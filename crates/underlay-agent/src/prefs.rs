//! The Mac's settings the guest follows (see `underlay_proto::Prefs`).
//!
//! The time zone is the system's, set through systemd-timedated as
//! `timedatectl set-timezone` would, so desktops hear of the change.
//!
//! Scrolling belongs to each compositor, which sets libinput's natural
//! scrolling from its own configuration. Every two seconds the agent looks
//! at the compositors running and sets theirs to the Mac's: Hyprland
//! through its socket (checked each time, so a configuration reload does
//! not undo it), sway through its IPC once per instance, KWin and GNOME
//! through the session bus, as the session's user (`underlay-agent
//! scroll`), once per session bus. The trackpad and the mouse have a
//! setting each, sent by the app (`scroll-direction`), and the guest's
//! devices are the ones they name. Others keep their own setting.
//!
//! The pointer's acceleration is the app's choice too: with *Behave like
//! the Mac* the pointer's motion comes already sped up as macOS does it,
//! and the guest's devices that carry it (`Underlay Mouse Follows the Mac`
//! and `Underlay Trackpad Follows the Mac`) are given libinput's flat
//! profile, or speeding it up again would make it run away
//! (`underlay-agent pointer`). With the setting off, the motion is the
//! device's own and the desktop accelerates it as it does any other.
//!
//! Plasma keeps a panel on the screen it was made on and hides it while
//! that screen is away, which here is whenever a display goes to macOS:
//! a desktop could be left with no panel at all. When the outputs change,
//! and at a new login, Plasma is asked (`underlay-agent panels`) to put
//! its panels on the first screen if none is on a screen there is.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use underlay_proto::{Bridge, Prefs};

const SCAN: Duration = Duration::from_secs(2);
const ZONEINFO: &str = "/usr/share/zoneinfo";
/// Between tries at a session bus with no desktop we know, which may yet
/// start one.
const ASK_AGAIN: Duration = Duration::from_secs(10);
/// Between tries at a desktop's pointer acceleration, once it answered.
const POINTER_AGAIN: Duration = Duration::from_secs(10);

#[derive(Default)]
struct Inner {
    prefs: Option<Prefs>,
    /// The scrolling direction of each of the guest's devices, from the app.
    scroll_trackpad: Option<bool>,
    scroll_mouse: Option<bool>,
    /// Whether the desktop's own acceleration is left off the Mac's
    /// pointers, from the app: on with *Behave like the Mac*.
    pointer_flat: Option<bool>,
    /// sway sockets already told, with what.
    sway: HashMap<PathBuf, (bool, bool)>,
    /// Session buses already told, with what, by the socket's inode (a new
    /// login makes a new one); or when one with no desktop we know was
    /// last asked.
    buses: HashMap<PathBuf, (u64, bool, bool)>,
    asked: HashMap<PathBuf, Instant>,
    /// Session buses already told about the pointer's acceleration, and
    /// when.
    pointers: HashMap<PathBuf, (Instant, bool, bool)>,
    sway_pointers: HashSet<PathBuf>,
    sway_flat: Option<bool>,
    /// The connected outputs, and since when they are these.
    outputs: Option<(String, Instant)>,
    /// Session buses whose panels were seen to with the outputs as they
    /// were then, by the socket's inode.
    panels: HashMap<PathBuf, (u64, String)>,
}

#[derive(Clone, Default)]
pub struct Follow(Arc<Mutex<Inner>>);

