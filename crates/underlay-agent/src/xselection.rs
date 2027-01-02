//! The clipboard of a session whose compositor has no data-control
//! protocol, which is GNOME: through Xwayland. Mutter keeps the X
//! selection and the Wayland one the same, and an X client may watch the
//! selection, read it and own it with no window on screen and no focus,
//! which is how clipboard managers work there.
//!
//! The same contract as [`crate::clipboard`], whose helper falls back to
//! this: each new copy goes to stdout as chunks, the chunks on stdin become
//! the selection, one representation per copy (a PNG, else UTF-8 text).
//! Copies too large for one request move in pieces, as ICCCM's `INCR` has
//! it, both ways.

use crate::clipboard::{PNG, TEXT, TEXT_TYPES, send_up};
use anyhow::{Context, Result, bail};
use std::collections::HashMap;
use std::io::Read;
use std::os::fd::{AsFd, AsRawFd};
use std::sync::Arc;
use underlay_proto::agent::Msg;
use underlay_proto::clip::{Assembler, MAX_CLIP};
use underlay_proto::Error;
use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::xfixes::{ConnectionExt as _, SelectionEventMask};
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ChangeWindowAttributesAux, ConnectionExt as _, CreateWindowAux, EventMask, PropMode, Property,
    SELECTION_NOTIFY_EVENT, SelectionNotifyEvent, SelectionRequestEvent, Window, WindowClass,
};
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;

/// The most of a copy put in one request; more goes in pieces.
const PIECE: usize = 256 * 1024;

struct Atoms {
    clipboard: Atom,
    targets: Atom,
    incr: Atom,
    png: Atom,
    /// Where a selection's data is asked to be put, on the requestor window.
    here: Atom,
    /// The text types, as [`TEXT_TYPES`].
    text: Vec<Atom>,
}

/// What is being read of someone else's selection.
enum Reading {
    Targets,
    Data(&'static str),
    Pieces(&'static str, Vec<u8>),
}

/// Each copy gets its own requestor. Even two conversions of the same
/// target can then be told apart, including failures (property NONE).
struct Incoming {
    window: Window,
    target: Atom,
    reading: Reading,
}

impl Incoming {
    fn expects(&self, e: &SelectionNotifyEvent, atoms: &Atoms) -> bool {
        e.requestor == self.window
            && e.selection == atoms.clipboard
            && e.target == self.target
            && (e.property == atoms.here || e.property == x11rb::NONE)
            && !matches!(self.reading, Reading::Pieces(..))
    }
}

impl Atoms {
    fn accepts(&self, mime: &str, kind: Atom, format: u8) -> bool {
        // A TEXT conversion can return a concrete text type such as STRING.
        format == 8 && if mime == PNG { kind == self.png } else { self.text.contains(&kind) }
    }
}

/// A copy going to a client in pieces: what is left of it.
struct Sending {
    data: Arc<Vec<u8>>,
    at: usize,
    kind: Atom,
}

struct Clipboard {
    conn: RustConnection,
    window: Window,
    atoms: Atoms,
    incoming: Option<Incoming>,
    /// What this helper's own selection holds, served on request.
    served: Option<(String, Arc<Vec<u8>>)>,
    sending: HashMap<(Window, Atom), Sending>,
    serial: u32,
}

/// `DISPLAY` and `XAUTHORITY` as the session's own programs have them:
/// the helper is started with neither.
fn environment() {
    if std::env::var_os("DISPLAY").is_some() {
        return;
    }
    let mut found = HashMap::new();
    if let Ok(out) = std::process::Command::new("systemctl").args(["--user", "show-environment"]).output() {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if let Some((k, v)) = line.split_once('=')
                && matches!(k, "DISPLAY" | "XAUTHORITY")
            {
                found.insert(k.to_string(), v.to_string());
            }
        }
    }
    for (k, v) in found {
        // SAFETY: the helper has one thread this early.
        unsafe { std::env::set_var(k, v) };
    }
}

fn input_window(conn: &RustConnection, parent: Window) -> Result<Window> {
    let window = conn.generate_id()?;
    conn.create_window(
        0,
        window,
        parent,
        0,
        0,
        1,
        1,
        0,
        WindowClass::INPUT_ONLY,
        0,
        &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
    )?;
    Ok(window)
}

pub fn main_loop() -> Result<()> {
    environment();
    let (conn, screen) = RustConnection::connect(None).context("connecting to Xwayland")?;
    let root = conn.setup().roots[screen].root;
    let window = input_window(&conn, root)?;
    let atom = |name: &str| -> Result<Atom> { Ok(conn.intern_atom(false, name.as_bytes())?.reply()?.atom) };
    let atoms = Atoms {
        clipboard: atom("CLIPBOARD")?,
        targets: atom("TARGETS")?,
        incr: atom("INCR")?,
        png: atom(PNG)?,
        here: atom("UNDERLAY_SELECTION")?,
        text: TEXT_TYPES.iter().map(|t| atom(t)).collect::<Result<_>>()?,
    };
    conn.xfixes_query_version(5, 0)?.reply().context("Xwayland has no XFIXES")?;
    conn.xfixes_select_selection_input(window, atoms.clipboard, SelectionEventMask::SET_SELECTION_OWNER)?;
    conn.flush()?;
    eprintln!("clipboard: through Xwayland, as the compositor has no data-control protocol");

    let mut c = Clipboard { conn, window, atoms, incoming: None, served: None, sending: HashMap::new(), serial: 0 };
    // What is there already.
    c.start_read()?;
    let mut input = Vec::new();
    let mut assembler = Assembler::default();
    let stdin = std::io::stdin();
    loop {
        while let Some(event) = c.conn.poll_for_event()? {
            c.event(event)?;
        }
        c.conn.flush()?;
        let mut fds = [
            libc::pollfd { fd: c.conn.stream().as_raw_fd(), events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: stdin.as_fd().as_raw_fd(), events: libc::POLLIN, revents: 0 },
        ];
        // SAFETY: poll on two valid descriptors.
        if unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) } < 0 {
            let e = std::io::Error::last_os_error();
            if e.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e.into());
        }
        if fds[1].revents != 0 {
            let mut chunk = [0u8; 64 * 1024];
            let n = stdin.lock().read(&mut chunk)?;
            if n == 0 {
                return Ok(()); // the agent went away
            }
            input.extend_from_slice(&chunk[..n]);
            loop {
                match Msg::decode(&input) {
                    Ok((m, len)) => {
                        input.drain(..len);
                        if let Msg::Clip(clip) = m
                            && let Some((mime, data)) = assembler.feed(clip)
                        {
                            c.cancel_read()?;
                            c.served = Some((mime, Arc::new(data)));
                            c.conn.set_selection_owner(c.window, c.atoms.clipboard, x11rb::CURRENT_TIME)?;
                        }
                    }
                    Err(Error::Short) => break,
                    Err(e) => bail!("bad message from the agent: {e}"),
                }
            }
        }
    }
}

