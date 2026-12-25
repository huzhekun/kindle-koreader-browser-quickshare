//! Pictures for the page viewer: finds the best address for each, downloads
//! them with the system's curl, and leaves drawing them to the viewer (MuPDF).
//! Only very large ones become grey JPEGs of screen size first, to save memory.
use image::{DynamicImage, GrayImage, ImageDecoder, ImageFormat, ImageReader};
use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{channel, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use std::{fs, io};

const MAX_IMAGES: usize = 100;
const MAX_FILE: u64 = 8 * 1024 * 1024;
/// The viewer reads JPEGs at reduced size: 14 megapixels take it 0.5 s and 13 MB.
const MAX_JPEG_PIXELS: u64 = 40_000_000;
/// It unpacks other formats completely (8 megapixels: 1.5 s, 58 MB; 16: 100 MB), so larger
/// ones are converted here. So is everything once a page has PLENTY of data: the files and
/// the viewer's copies are in memory, and a screen-size grey JPEG looks the same on this screen.
const LARGE_PIXELS: u64 = 8_100_000;
const MAX_PIXELS: u64 = 16_000_000;
const PLENTY: u64 = 10 * 1024 * 1024;
/// Not worth converting for its size: that takes a Kindle 0.3 s for each.
const SMALL: u64 = 256 * 1024;
/// Downloads stop when a page's pictures reach this, as they come from the web.
const MAX_PAGE: u64 = 50 * 1024 * 1024;
/// What is left of them after converting: PLENTY, and up to about SMALL for each of the others.
const MAX_STORED: u64 = 30 * 1024 * 1024;
/// Downloads wait while there are pictures to convert and the folder, unfinished files
/// included, holds this much: the network can be faster than converting.
const PAUSE: u64 = 30 * 1024 * 1024;
/// Downloads stop when it holds this much. The disk in memory has 64 MB, for everything.
/// Must exceed PARALLEL largest files plus KEEP, or huge ones would never finish.
const MAX_FOLDER: u64 = 46 * 1024 * 1024;
const PARALLEL: &str = "4";
/// Largest unpacked picture to convert.
const MAX_UNPACKED: u64 = 64 * 1024 * 1024;
/// Icons and tracking pixels.
const MIN_SIDE: u32 = 40;
/// A web pixel is this many Kindle pixels at most.
const ENLARGE: f32 = 1.8;
const DOWNLOAD_SECS: u32 = 45;
/// Gives up on a picture that gets fewer bytes a second than this, for SLOW_SECS.
const SLOW_BYTES: &str = "50000";
const SLOW_SECS: &str = "10";
/// After this, what is there is shown while the rest is downloaded.
const FIRST_SHOWN: Duration = Duration::from_secs(14);
/// After this, the rest stay captions.
const TOTAL_TIME: Duration = Duration::from_secs(120);
/// Wide enough for the text column; twice the pixels take twice as long.
const ENOUGH: f32 = 800.0;
/// Kept for going back to a page. The folder is in memory, so not much.
const KEEP: u64 = 12 * 1024 * 1024;

pub struct Picture {
    pub file: String,
    pub width: u32,
    pub height: u32,
}

/// The address to use from `src` and `srcset`: the smallest that fills the screen.
pub fn best_source(src: &str, srcset: &str) -> Option<String> {
    let mut best: Option<(f32, &str)> = None;
    let mut rest = srcset;
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_whitespace() || c == ',');
        if rest.is_empty() {
            break;
        }
        // An address ends at a space, and may contain commas but not end with one.
        let (mut url, after) = rest.split_once(char::is_whitespace).unwrap_or((rest, ""));
        let mut size = "";
        rest = after;
        if url.ends_with(',') {
            url = url.trim_end_matches(',');
        } else {
            (size, rest) = after.split_once(',').unwrap_or((after, ""));
        }
        let number = |unit| size.trim().strip_suffix(unit).and_then(|n| n.parse::<f32>().ok());
        // Without the real width: assume 500 at normal density.
        let width = number('w').or(number('x').map(|x| x * 500.0)).unwrap_or(500.0);
        let better = best.is_none_or(|(b, _)| if b < ENOUGH { width > b } else { width >= ENOUGH && width < b });
        if better && usable(url) {
            best = Some((width, url));
        }
    }
    best.map(|(_, url)| url).or(Some(src).filter(|s| usable(s))).map(str::to_string)
}

fn usable(url: &str) -> bool {
    !url.is_empty() && !url.starts_with("data:") && !url.starts_with("blob:")
}