impl Follow {
    pub fn start(&self) {
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("prefs".into()).spawn(move || {
            loop {
                me.scroll();
                std::thread::sleep(SCAN);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the prefs thread: {e}");
        }
    }

    pub fn update(&self, p: Prefs) {
        if let Some(tz) = &p.timezone {
            set_timezone(tz);
        }
        self.0.lock().unwrap().prefs = Some(p);
        self.scroll();
    }

    /// A bridge message from the app about the pointers: the natural
    /// scrolling of the trackpad and of the mouse, or whether the desktop's
    /// own acceleration is left off the Mac's pointers.
    pub fn from_mac(&self, b: &Bridge) -> bool {
        if let Some((trackpad, mouse)) = Self::scroll_direction(b) {
            {
                let mut inner = self.0.lock().unwrap();
                inner.scroll_trackpad = Some(trackpad);
                inner.scroll_mouse = Some(mouse);
            }
            self.apply_scroll();
            return true;
        }
        if b.topic != "pointer-flat" {
            return false;
        }
        {
            let mut inner = self.0.lock().unwrap();
            inner.pointer_flat = Some(b.fields().first() == Some(&"on"));
        }
        self.apply_pointer();
        true
    }

    fn apply_pointer(&self) {
        let mut inner = self.0.lock().unwrap();
        self.pointer(&mut inner);
    }

    fn scroll_direction(b: &Bridge) -> Option<(bool, bool)> {
        if b.topic != "scroll-direction" {
            return None;
        }
        let fields = b.fields();
        Some((fields.first() == Some(&"on"), fields.get(1) == Some(&"on")))
    }

    fn apply_scroll(&self) {
        let mut inner = self.0.lock().unwrap();
        self.scroll_settings(&mut inner);
    }

    fn scroll(&self) {
        let mut inner = self.0.lock().unwrap();
        self.pointer(&mut inner);
        self.scroll_settings(&mut inner);
        self.panels(&mut inner);
    }

    fn scroll_settings(&self, inner: &mut Inner) {
        // The Mac's own setting, for an app that follows it; the app's two,
        // when it has them.
        let from_mac = inner.prefs.as_ref().and_then(|p| p.natural_scroll);
        let Some(trackpad_natural) = inner.scroll_trackpad.or(from_mac) else { return };
        let mouse_natural = inner.scroll_mouse.unwrap_or(from_mac.unwrap_or(trackpad_natural));
        for sock in hyprland_sockets() {
            hyprland_scroll(&sock, trackpad_natural, mouse_natural);
        }
        let sway = sway_sockets();
        inner.sway.retain(|s, _| sway.contains(s));
        for sock in sway {
            if inner.sway.get(&sock) != Some(&(trackpad_natural, mouse_natural))
                && sway_scroll(&sock, trackpad_natural, mouse_natural)
            {
                inner.sway.insert(sock, (trackpad_natural, mouse_natural));
            }
        }
        for (bus, uid, inode) in session_buses() {
            if inner.buses.get(&bus) == Some(&(inode, trackpad_natural, mouse_natural))
                || inner.asked.get(&bus).is_some_and(|t| t.elapsed() < ASK_AGAIN)
            {
                continue;
            }
            if bus_scroll(&bus, uid, trackpad_natural, mouse_natural) {
                inner.buses.insert(bus, (inode, trackpad_natural, mouse_natural));
            } else {
                inner.asked.insert(bus, Instant::now());
            }
        }
    }

    fn pointer(&self, inner: &mut Inner) {
        let Some(flat) = inner.pointer_flat else { return };
        for sock in hyprland_sockets() {
            hyprland_pointer(&sock, flat);
        }
        let sway = sway_sockets();
        if inner.sway_flat != Some(flat) {
            inner.sway_pointers.clear();
            inner.sway_flat = Some(flat);
        }
        inner.sway_pointers.retain(|s| sway.contains(s));
        for sock in sway {
            if !inner.sway_pointers.contains(&sock) && sway_pointer(&sock, flat) {
                inner.sway_pointers.insert(sock);
            }
        }
        for (bus, uid, _) in session_buses() {
            let again = match inner.pointers.get(&bus) {
                Some((when, told, was)) => {
                    *was != flat || when.elapsed() >= if *told { POINTER_AGAIN } else { ASK_AGAIN }
                }
                None => true,
            };
            if !again {
                continue;
            }
            let told = bus_pointer(&bus, uid, flat);
            inner.pointers.insert(bus, (Instant::now(), told, flat));
        }
    }

    /// Once the outputs have held still for a moment: Plasma moves its
    /// screens about as they come and go.
    fn panels(&self, inner: &mut Inner) {
        let now = connected_outputs();
        if inner.outputs.as_ref().map(|o| &o.0) != Some(&now) {
            inner.outputs = Some((now, Instant::now()));
            return;
        }
        let Some((outputs, since)) = inner.outputs.clone() else { return };
        if since.elapsed() < SETTLE {
            return;
        }
        let buses = session_buses();
        inner.panels.retain(|b, _| buses.iter().any(|(bus, _, _)| bus == b));
        for (bus, uid, inode) in buses {
            if inner.panels.get(&bus) == Some(&(inode, outputs.clone())) {
                continue;
            }
            // 0: seen to; 3: no Plasma in this session. Otherwise Plasma
            // is not up yet, and the next scan asks again.
            if matches!(as_user(&bus, uid, &["panels"]), Some(0 | 3)) {
                inner.panels.insert(bus, (inode, outputs.clone()));
            }
        }
    }
}

/// How long the outputs hold still before Plasma's panels are looked at.
const SETTLE: Duration = Duration::from_secs(4);

/// The DRM connectors that are connected, as one string.
fn connected_outputs() -> String {
    let mut out: Vec<String> = read_dir("/sys/class/drm")
        .into_iter()
        .filter(|p| std::fs::read_to_string(p.join("status")).is_ok_and(|s| s.trim() == "connected"))
        .filter_map(|p| p.file_name()?.to_str().map(str::to_owned))
        .collect();
    out.sort();
    out.join(",")
}

fn set_timezone(tz: &str) {
    if !Prefs::plain_timezone(tz) || !Path::new(ZONEINFO).join(tz).is_file() {
        eprintln!("the host's time zone {tz:?} is not one this guest has");
        return;
    }
    let current = std::fs::read_link("/etc/localtime").ok();
    if current.is_some_and(|l| l.ends_with(tz)) {
        return;
    }
    let set = zbus::blocking::Connection::system().and_then(|bus| {
        bus.call_method(
            Some("org.freedesktop.timedate1"),
            "/org/freedesktop/timedate1",
            Some("org.freedesktop.timedate1"),
            "SetTimezone",
            &(tz, false),
        )
    });
    match set {
        Ok(_) => eprintln!("time zone set to {tz}"),
        Err(e) => eprintln!("setting the time zone to {tz}: {e}"),
    }
}

/// Each running Hyprland's request socket, `/run/user/UID/hypr/SIG/`.
fn hyprland_sockets() -> Vec<PathBuf> {
    let mut out = Vec::new();
    for user in read_dir("/run/user") {
        for inst in read_dir(user.join("hypr")) {
            let sock = inst.join(".socket.sock");
            if sock.exists() {
                out.push(sock);
            }
        }
    }
    out
}

/// Each running sway's IPC socket, `/run/user/UID/sway-ipc.UID.PID.sock`.
fn sway_sockets() -> Vec<PathBuf> {
    read_dir("/run/user")
        .into_iter()
        .flat_map(read_dir)
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("sway-ipc.")))
        .collect()
}