impl Clipboard {
    fn cancel_read(&mut self) -> Result<()> {
        if let Some(read) = self.incoming.take() {
            self.conn.destroy_window(read.window)?;
        }
        Ok(())
    }

    // A new requestor isolates late property writes as well as late notifications.
    // Never wait for a previous owner to finish or even respond.
    fn start_read(&mut self) -> Result<()> {
        let window = input_window(&self.conn, self.window)?;
        let target = self.atoms.targets;
        self.conn.convert_selection(window, self.atoms.clipboard, target, self.atoms.here, x11rb::CURRENT_TIME)?;
        self.incoming = Some(Incoming { window, target, reading: Reading::Targets });
        Ok(())
    }

    fn receive(&mut self) -> Result<()> {
        let Some(mut read) = self.incoming.take() else { return Ok(()) };
        let a = &self.atoms;
        let got = self.conn.get_property(true, read.window, a.here, AtomEnum::ANY, 0, u32::MAX)?.reply()?;
        match read.reading {
            Reading::Targets if got.type_ == u32::from(AtomEnum::ATOM) && got.format == 32 => {
                let offered: Vec<Atom> = got.value32().map(Iterator::collect).unwrap_or_default();
                let choice = if offered.contains(&a.png) {
                    Some((a.png, PNG))
                } else {
                    a.text.iter().find(|t| offered.contains(t)).map(|&t| (t, TEXT))
                };
                if let Some((target, mime)) = choice {
                    self.conn.convert_selection(read.window, a.clipboard, target, a.here, x11rb::CURRENT_TIME)?;
                    self.incoming = Some(Incoming { target, reading: Reading::Data(mime), ..read });
                    return Ok(());
                }
            }
            Reading::Data(mime) if got.type_ == a.incr && got.format == 32 => {
                read.reading = Reading::Pieces(mime, Vec::new());
                self.incoming = Some(read);
                return Ok(());
            }
            Reading::Data(mime) if a.accepts(mime, got.type_, got.format) && got.value.len() <= MAX_CLIP => {
                self.copied(mime, &got.value)?;
            }
            Reading::Pieces(mime, mut data) if a.accepts(mime, got.type_, got.format) => {
                if got.value.is_empty() {
                    self.copied(mime, &data)?;
                } else if data.len() + got.value.len() <= MAX_CLIP {
                    data.extend_from_slice(&got.value);
                    read.reading = Reading::Pieces(mime, data);
                    self.incoming = Some(read);
                    return Ok(());
                } else {
                    eprintln!("clipboard: the copy is over {MAX_CLIP} bytes");
                }
            }
            _ => {}
        }
        self.conn.destroy_window(read.window)?;
        Ok(())
    }

