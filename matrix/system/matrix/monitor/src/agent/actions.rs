// actions — the Commands tab on a NixOS machine: which of the commands in
// ../actions.rs this machine has and where each switch is (`actions`), and
// running one of them by its name (`act <name>`).
//
// What it has is looked at, not configured: NetworkManager's radios (Wi-Fi,
// mobile broadband) and its hotspot, a Bluetooth adapter, what logind lets
// this user do here, whether DankMaterialShell answers (and its
// ScreenCatcher plugin), a Niri session, PipeWire's speakers and
// microphone, a backlight, power profiles, the VPN and Tor. Each is one
// short command, all asked at once.
//
// Over SSH the agent has no desktop of its own: the user's is found in their
// runtime folder (the Wayland socket, Niri's socket, the session bus),
// so dms, niri, wpctl and playerctl reach the desktop the person sees.
// fct's shims are kept out (FCT_DISABLE): a curl run here is no download to
// log.

use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

use crate::actions::{self, LINUX, LINUX_PRELUDE};
use crate::agent::Ctx;
use crate::util;

/// What the commands here run in: the agent's own environment, and the
/// user's desktop session where the agent was not started inside it.
pub fn session_env(ctx: &Ctx) -> Vec<(String, String)> {
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let run = var("XDG_RUNTIME_DIR").unwrap_or_else(|| ctx.runtime.clone());
    let mut env = vec![
        ("NO_COLOR".to_string(), "1".to_string()),
        ("FCT_DISABLE".to_string(), "1".to_string()),
        ("MATRIX".to_string(), ctx.matrix.clone()),
        ("XDG_RUNTIME_DIR".to_string(), run.clone()),
    ];
    // dms warns on stderr in the C locale an SSH command can come with.
    if var("LANG").is_none() {
        env.push(("LANG".into(), "C.UTF-8".into()));
    }
    // Each the agent's own while it still works, else the one found.
    let wayland = var("WAYLAND_DISPLAY").filter(|w| Path::new(&run).join(w).exists()).or_else(|| wayland_display(&run));
    let niri = var("NIRI_SOCKET").filter(|p| Path::new(p).exists()).or_else(|| niri_socket(&run));
    let bus = var("DBUS_SESSION_BUS_ADDRESS").or_else(|| Path::new(&run).join("bus").exists().then(|| format!("unix:path={run}/bus")));
    for (k, v) in [("WAYLAND_DISPLAY", wayland), ("NIRI_SOCKET", niri), ("DBUS_SESSION_BUS_ADDRESS", bus)] {
        if let Some(v) = v {
            env.push((k.to_string(), v));
        }
    }
    env
}

/// The compositor's socket, wayland-1: not its lock, nor another program's
/// socket named after it.
fn wayland_display(run: &str) -> Option<String> {
    let mut names: Vec<String> = std::fs::read_dir(run)
        .ok()?
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.strip_prefix("wayland-").is_some_and(|k| !k.is_empty() && k.chars().all(|c| c.is_ascii_digit())))
        .collect();
    names.sort();
    names.into_iter().next()
}

/// Niri names its socket niri.<wayland display>.<pid>.sock.
fn niri_socket(run: &str) -> Option<String> {
    std::fs::read_dir(run)
        .ok()?
        .filter_map(|e| e.ok())
        .filter(|e| {
            let name = e.file_name();
            let name = name.to_string_lossy();
            name.starts_with("niri.wayland-") && name.ends_with(".sock")
        })
        .max_by_key(|e| e.metadata().and_then(|m| m.modified()).ok())
        .map(|e| e.path().to_string_lossy().into_owned())
}

fn value<'a>(env: &'a [(String, String)], key: &str) -> Option<&'a str> {
    env.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
}

/// A few lines of sh, run in that environment: what they printed and how
/// they ended.
fn sh(env: &[(String, String)], script: &str, secs: u64) -> Option<(String, i32)> {
    let refs: Vec<(&str, &str)> = env.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
    util::run_env("sh", &["-c", script], &refs, Duration::from_secs(secs))
}

fn has_entries(dir: &str) -> bool {
    std::fs::read_dir(dir).map(|mut d| d.next().is_some()).unwrap_or(false)
}

/// What no command's output says: which tools there are.
#[derive(Default)]
pub struct Tools {
    pub player: bool,
    pub grim: bool,
    pub curl: bool,
}

/// What this machine has, where its switches are, and logind's word on what
/// it would not allow.
#[derive(Default, Debug)]
pub struct Found {
    pub has: std::collections::HashSet<String>,
    pub now: HashMap<String, String>,
    pub notes: HashMap<&'static str, String>,
}

