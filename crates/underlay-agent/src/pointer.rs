use std::process::Command;
use zbus::blocking::{Connection, Proxy};

const NEITHER: i32 = 3;

const MAC_MOUSE: &str = "Underlay Mouse Follows the Mac";

pub fn main() -> ! {
    let flat = std::env::args().nth(2).as_deref() == Some("true");
    let code = match run(flat) {
        Ok(true) => 0,
        Ok(false) => NEITHER,
        Err(e) => {
            eprintln!("pointer: {e}");
            1
        }
    };
    std::process::exit(code)
}

fn run(flat: bool) -> zbus::Result<bool> {
    let bus = Connection::session()?;
    let dbus = Proxy::new(&bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
    let has = |name: &str| dbus.call::<_, _, bool>("NameHasOwner", &(name,));
    let mut told = false;
    if has("org.kde.KWin")? {
        kwin(&bus, flat)?;
        told = true;
    }
    if has("org.gnome.Shell")? {
        gnome(flat);
        told = true;
    }
    Ok(told)
}

fn kwin(bus: &Connection, flat: bool) -> zbus::Result<()> {
    if !flat {
        return Ok(());
    }
    const ROOT: &str = "/org/kde/KWin/InputDevice";
    let manager = Proxy::new(bus, "org.kde.KWin", ROOT, "org.kde.KWin.InputDeviceManager")?;
    for name in manager.get_property::<Vec<String>>("devicesSysNames")? {
        let device = Proxy::new(bus, "org.kde.KWin", format!("{ROOT}/{name}"), "org.kde.KWin.InputDevice")?;
        if device.get_property::<String>("name").ok().as_deref() != Some(MAC_MOUSE)
            || !device.get_property::<bool>("supportsPointerAcceleration").unwrap_or(false)
        {
            continue;
        }
        if device
            .get_property::<bool>("pointerAccelerationProfileFlat")
            .ok()
            != Some(true)
        {
            device
                .set_property("pointerAccelerationProfileFlat", true)
                .map_err(zbus::Error::from)?;
        }
        if device.get_property::<f64>("pointerAcceleration").ok() != Some(0.0) {
            device.set_property("pointerAcceleration", 0.0).map_err(zbus::Error::from)?;
        }
    }
    Ok(())
}

fn gnome(flat: bool) {
    let schema = "org.gnome.desktop.peripherals.mouse";
    let get = |key: &str| {
        Command::new("gsettings")
            .args(["get", schema, key])
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let set = |key: &str, value: &str| {
        let _ = Command::new("gsettings").args(["set", schema, key, value]).status();
    };
    let profile = if flat { "flat" } else { "default" };
    if get("accel-profile").as_deref() != Some(&format!("'{profile}'")) {
        set("accel-profile", profile);
    }
    if flat && get("speed").as_deref() != Some("0.0") {
        set("speed", "0.0");
    }
}
