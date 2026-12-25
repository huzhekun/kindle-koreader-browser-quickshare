//! One Quick Share transfer, from the phone's first frame to the last byte.
//! Knows nothing about the transport: frames go in, `out` collects replies.
use crate::crypto::{self, Keys};
use crate::pb::{out, Msg, Out};
use crate::{log, random};
use p256::SecretKey;
use sha2::{Digest, Sha512};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

type Res<T> = Result<T, String>;

const FILE_TYPES: [&str; 6] = ["pdf", "epub", "html", "htm", "txt", "mobi"];
const MAX_FILES: usize = 20;
const MAX_TOTAL: u64 = 100 * 1024 * 1024;
const MAX_TEXT: usize = 256 * 1024;
// ConnectionResponseFrame.Status
const ACCEPT: u64 = 1;
const REJECT: u64 = 2;
const NOT_ENOUGH_SPACE: u64 = 3;
const UNSUPPORTED: u64 = 4;
const TIMED_OUT: u64 = 5;
const ANSWER_TIME: Duration = Duration::from_secs(60);

enum Step {
    Request,
    ClientInit,
    ClientFinish { mine: SecretKey, commitment: Vec<u8>, client_init: Vec<u8>, server_init: Vec<u8> },
    Response(Keys),
    Secure(Keys),
    Over,
}

struct Incoming {
    name: String,
    part: PathBuf,
    file: File,
    size: u64,
    got: u64,
}

impl Drop for Incoming {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.part); // already renamed when complete
    }
}

/// Removes what a killed receiver left behind.
#[cfg_attr(not(unix), allow(dead_code))]
pub fn remove_unfinished(inbox: &Path) {
    for f in fs::read_dir(inbox).into_iter().flatten().flatten() {
        let name = f.file_name();
        let id = name.to_str().and_then(|n| n.strip_prefix('.')?.strip_suffix(".part"));
        if id.is_some_and(|id| id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit())) {
            let _ = fs::remove_file(f.path());
        }
    }
}

/// Tells the plugin that files are on their way: keep awake, open nothing yet.
struct Receiving(PathBuf);

impl Drop for Receiving {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Where to save, and whom to ask before receiving files.
#[derive(Clone)]
pub struct Options {
    pub inbox: PathBuf,
    /// Folder for questions. We write `ask-ID` (sender, PIN, then one file per
    /// line) and wait for `answer-ID` holding "yes" or "no". `receiving-ID`
    /// exists while files are on their way. `None`: don't ask.
    pub ask: Option<PathBuf>,
}

#[derive(Default)]
struct Offer {
    files: Vec<(u64, String, u64)>,
    texts: Vec<(u64, String)>,
}

struct Question {
    ask: PathBuf,
    answer: PathBuf,
    since: Instant,
    offer: Offer,
}

impl Drop for Question {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.ask);
        let _ = fs::remove_file(&self.answer);
    }
}

pub struct Session {
    pub out: Vec<Vec<u8>>,
    /// Everything arrived, or the transfer was refused: nothing more to do.
    pub done: bool,
    step: Step,
    dir: PathBuf,
    ask: Option<PathBuf>,
    question: Option<Question>,
    receiving: Option<Receiving>,
    sender: String,
    pin: String,
    introduced: bool,
    buffers: HashMap<u64, Vec<u8>>,
    texts: HashMap<u64, String>,
    files: HashMap<u64, Incoming>,
}

/// An OfflineFrame of this type, with its content in the matching field.
fn offline(kind: u64, content: Out) -> Vec<u8> {
    out().int(1, 1).msg(2, out().int(1, kind).msg(kind as u32 + 1, content)).0
}

/// A sharing Frame. Its content fields are numbered the same way.
fn sharing(kind: u64, content: Out) -> Vec<u8> {
    offline(kind, content)
}

impl Session {
    pub fn new(options: &Options) -> Self {
        Session {
            out: vec![],
            done: false,
            step: Step::Request,
            dir: options.inbox.clone(),
            ask: options.ask.clone(),
            question: None,
            receiving: None,
            sender: String::new(),
            pin: String::new(),
            introduced: false,
            buffers: HashMap::new(),
            texts: HashMap::new(),
            files: HashMap::new(),
        }
    }

