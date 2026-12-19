//! Hyprland's logical pointer position, for the Mac's return handoff.
//! Aquamarine positions the DRM cursor plane by its top-left corner without
//! the hotspot, so the cursor plane alone is short by the sprite's hotspot.

use std::fs::read_dir;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;
use underlay_proto::Bridge;

pub(super) const TOPIC: &str = "pointer-position-v1";
const INTERVAL: Duration = Duration::from_millis(50);
const RETRY: Duration = Duration::from_millis(500);

fn socket() -> Option<PathBuf> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")?;
    read_dir(Path::new(&runtime).join("hypr"))
        .ok()?
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path().join(".socket.sock"))
        .find(|sock| sock.exists())
}

fn request(sock: &Path, text: &str) -> Option<String> {
    let mut stream = UnixStream::connect(sock).ok()?;
    stream.set_read_timeout(Some(RETRY)).ok()?;
    stream.set_write_timeout(Some(RETRY)).ok()?;
    stream.write_all(text.as_bytes()).ok()?;
    let mut response = String::new();
    stream.read_to_string(&mut response).ok()?;
    Some(response)
}

fn parse_repl(response: &str) -> Option<(f64, f64)> {
    let mut fields = response.split_whitespace();
    let x: f64 = fields.next()?.parse().ok()?;
    let y: f64 = fields.next()?.parse().ok()?;
    (fields.next().is_none() && x.is_finite() && y.is_finite()).then_some((x, y))
}

fn parse_cursorpos(response: &str) -> Option<(f64, f64)> {
    let (x, y) = response.trim().split_once(',')?;
    let x: f64 = x.trim().parse().ok()?;
    let y: f64 = y.trim().parse().ok()?;
    (x.is_finite() && y.is_finite()).then_some((x, y))
}

fn query(sock: &Path) -> Option<(f64, f64)> {
    let lua = r#"repl local p=hl.get_cursor_pos(); return string.format("%.6f %.6f", p.x, p.y)"#;
    request(sock, lua)
        .and_then(|r| parse_repl(&r))
        .or_else(|| request(sock, "cursorpos").and_then(|r| parse_cursorpos(&r)))
}

pub(super) fn watch() {
    let mut last = String::new();
    loop {
        if let Some(sock) = socket()
            && let Some((x, y)) = query(&sock)
        {
            let now = format!("{x}\0{y}");
            if now != last {
                super::say(Bridge::new(TOPIC, now.clone()));
                last = now;
            }
            std::thread::sleep(INTERVAL);
            continue;
        }
        if !last.is_empty() {
            super::say(Bridge::new(TOPIC, ""));
            last.clear();
        }
        std::thread::sleep(RETRY);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_hyprland_pointer_position() {
        assert_eq!(parse_repl("855.000000 553.500000\n"), Some((855.0, 553.5)));
        assert_eq!(parse_cursorpos("855, 553"), Some((855.0, 553.0)));
        assert_eq!(parse_repl("error: unsupported"), None);
    }
}
