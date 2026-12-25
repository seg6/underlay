//! Optional socket_vmnet connection. The external service chooses the
//! physical interface. Keep stream framing off the virtio worker and
//! leave checksum and segmentation to Linux for a plain Ethernet link.
use crate::krun;
use anyhow::{Context, Result};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, IntoRawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::net::{UnixDatagram, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

static WAITING: Mutex<Option<Bridge>> = Mutex::new(None);
static ENABLED: AtomicBool = AtomicBool::new(false);
const MAX: usize = 16384;
const RETRY: Duration = Duration::from_millis(100);
const MAX_RETRY: Duration = Duration::from_secs(5);
const DATAGRAM_BUFFER: libc::c_int = 1024 * 1024;
const CONGESTION_TIMEOUT: Duration = Duration::from_millis(10);
const CONGESTION_RETRY: Duration = Duration::from_micros(100);

struct Bridge {
    peer: UnixDatagram,
    stream: UnixStream,
    endpoint: Endpoint,
}

/// A replacement socket may have a new inode. Keep the chosen path and
/// original identities, and never rediscover a different interface.
struct Endpoint {
    path: PathBuf,
    owner: u32,
    service: u32,
}

impl Endpoint {
    fn open(socket: &Path) -> io::Result<(Self, UnixStream)> {
        let path = std::path::absolute(socket)?;
        let name = path
            .file_name()
            .ok_or_else(|| io::Error::other("missing bridge socket name"))?;
        // Resolve directory aliases such as /var/run just once. Never
        // follow a replacement symlink at the socket itself.
        let path = path.parent().unwrap().canonicalize()?.join(name);
        let owner = std::fs::symlink_metadata(&path)?.uid();
        let stream = connect(&path, owner)?;
        let service = peer_uid(&stream)?;
        Ok((Self { path, owner, service }, stream))
    }

    fn reconnect(&self) -> io::Result<UnixStream> {
        let stream = connect(&self.path, self.owner)?;
        if peer_uid(&stream)? != self.service {
            return Err(io::Error::other("bridge peer changed identity"));
        }
        Ok(stream)
    }
}

fn connect(path: &Path, owner: u32) -> io::Result<UnixStream> {
    let before = std::fs::symlink_metadata(path)?;
    if !before.file_type().is_socket() || before.uid() != owner || path.canonicalize()? != path {
        return Err(io::Error::other("bridge socket changed type or owner"));
    }
    let stream = UnixStream::connect(path)?;
    let after = std::fs::symlink_metadata(path)?;
    if (before.dev(), before.ino()) != (after.dev(), after.ino()) {
        return Err(io::Error::other("bridge replaced during connection"));
    }
    stream.set_write_timeout(Some(MAX_RETRY))?;
    Ok(stream)
}

fn peer_uid(stream: &UnixStream) -> io::Result<u32> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: stream owns a connected Unix fd. Both output pointers are valid.
    if unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(uid)
}

pub fn attach(ctx: u32, socket: &Path, disk: &Path) -> Result<()> {
    let (endpoint, stream) = Endpoint::open(socket).with_context(|| format!("connecting to {}", socket.display()))?;
    let (device, peer) = UnixDatagram::pair()?;
    set_receive_buffer(&device).context("configuring guest network receive buffer")?;
    set_receive_buffer(&peer).context("configuring bridge network receive buffer")?;
    // Locally administered unicast address. Distinct from gvproxy's fixed MAC.
    let mut hash = DefaultHasher::new();
    disk.hash(&mut hash);
    let mut mac = [0x02; 6];
    mac[1..].copy_from_slice(&hash.finish().to_be_bytes()[3..]);
    // SAFETY: libkrun takes ownership of the device fd and copies the MAC.
    let rc =
        unsafe { krun::krun_add_net_unixgram(ctx, std::ptr::null(), device.into_raw_fd(), mac.as_mut_ptr(), 0, 0) };
    krun::check("krun_add_net_unixgram", rc)?;
    *WAITING.lock().unwrap() = Some(Bridge { peer, stream, endpoint });
    Ok(())
}

fn set_receive_buffer(socket: &UnixDatagram) -> io::Result<()> {
    // SAFETY: socket is valid and the option points to an initialized integer.
    let result = unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            (&DATAGRAM_BUFFER as *const libc::c_int).cast(),
            std::mem::size_of_val(&DATAGRAM_BUFFER) as libc::socklen_t,
        )
    };
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

// Older agents create relays for localhost listeners unconditionally.
// Keep this NIC offline until the guest speaks the opt-in protocol.
pub fn activate(version: u32) {
    let mut waiting = WAITING.lock().unwrap();
    ENABLED.store(version >= 10, Ordering::Release);
    if version < 10 {
        if waiting.is_some() {
            log::warn!("bridged network offline until the Linux agent is updated");
        }
        return;
    }
    if let Some(bridge) = waiting.take()
        && let Err(e) = start(bridge, &ENABLED)
    {
        log::error!("starting bridged network: {e}");
    }
}