    /// After an error the connection must be dropped.
    pub fn on_frame(&mut self, frame: &[u8]) -> Res<()> {
        let bad = "malformed message";
        match std::mem::replace(&mut self.step, Step::Over) {
            Step::Request => {
                let v1 = Msg::parse(frame).and_then(|m| m.msg(2)).ok_or(bad)?;
                let request = v1.msg(2).ok_or("expected a connection request")?;
                self.sender = sender(&request);
                log("phone connected");
                self.step = Step::ClientInit;
            }
            Step::ClientInit => self.client_init(frame)?,
            Step::ClientFinish { mine, commitment, client_init, server_init } => {
                if Sha512::digest(frame)[..] != commitment[..] {
                    return Err("key does not match its commitment".into());
                }
                let m = Msg::parse(frame).ok_or(bad)?;
                let data = m.msg(2).filter(|_| m.int(1) == Some(4)).ok_or("expected a client finish")?;
                let peer = data.bytes(1).and_then(crypto::decode_public).ok_or("bad public key")?;
                let keys = Keys::derive(&mine, &peer, &client_init, &server_init, true);
                log(&format!("keys agreed, PIN {}", keys.pin));
                self.pin = keys.pin.clone();
                self.step = Step::Response(keys);
            }
            Step::Response(keys) => {
                let v1 = Msg::parse(frame).and_then(|m| m.msg(2)).ok_or(bad)?;
                let response = v1.msg(3).ok_or("expected a connection response")?;
                // Newer phones answer in field 3 (1 = accept), older ones in field 1 (0 = ok).
                if !matches!((response.int(3), response.int(1)), (Some(1), _) | (None, None | Some(0))) {
                    return Err("the phone refused the connection".into());
                }
                self.out.push(offline(2, out().int(1, 0).int(3, 1).msg(4, out().int(1, 100))));
                self.step = Step::Secure(keys);
                let rnd = |n: usize| -> Res<Vec<u8>> { Ok(random::<72>().map_err(|e| e.to_string())?[..n].to_vec()) };
                self.send_sharing(&sharing(3, out().bytes(1, &rnd(72)?).bytes(2, &rnd(6)?)))?;
            }
            Step::Secure(mut keys) => {
                let plain = keys.open(frame)?;
                self.step = Step::Secure(keys);
                self.offline_frame(&plain)?;
            }
            Step::Over => {}
        }
        Ok(())
    }

    /// Call every 10 seconds or so while connected.
    pub fn keep_alive(&mut self) -> Res<()> {
        if matches!(self.step, Step::Secure(_)) && !self.done {
            self.send(&offline(5, out().int(1, 0)))?;
        }
        Ok(())
    }

    /// Call at least every second: notices the answer to a question.
    pub fn tick(&mut self) -> Res<()> {
        let Some(q) = &self.question else { return Ok(()) };
        let answer = fs::read_to_string(&q.answer).unwrap_or_default();
        let status = match answer.trim() {
            "yes" => ACCEPT,
            "no" => REJECT,
            _ if q.since.elapsed() > ANSWER_TIME => TIMED_OUT,
            _ => return Ok(()),
        };
        let offer = self.question.take().map(|mut q| std::mem::take(&mut q.offer)).unwrap_or_default();
        self.reply(status, offer)
    }

    fn client_init(&mut self, frame: &[u8]) -> Res<()> {
        let m = Msg::parse(frame).ok_or("malformed client init")?;
        let init = m.msg(2).filter(|_| m.int(1) == Some(2)).ok_or("expected a client init")?;
        if init.int(1) != Some(1) || init.bytes(2).map(<[u8]>::len) != Some(32) {
            return Err("unsupported key exchange version".into());
        }
        if init.bytes(4) != Some(b"AES_256_CBC-HMAC_SHA256") {
            return Err(format!("unsupported encryption {:?}", init.text(4)));
        }
        let commitment = init
            .all(3)
            .filter_map(Msg::parse)
            .find(|c| c.int(1) == Some(100))
            .and_then(|c| c.bytes(2))
            .ok_or("no P-256 key offered")?;
        let mine = crypto::keypair()?;
        let nonce: [u8; 32] = random().map_err(|e| e.to_string())?;
        let init = out().int(1, 1).bytes(2, &nonce).int(3, 100).bytes(4, &crypto::encode_public(&mine));
        let server_init = out().int(1, 3).msg(2, init).0;
        self.out.push(server_init.clone());
        self.step = Step::ClientFinish { mine, commitment: commitment.into(), client_init: frame.into(), server_init };
        Ok(())
    }