/// Ask every question at once, each for at most 5 seconds.
fn look(ctx: &Ctx, env: &[(String, String)]) -> Found {
    let have = |c: &str| util::which(c).is_some();
    let mut jobs: Vec<(&'static str, String)> = Vec::new();
    if have("nmcli") {
        jobs.push(("radio", "nmcli -t radio".into()));
        jobs.push(("active", "nmcli -t -f NAME connection show --active".into()));
    }
    if has_entries("/sys/class/bluetooth") && have("bluetoothctl") {
        jobs.push(("bluetooth", "bluetoothctl show".into()));
    }
    if have("dms") {
        for (k, call) in [("theme", "theme getMode"), ("inhibit", "inhibit status"), ("dnd", "notifications getDoNotDisturb"), ("night", "night status"), ("catcher", "screenCatcher status")] {
            jobs.push((k, format!("dms ipc call {call}")));
        }
    }
    if value(env, "NIRI_SOCKET").is_some() && have("niri") {
        jobs.push(("monitors", "niri msg --json outputs".into()));
        // Niri reports the configured mode even when the display is asleep.
        jobs.push(("power", r#"for file in /sys/class/drm/card*-*/dpms; do
            [ -r "$file" ] && [ "$(cat "${file%/*}/status")" = connected ] && cat "$file"
        done"#.into()));
    }
    if have("wpctl") {
        jobs.push(("sink", "wpctl get-volume @DEFAULT_AUDIO_SINK@".into()));
        jobs.push(("source", "wpctl get-volume @DEFAULT_AUDIO_SOURCE@".into()));
    }
    if have("powerprofilesctl") {
        jobs.push(("profile", "powerprofilesctl get".into()));
    }
    if has_entries("/sys/class/backlight") && have("brightnessctl") {
        jobs.push(("backlight", "brightnessctl -m info".into()));
    }
    if !ctx.matrix.is_empty() {
        jobs.push(("vpn", r#""$MATRIX" security shield vpn status --json"#.into()));
        jobs.push(("tor", r#""$MATRIX" security shield tor status --json"#.into()));
    }
    if have("busctl") {
        for m in ["CanReboot", "CanPowerOff", "CanSuspend", "CanHibernate"] {
            jobs.push((m, format!("busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager {m}")));
        }
    }
    let handles: Vec<_> = jobs
        .into_iter()
        .map(|(key, script)| {
            let env = env.to_vec();
            std::thread::spawn(move || (key, sh(&env, &script, 5).map(|(out, _)| out).unwrap_or_default()))
        })
        .collect();
    let mut out: HashMap<&str, String> = HashMap::new();
    for h in handles {
        if let Ok((key, text)) = h.join() {
            out.insert(key, text);
        }
    }
    let wayland = value(env, "WAYLAND_DISPLAY").is_some();
    read(&out, &Tools { player: have("playerctl"), grim: wayland && have("grim"), curl: have("curl") })
}

pub fn caffeine(status: &str) -> Option<bool> {
    match status.trim().to_ascii_lowercase().strip_prefix("idle inhibit is ")? {
        "disabled" => Some(false),
        "enabled" => Some(true),
        state if state.starts_with("enabled ") => Some(true),
        _ => None,
    }
}

/// Read the answers `look` collected.
pub fn read(out: &HashMap<&str, String>, tools: &Tools) -> Found {
    let get = |k: &str| out.get(k).map(|s| s.trim()).unwrap_or("");
    let mut f = Found::default();
    let has = |f: &mut Found, what: &str| {
        f.has.insert(what.to_string());
    };
    let at = |f: &mut Found, feature: &str, on: bool| {
        f.now.insert(feature.to_string(), if on { "on" } else { "off" }.to_string());
    };

    // NetworkManager: WIFI-HW:WIFI:WWAN-HW:WWAN, each enabled, disabled or missing.
    let radio: Vec<&str> = get("radio").split(':').collect();
    let (mut wifi, mut wwan) = (None, None);
    if radio.len() >= 4 {
        if radio[0] != "missing" {
            has(&mut f, "wifi");
            wifi = Some(radio[1] == "enabled");
        }
        if radio[2] != "missing" {
            has(&mut f, "wwan");
            wwan = Some(radio[3] == "enabled");
        }
    }
    let bt = get("bluetooth");
    let bluetooth = bt.contains("Controller").then(|| bt.lines().any(|l| l.trim() == "Powered: yes"));
    if let Some(on) = bluetooth {
        has(&mut f, "bluetooth");
        at(&mut f, "bluetooth", on);
    }
    if let Some(w) = wifi {
        at(&mut f, "wifi", w);
        at(&mut f, "hotspot", get("active").lines().any(|l| l.trim() == "matrix-hotspot"));
        at(&mut f, "airplane", !w && wwan != Some(true) && bluetooth != Some(true));
    }
    if let Some(on) = wwan {
        at(&mut f, "mobile-data", on);
    }

    // DankMaterialShell, when it answers at all.
    let theme = get("theme");
    if theme == "dark" || theme == "light" {
        has(&mut f, "dms");
        at(&mut f, "dark", theme == "dark");
        if let Some(on) = caffeine(get("inhibit")) {
            at(&mut f, "caffeine", on);
        }
        match get("dnd") {
            "true" => at(&mut f, "dnd", true),
            "false" => at(&mut f, "dnd", false),
            _ => {}
        }
        let night = get("night");
        if night.contains("Night mode: enabled") {
            at(&mut f, "nightlight", true);
        } else if night.contains("Night mode: disabled") {
            at(&mut f, "nightlight", false);
        }
        // "closed\tidle", "open\trecording:full:00:12": the plugin is there.
        let catcher = get("catcher");
        if catcher.contains('\t') && ["idle", "recording", "starting"].iter().any(|w| catcher.contains(w)) {
            has(&mut f, "screencatcher");
            at(&mut f, "record", catcher.contains("recording") || catcher.contains("starting"));
        }
    }

    if let Ok(Value::Object(_)) = serde_json::from_str::<Value>(get("monitors")) {
        has(&mut f, "niri");
        // Leave the state unknown if the driver doesn't report power.
        if !get("power").is_empty() {
            at(&mut f, "screen", get("power").lines().any(|s| s == "On"));
        }
    }

    // PipeWire: "Volume: 0.55", "Volume: 0.55 [MUTED]".
    let volume = |text: &str| text.strip_prefix("Volume:").and_then(|v| v.split_whitespace().next()).and_then(|v| v.parse::<f64>().ok());
    if let Some(v) = volume(get("sink")) {
        has(&mut f, "audio");
        at(&mut f, "sound", !get("sink").contains("[MUTED]"));
        f.now.insert("volume".into(), format!("{:.0}%", v * 100.0));
    }
    if volume(get("source")).is_some() {
        has(&mut f, "mic");
        at(&mut f, "mic", !get("source").contains("[MUTED]"));
    }

    let profile = get("profile");
    if ["performance", "balanced", "power-saver"].contains(&profile) {
        has(&mut f, "profiles");
        f.now.insert("profile".into(), profile.to_string());
    }
    // brightnessctl -m: device,class,value,percent,max.
    let light: Vec<&str> = get("backlight").split(',').collect();
    if light.len() >= 4 && light[3].ends_with('%') {
        has(&mut f, "backlight");
        f.now.insert("brightness".into(), light[3].to_string());
    }
    let state_of = |k: &str| serde_json::from_str::<Value>(get(k)).ok().and_then(|v| v.get("state").and_then(|m| m.as_str()).map(String::from));
    if let Some(state) = state_of("vpn") {
        has(&mut f, "vpn");
        if let Ok(vpn) = serde_json::from_str::<Value>(get("vpn")) {
            if vpn["proton"] == true {
                has(&mut f, "proton");
                if let Some(auto) = vpn["autoconnect"].as_bool() {
                    has(&mut f, "vpn-auto");
                    at(&mut f, "vpn-auto", auto);
                }
            }
        }
        if state == "error" || state == "unknown" {
            f.now.insert("vpn".into(), state);
        } else {
            at(&mut f, "vpn", state == "on" || state == "connecting");
        }
    }
    if let Some(state) = state_of("tor") {
        has(&mut f, "tor");
        at(&mut f, "tor", state != "off");
    }

    // logind: s "yes", or challenge (a password), no, na (cannot).
    for (method, id) in [("CanReboot", "reboot"), ("CanPowerOff", "shutdown"), ("CanSuspend", "sleep"), ("CanHibernate", "hibernate")] {
        let answer = get(method).split('"').nth(1).unwrap_or("");
        if !matches!(answer, "yes" | "challenge" | "no") {
            continue;
        }
        has(&mut f, &format!("logind:{method}"));
        match answer {
            "challenge" => {
                f.notes.insert(id, "Here logind wants a password for it, so over SSH it is refused: a polkit rule has to allow it (the agent-host module adds one).".into());
            }
            "no" => {
                f.notes.insert(id, "logind does not allow it here.".into());
            }
            _ => {}
        }
    }

    for (on, what) in [(tools.player, "player"), (tools.grim, "grim"), (tools.curl, "curl")] {
        if on {
            has(&mut f, what);
        }
    }
    f
}

/// `actions`: the commands this machine has, and where its switches are.
pub fn list(ctx: &Ctx) -> Result<Value, String> {
    let env = session_env(ctx);
    let found = look(ctx, &env);
    Ok(actions::listing(LINUX, &|n| found.has.contains(n), &found.now, &found.notes, &ctx.user))
}

/// `act <name>`: run one of the commands here.
pub fn act(ctx: &Ctx, name: &str) -> Result<Value, String> {
    let Some(def) = LINUX.iter().find(|d| d.id == name) else {
        return Err(format!("this agent has no command `{name}` — rebuild this machine for the newest list"));
    };
    let env = session_env(ctx);
    let script = format!("{LINUX_PRELUDE}\n{}\n", def.run);
    let Some((out, code)) = sh(&env, &script, 45) else {
        return Err(format!("{} did not finish in 45 seconds", def.title));
    };
    let text = out.trim().to_string();
    if code != 0 {
        return Err(if text.is_empty() { format!("it failed (exit {code})") } else { text });
    }
    if def.id == "location" {
        return actions::ipinfo_location(&text);
    }
    Ok(json!({ "text": text }))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What nebuchadnezzar's tools answered on 2026-11-14.
    fn laptop() -> HashMap<&'static str, String> {
        let mut out = HashMap::new();
        for (k, v) in [
            ("radio", "enabled:enabled:missing:enabled"),
            ("active", "SOULMATE CAFE\ntailscale0\nlo\n"),
            ("bluetooth", "Controller A0:D3:65:EE:58:03 (public)\n\tName: nebuchadnezzar\n\tPowered: no\n\tPowerState: off-blocked\n"),
            ("theme", "dark"),
            ("inhibit", "Idle inhibit is enabled indefinitely"),
            ("dnd", "false"),
            ("night", "Night mode: disabled\nCurrent temperature: 6500K\n"),
            ("catcher", "closed\tidle"),
            ("monitors", r#"{"eDP-1":{"current_mode":0}}"#),
            ("power", "On\n"),
            ("sink", "Volume: 0.55"),
            ("source", "Volume: 1.00 [MUTED]"),
            ("profile", "performance"),
            ("backlight", "intel_backlight,backlight,160,20%,800"),
            ("vpn", r#"{"state": "off", "mode": "off"}"#),
            ("tor", r#"{"state": "on", "order": "first"}"#),
            ("CanReboot", "s \"yes\""),
            ("CanPowerOff", "s \"yes\""),
            ("CanSuspend", "s \"challenge\""),
            ("CanHibernate", "s \"na\""),
        ] {
            out.insert(k, v.to_string());
        }
        out
    }

    #[test]
    fn a_laptops_answers_read_as_switches() {
        let f = read(&laptop(), &Tools { player: true, grim: true, curl: true });
        let at = |k: &str| f.now.get(k).map(String::as_str).unwrap_or("?");
        assert_eq!((at("wifi"), at("bluetooth"), at("airplane"), at("hotspot")), ("on", "off", "off", "off"));
        assert_eq!((at("dark"), at("caffeine"), at("dnd"), at("nightlight"), at("record")), ("on", "on", "off", "off", "off"));
        assert_eq!((at("screen"), at("sound"), at("volume"), at("mic")), ("on", "on", "55%", "off"));
        assert_eq!((at("profile"), at("brightness"), at("vpn"), at("tor")), ("performance", "20%", "off", "on"));
        for what in ["wifi", "bluetooth", "dms", "screencatcher", "niri", "audio", "mic", "profiles", "backlight", "vpn", "tor", "player", "curl", "logind:CanReboot", "logind:CanSuspend"] {
            assert!(f.has.contains(what), "{what}");
        }
        assert!(!f.has.contains("wwan") && !f.has.contains("logind:CanHibernate"), "no modem, and it cannot hibernate");
        assert!(f.notes.get("sleep").is_some_and(|n| n.contains("password")));
        let rows = actions::rows(&actions::listing(LINUX, &|n| f.has.contains(n), &f.now, &f.notes, "sam"));
        assert!(rows.iter().any(|r| r.id == "record-start") && rows.iter().all(|r| r.id != "hibernate" && r.id != "mobile-data-on"));
        assert!(rows.iter().find(|r| r.id == "caffeine-on").unwrap().already());
    }

    #[test]
    fn proton_commands_follow_the_remote_capability_and_state() {
        for (answer, supported, active) in [
            (r#"{"state":"off"}"#, false, false),
            (r#"{"proton":true,"state":"blocked"}"#, true, false),
            (r#"{"proton":true,"state":"connecting"}"#, true, true),
            (r#"{"proton":true,"state":"on"}"#, true, true),
        ] {
            let mut out = laptop();
            out.insert("vpn", answer.into());
            let f = read(&out, &Tools { player: false, grim: false, curl: false });
            let rows = actions::rows(&actions::listing(LINUX, &|n| f.has.contains(n), &f.now, &f.notes, "sam"));
            assert_eq!(rows.iter().find(|r| r.id == "vpn-up").map(|r| r.already()), supported.then_some(active));
            assert_eq!(rows.iter().find(|r| r.id == "vpn-down").unwrap().already(), !active);
        }
    }

    #[test]
    fn vpn_auto_connect_is_independent_of_the_current_tunnel() {
        for auto in [None, Some(true), Some(false)] {
            let mut out = laptop();
            out.insert("vpn", json!({"state":"on", "proton":true, "autoconnect":auto}).to_string());
            let f = read(&out, &Tools { player: false, grim: false, curl: false });
            let rows = actions::rows(&actions::listing(LINUX, &|n| f.has.contains(n), &f.now, &f.notes, "sam"));
            let already = |id: &str| rows.iter().find(|r| r.id == id).map(|r| r.already());
            assert_eq!(already("vpn-up"), Some(true));
            assert_eq!(already("vpn-auto-on"), auto);
            assert_eq!(already("vpn-auto-off"), auto.map(|on| !on));
        }
    }

    #[test]
    fn niri_controls_work_without_driver_power_reporting() {
        let mut out = laptop();
        out.remove("power");
        let f = read(&out, &Tools::default());
        assert!(f.has.contains("niri") && !f.now.contains_key("screen"));
        out.insert("power", "Off\nOff\n".into());
        assert_eq!(read(&out, &Tools::default()).now["screen"], "off");
        for (id, action) in [("screen-on", "power-on-monitors"), ("screen-off", "power-off-monitors")] {
            let command = LINUX.iter().find(|d| d.id == id).unwrap();
            assert_eq!(command.run, format!("niri msg action {action}"));
        }
    }

    #[test]
    fn a_server_without_a_desktop_has_less() {
        let mut out = HashMap::new();
        out.insert("radio", "missing:enabled:missing:enabled".to_string());
        out.insert("theme", "Could not retrieve IPC targets.".to_string());
        out.insert("catcher", "error".to_string());
        out.insert("CanReboot", "s \"yes\"".to_string());
        let f = read(&out, &Tools::default());
        assert!(f.has.contains("logind:CanReboot"));
        assert!(!f.has.contains("wifi") && !f.has.contains("dms") && !f.has.contains("screencatcher"));
        assert!(!f.now.contains_key("airplane"), "no Wi-Fi, no airplane mode");
    }

    #[test]
    fn every_command_is_sh() {
        // Read by sh without running it: a quote out of place shows here.
        let check = |script: &str| std::process::Command::new("sh").args(["-n", "-c", script]).status().is_ok_and(|s| s.success());
        for d in LINUX {
            assert!(check(&format!("{LINUX_PRELUDE}\n{}\n", d.run)), "{}", d.id);
        }
        for d in actions::ANDROID {
            assert!(check(d.run), "phone: {}", d.id);
        }
    }

    #[test]
    fn the_desktop_is_found_from_its_runtime_folder() {
        let run = std::env::temp_dir().join(format!("matrix-monitor-test-{}", std::process::id()));
        let socket = run.join("niri.wayland-1.123.sock");
        std::fs::create_dir_all(&run).unwrap();
        for f in ["wayland-1", "wayland-1.lock", "wayland-1-awww-daemon.sock", "bus"] {
            std::fs::write(run.join(f), "").unwrap();
        }
        std::fs::write(&socket, "").unwrap();
        let r = run.to_string_lossy().into_owned();
        assert_eq!(wayland_display(&r).as_deref(), Some("wayland-1"));
        assert_eq!(niri_socket(&r).as_deref(), socket.to_str());
        let _ = std::fs::remove_dir_all(&run);
    }
}