// Keep a single pair of workers for the VM's lifetime. A broken stream
// must never shut down the guest's datagram socket. Continue draining guest
// traffic during outages so stale packets are not replayed after recovery.
fn start(bridge: Bridge, enabled: &'static AtomicBool) -> io::Result<()> {
    let Bridge { peer, stream, endpoint } = bridge;
    let rx = peer.try_clone()?;
    rx.set_write_timeout(Some(CONGESTION_TIMEOUT))?;
    let mut input = stream.try_clone()?;
    let current = Arc::new(Mutex::new(Some(Arc::new(stream))));
    let output = Arc::downgrade(&current);
    std::thread::Builder::new().name("lan-out".into()).spawn(move || {
        let mut buf = [0u8; MAX + 5];
        while let Ok(n) = peer.recv(&mut buf[4..]) {
            if n == 0 {
                break;
            }
            if !(14..=MAX).contains(&n) || !enabled.load(Ordering::Acquire) {
                continue;
            }
            let Some(stream) = current.lock().unwrap().clone() else {
                continue;
            };
            buf[..4].copy_from_slice(&(n as u32).to_be_bytes());
            if (&*stream).write_all(&buf[..4 + n]).is_err() {
                // Wake the reader even if only the write side failed.
                let _ = stream.shutdown(Shutdown::Both);
            }
        }
        if let Some(stream) = current.lock().unwrap().take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    })?;
    std::thread::Builder::new().name("lan-in".into()).spawn(move || {
        let mut delay = RETRY;
        loop {
            let since = Instant::now();
            let Err(error) = receive(&mut input, &rx, enabled) else {
                return;
            };
            let _ = input.shutdown(Shutdown::Both);
            let Some(link) = output.upgrade() else { return };
            *link.lock().unwrap() = None;
            drop(link);
            if since.elapsed() >= MAX_RETRY {
                delay = RETRY;
            }
            log::warn!("bridge disconnected: {error}; retrying {}", endpoint.path.display());
            loop {
                std::thread::sleep(delay);
                delay = (delay * 2).min(MAX_RETRY);
                if output.strong_count() == 0 {
                    return;
                }
                if !enabled.load(Ordering::Acquire) {
                    continue;
                }
                if let Ok(stream) = endpoint.reconnect()
                    && let Ok(reader) = stream.try_clone()
                    && let Some(link) = output.upgrade()
                {
                    input = reader;
                    *link.lock().unwrap() = Some(Arc::new(stream));
                    log::info!("bridge reconnected to {}", endpoint.path.display());
                    break;
                }
            }
        }
    })?;
    Ok(())
}

fn receive(input: &mut UnixStream, rx: &UnixDatagram, enabled: &AtomicBool) -> io::Result<()> {
    let mut buf = [0u8; MAX];
    let mut len = [0; 4];
    let mut dropped = 0u64;
    loop {
        input.read_exact(&mut len)?;
        let n = u32::from_be_bytes(len) as usize;
        if !(14..=MAX).contains(&n) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid Ethernet frame length",
            ));
        }
        input.read_exact(&mut buf[..n])?;
        if enabled.load(Ordering::Acquire) {
            if send_to_guest(rx, &buf[..n], enabled)? {
                if dropped > 0 {
                    log::warn!("bridge guest queue recovered after dropping {dropped} frames");
                    dropped = 0;
                }
            } else {
                dropped = dropped.saturating_add(1);
                if dropped.is_power_of_two() {
                    log::warn!("bridge guest queue full; dropped {dropped} frames");
                }
            }
        }
    }
}