    fn send(&mut self, plain: &[u8]) -> Res<()> {
        let Step::Secure(keys) = &mut self.step else { return Err("not encrypted yet".into()) };
        let sealed = keys.seal(plain)?;
        self.out.push(sealed);
        Ok(())
    }

    /// Sends a sharing Frame as a bytes payload: the data, then an empty last chunk.
    fn send_sharing(&mut self, body: &[u8]) -> Res<()> {
        let id = u64::from_ne_bytes(random().map_err(|e| e.to_string())?) >> 1;
        let len = body.len() as u64;
        for (flags, offset, body) in [(0, 0, body), (1, len, &[][..])] {
            let header = out().int(1, id).int(2, 1).int(3, len).int(4, 0);
            let chunk = out().int(1, flags).int(2, offset).bytes(3, body);
            self.send(&offline(3, out().int(1, 1).msg(2, header).msg(3, chunk)))?;
        }
        Ok(())
    }

    fn finish(&mut self) -> Res<()> {
        self.done = true;
        self.receiving = None;
        self.send(&offline(6, out()))
    }

    fn offline_frame(&mut self, plain: &[u8]) -> Res<()> {
        let v1 = Msg::parse(plain).and_then(|m| m.msg(2)).ok_or("malformed frame")?;
        match v1.int(1) {
            Some(3) if self.done => Ok(()), // refused or complete: nothing more is wanted
            Some(3) => {
                let t = v1.msg(4).ok_or("malformed payload")?;
                let header = t.msg(2).ok_or("payload without header")?;
                if t.int(1) == Some(2) {
                    // 1 = error, 2 = cancelled
                    if let Some(1 | 2) = t.msg(4).and_then(|c| c.int(1)) {
                        return Err("the phone cancelled the transfer".into());
                    }
                    return Ok(());
                }
                let Some(chunk) = t.msg(3).filter(|_| t.int(1) == Some(1)) else { return Ok(()) };
                let id = header.int(1).unwrap_or(0);
                let (offset, body) = (chunk.int(2).unwrap_or(0), chunk.bytes(3).unwrap_or(&[]));
                let last = chunk.int(1).unwrap_or(0) & 1 == 1;
                match header.int(2) {
                    Some(1) => self.bytes_chunk(id, offset, body, last),
                    Some(2) => self.file_chunk(id, offset, body, last),
                    other => Err(format!("unsupported payload type {other:?}")),
                }
            }
            Some(5) => {
                let k = v1.msg(6);
                if k.as_ref().and_then(|k| k.int(1)) == Some(1) {
                    return Ok(()); // an answer to ours
                }
                let mut reply = out().int(1, 1);
                if let Some(seq) = k.and_then(|k| k.int(2)) {
                    reply = reply.int(2, seq);
                }
                self.send(&offline(5, reply))
            }
            Some(6) => {
                let wants_ack = v1.msg(7).and_then(|d| d.int(1)) == Some(1);
                log(&format!("the phone said goodbye{}", if wants_ack { ", asking for an answer" } else { "" }));
                if wants_ack {
                    self.send(&offline(6, out().int(2, 1)))?;
                }
                if !self.done {
                    return Err("the phone left before finishing".into());
                }
                Ok(())
            }
            other => {
                log(&format!("ignoring frame type {other:?}"));
                Ok(())
            }
        }
    }