pub fn absolute(base: &str, url: &str) -> String {
    let Some((scheme, rest)) = base.split_once("://") else { return url.into() };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    let path = rest[host.len()..].split(['?', '#']).next().unwrap_or("");
    if url.split(['/', '?', '#']).next().is_some_and(|start| start.contains(':')) {
        url.into()
    } else if url.starts_with("//") {
        format!("{scheme}:{url}")
    } else if url.starts_with('/') {
        format!("{scheme}://{host}{url}")
    } else {
        format!("{scheme}://{host}{}/{url}", path.rsplit_once('/').map_or("", |(dir, _)| dir))
    }
}

/// Web addresses only, and nothing that could end the quotes in curl's config.
fn downloadable(url: &str) -> bool {
    let path = url.split(['?', '#']).next().unwrap_or("").to_ascii_lowercase();
    (url.starts_with("https://") || url.starts_with("http://"))
        && !path.ends_with(".svg")
        && !url.contains(|c: char| c.is_control() || c.is_whitespace() || c == '"' || c == '\\')
}

/// A running curl, or None once it is stopped.
type Running = Arc<Mutex<Option<Child>>>;

/// Halts curl or lets it go on.
fn halt(curl: &Running, halt: bool) {
    #[cfg(target_os = "linux")]
    if let Some(child) = &*curl.lock().unwrap() {
        unsafe { libc::kill(child.id() as i32, if halt { libc::SIGSTOP } else { libc::SIGCONT }) };
    }
    #[cfg(not(target_os = "linux"))]
    let _ = (curl, halt);
}

fn stop(curl: &Running) {
    if let Some(mut child) = curl.lock().unwrap().take() {
        let _ = child.kill();
        let _ = child.wait();
    }
}

fn folder_size(dir: &Path) -> u64 {
    files(dir).iter().map(|f| f.1).sum()
}