/// Each user's session bus, `/run/user/UID/bus`, with the user and the
/// socket's inode.
fn session_buses() -> Vec<(PathBuf, u32, u64)> {
    read_dir("/run/user")
        .into_iter()
        .filter_map(|dir| {
            let uid = dir.file_name()?.to_str()?.parse().ok()?;
            let bus = dir.join("bus");
            let inode = std::fs::metadata(&bus).ok()?.ino();
            Some((bus, uid, inode))
        })
        .collect()
}

/// KWin and GNOME, told as the session's user; false when the session has
/// neither (yet), or could not be asked.
fn bus_scroll(bus: &Path, uid: u32, trackpad_natural: bool, mouse_natural: bool) -> bool {
    let told = as_user(bus, uid, &[
        "scroll",
        if trackpad_natural { "true" } else { "false" },
        if mouse_natural { "true" } else { "false" },
    ]) == Some(0);
    if told {
        eprintln!(
            "natural scrolling trackpad {trackpad_natural}, mouse {mouse_natural} in the desktop at {}",
            bus.display()
        );
    }
    told
}

fn bus_pointer(bus: &Path, uid: u32, flat: bool) -> bool {
    let told = as_user(bus, uid, &["pointer", if flat { "true" } else { "false" }]) == Some(0);
    if told {
        eprintln!(
            "the pointer's acceleration {} in the desktop at {}",
            if flat { "left to the Mac" } else { "back to its own" },
            bus.display()
        );
    }
    told
}

/// `underlay-agent ARGS` as the session's user, on its bus; its exit code.
fn as_user(bus: &Path, uid: u32, args: &[&str]) -> Option<i32> {
    let runtime = bus.parent()?;
    // SAFETY: getpwuid returns a pointer into static storage or null; only
    // the gid is read from it, before any other call could reuse it.
    let gid = unsafe {
        let pw = libc::getpwuid(uid);
        if pw.is_null() { uid } else { (*pw).pw_gid }
    };
    // A session that does not answer must not hold up the rest.
    let status = Command::new("timeout")
        .args(["5", "/usr/lib/underlay/underlay-agent"])
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin")
        .env("XDG_RUNTIME_DIR", runtime)
        .env("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={}", bus.display()))
        .uid(uid)
        .gid(gid)
        .status();
    status.ok()?.code()
}