    fn bytes_chunk(&mut self, id: u64, offset: u64, body: &[u8], last: bool) -> Res<()> {
        if self.buffers.len() >= 16 && !self.buffers.contains_key(&id) {
            return Err("too many messages at once".into());
        }
        let buffer = self.buffers.entry(id).or_default();
        if offset != buffer.len() as u64 || buffer.len() + body.len() > MAX_TEXT {
            return Err("message out of order or too large".into());
        }
        buffer.extend(body);
        if !last {
            return Ok(());
        }
        let data = self.buffers.remove(&id).unwrap_or_default();
        if let Some(title) = self.texts.remove(&id) {
            self.save_text(&title, &String::from_utf8_lossy(&data))?;
            return self.check_done();
        }
        let v1 = Msg::parse(&data).and_then(|m| m.msg(2)).ok_or("malformed sharing message")?;
        match v1.int(1) {
            Some(1) => self.introduction(&v1.msg(2).ok_or("empty introduction")?),
            Some(3) => self.send_sharing(&sharing(4, out().int(1, 3))), // pairing: "unable"
            Some(6) => Err("the phone cancelled the transfer".into()),
            _ => Ok(()),
        }
    }

    fn introduction(&mut self, intro: &Msg) -> Res<()> {
        if std::mem::replace(&mut self.introduced, true) {
            return Err("second introduction".into());
        }
        let count = intro.all(1).chain(intro.all(2)).take(MAX_FILES + 1).count();
        if count == 0 || count > MAX_FILES || [4, 5, 7].iter().any(|&f| intro.bytes(f).is_some()) {
            return self.reply(UNSUPPORTED, Offer::default());
        }
        let files: Vec<Msg> = intro.all(1).filter_map(Msg::parse).collect();
        let texts: Vec<Msg> = intro.all(2).filter_map(Msg::parse).collect();
        let mut ids: Vec<_> = files.iter().filter_map(|f| f.int(3)).chain(texts.iter().filter_map(|t| t.int(4))).collect();
        ids.sort_unstable();
        ids.dedup();
        if ids.len() != count {
            return self.reply(UNSUPPORTED, Offer::default());
        }
        let total = files.iter().try_fold(0u64, |sum, f| sum.checked_add(f.int(4).unwrap_or(0)));
        let supported = files.iter().all(|f| file_name(&f.text(1).unwrap_or_default()).is_some());
        let status = if !supported {
            UNSUPPORTED
        } else if total.is_none_or(|t| t > MAX_TOTAL || !has_room(&self.dir, t)) {
            NOT_ENOUGH_SPACE
        } else {
            ACCEPT
        };
        if status != ACCEPT {
            return self.reply(status, Offer::default());
        }
        let mut offer = Offer::default();
        log(&format!("offered {} files and {} texts", files.len(), texts.len()));
        for f in &files {
            let name = file_name(&f.text(1).unwrap_or_default()).ok_or("bad name")?;
            offer.files.push((f.int(3).ok_or("file without an id")?, name, f.int(4).unwrap_or(0)));
        }
        for t in &texts {
            offer.texts.push((t.int(4).ok_or("text without an id")?, t.text(2).unwrap_or_default()));
        }
        match self.ask.clone() {
            Some(dir) if !offer.files.is_empty() => self.question(&dir, offer).map_err(|e| e.to_string()),
            _ => self.reply(ACCEPT, offer),
        }
    }

    fn question(&mut self, dir: &Path, offer: Offer) -> std::io::Result<()> {
        let id = u32::from_ne_bytes(random()?);
        let mut text = format!("{}\n{}\n", self.sender, self.pin);
        for (_, name, size) in &offer.files {
            text += &format!("{name} ({})\n", human(*size));
        }
        let ask = dir.join(format!("ask-{id:08x}"));
        let q = Question { ask: ask.clone(), answer: dir.join(format!("answer-{id:08x}")), since: Instant::now(), offer };
        let draft = dir.join(format!("draft-{id:08x}"));
        fs::write(&draft, text)?;
        fs::rename(&draft, &ask)?;
        self.question = Some(q);
        log("asking the user");
        Ok(())
    }

    fn reply(&mut self, status: u64, offer: Offer) -> Res<()> {
        if status == ACCEPT {
            self.expect(offer).map_err(|e| e.to_string())?;
        }
        log(&format!("answered with status {status}"));
        self.send_sharing(&sharing(2, out().int(1, status)))?;
        if status != ACCEPT {
            self.finish()?;
        }
        Ok(())
    }