/// Calls `ready` for each file as soon as it is complete, until that returns false, and with
/// None once FIRST_SHOWN is over.
fn download(jobs: &[(String, PathBuf)], dir: &Path, mut ready: impl FnMut(Option<&Path>) -> bool) -> io::Result<()> {
    let mut config = String::new();
    for (url, raw) in jobs {
        let file = raw.to_string_lossy().replace('\\', "\\\\").replace('"', "\\\"");
        config += &format!("url = \"{url}\"\noutput = \"{file}\"\n");
    }
    let mut command = Command::new("curl");
    #[cfg(target_os = "linux")]
    unsafe {
        use std::os::unix::process::CommandExt;
        command.pre_exec(crate::stop_with_parent);
    }
    let mut curl = command
        .args(["--silent", "--parallel", "--parallel-max", PARALLEL, "--globoff", "--location", "--max-redirs", "4"])
        .args(["--proto", "=http,https", "--proto-redir", "=http,https", "--connect-timeout", "5"])
        .args(["--max-time", &DOWNLOAD_SECS.to_string(), "--max-filesize", &MAX_FILE.to_string(), "--fail"])
        .args(["--speed-limit", SLOW_BYTES, "--speed-time", SLOW_SECS])
        .args(["--user-agent", "Mozilla/5.0 (compatible; KOReader)"])
        .args(["--write-out", "%{stderr}%{exitcode} %{filename_effective}\\n"])
        .args(["--header", "Accept: image/webp,image/jpeg,image/png,image/gif;q=0.8", "--config", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped()) // unlike stdout, not held back until the end
        .spawn()?;
    if let Some(mut stdin) = curl.stdin.take() {
        stdin.write_all(config.as_bytes())?;
    }
    let finished = curl.stderr.take().map(BufReader::new);
    let curl: Running = Arc::new(Mutex::new(Some(curl)));
    let (tell, lines) = channel();
    let to_do = Arc::new(AtomicUsize::new(0)); // finished downloads that `ready` has not had yet
    std::thread::spawn({
        let to_do = to_do.clone();
        move || {
            for line in finished.into_iter().flat_map(BufRead::lines).map_while(Result::ok) {
                to_do.fetch_add(1, Ordering::Relaxed);
                if tell.send(line).is_err() {
                    break;
                }
            }
        }
    });
    // Queued downloads each get the full time, so the total needs its own limit.
    let (over, wait) = channel::<()>();
    let start = Instant::now();
    let limit = std::thread::spawn({
        let (curl, dir, to_do) = (curl.clone(), dir.to_path_buf(), to_do.clone());
        move || {
            let mut halted = false;
            while wait.recv_timeout(Duration::from_millis(50)) == Err(RecvTimeoutError::Timeout) && start.elapsed() < TOTAL_TIME {
                let size = folder_size(&dir);
                if size >= MAX_FOLDER {
                    break;
                }
                // Not when there is nothing to convert: then only going on makes room.
                let enough = size > PAUSE && to_do.load(Ordering::Relaxed) > 0;
                if enough != halted {
                    halted = enough;
                    halt(&curl, halted);
                }
            }
            stop(&curl);
        }
    });
    let mut first = true;
    loop {
        let time = if first { FIRST_SHOWN.saturating_sub(start.elapsed()) } else { TOTAL_TIME };
        let more = match lines.recv_timeout(time) {
            Ok(line) => {
                let more = line.strip_prefix("0 ").is_none_or(|file| ready(Some(Path::new(file))));
                to_do.fetch_sub(1, Ordering::Relaxed);
                more
            }
            Err(RecvTimeoutError::Timeout) if first => true,
            Err(_) => false,
        };
        if !more {
            break;
        }
        if first && start.elapsed() >= FIRST_SHOWN {
            first = false;
            ready(None);
        }
    }
    drop(over);
    let _ = limit.join();
    Ok(())
}

/// Halves (or thirds, ...) by averaging, then interpolates the rest. The image
/// crate's own resize takes most of a second per picture on a Kindle.
fn resize(from: GrayImage, w: u32, h: u32) -> GrayImage {
    if from.dimensions() == (w, h) {
        return from;
    }
    let step = (from.width() / w).min(from.height() / h).max(1) as usize;
    let (mut fw, mut fh, mut src) = (from.width() as usize, from.height() as usize, from.into_raw());
    if step > 1 {
        let (nw, nh) = (fw / step, fh / step);
        let mut small = Vec::with_capacity(nw * nh);
        for y in 0..nh {
            for x in 0..nw {
                let rows = (0..step).map(|r| &src[(y * step + r) * fw + x * step..][..step]);
                let sum: u32 = rows.flatten().map(|&p| p as u32).sum();
                small.push((sum / (step * step) as u32) as u8);
            }
        }
        (fw, fh, src) = (nw, nh, small);
    }
    // For each target position: the source position before it, and 256ths beyond that.
    let places = |from: usize, to: usize| -> Vec<(usize, u32)> {
        let place = |i: usize| ((2 * i + 1) * from * 128 / to).saturating_sub(128).min((from - 1) * 256);
        (0..to).map(|i| (place(i) / 256, (place(i) % 256) as u32)).collect()
    };
    let columns = places(fw, w as usize);
    let mut out = Vec::with_capacity((w * h) as usize);
    for (y, fy) in places(fh, h as usize) {
        let above = &src[y * fw..][..fw];
        let below = &src[(y + 1).min(fh - 1) * fw..][..fw];
        for &(x, fx) in &columns {
            let right = (x + 1).min(fw - 1);
            let top = above[x] as u32 * (256 - fx) + above[right] as u32 * fx;
            let bottom = below[x] as u32 * (256 - fx) + below[right] as u32 * fx;
            out.push(((top * (256 - fy) + bottom * fy + 32768) >> 16) as u8);
        }
    }
    GrayImage::from_raw(w, h, out).expect("sizes match")
}

/// How large to show a picture.
fn fit((w, h): (u32, u32), max: (u32, u32)) -> (u32, u32) {
    let scale = (max.0 as f32 / w as f32).min(max.1 as f32 / h as f32).min(ENLARGE);
    let size = |n: u32| ((n as f32 * scale).round() as u32).max(1);
    (size(w), size(h))
}

fn inspect(path: &Path) -> Option<(ImageFormat, (u32, u32))> {
    let reader = ImageReader::open(path).ok()?.with_guessed_format().ok()?;
    Some((reader.format()?, reader.into_dimensions().ok()?))
}

/// Turns a finished download into a picture at `target`. Returns its size in bytes.
fn accept(raw: &Path, target: &Path, max: (u32, u32), so_far: u64) -> Option<u64> {
    let bytes = fs::metadata(raw).ok()?.len();
    let (format, (w, h)) = inspect(raw)?;
    let pixels = w as u64 * h as u64;
    if bytes > MAX_FILE || w < MIN_SIDE || h < MIN_SIDE {
        return None;
    }
    let easy = if format == ImageFormat::Jpeg { MAX_JPEG_PIXELS } else { LARGE_PIXELS };
    if pixels <= easy && so_far + bytes <= if bytes <= SMALL { MAX_STORED } else { PLENTY } {
        fs::rename(raw, target).ok()?;
    } else if so_far < MAX_STORED && pixels <= MAX_PIXELS {
        // Under its final name only when complete: it is reused later.
        let part = raw.with_extension("part");
        let done = convert(raw, &part, max)
            .filter(|_| fs::metadata(&part).is_ok_and(|m| m.len() <= MAX_STORED - so_far))
            .and_then(|_| fs::rename(&part, target).ok());
        let _ = fs::remove_file(&part);
        done?;
    } else if pixels <= easy && so_far + bytes <= MAX_STORED {
        fs::rename(raw, target).ok()?;
    } else {
        return None;
    }
    Some(fs::metadata(target).ok()?.len())
}

fn convert(raw: &Path, target: &Path, max: (u32, u32)) -> Option<()> {
    let decoder = ImageReader::open(raw).ok()?.with_guessed_format().ok()?.into_decoder().ok()?;
    let (w, h) = decoder.dimensions();
    if decoder.total_bytes() > MAX_UNPACKED {
        return None;
    }
    let image = DynamicImage::from_decoder(decoder).ok()?;
    let grey = |p: &[u8]| (p[0] as u32 * 54 + p[1] as u32 * 183 + p[2] as u32 * 19) >> 8;
    // On white, like the page.
    let on_white = |grey: u32, alpha: u8| ((grey * alpha as u32 + 255 * (255 - alpha as u32)) / 255) as u8;
    let pixels: Vec<u8> = match image {
        DynamicImage::ImageRgb8(i) => i.as_raw().chunks_exact(3).map(|p| grey(p) as u8).collect(),
        DynamicImage::ImageRgba8(i) => i.as_raw().chunks_exact(4).map(|p| on_white(grey(p), p[3])).collect(),
        other if other.color().has_alpha() => {
            other.into_luma_alpha8().as_raw().chunks_exact(2).map(|p| on_white(p[0] as u32, p[1])).collect()
        }
        other => other.into_luma8().into_raw(),
    };
    let grey = GrayImage::from_raw(w, h, pixels)?;
    let (tw, th) = fit((w, h), max);
    let grey = resize(grey, tw.min(w), th.min(h));
    let mut file = io::BufWriter::new(fs::File::create(target).ok()?);
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut file, 85).encode_image(&grey).ok()?;
    file.flush().ok()
}

