//! Quick Share receiver: takes links and documents from an Android phone.
//!
//! `bt SOCKET_DIR INBOX [SECS] [NAME] [ASK_DIR]` uses Bluetooth LE (run it through
//! quickshare.koplugin/bt-run.sh); SECS 0 means until stopped. `wifi INBOX [PORT]
//! [SECS] [NAME]` uses Wi-Fi. `local INBOX PORT [ASK_DIR]` is for testing on one
//! computer. Received items land in the INBOX folder and are listed in its
//! inbox.tsv. With ASK_DIR, files wait for an answer (see session::Options).
#[cfg_attr(not(unix), allow(dead_code))]
mod advert;
#[cfg(unix)]
mod bsa;
mod crypto;
mod mdns;
mod pb;
mod session;
#[cfg_attr(not(unix), allow(dead_code))]
mod weave;

use session::{Options, Session};
use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, TcpListener, TcpStream, UdpSocket};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

static STOP: AtomicBool = AtomicBool::new(false);

/// The log is in memory, and "always available" can run for weeks.
const MAX_LOG: usize = 512 * 1024;

pub fn log(msg: &str) {
    static WRITTEN: AtomicUsize = AtomicUsize::new(0);
    if WRITTEN.fetch_add(msg.len() + 12, Ordering::Relaxed) > MAX_LOG {
        WRITTEN.store(0, Ordering::Relaxed);
        #[cfg(unix)]
        unsafe {
            // Starts the file over; does nothing on a terminal or pipe.
            libc::ftruncate(1, 0);
            libc::lseek(1, 0, libc::SEEK_SET);
        }
    }
    let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    println!("{t} {msg}");
}

#[cfg(unix)]
fn catch_signals() {
    extern "C" fn on_signal(_: i32) {
        STOP.store(true, Ordering::Relaxed);
    }
    extern "C" {
        fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
    }
    unsafe {
        signal(2, on_signal);
        signal(15, on_signal);
    }
}
#[cfg(not(unix))]
fn catch_signals() {}

fn local_ip() -> io::Result<Ipv4Addr> {
    let s = UdpSocket::bind("0.0.0.0:0")?;
    s.connect("224.0.0.251:5353")?; // picks the outgoing interface, sends nothing
    match s.local_addr()?.ip() {
        IpAddr::V4(ip) if !ip.is_unspecified() => Ok(ip),
        _ => Err(io::Error::other("no IPv4 address; is Wi-Fi on?")),
    }
}

/// Runs one transfer over TCP.
fn serve(mut c: TcpStream, options: &Options) -> Result<(), String> {
    let text = |e: io::Error| e.to_string();
    c.set_read_timeout(Some(Duration::from_millis(500))).map_err(text)?;
    let (mut session, mut framer) = (Session::new(options), weave::Framer::default());
    let mut buf = vec![0; 64 * 1024];
    let (mut alive, mut heard) = (Instant::now(), Instant::now());
    loop {
        match c.read(&mut buf) {
            Ok(0) => return if session.done { Ok(()) } else { Err("connection closed early".into()) },
            Ok(n) => {
                heard = Instant::now();
                for frame in framer.push(&buf[..n])? {
                    session.on_frame(&frame)?;
                }
            }
            Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {}
            Err(e) => return Err(e.to_string()),
        }
        if heard.elapsed() > Duration::from_secs(60) {
            return Err("the phone went silent".into());
        }
        session.tick()?;
        if alive.elapsed() > Duration::from_secs(10) {
            alive = Instant::now();
            session.keep_alive()?;
        }
        for frame in session.out.drain(..) {
            c.write_all(&[&(frame.len() as u32).to_be_bytes(), &frame[..]].concat()).map_err(text)?;
        }
    }
}

pub fn random<const N: usize>() -> io::Result<[u8; N]> {
    let mut b = [0; N];
    getrandom::getrandom(&mut b).map_err(|e| io::Error::other(e.to_string()))?;
    Ok(b)
}

fn endpoint_id(rnd: [u8; 4]) -> [u8; 4] {
    rnd.map(|r| b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"[r as usize % 36])
}

fn usage() -> io::Error {
    io::Error::other("usage: bt SOCKET_DIR INBOX [SECS] [NAME] [ASK_DIR] | wifi INBOX [PORT] [SECS] [NAME] | local INBOX PORT [ASK_DIR]")
}

#[cfg(unix)]
fn bluetooth(args: &[String]) -> io::Result<()> {
    let [socket_dir, inbox, rest @ ..] = args else { return Err(usage()) };
    let secs = rest.first().and_then(|a| a.parse().ok()).unwrap_or(60);
    let name = rest.get(1).map_or("Kindle", |n| n);
    let options = Options { inbox: inbox.into(), ask: rest.get(2).map(PathBuf::from) };
    let until = (secs > 0).then(|| Instant::now() + Duration::from_secs(secs));
    // If the script that started us is killed, stop as well.
    unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) };
    if unsafe { libc::getppid() } == 1 {
        return Err(io::Error::other("startup script is gone"));
    }
    session::remove_unfinished(&options.inbox);
    let info = mdns::endpoint_info(&random()?, name);
    bsa::receiver(endpoint_id(random()?), &info, random()?, socket_dir, options).run(&STOP, until)
}
#[cfg(not(unix))]
fn bluetooth(_: &[String]) -> io::Result<()> {
    Err(io::Error::other("Bluetooth works on the Kindle only"))
}

fn accept(listener: &TcpListener, options: &Options) {
    for c in listener.incoming().flatten() {
        match serve(c, options) {
            Ok(()) => log("transfer finished"),
            Err(e) => log(&format!("transfer ended: {e}")),
        }
    }
}

/// For scripts/fake_phone.py: no announcement, reachable from this computer only.
fn local(args: &[String]) -> io::Result<()> {
    let [inbox, port, rest @ ..] = args else { return Err(usage()) };
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port.parse().map_err(|_| usage())?))?;
    accept(&listener, &Options { inbox: inbox.into(), ask: rest.first().map(PathBuf::from) });
    Ok(())
}

fn wifi(args: &[String]) -> io::Result<()> {
    let [inbox, rest @ ..] = args else { return Err(usage()) };
    let options = Options { inbox: inbox.into(), ask: None };
    let port: u16 = rest.first().and_then(|a| a.parse().ok()).unwrap_or(47800);
    let secs: u64 = rest.get(1).and_then(|a| a.parse().ok()).unwrap_or(600);
    let name = rest.get(2).map_or("Kindle", |n| n);
    let id = endpoint_id(random()?);
    let ip = local_ip()?;
    let service = mdns::Service {
        instance: mdns::instance_name(&id),
        host: format!("kindle-{}.local", String::from_utf8_lossy(&id).to_lowercase()),
        ip,
        port,
        txt: format!("n={}", mdns::b64url(&mdns::endpoint_info(&random()?, name))),
    };
    let listener = TcpListener::bind((ip, port))?;
    std::thread::spawn(move || accept(&listener, &options));
    log(&format!("visible as \"{name}\" at {ip}:{port} for {secs}s"));
    service.run(&STOP, Instant::now() + Duration::from_secs(secs))?;
    log("stopped");
    Ok(())
}

fn main() -> io::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    catch_signals();
    match args.first().map(String::as_str) {
        Some("bt") => bluetooth(&args[1..]),
        Some("wifi") => wifi(&args[1..]),
        Some("local") => local(&args[1..]),
        _ => Err(usage()),
    }
}