    /// From here on these items may arrive. Nothing else is ever stored.
    fn expect(&mut self, offer: Offer) -> std::io::Result<()> {
        if let Some(dir) = self.ask.as_ref().filter(|_| !offer.files.is_empty()) {
            let mark = Receiving(dir.join(format!("receiving-{:08x}", u32::from_ne_bytes(random()?))));
            fs::write(&mark.0, "")?;
            self.receiving = Some(mark);
        }
        for (id, name, size) in offer.files {
            fs::create_dir_all(&self.dir)?;
            // Not the phone's number for it: two phones could pick the same.
            let part = self.dir.join(format!(".{:016x}.part", u64::from_ne_bytes(random()?)));
            let file = File::create_new(&part)?;
            self.files.insert(id, Incoming { name, part, file, size, got: 0 });
        }
        self.texts.extend(offer.texts);
        Ok(())
    }

    fn file_chunk(&mut self, id: u64, offset: u64, body: &[u8], last: bool) -> Res<()> {
        let f = self.files.get_mut(&id).ok_or("a file nobody announced")?;
        let end = f.got + body.len() as u64;
        if offset != f.got || end > f.size {
            return Err("file data out of order or larger than announced".into());
        }
        f.file.write_all(body).map_err(|e| e.to_string())?;
        f.got = end;
        if !last {
            return Ok(());
        }
        if f.got != f.size {
            return Err("file ended early".into());
        }
        f.file.sync_all().map_err(|e| e.to_string())?;
        let target = claim(&self.dir, &f.name).map_err(|e| e.to_string())?;
        if let Err(e) = fs::rename(&f.part, &target) {
            let _ = fs::remove_file(&target);
            return Err(e.to_string());
        }
        let name = target.file_name().unwrap_or_default().to_string_lossy().into_owned();
        self.files.remove(&id);
        self.note("file", &name, "")?;
        self.check_done()
    }

    fn save_text(&mut self, title: &str, text: &str) -> Res<()> {
        if let Some(url) = find_url(text) {
            // Phones cut the title short or repeat the address in it: keep it only as a hint.
            return self.note("link", url, title);
        }
        fs::create_dir_all(&self.dir).map_err(|e| e.to_string())?;
        let target = claim(&self.dir, "Shared text.txt").map_err(|e| e.to_string())?;
        fs::write(&target, text).map_err(|e| e.to_string())?;
        let name = target.file_name().unwrap_or_default().to_string_lossy().into_owned();
        self.note("text", &name, "")
    }

    /// Adds a line to the inbox: `kind TAB link-or-file-name TAB title TAB sender`.
    /// Kinds: link, file (the user was asked first), text (nobody was asked).
    fn note(&mut self, kind: &str, what: &str, title: &str) -> Res<()> {
        let title: String = title.chars().map(|c| if hidden(c) { ' ' } else { c }).collect();
        // Not what: a declined link must not be left in the log.
        log(&format!("RECEIVED {kind}"));
        fs::create_dir_all(&self.dir).map_err(|e| e.to_string())?;
        let mut inbox = File::options().create(true).append(true).open(self.dir.join("inbox.tsv")).map_err(|e| e.to_string())?;
        inbox.write_all(format!("{kind}\t{what}\t{title}\t{}\n", self.sender).as_bytes()).and_then(|_| inbox.sync_all()).map_err(|e| e.to_string())
    }

    fn check_done(&mut self) -> Res<()> {
        if self.introduced && self.files.is_empty() && self.texts.is_empty() {
            self.finish()?;
        }
        Ok(())
    }
}

/// Characters that do not show, or that change the order of others: they could
/// make a name look like something else.
fn hidden(c: char) -> bool {
    c.is_control() || matches!(c, '\u{61c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{2069}' | '\u{feff}')
}

/// The phone's name, from its endpoint info: flags, 16 bytes, length, name.
fn sender(request: &Msg) -> String {
    let info = request.bytes(6).unwrap_or(&[]);
    let name = info.get(17).and_then(|&n| info.get(18..18 + n as usize));
    let name = name.map(|n| String::from_utf8_lossy(n).into_owned()).or_else(|| request.text(2)).unwrap_or_default();
    let name: String = name.chars().filter(|&c| !hidden(c)).take(40).collect();
    if name.trim().is_empty() { "A phone".into() } else { name.trim().into() }
}

fn human(size: u64) -> String {
    match size {
        0..=1023 => format!("{size} bytes"),
        1024..=1048575 => format!("{} KB", size / 1024),
        _ => format!("{:.1} MB", size as f64 / 1048576.0),
    }
}