fn send_to_guest(rx: &UnixDatagram, frame: &[u8], enabled: &AtomicBool) -> io::Result<bool> {
    let deadline = Instant::now() + CONGESTION_TIMEOUT;
    loop {
        if !enabled.load(Ordering::Acquire) {
            return Ok(true);
        }
        match rx.send(frame) {
            Ok(_) => return Ok(true),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error)
                if error.raw_os_error() == Some(libc::ENOBUFS)
                    || matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) =>
            {
                if Instant::now() >= deadline {
                    return Ok(false);
                }
                std::thread::sleep(CONGESTION_RETRY);
            }
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::os::unix::net::UnixListener;

    #[test]
    fn congestion_keeps_bridge_connected_and_recovers() {
        static READY: AtomicBool = AtomicBool::new(true);
        let (device, rx) = UnixDatagram::pair().unwrap();
        set_receive_buffer(&device).unwrap();
        rx.set_nonblocking(true).unwrap();
        let frame = [42; 1514];
        let mut queued = 0;
        let error = loop {
            match rx.send(&frame) {
                Ok(_) => queued += 1,
                Err(error) => break error,
            }
        };
        assert!(queued > 100, "receive buffer held only {queued} frames");
        assert!(
            error.raw_os_error() == Some(libc::ENOBUFS) || error.kind() == io::ErrorKind::WouldBlock,
            "unexpected saturation error: {error}"
        );
        assert!(!send_to_guest(&rx, &frame, &READY).unwrap());

        let (mut helper, mut input) = UnixStream::pair().unwrap();
        let worker = std::thread::spawn(move || receive(&mut input, &rx, &READY));
        helper.write_all(&(frame.len() as u32).to_be_bytes()).unwrap();
        helper.write_all(&frame).unwrap();
        helper.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let mut byte = [0];
        let error = helper.read(&mut byte).unwrap_err();
        assert!(matches!(
            error.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
        ));

        device.set_nonblocking(true).unwrap();
        let mut received = [0; 1514];
        loop {
            match device.recv(&mut received) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) => panic!("draining guest queue: {error}"),
            }
        }
        device.set_nonblocking(false).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let next = [23; 1514];
        helper.write_all(&(next.len() as u32).to_be_bytes()).unwrap();
        helper.write_all(&next).unwrap();
        assert_eq!(device.recv(&mut received).unwrap(), next.len());
        assert_eq!(received, next);
        drop(helper);
        assert_eq!(worker.join().unwrap().unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn guest_socket_errors_are_not_treated_as_congestion() {
        let (_device, rx) = UnixDatagram::pair().unwrap();
        rx.shutdown(Shutdown::Write).unwrap();
        let error = send_to_guest(&rx, &[0; 14], &AtomicBool::new(true)).unwrap_err();
        assert_ne!(error.raw_os_error(), Some(libc::ENOBUFS));
    }

    #[test]
    fn replacement_must_keep_socket_and_peer_identity() {
        let path = PathBuf::from(format!("/tmp/underlay-lan-peer-{}.sock", std::process::id()));
        let _listener = UnixListener::bind(&path).unwrap();
        let (mut endpoint, _stream) = Endpoint::open(&path).unwrap();
        endpoint.owner ^= 1;
        assert!(endpoint.reconnect().is_err());
        endpoint.owner ^= 1;
        endpoint.service ^= 1;
        assert!(endpoint.reconnect().is_err());
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn framing_and_reconnect() {
        static READY: AtomicBool = AtomicBool::new(true);
        let path = PathBuf::from(format!("/tmp/underlay-lan-{}.sock", std::process::id()));
        let server = UnixListener::bind(&path).unwrap();
        let (endpoint, stream) = Endpoint::open(&path).unwrap();
        let (mut helper, _) = server.accept().unwrap();
        let (device, peer) = UnixDatagram::pair().unwrap();
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        start(Bridge { peer, stream, endpoint }, &READY).unwrap();
        let data = [42; 256];
        device.send(&data).unwrap();
        let mut encoded = [0; 260];
        helper.read_exact(&mut encoded).unwrap();
        assert_eq!(&encoded[..4], &256u32.to_be_bytes());
        assert_eq!(&encoded[4..], &data);
        for chunk in encoded.chunks(7) {
            helper.write_all(chunk).unwrap();
        }
        let mut received = [0; 256];
        assert_eq!(device.recv(&mut received).unwrap(), received.len());
        assert_eq!(received, data);
        // The guest may restart into an agent too old for opt-in relays.
        READY.store(false, Ordering::Release);
        device.send(&data).unwrap();
        helper.write_all(&encoded).unwrap();
        helper.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        device.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        assert!(helper.read(&mut received).is_err());
        assert!(device.recv(&mut received).is_err());
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        READY.store(true, Ordering::Release);
        helper.write_all(&u32::MAX.to_be_bytes()).unwrap();
        assert_eq!(helper.read(&mut received).unwrap(), 0);

        // A symlink to another valid service must not receive guest data.
        std::fs::remove_file(&path).unwrap();
        let other = path.with_extension("other");
        let wrong = UnixListener::bind(&other).unwrap();
        symlink(&other, &path).unwrap();
        assert!(Endpoint::open(&path).is_err());
        std::thread::sleep(Duration::from_millis(200));
        wrong.set_nonblocking(true).unwrap();
        assert!(wrong.accept().is_err());
        std::fs::remove_file(other).unwrap();
        std::fs::remove_file(&path).unwrap();

        let server = UnixListener::bind(&path).unwrap();
        server.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut helper = loop {
            assert!(Instant::now() < deadline);
            if let Ok((stream, _)) = server.accept() {
                break stream;
            }
            std::thread::sleep(Duration::from_millis(10));
        };
        helper.set_nonblocking(false).unwrap();
        helper.write_all(&encoded).unwrap();
        assert_eq!(device.recv(&mut received).unwrap(), received.len());
        assert_eq!(received, data);
        device.send(&data).unwrap();
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut next = [0; 260];
        helper.read_exact(&mut next).unwrap();
        assert_eq!(next, encoded);
        std::fs::remove_file(path).unwrap();
        let _ = device.shutdown(Shutdown::Both);
    }
}
