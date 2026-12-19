//! Report the Wayland desktop's logical output rectangles to the Mac.
//! Absolute mouse input on Plasma, GNOME and Hyprland spans this layout.

use anyhow::Result;
use std::collections::BTreeMap;
use std::time::Duration;
use underlay_proto::{Bridge, MAX_SCANOUTS};
use wayland_client::globals::{GlobalListContents, registry_queue_init};
use wayland_client::protocol::{wl_output::WlOutput, wl_registry};
use wayland_client::{Connection, Dispatch, Proxy, QueueHandle, delegate_noop};
use wayland_protocols::xdg::xdg_output::zv1::client::{
    zxdg_output_manager_v1::ZxdgOutputManagerV1, zxdg_output_v1 as xdg_output,
};

pub(super) const TOPIC: &str = "pointer-layout-v1";

#[derive(Default)]
struct Geometry {
    scanout: Option<u8>,
    position: Option<(i32, i32)>,
    size: Option<(i32, i32)>,
    done: bool,
}

struct Output {
    wl: WlOutput,
    xdg: xdg_output::ZxdgOutputV1,
    geometry: Geometry,
}

struct State {
    manager: ZxdgOutputManagerV1,
    outputs: BTreeMap<u32, Output>,
}

impl State {
    fn add(&mut self, registry: &wl_registry::WlRegistry, name: u32, version: u32, qh: &QueueHandle<Self>) {
        if self.outputs.contains_key(&name) {
            return;
        }
        let wl = registry.bind(name, version.min(3), qh, ());
        let xdg = self.manager.get_xdg_output(&wl, qh, name);
        self.outputs.insert(
            name,
            Output {
                wl,
                xdg,
                geometry: Geometry::default(),
            },
        );
    }
}

fn scanout(name: &str) -> Option<u8> {
    let n = name.strip_prefix("Virtual-")?.parse::<u8>().ok()?;
    (1..=MAX_SCANOUTS).contains(&n).then(|| n - 1)
}

/// Send a complete snapshot or nothing. Omitting an unknown output would
/// give the Mac the wrong absolute range, even on the known outputs.
fn snapshot<'a>(outputs: impl Iterator<Item = &'a Geometry>) -> Option<String> {
    let mut layout = BTreeMap::new();
    for g in outputs {
        let scanout = g.scanout?;
        let (x, y) = g.position?;
        let (w, h) = g.size?;
        if !g.done
            || w <= 0
            || h <= 0
            || layout
                .insert(scanout, format!("{scanout}\0{x}\0{y}\0{w}\0{h}"))
                .is_some()
        {
            return None;
        }
    }
    (!layout.is_empty()).then(|| layout.into_values().collect::<Vec<_>>().join("\0"))
}

fn watch_once(last: &mut String) -> Result<()> {
    let conn = Connection::connect_to_env()?;
    let (globals, mut queue) = registry_queue_init::<State>(&conn)?;
    let all = globals.contents().clone_list();
    let qh = queue.handle();
    // v2 supplies the connector name and its own done event.
    let Ok(manager) = globals.bind(&qh, 2..=2, ()) else {
        return Ok(());
    };
    let mut state = State {
        manager,
        outputs: BTreeMap::new(),
    };
    for g in all.iter().filter(|g| g.interface == WlOutput::interface().name) {
        state.add(globals.registry(), g.name, g.version, &qh);
    }
    loop {
        queue.blocking_dispatch(&mut state)?;
        let now = snapshot(state.outputs.values().map(|o| &o.geometry)).unwrap_or_default();
        if now != *last {
            super::say(Bridge::new(TOPIC, now.clone()));
            *last = now;
        }
    }
}

pub(super) fn watch() {
    let mut last = String::new();
    while watch_once(&mut last).is_err() {
        // The compositor may be restarting at the same socket path.
        if !last.is_empty() {
            super::say(Bridge::new(TOPIC, ""));
            last.clear();
        }
        std::thread::sleep(Duration::from_secs(2));
    }
}

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            wl_registry::Event::Global {
                name,
                interface,
                version,
            } if interface == WlOutput::interface().name => state.add(registry, name, version, qh),
            wl_registry::Event::GlobalRemove { name } => {
                if let Some(o) = state.outputs.remove(&name) {
                    o.xdg.destroy();
                    if o.wl.version() >= 3 {
                        o.wl.release();
                    }
                }
            }
            _ => {}
        }
    }
}

impl Dispatch<xdg_output::ZxdgOutputV1, u32> for State {
    fn event(
        state: &mut Self,
        _: &xdg_output::ZxdgOutputV1,
        event: xdg_output::Event,
        name: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(o) = state.outputs.get_mut(name) else { return };
        let g = &mut o.geometry;
        match event {
            xdg_output::Event::Name { name } => {
                g.scanout = scanout(&name);
                g.done = false;
            }
            xdg_output::Event::LogicalPosition { x, y } => {
                g.position = Some((x, y));
                g.done = false;
            }
            xdg_output::Event::LogicalSize { width, height } => {
                g.size = Some((width, height));
                g.done = false;
            }
            xdg_output::Event::Done => g.done = true,
            _ => {}
        }
    }
}

delegate_noop!(State: ignore WlOutput);
delegate_noop!(State: ignore ZxdgOutputManagerV1);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_complete_layouts_in_scanout_order() {
        let left = Geometry {
            scanout: scanout("Virtual-1"),
            position: Some((0, 150)),
            size: Some((1440, 900)),
            done: true,
        };
        let mut right = Geometry {
            scanout: scanout("Virtual-2"),
            position: Some((1440, 0)),
            size: Some((960, 1200)),
            done: true,
        };
        let expected = ["0", "0", "150", "1440", "900", "1", "1440", "0", "960", "1200"].join("\0");
        assert_eq!(snapshot([&right, &left].into_iter()), Some(expected));
        assert_eq!(snapshot([&left].into_iter()), Some(["0", "0", "150", "1440", "900"].join("\0")));
        assert_eq!(snapshot(std::iter::empty()), None);
        right.done = false;
        assert_eq!(snapshot([&left, &right].into_iter()), None);
        right.done = true;
        right.scanout = scanout("DP-1");
        assert_eq!(snapshot([&left, &right].into_iter()), None);
        right.scanout = scanout("Virtual-1");
        assert_eq!(snapshot([&left, &right].into_iter()), None);
    }
}