fn read_dir(dir: impl AsRef<Path>) -> Vec<PathBuf> {
    std::fs::read_dir(dir).map_or_else(|_| Vec::new(), |d| d.flatten().map(|e| e.path()).collect())
}

/// One request on a Hyprland socket, which answers and closes.
fn hyprland(sock: &Path, req: &str) -> Option<String> {
    let mut s = UnixStream::connect(sock).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(1))).ok()?;
    s.write_all(req.as_bytes()).ok()?;
    let mut out = String::new();
    s.read_to_string(&mut out).ok()?;
    Some(out)
}

fn hyprland_scroll(sock: &Path, trackpad_natural: bool, mouse_natural: bool) {
    let set = |option: &str, natural: bool| {
        let want = [format!("bool: {natural}"), format!("int: {}", natural as u8)];
        hyprland(sock, &format!("getoption {option}"))
            .is_some_and(|r| r.lines().next().is_some_and(|l| want.iter().any(|w| w == l)))
    };
    if set("input:touchpad:natural_scroll", trackpad_natural)
        && set("input:natural_scroll", mouse_natural)
    {
        return;
    }
    // Lua configuration (0.55 and later) takes eval; the older keyword.
    let lua = format!(
        "eval hl.config({{ input = {{ natural_scroll = {mouse_natural}, touchpad = {{ natural_scroll = {trackpad_natural} }} }} }})"
    );
    if hyprland(sock, &lua).as_deref() != Some("ok") {
        hyprland(sock, &format!("keyword input:touchpad:natural_scroll {trackpad_natural}"));
        hyprland(sock, &format!("keyword input:natural_scroll {mouse_natural}"));
    }
    eprintln!(
        "natural scrolling trackpad {trackpad_natural}, mouse {mouse_natural} in Hyprland at {}",
        sock.display()
    );
}

fn hyprland_pointer(sock: &Path, flat: bool) {
    let want = if flat { "flat" } else { "adaptive" };
    let already = hyprland(sock, "getoption input:accel_profile")
        .and_then(|r| r.lines().next().map(str::to_owned))
        .is_some_and(|l| l == want || l == format!("str: {want}"));
    if already {
        return;
    }
    let lua = format!("eval hl.config({{ input = {{ accel_profile = \"{want}\" }} }})");
    if hyprland(sock, &lua).as_deref() != Some("ok") {
        hyprland(sock, &format!("keyword input:accel_profile {want}"));
    }
    eprintln!("pointer acceleration {want} in Hyprland at {}", sock.display());
}

/// sway's IPC: "i3-ipc", u32 length, u32 type, payload; RUN_COMMAND is 0.
fn sway_scroll(sock: &Path, trackpad_natural: bool, mouse_natural: bool) -> bool {
    let trackpad = if trackpad_natural { "enabled" } else { "disabled" };
    let mouse = if mouse_natural { "enabled" } else { "disabled" };
    let cmd = format!("input type:touchpad natural_scroll {trackpad}; input type:pointer natural_scroll {mouse}");
    if sway_command(sock, &cmd) {
        eprintln!("natural scrolling trackpad {trackpad}, mouse {mouse} in sway at {}", sock.display());
        return true;
    }
    false
}

fn sway_pointer(sock: &Path, flat: bool) -> bool {
    let want = if flat { "flat" } else { "adaptive" };
    let told = sway_command(sock, &format!("input type:pointer accel_profile {want}"));
    if told {
        eprintln!("pointer acceleration {want} in sway at {}", sock.display());
    }
    told
}

fn sway_command(sock: &Path, cmd: &str) -> bool {
    let mut msg = b"i3-ipc".to_vec();
    msg.extend_from_slice(&(cmd.len() as u32).to_ne_bytes());
    msg.extend_from_slice(&0u32.to_ne_bytes());
    msg.extend_from_slice(cmd.as_bytes());
    UnixStream::connect(sock)
        .and_then(|mut s| {
            s.set_read_timeout(Some(Duration::from_secs(1)))?;
            s.write_all(&msg)?;
            let mut header = [0; 14];
            s.read_exact(&mut header)
        })
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scroll_direction_reads_the_bridge() {
        let on = Bridge::new("scroll-direction", "on\0off");
        assert_eq!(Follow::scroll_direction(&on), Some((true, false)));
        let off = Bridge::new("scroll-direction", "off\0on");
        assert_eq!(Follow::scroll_direction(&off), Some((false, true)));
        assert_eq!(Follow::scroll_direction(&Bridge::new("pointer-flat", "on")), None);
    }
}
