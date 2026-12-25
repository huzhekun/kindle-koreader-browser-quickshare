//! Minimal client for the Kindle's own Bluetooth library (Broadcom libbsa).
//!
//! Structures are passed as raw buffers. The offsets come from the Kindle's
//! binaries (firmware 5.18.1, BSA0107_00.36.00); Broadcom's public headers are
//! older and differ in several of them.
use crate::session::{Options, Session};
use crate::weave::{Input, Weave};
use crate::{advert, log};
use std::collections::{HashMap, VecDeque};
use std::ffi::{c_char, c_void, CStr, CString};
use std::io;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Mutex};
use std::time::{Duration, Instant};

type Call = unsafe extern "C" fn(*mut c_void) -> u16;
type Event = (u32, Vec<u8>);

// Server event numbers as this library reports them (they differ from the public header).
const EV_CREATE: u32 = 0x0e;
const EV_ADDCHAR: u32 = 0x0f;
const EV_START: u32 = 0x10;
const EV_WRITE: u32 = 0x12;
const EV_READ: u32 = 0x15;
const EV_OPEN: u32 = 0x16;
const EV_CLOSE: u32 = 0x17;
const EV_CONFIRM: u32 = 0x18;
const EV_MTU: u32 = 0x19;

const READ: (u16, u8) = (0x01, 0x02); // (permission, property)
const WRITE: (u16, u8) = (0x10, 0x08);
const NOTIFY: (u16, u8) = (0x01, 0x30);
const CCCD: (u16, u8) = (0x11, 0);

const SLOT0: u128 = 0x00000000_0000_3000_8000_000000000000;
const TO_US: u128 = 0x00000100_0004_1000_8000_001a11000101;
const FROM_US: u128 = 0x00000100_0004_1000_8000_001a11000102;

static EVENTS: Mutex<Option<mpsc::SyncSender<Event>>> = Mutex::new(None);

// Both callbacks run on the library's own thread and must not call back into it.
unsafe extern "C" fn on_ble(event: u32, data: *const u8) {
    let len = match event {
        EV_WRITE => 0x26d,
        EV_READ => 18,
        EV_OPEN | EV_CLOSE => 10,
        EV_ADDCHAR => 6,
        EV_CREATE | EV_MTU => 4,
        EV_CONFIRM => 2,
        EV_START => 1,
        _ => return, // of unknown size, and not needed
    };
    if data.is_null() {
        return;
    }
    let bytes = std::slice::from_raw_parts(data, len).to_vec();
    if let Ok(guard) = EVENTS.lock() {
        if let Some(tx) = guard.as_ref() {
            // Full: a phone is flooding us. Its transfer then fails its signature check.
            let _ = tx.try_send((event, bytes));
        }
    }
}
unsafe extern "C" fn on_mgt(event: u32, _data: *const u8) {
    log(&format!("library connection event {event}"));
}

/// A parameter block. Oversized on purpose, so a wrong size guess stays inside it.
#[repr(align(8))]
struct Block([u8; 2048]);

impl Block {
    fn put(&mut self, at: usize, bytes: &[u8]) -> &mut Self {
        self.0[at..at + bytes.len()].copy_from_slice(bytes);
        self
    }
    fn uuid16(&mut self, at: usize, v: u16) -> &mut Self {
        self.put(at, &2u16.to_ne_bytes()).put(at + 4, &v.to_ne_bytes())
    }
    fn uuid128(&mut self, at: usize, v: u128) -> &mut Self {
        self.put(at, &16u16.to_ne_bytes()).put(at + 4, &v.to_le_bytes())
    }
}

struct Lib(*mut c_void);