/// By address only: saved articles keep their pictures under this name, also when the
/// margins or the screen's orientation change. DefaultHasher's results never changed so far;
/// if they do, saved pictures are downloaded again.
fn cache_name(url: &str) -> String {
    let mut h = std::hash::DefaultHasher::new();
    url.hash(&mut h);
    format!("{:016x}.img", h.finish())
}

/// Gets the pictures into `dir`, at most `max` large. Missing ones are left out.
/// The second result says whether a cache-only pass left downloads to do.
/// When it takes long, `early` gets the pictures there are until then.
pub fn fetch(
    urls: &[String], dir: &Path, max: (u32, u32), cached: bool, mut early: impl FnMut(HashMap<String, Picture>),
) -> (HashMap<String, Picture>, bool) {
    let _ = fs::create_dir_all(dir);
    let name = cache_name;
    let mut wanted: Vec<&String> = vec![];
    for url in urls.iter().filter(|u| downloadable(u)) {
        if wanted.len() < MAX_IMAGES && !wanted.contains(&url) {
            wanted.push(url);
        }
    }
    let raw = |url: &str| dir.join(format!("{}-{}", std::process::id(), name(url))).with_extension("raw");
    let jobs: Vec<_> = wanted.iter().filter(|u| !dir.join(name(u)).exists()).map(|u| (u.to_string(), raw(u))).collect();
    let kept: Vec<String> = wanted.iter().map(|u| name(u)).filter(|n| dir.join(n).exists()).collect();
    // Pictures in the cache can come from several different pages.
    let found = || {
        let mut left = MAX_STORED;
        let picture = |url: &&String| {
            let file = name(url);
            let path = dir.join(&file);
            let (width, height) = fit(inspect(&path)?.1, max);
            left = left.checked_sub(fs::metadata(path).ok()?.len())?;
            Some((url.to_string(), Picture { file, width, height }))
        };
        wanted.iter().filter_map(picture).collect::<HashMap<_, _>>()
    };
    let start = Instant::now();
    if !cached && !jobs.is_empty() {
        // Room for the new ones, and what this page already has.
        forget_old(dir, &kept);
        let mut total = files(dir).iter().filter(|f| kept.iter().any(|k| f.2.ends_with(k))).map(|f| f.1).sum();
        let mut downloaded = 0;
        let result = download(&jobs, dir, |raw| {
            let Some(raw) = raw else {
                early(found());
                return true;
            };
            downloaded += fs::metadata(raw).map_or(0, |m| m.len());
            let in_time = start.elapsed() < TOTAL_TIME && downloaded <= MAX_PAGE;
            if in_time {
                if let Some((url, _)) = jobs.iter().find(|(_, path)| path == raw) {
                    total += accept(raw, &dir.join(name(url)), max, total).unwrap_or(0);
                }
            }
            let _ = fs::remove_file(raw);
            in_time
        });
        if let Err(e) = result {
            eprintln!("curl: {e}");
        }
        for (_, raw) in &jobs {
            let _ = fs::remove_file(raw);
        }
    }
    let found = found();
    if !cached {
        forget_old(dir, &found.values().map(|p| p.file.clone()).collect::<Vec<_>>());
    }
    (found, cached && !jobs.is_empty())
}