    fn event(&mut self, event: Event) -> Result<()> {
        match event {
            Event::XfixesSelectionNotify(e) if e.selection == self.atoms.clipboard => {
                self.cancel_read()?;
                if e.owner != self.window && e.owner != x11rb::NONE {
                    self.start_read()?;
                }
            }
            Event::SelectionNotify(e) if self.incoming.as_ref().is_some_and(|r| r.expects(&e, &self.atoms)) => {
                if e.property == x11rb::NONE {
                    self.cancel_read()?;
                } else {
                    self.receive()?;
                }
            }
            Event::PropertyNotify(e) if e.state == Property::NEW_VALUE && e.atom == self.atoms.here => {
                // Only INCR uses property changes rather than SelectionNotify for the data.
                if let Some(r) = &self.incoming
                    && r.window == e.window
                    && matches!(r.reading, Reading::Pieces(..))
                {
                    self.receive()?;
                }
            }
            // A client took a piece: the next, and an empty one to end.
            Event::PropertyNotify(e) if e.state == Property::DELETE => {
                let Some(s) = self.sending.get_mut(&(e.window, e.atom)) else { return Ok(()) };
                let end = (s.at + PIECE).min(s.data.len());
                self.conn.change_property8(PropMode::REPLACE, e.window, e.atom, s.kind, &s.data[s.at..end])?;
                if s.at == end {
                    self.sending.remove(&(e.window, e.atom));
                } else {
                    s.at = end;
                }
            }
            Event::SelectionRequest(e) if e.owner == self.window => self.requested(&e)?,
            _ => {}
        }
        Ok(())
    }

    fn copied(&mut self, mime: &'static str, data: &[u8]) -> Result<()> {
        if data.is_empty() {
            return Ok(());
        }
        self.serial = self.serial.wrapping_add(1);
        send_up(self.serial, mime, data)
    }

    /// A client pastes the Mac's copy.
    fn requested(&mut self, e: &SelectionRequestEvent) -> Result<()> {
        // A client of before ICCCM names no property: the target's.
        let property = if e.property == x11rb::NONE { e.target } else { e.property };
        let mut answered = x11rb::NONE;
        if let Some((mime, data)) = self.served.clone() {
            let types: Vec<Atom> = if mime == TEXT { self.atoms.text.clone() } else { vec![self.atoms.png] };
            if e.target == self.atoms.targets {
                let mut all = vec![self.atoms.targets];
                all.extend(&types);
                self.conn.change_property32(PropMode::REPLACE, e.requestor, property, AtomEnum::ATOM, &all)?;
                answered = property;
            } else if types.contains(&e.target) {
                if data.len() <= PIECE {
                    self.conn.change_property8(PropMode::REPLACE, e.requestor, property, e.target, &data)?;
                } else {
                    // To hear the client take each piece.
                    self.conn.change_window_attributes(
                        e.requestor,
                        &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE),
                    )?;
                    let size = u32::try_from(data.len()).unwrap_or(u32::MAX);
                    self.conn.change_property32(PropMode::REPLACE, e.requestor, property, self.atoms.incr, &[size])?;
                    self.sending.insert((e.requestor, property), Sending { data, at: 0, kind: e.target });
                }
                answered = property;
            }
        }
        let notify = SelectionNotifyEvent {
            response_type: SELECTION_NOTIFY_EVENT,
            sequence: 0,
            time: e.time,
            requestor: e.requestor,
            selection: e.selection,
            target: e.target,
            property: answered,
        };
        self.conn.send_event(false, e.requestor, EventMask::NO_EVENT, notify)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn atoms() -> Atoms {
        Atoms { clipboard: 100, targets: 101, incr: 102, png: 103, here: 104, text: vec![105, 106] }
    }

    #[test]
    fn overlapping_conversions() {
        let a = atoms();
        let mut read = Incoming { window: 2, target: a.targets, reading: Reading::Targets };
        let mut reply = SelectionNotifyEvent {
            response_type: SELECTION_NOTIFY_EVENT,
            sequence: 0,
            time: 0,
            requestor: 1,
            selection: a.clipboard,
            target: a.targets,
            property: a.here,
        };
        // The previous owner can still answer or refuse the same conversion.
        assert!(!read.expects(&reply, &a));
        reply.property = x11rb::NONE;
        assert!(!read.expects(&reply, &a));
        reply.requestor = read.window;
        assert!(read.expects(&reply, &a));
        reply.property = a.here;
        assert!(read.expects(&reply, &a));

        // A delayed TARGETS must never be consumed as the requested text.
        read.target = a.text[0];
        read.reading = Reading::Data(TEXT);
        assert!(!read.expects(&reply, &a));
        reply.target = read.target;
        assert!(read.expects(&reply, &a));
        reply.property = a.incr;
        assert!(!read.expects(&reply, &a));
        reply.property = a.here;
        reply.selection = 1;
        assert!(!read.expects(&reply, &a));
        reply.selection = a.clipboard;
        read.reading = Reading::Pieces(TEXT, Vec::new());
        assert!(!read.expects(&reply, &a));
    }

    #[test]
    fn only_byte_data_of_the_requested_kind() {
        let a = atoms();
        for mime in [TEXT, PNG] {
            assert!(!a.accepts(mime, u32::from(AtomEnum::ATOM), 32));
            assert!(!a.accepts(mime, u32::from(AtomEnum::ATOM), 8));
            assert!(!a.accepts(mime, a.text[0], 32));
        }
        assert!(a.accepts(TEXT, a.text[1], 8));
        assert!(a.accepts(PNG, a.png, 8));
        assert!(!a.accepts(TEXT, a.png, 8));
        assert!(!a.accepts(PNG, a.text[0], 8));
    }
}