/// The first web address in the text, if any.
fn find_url(text: &str) -> Option<&str> {
    text.split_whitespace().find(|w| {
        let lower = w.get(..8).unwrap_or(w).to_ascii_lowercase();
        (lower.starts_with("http://") || lower.starts_with("https://")) && w.len() > 10 && w.len() < 8192 && !w.contains(hidden)
    })
}

/// A safe file name, or `None` for a type the Kindle cannot open.
fn file_name(raw: &str) -> Option<String> {
    let base = raw.rsplit(['/', '\\']).next()?;
    let clean: String = base.chars().map(|c| if hidden(c) || r#"<>:"|?*"#.contains(c) { '_' } else { c }).collect();
    let (stem, ext) = clean.rsplit_once('.')?;
    let ext = ext.to_ascii_lowercase();
    let stem: String = stem.trim_matches([' ', '.']).chars().take(80).collect();
    FILE_TYPES.contains(&&*ext).then(|| format!("{}.{ext}", if stem.is_empty() { "Shared" } else { stem.trim_end() }))
}

/// Creates an empty file under this name, or a numbered one if it is taken.
fn claim(dir: &Path, name: &str) -> std::io::Result<PathBuf> {
    let (stem, ext) = name.rsplit_once('.').unwrap_or((name, "txt"));
    for n in 1.. {
        let path = dir.join(if n == 1 { name.to_string() } else { format!("{stem} ({n}).{ext}") });
        match File::create_new(&path) {
            Ok(_) => return Ok(path),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }
    unreachable!()
}

/// Leaves at least 200 MB free. An unknown amount counts as enough.
#[cfg(unix)]
fn has_room(dir: &Path, need: u64) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let _ = fs::create_dir_all(dir);
    let Ok(path) = std::ffi::CString::new(dir.as_os_str().as_bytes()) else { return true };
    let mut s: libc::statvfs64 = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs64(path.as_ptr(), &mut s) } != 0 {
        return true;
    }
    s.f_bavail as u64 * s.f_frsize as u64 > need + 200 * 1024 * 1024
}
#[cfg(not(unix))]
fn has_room(_: &Path, _: u64) -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        let name = |s: &str| file_name(s);
        assert_eq!(name("My page.PDF").unwrap(), "My page.pdf");
        assert_eq!(name("../../etc/a:b.epub").unwrap(), "a_b.epub");
        assert_eq!(name("..\\..\\x.txt").unwrap(), "x.txt");
        assert_eq!(name(".pdf").unwrap(), "Shared.pdf");
        assert!(name(&format!("{}.pdf", "é".repeat(300))).unwrap().chars().count() == 84);
        assert_eq!(name("a\u{202e}fdp.exe.txt").unwrap(), "a_fdp.exe.txt");
        for bad in ["run.sh", "noext", "x.pdf.lua", "x.pdf/", ""] {
            assert!(name(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn urls() {
        assert_eq!(find_url("Title here https://a.example/x?y=1"), Some("https://a.example/x?y=1"));
        assert_eq!(find_url("HTTPS://a.example"), Some("HTTPS://a.example"));
        for none in ["", "javascript:alert(1)", "file:///etc/passwd", "http://", "ééééé", "https://a.example/\u{202e}x"] {
            assert_eq!(find_url(none), None, "{none}");
        }
    }
    /// A session past the handshake, asking in the same folder it saves to.
    fn ready(name: &str) -> Session {
        let dir = std::env::temp_dir().join(format!("qs-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let (a, b) = (crypto::keypair().unwrap(), crypto::keypair().unwrap());
        let peer = crypto::decode_public(&crypto::encode_public(&b)).unwrap();
        let mut s = Session::new(&Options { inbox: dir.clone(), ask: Some(dir) });
        s.step = Step::Secure(Keys::derive(&a, &peer, b"c", b"s", true));
        s
    }
    fn payload(kind: u64, id: u64, body: &[u8]) -> Vec<u8> {
        let chunk = out().int(1, 1).int(2, 0).bytes(3, body);
        offline(3, out().int(1, 1).msg(2, out().int(1, id).int(2, kind)).msg(3, chunk))
    }
    fn file(id: u64, size: u64) -> Out {
        out().bytes(1, b"a.txt").int(3, id).int(4, size)
    }
    fn text(id: u64) -> Out {
        out().bytes(2, b"T").int(3, 1).int(4, id)
    }
    fn offer(s: &mut Session, intro: Out) {
        s.offline_frame(&payload(1, 1, &offline(1, intro))).unwrap();
    }
    fn listed(s: &Session) -> Vec<String> {
        let mut names: Vec<_> = fs::read_dir(&s.dir).unwrap().map(|f| f.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        names
    }
    fn answer(s: &mut Session, word: &str) {
        fs::write(&s.question.as_ref().unwrap().answer, word).unwrap();
        s.tick().unwrap();
    }

    #[test]
    fn declined_files_are_never_stored() {
        for word in ["no", ""] {
            let mut s = ready(&format!("declined{word}"));
            offer(&mut s, out().msg(1, file(7, 5)).msg(2, text(8)));
            assert!(s.offline_frame(&payload(2, 7, b"hello")).is_err(), "taken before the answer");
            if word.is_empty() {
                s.question.as_mut().unwrap().since -= ANSWER_TIME * 2;
            }
            answer(&mut s, word);
            assert!(s.done);
            s.offline_frame(&payload(2, 7, b"hello")).unwrap();
            s.offline_frame(&payload(1, 8, b"https://a.example")).unwrap();
            offer(&mut s, out().msg(2, text(9)));
            assert_eq!(listed(&s), [""; 0]);
        }
    }

    #[test]
    fn accepted_files_arrive_whole_and_under_a_free_name() {
        let mut s = ready("accepted");
        fs::write(s.dir.join("a.txt"), "mine").unwrap();
        offer(&mut s, out().msg(1, file(7, 5)).msg(2, text(8)));
        answer(&mut s, "yes");
        assert_eq!(listed(&s).iter().filter(|n| n.starts_with("receiving-")).count(), 1);
        s.offline_frame(&payload(2, 7, b"hello")).unwrap();
        s.offline_frame(&payload(1, 8, b"just words")).unwrap();
        assert!(s.done);
        assert_eq!(listed(&s), ["Shared text.txt", "a (2).txt", "a.txt", "inbox.tsv"]);
        assert_eq!(fs::read_to_string(s.dir.join("a.txt")).unwrap(), "mine");
        assert_eq!(fs::read_to_string(s.dir.join("a (2).txt")).unwrap(), "hello");
        assert_eq!(fs::read_to_string(s.dir.join("inbox.tsv")).unwrap(), "file\ta (2).txt\t\t\ntext\tShared text.txt\t\t\n");
    }

    #[test]
    fn same_number_twice_and_too_many_are_refused() {
        let mut s = ready("twice");
        offer(&mut s, out().msg(1, file(7, 5)).msg(1, file(7, 5)));
        assert!(s.done && s.question.is_none());
        let mut s = ready("many");
        offer(&mut s, (0..=MAX_FILES as u64).fold(out(), |o, i| o.msg(1, file(i, 5))));
        assert!(s.done && s.question.is_none());
    }

    #[test]
    fn two_phones_with_the_same_number() {
        let (mut a, mut b) = (ready("a"), ready("b"));
        b.dir = a.dir.clone();
        for s in [&mut a, &mut b] {
            offer(s, out().msg(1, file(7, 5)));
            answer(s, "yes");
        }
        a.offline_frame(&payload(2, 7, b"aaaaa")).unwrap();
        b.offline_frame(&payload(2, 7, b"bbbbb")).unwrap();
        assert_eq!(fs::read_to_string(a.dir.join("a.txt")).unwrap(), "aaaaa");
        assert_eq!(fs::read_to_string(a.dir.join("a (2).txt")).unwrap(), "bbbbb");
    }

    #[test]
    fn leftovers() {
        let s = ready("left");
        for n in [".0123456789abcdef.part", ".abcdefghijklmnop.part", ".hidden.part", "x.part"] {
            fs::write(s.dir.join(n), "").unwrap();
        }
        remove_unfinished(&s.dir);
        assert_eq!(listed(&s), [".abcdefghijklmnop.part", ".hidden.part", "x.part"]);
    }
}