/// Age, size and path of everything in the folder except the links to fonts.
fn files(dir: &Path) -> Vec<(std::time::SystemTime, u64, PathBuf)> {
    let files = fs::read_dir(dir).into_iter().flatten().flatten();
    let files = files.filter(|f| f.file_type().is_ok_and(|t| t.is_file()));
    files.filter_map(|f| f.metadata().ok().and_then(|m| Some((m.modified().ok()?, m.len(), f.path())))).collect()
}

fn forget_old(dir: &Path, used: &[String]) {
    let mut files = files(dir);
    files.sort();
    let mut total: u64 = files.iter().map(|f| f.1).sum();
    for (_, size, path) in files {
        // Anything but a picture was left by an interrupted run.
        let stale = path.extension().is_none_or(|e| e != "img");
        let in_use = used.iter().any(|name| path.ends_with(name));
        if (stale || total > KEEP && !in_use) && fs::remove_file(&path).is_ok() {
            total -= size;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picks_the_screen_sized_source() {
        let set = "a.jpg?w=640&f=webp 640w, b.jpg 828w, c.jpg 1920w";
        assert_eq!(best_source("x.jpg", set).unwrap(), "b.jpg");
        assert_eq!(best_source("x.jpg", "a.jpg 320w,\n b.jpg 640w").unwrap(), "b.jpg");
        assert_eq!(best_source("x.jpg", "a.jpg 2x").unwrap(), "a.jpg");
        assert_eq!(best_source("x.jpg", "a.jpg, b.jpg 2x").unwrap(), "b.jpg");
        assert_eq!(best_source("x.jpg", "").unwrap(), "x.jpg");
        assert_eq!(best_source("x.jpg", "small.jpg 400w,large.jpg 900w").unwrap(), "large.jpg");
        assert_eq!(best_source("x.jpg", "a,b/c.jpg 900w , d.jpg 1x").unwrap(), "a,b/c.jpg");
        assert_eq!(best_source("data:image/gif;base64,AA", ""), None);
    }

    #[test]
    fn resizing() {
        let ramp = |w: u32, h: u32| GrayImage::from_fn(w, h, |x, y| image::Luma([(x * 200 / w + y * 50 / h) as u8]));
        for (from, to) in [((100, 80), (100, 80)), ((100, 80), (180, 144)), ((1000, 700), (945, 661)), ((3000, 2000), (945, 630)), ((41, 3000), (13, 965)), ((3000, 40), (945, 13))] {
            let (got, want) = (resize(ramp(from.0, from.1), to.0, to.1), ramp(to.0, to.1));
            assert_eq!(got.dimensions(), to);
            let worst = got.pixels().zip(want.pixels()).map(|(a, b)| a.0[0].abs_diff(b.0[0])).max();
            assert!(worst <= Some(6), "{from:?} to {to:?}: {worst:?}");
        }
        assert_eq!(resize(ramp(100, 80), 100, 80), ramp(100, 80));
    }

    #[test]
    fn accepting() {
        let dir = std::env::temp_dir().join(format!("reader-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let (raw, target) = (dir.join("a.raw"), dir.join("a.img"));
        let try_one = |image: DynamicImage, format, so_far| {
            image.save_with_format(&raw, format).unwrap();
            let _ = fs::remove_file(&target);
            let size = accept(&raw, &target, (945, 965), so_far)?;
            assert_eq!(size, fs::metadata(&target).unwrap().len());
            Some((inspect(&target).unwrap().0, inspect(&target).unwrap().1))
        };
        use ImageFormat::{Jpeg, Png};
        let half_clear = || DynamicImage::ImageRgba8(image::RgbaImage::from_pixel(3400, 2500, image::Rgba([0, 0, 0, 128])));
        let small = || DynamicImage::new_rgb8(1000, 500);
        let noise = || DynamicImage::ImageRgb8(image::RgbImage::from_fn(1000, 500, |x, y| {
            let n = (x * 7919 + y * 104729).wrapping_mul(2654435761);
            image::Rgb([(n >> 24) as u8, (n >> 16) as u8, (n >> 8) as u8])
        }));
        assert_eq!(try_one(small(), Png, 0), Some((Png, (1000, 500))));
        assert_eq!(try_one(small(), Png, PLENTY), Some((Png, (1000, 500)))); // small as it is
        assert_eq!(try_one(noise(), Png, PLENTY), Some((Jpeg, (945, 473))));
        assert_eq!(try_one(small(), Png, MAX_STORED), None);
        assert_eq!(try_one(small(), Png, MAX_STORED - 1), None);
        assert!(!target.exists());
        assert_eq!(try_one(DynamicImage::new_rgb8(20, 500), Png, 0), None);
        assert_eq!(try_one(DynamicImage::new_luma8(3300, 3300), Png, 0), Some((Jpeg, (945, 945))));
        assert_eq!(try_one(DynamicImage::new_luma8(4100, 4100), Png, 0), None);
        assert_eq!(try_one(DynamicImage::new_luma8(5000, 4000), Jpeg, PLENTY), Some((Jpeg, (5000, 4000))));
        assert_eq!(try_one(DynamicImage::new_rgba16(3400, 3000), Png, 0), None);
        assert_eq!(try_one(half_clear(), Png, PLENTY), Some((Jpeg, (945, 695))));
        let grey = image::load_from_memory(&fs::read(&target).unwrap()).unwrap().into_luma8().get_pixel(400, 200).0[0];
        assert!((125..=130).contains(&grey), "{grey}");
        assert!(!dir.join("a.part").exists());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn cached_pictures_share_the_page_limit() {
        let dir = std::env::temp_dir().join(format!("reader-cache-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let max = (800, 800);
        let urls: Vec<_> = (0..4).map(|n| format!("https://example.org/{n}")).collect();
        let size = MAX_STORED * 2 / 5;
        for (url, size) in urls.iter().zip([size, size, size, MAX_STORED - 2 * size]) {
            let path = dir.join(cache_name(url));
            DynamicImage::new_luma8(64, 64).save_with_format(&path, ImageFormat::Png).unwrap();
            fs::OpenOptions::new().write(true).open(path).unwrap().set_len(size).unwrap();
        }
        let (found, pending) = fetch(&urls, &dir, max, true, |_| ());
        assert!(!pending);
        assert_eq!(found.len(), 3);
        assert!(!found.contains_key(&urls[2]));
        let (partial, pending) = fetch(&[urls[0].clone(), "https://example.org/missing".into()], &dir, max, true, |_| ());
        assert!(pending && partial.len() == 1);
        // Another margin or orientation: the same files, shown at another size.
        let (smaller, pending) = fetch(&urls[..1], &dir, (32, 32), true, |_| ());
        assert!(!pending && smaller[&urls[0]].file == partial[&urls[0]].file && smaller[&urls[0]].width == 32);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn addresses() {
        let base = "https://a.example/news/story.html?x=/y";
        for (url, want) in [
            ("p.jpg", "https://a.example/news/p.jpg"),
            ("/p.jpg", "https://a.example/p.jpg"),
            ("//b.example/p.jpg", "https://b.example/p.jpg"),
            ("http://c.example/p.jpg", "http://c.example/p.jpg"),
            ("/proxy?url=https://b.example/p.jpg", "https://a.example/proxy?url=https://b.example/p.jpg"),
        ] {
            assert_eq!(absolute(base, url), want);
        }
        assert_eq!(absolute("https://a.example", "p.jpg"), "https://a.example/p.jpg");
        assert!(downloadable("https://a.example/p.jpg?w={1-9}"));
        for bad in ["file:///etc/passwd", "p.jpg", "https://a/x.svg?y", "https://a/\"\noutput = \"x", "https://a/\\"] {
            assert!(!downloadable(bad), "{bad}");
        }
    }
}