impl Lib {
    fn open() -> io::Result<Self> {
        // libbsa uses a variable from Amazon's logging library without naming it.
        unsafe { libc::dlopen(c"libllog.so.1".as_ptr(), libc::RTLD_NOW | libc::RTLD_GLOBAL) };
        let h = unsafe { libc::dlopen(c"libbsa.so.1".as_ptr(), libc::RTLD_NOW) };
        if h.is_null() {
            let why = unsafe { CStr::from_ptr(libc::dlerror()) };
            return Err(io::Error::other(why.to_string_lossy().into_owned()));
        }
        Ok(Lib(h))
    }
    fn raw(&self, name: &str, p: &mut Block) -> io::Result<u16> {
        let c = CString::new(name)?;
        let f = unsafe { libc::dlsym(self.0, c.as_ptr() as *const c_char) };
        if f.is_null() {
            return Err(io::Error::other(format!("libbsa has no {name}")));
        }
        Ok(unsafe { std::mem::transmute::<*mut c_void, Call>(f)(p.0.as_mut_ptr().cast()) })
    }
    /// Runs `BSA_<name>Init`, lets `fill` set fields, then runs `BSA_<name>`.
    fn call(&self, name: &str, fill: impl FnOnce(&mut Block)) -> io::Result<Block> {
        let mut p = Block([0; 2048]);
        self.raw(&format!("BSA_{name}Init"), &mut p)?;
        fill(&mut p);
        let status = self.raw(&format!("BSA_{name}"), &mut p)?;
        if name != "BleSeSendRsp" && name != "BleSeSendInd" {
            log(&format!("{name}: status {status}"));
        }
        if status != 0 {
            return Err(io::Error::other(format!("{name} failed with status {status}")));
        }
        Ok(p)
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn wait(rx: &mpsc::Receiver<Event>, want: u32) -> io::Result<Vec<u8>> {
    let end = Instant::now() + Duration::from_secs(5);
    while let Ok((event, data)) = rx.recv_timeout(end.saturating_duration_since(Instant::now())) {
        log(&format!("event {event:#x}: {}", hex(&data[..data.len().min(24)])));
        if event == want {
            return Ok(data);
        }
    }
    Err(io::Error::other(format!("no event {want:#x} within 5 s")))
}

/// Full CPU speed, real-time priority and no Wi-Fi power saving: used while
/// starting and while a phone is connected, never while only announcing.
/// bt-run.sh starts with all of it on, passes the normal values in the
/// environment, and puts those back when it ends, however we end.
struct Boost {
    governor: Option<String>,
    /// Runs the slow `wl` one change after the other, without making a phone wait.
    wifi: Option<(mpsc::Sender<bool>, std::thread::JoinHandle<()>)>,
    server: Option<i32>,
    /// Exists while a phone is connected, so that the plugin looks more often.
    mark: Option<PathBuf>,
    on: bool,
    needed: Instant,
}

impl Boost {
    fn new(options: &Options) -> Self {
        let get = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
        let wifi = get("QS_WIFI_PM").map(|normal| {
            let (tx, rx) = mpsc::channel();
            let worker = std::thread::spawn(move || {
                for on in rx {
                    let _ = std::process::Command::new("wl").args(["PM", if on { "0" } else { &normal }]).status();
                }
            });
            (tx, worker)
        });
        let now = Instant::now();
        Boost {
            governor: get("QS_GOVERNOR"),
            wifi,
            server: get("QS_SERVER").and_then(|v| v.parse().ok()),
            mark: options.ask.as_ref().map(|dir| dir.join("phone")),
            on: true,
            needed: now.checked_sub(Duration::from_secs(3)).unwrap_or(now), // starting is over
        }
    }

    /// Goes on at once, and off two seconds after it was last needed, because
    /// phones disconnect and come straight back.
    fn update(&mut self, needed: bool) {
        if needed {
            self.needed = Instant::now();
        }
        if needed != self.on && (needed || self.needed.elapsed() > Duration::from_secs(2)) {
            self.set(needed);
        }
    }

    fn set(&mut self, on: bool) {
        self.on = on;
        log(if on { "boost on" } else { "boost off" });
        if let Some(normal) = &self.governor {
            let value = if on { "performance" } else { normal };
            let _ = std::fs::write("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", value);
        }
        // Only the server's main thread: Amazon already runs its others in real time.
        let threads = std::fs::read_dir("/proc/self/task").into_iter().flatten().flatten();
        let ours = threads.filter_map(|t| t.file_name().to_str()?.parse().ok());
        for thread in ours.chain(self.server) {
            let (policy, priority) = if on { (libc::SCHED_RR, 30) } else { (libc::SCHED_OTHER, 0) };
            let param = libc::sched_param { sched_priority: priority };
            unsafe { libc::sched_setscheduler(thread, policy, &param) };
        }
        if let Some(mark) = &self.mark {
            let _ = if on { std::fs::write(mark, "") } else { std::fs::remove_file(mark) };
        }
        if let Some((wifi, _)) = &self.wifi {
            let _ = wifi.send(on);
        }
    }
}

impl Drop for Boost {
    fn drop(&mut self) {
        // Finish any pending wl command before the script restores power saving.
        if let Some((tx, worker)) = self.wifi.take() {
            drop(tx);
            let _ = worker.join();
        }
    }
}

/// One connected phone.
struct Link {
    mtu: usize,
    weave: Weave,
    session: Option<Session>,
    queue: VecDeque<Vec<u8>>,
    /// When we sent the indication the phone has yet to confirm.
    unconfirmed: Option<Instant>,
    heard: Instant,
    alive: Instant,
    /// When it connected, or its last transfer ended.
    idle: Instant,
}

/// Packets waiting for a phone to confirm the ones before. Our longest answer takes a few.
const MAX_QUEUE: usize = 256;

impl Link {
    fn new() -> Self {
        let now = Instant::now();
        Link { mtu: 23, weave: Weave::new(), session: None, queue: VecDeque::new(), unconfirmed: None, heard: now, alive: now, idle: now }
    }

    fn receive(&mut self, packet: &[u8], options: &Options) {
        self.heard = Instant::now();
        match self.weave.receive(packet, (self.mtu - 3).min(509)) {
            Input::Connect => {
                log("phone opened a socket");
                self.session = Some(Session::new(options));
                self.queue = [self.weave.confirm()].into();
            }
            Input::Closed(why) => {
                log(&format!("socket closed: {why}"));
                self.end();
            }
            Input::Frames(frames) => {
                for f in frames {
                    let Some(session) = &mut self.session else { return };
                    let result = session.on_frame(&f);
                    self.collect();
                    if let Err(e) = result {
                        log(&format!("transfer ended: {e}"));
                        return self.end();
                    }
                }
            }
        }
    }

    fn collect(&mut self) {
        if let Some(session) = &mut self.session {
            for frame in std::mem::take(&mut session.out) {
                self.queue.extend(self.weave.packets(&frame));
            }
            if self.queue.len() > MAX_QUEUE {
                log("transfer ended: the phone does not take our answers");
                self.end();
            }
        }
    }

    /// A phone that stays connected without a transfer does not count.
    fn busy(&self) -> bool {
        match &self.session {
            Some(s) => !s.done || !self.queue.is_empty() || self.unconfirmed.is_some(),
            None => self.idle.elapsed() < Duration::from_secs(10),
        }
    }

    fn end(&mut self) {
        self.idle = Instant::now();
        self.session = None;
        self.queue.clear();
    }

    fn tick(&mut self) {
        if let Some(Err(e)) = self.session.as_mut().map(Session::tick) {
            log(&format!("transfer ended: {e}"));
            self.end();
        }
        self.collect();
        if self.session.is_some() && self.heard.elapsed() > Duration::from_secs(60) {
            log("transfer ended: the phone went silent");
            self.end();
        }
        if self.alive.elapsed() > Duration::from_secs(10) {
            self.alive = Instant::now();
            if let Some(Err(e)) = self.session.as_mut().map(Session::keep_alive) {
                log(&format!("keep-alive failed: {e}"));
            }
            self.collect();
        }
    }
}

pub struct Receiver<'a> {
    pub socket_dir: &'a str,
    pub options: Options,
    pub header: [u8; 17],
    pub slot: Vec<u8>,
}

impl Receiver<'_> {
    pub fn run(&self, stop: &AtomicBool, until: Option<Instant>) -> io::Result<()> {
        let (tx, rx) = mpsc::sync_channel(1024);
        *EVENTS.lock().unwrap() = Some(tx);
        let lib = Lib::open()?;
        if self.socket_dir.len() >= 100 {
            return Err(io::Error::other("socket path too long"));
        }
        // The server creates its socket a few seconds before it accepts anyone.
        let mut tries = 75;
        while let Err(e) = lib.call("MgtOpen", |p| {
            p.put(0, self.socket_dir.as_bytes()).put(100, &(on_mgt as *const () as usize as u32).to_ne_bytes());
        }) {
            tries -= 1;
            if tries == 0 || stop.load(Ordering::Relaxed) {
                return Err(e);
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        let result = self.serve(&lib, &rx, stop, until);
        if let Err(e) = &result {
            log(&format!("ERROR {e}"));
        }
        // Stop announcing even after a failure, then detach.
        let _ = self.visible(&lib, false);
        let _ = lib.call("BleDisable", |_| ());
        let _ = lib.call("MgtClose", |_| ());
        result
    }

    /// config_mask 0x2001: Classic and LE visibility. Classic always stays off.
    fn visible(&self, lib: &Lib, on: bool) -> io::Result<()> {
        lib.call("DmSetConfig", |p| {
            p.put(0, &0x2001u32.to_ne_bytes()).put(4, &[1, 0, 0]).put(0x201, &[on as u8, on as u8]);
        })?;
        Ok(())
    }

    fn serve(&self, lib: &Lib, rx: &mpsc::Receiver<Event>, stop: &AtomicBool, until: Option<Instant>) -> io::Result<()> {
        match lib.call("TmReadVersion", |_| ()) {
            Ok(v) => log(&format!("version: {}", hex(&v.0[..58]))),
            Err(e) => log(&format!("version unavailable: {e}")),
        }
        lib.call("BleEnable", |_| ())?;
        let app = lib.call("BleSeAppRegister", |p| {
            p.uuid16(0, 0xFEF3).put(0x18, &(on_ble as *const () as usize as u32).to_ne_bytes());
        })?;
        let server_if = app.0[0x14];
        log(&format!("server_if {server_if}"));

        lib.call("BleSeCreateService", |p| {
            p.put(0, &[server_if]).uuid16(4, 0xFEF3).put(0x1a, &10u16.to_ne_bytes()).put(0x1c, &[1]);
        })?;
        let created = wait(rx, EV_CREATE)?;
        let service = u16::from_ne_bytes([created[2], created[3]]);

        let add = |descr: bool, uuid: Result<u128, u16>, (perm, prop): (u16, u8)| -> io::Result<u16> {
            lib.call("BleSeAddChar", |p| {
                p.put(0, &[descr as u8]).put(2, &service.to_ne_bytes());
                p.put(0x18, &perm.to_ne_bytes()).put(0x1a, &[prop]);
                match uuid {
                    Ok(u) => p.uuid128(4, u),
                    Err(u) => p.uuid16(4, u),
                };
            })?;
            let e = wait(rx, EV_ADDCHAR)?;
            Ok(u16::from_ne_bytes([e[4], e[5]]))
        };
        let slot0 = add(false, Ok(SLOT0), READ)?;
        let to_us = add(false, Ok(TO_US), WRITE)?;
        let from_us = add(false, Ok(FROM_US), NOTIFY)?;
        let cccd = add(true, Err(0x2902), CCCD)?;
        log(&format!("service {service}: slot0 {slot0}, to_us {to_us}, from_us {from_us}, cccd {cccd}"));

        lib.call("BleSeStartService", |p| {
            p.put(0, &service.to_ne_bytes()).put(2, &[1]); // LE only
        })?;
        wait(rx, EV_START)?;

        // 0x8000: LE advertising content. 0x102: flags + service data.
        lib.call("DmSetConfig", |p| {
            p.put(0, &0x8000u32.to_ne_bytes()).put(0x219, &[0x06]).put(0x23c, &0x102u32.to_ne_bytes());
            p.put(0x250, &[self.header.len() as u8]).uuid16(0x254, 0xFEF3).put(0x268, &self.header);
        })?;
        self.visible(lib, true)?;
        log("ANNOUNCING");

        let mut links: HashMap<u16, Link> = HashMap::new();
        let mut boost = Boost::new(&self.options);
        while !stop.load(Ordering::Relaxed) && until.is_none_or(|t| Instant::now() < t) {
            boost.update(links.values().any(Link::busy));
            for (&conn, link) in &mut links {
                link.tick();
                if link.unconfirmed.is_some_and(|t| t.elapsed() > Duration::from_secs(3)) {
                    log("no confirmation from the phone, carrying on");
                    link.unconfirmed = None;
                }
                if link.unconfirmed.is_none() {
                    if let Some(packet) = link.queue.pop_front() {
                        self.indicate(lib, conn, from_us, &packet)?;
                        link.unconfirmed = Some(Instant::now());
                    }
                }
            }
            let Ok((event, d)) = rx.recv_timeout(Duration::from_millis(500)) else { continue };
            let at = |i: usize| u16::from_ne_bytes([d[i], d[i + 1]]);
            if event != EV_WRITE && event != EV_CONFIRM {
                log(&format!("event {event:#x}: {}", hex(&d[..d.len().min(24)])));
            }
            match event {
                EV_OPEN => {
                    links.insert(at(8), Link::new());
                }
                EV_CLOSE => {
                    links.remove(&at(8));
                }
                EV_CONFIRM => {
                    if let Some(link) = links.get_mut(&at(0)) {
                        link.unconfirmed = None;
                    }
                }
                EV_MTU => links.entry(at(0)).or_insert_with(Link::new).mtu = (at(2) as usize).max(23),
                EV_READ => {
                    let (conn, trans, handle, offset) = (at(12), at(8), at(14), at(16));
                    let value: &[u8] = if handle == slot0 { &self.slot } else { &[0, 0] };
                    self.respond(lib, conn, trans, handle, offset, value)?;
                }
                EV_WRITE => {
                    let (conn, handle) = (at(12), at(14));
                    if d[0x26c] != 0 {
                        self.respond(lib, conn, at(8), handle, at(16), &[])?;
                    }
                    let value = &d[0x14..][..(at(18) as usize).min(600)];
                    if handle == to_us {
                        links.entry(conn).or_insert_with(Link::new).receive(value, &self.options);
                    } else {
                        log(&format!("write to {handle}: {}", hex(value)));
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn indicate(&self, lib: &Lib, conn: u16, attr: u16, value: &[u8]) -> io::Result<()> {
        log(&format!("sending {} bytes: {}", value.len(), hex(&value[..value.len().min(8)])));
        let sent = lib.call("BleSeSendInd", |p| {
            p.put(0, &conn.to_ne_bytes()).put(2, &attr.to_ne_bytes()).put(4, &(value.len() as u16).to_ne_bytes());
            p.put(6, value).put(606, &[1]);
        });
        self.tolerate(sent)
    }

    /// One phone's failed message must not stop the receiver, but a lost
    /// library connection (105 to 108) does.
    fn tolerate(&self, sent: io::Result<Block>) -> io::Result<()> {
        match sent {
            Err(e) if (105..=108).any(|s| e.to_string().ends_with(&format!(" {s}"))) => Err(e),
            Err(e) => {
                log(&format!("carrying on after: {e}"));
                Ok(())
            }
            Ok(_) => Ok(()),
        }
    }

    fn respond(&self, lib: &Lib, conn: u16, trans: u16, handle: u16, offset: u16, value: &[u8]) -> io::Result<()> {
        let rest = value.get(offset as usize..).unwrap_or(&[]);
        let rest = &rest[..rest.len().min(600)];
        let sent = lib.call("BleSeSendRsp", |p| {
            p.put(0, &conn.to_ne_bytes()).put(2, &trans.to_ne_bytes()).put(4, &[0]);
            p.put(6, &handle.to_ne_bytes()).put(8, &offset.to_ne_bytes());
            p.put(10, &(rest.len() as u16).to_ne_bytes()).put(12, &[0]).put(13, rest);
        });
        self.tolerate(sent)
    }
}

pub fn receiver<'a>(endpoint_id: [u8; 4], endpoint_info: &[u8], rnd: [u8; 6], socket_dir: &'a str, options: Options) -> Receiver<'a> {
    Receiver {
        socket_dir,
        options,
        header: advert::header(rnd[..4].try_into().unwrap()),
        slot: advert::slot(endpoint_id, endpoint_info, [rnd[4], rnd[5]]),
    }
}
