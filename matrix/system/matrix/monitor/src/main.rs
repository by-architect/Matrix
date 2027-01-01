// matrix-monitor — `matrix monitor`: a live screen of every machine.
//
// Started by the matrix command (cmd_monitor in matrix-script.nix), which
// hands over its host list and log paths in the environment (config.rs).
//
//   matrix monitor                 the screen
//   matrix monitor --tab network   start on a tab (overview, network,
//                                  machines, health, security, sync, files,
//                                  history, commands)
//   matrix monitor --host logos    start on a machine (Machines, Health,
//                                  Security show it)
//   matrix monitor --demo          the screen with made-up machines, to try
//                                  it out or show it without touching any
//   matrix monitor --print <tab>   draw one screen of a tab as text and exit
//                                  (--size 160x48, --wait <seconds>; --panel
//                                  <n> focuses a panel, --full fills the
//                                  screen with it)
//   matrix monitor --raw           every message from every machine, as
//                                  JSON lines, for digging
//   matrix monitor --ask shield --host logos
//                                  one machine's answer (health, shield, or
//                                  actions: what the Commands tab can do
//                                  there) as JSON — a phone's too, which no
//                                  other matrix command can ask
//   matrix monitor --agent         the agent itself: what the screen starts
//                                  on each machine over SSH; not for people
//
// A phone gets agent/android.sh instead (hub.rs), read by android.rs.

mod actions;
mod agent;
mod android;
mod app;
mod attempts;
mod bar;
mod caffeine;
mod checks;
mod config;
mod demo;
mod files;
mod hub;
mod proto;
mod services;
mod state;
mod ui;
mod util;

use std::time::{Duration, Instant};

fn usage() -> &'static str {
    "matrix monitor — a live screen of every machine: what runs, moves, syncs and connects,
health, security, sync and history, and the commands each can run, in tabs.

  matrix monitor                 open the screen
  matrix monitor --tab <tab>     start on a tab: overview network machines health security sync files history commands
  matrix monitor --host <name>   start on a machine (Machines, Health and Security show it)
  matrix monitor --demo          made-up machines, to try the screen out
  matrix monitor --print <tab>   print one screen of a tab as text and exit
                                 (--size 160x48, --wait <seconds> to gather first, --demo,
                                 --panel <n> to focus a panel, --full to fill the screen with it)
  matrix monitor --raw           every message every machine sends, as JSON lines
  matrix monitor --bar --json     stream local panel readings every two seconds (JSON lines)
                                 add --demo for one sample with automatic security updates paused
  matrix monitor --caffeine --host <name> --json
                                 stream one device's Caffeine status (--demo for one sample)
  matrix monitor --temperatures --json
                                 local CPU, GPU and battery in Celsius (null if unavailable)
  matrix monitor --tab files --json [--demo]
                                 stream running FCT jobs and new file changes across hosts
  matrix monitor --tab commands --json
                                 commands by host and unavailable machines (--wait <seconds>)
  matrix monitor --ask <health|shield|actions> --host <name>
                                 one machine's answer as JSON (a phone's too)

Inside: Alt+j/k (or 1-9) switch tabs, Alt+h/l the panel, Enter fills the screen with it,
Esc goes back, ? explains every key and symbol, q quits. On Commands, typing searches
and Enter runs the command; F1 is help and Ctrl+C quits there."
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut demo = false;
    let mut tab = String::new();
    let mut host = String::new();
    let mut print: Option<String> = None;
    let mut size = (160u16, 48u16);
    let mut wait = 6.0f64;
    let mut raw = false;
    let mut json = false;
    let mut bar = false;
    let mut caffeine = false;
    let mut temperatures = false;
    let mut ask = String::new();
    let mut panel: Option<usize> = None;
    let mut full = false;

    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        let next = || args.get(i + 1).cloned().unwrap_or_default();
        match a {
            "--agent" => agent::run_stdio(next() == "--files-only"),
            "--demo" => demo = true,
            "--raw" => raw = true,
            "--json" => json = true,
            "--bar" => bar = true,
            "--caffeine" => caffeine = true,
            "--temperatures" => temperatures = true,
            "--ask" => {
                ask = next();
                i += 1;
            }
            "--tab" => {
                tab = next();
                i += 1;
            }
            "--host" => {
                host = next();
                i += 1;
            }
            "--print" => {
                print = Some(next());
                i += 1;
            }
            "--size" => {
                let s = next();
                if let Some((w, h)) = s.split_once('x') {
                    size = (w.parse().unwrap_or(160), h.parse().unwrap_or(48));
                }
                i += 1;
            }
            "--wait" => {
                wait = next().parse().unwrap_or(6.0);
                i += 1;
            }
            "--panel" => {
                panel = next().parse().ok();
                i += 1;
            }
            "--full" => full = true,
            "-h" | "--help" | "help" => {
                println!("{}", usage());
                return;
            }
            "--version" => {
                println!("matrix-monitor {}", env!("CARGO_PKG_VERSION"));
                return;
            }
            other => {
                eprintln!("matrix monitor: unknown option {other}\n\n{}", usage());
                std::process::exit(1);
            }
        }
        i += 1;
    }

    if caffeine {
        if !json || host.is_empty() || bar || temperatures || raw || print.is_some() || !tab.is_empty() || !ask.is_empty() {
            eprintln!("Use matrix monitor --caffeine --host <name> --json");
            std::process::exit(2);
        }
        if let Err(e) = caffeine::stream(&host, demo) {
            eprintln!("matrix monitor: {e}");
            std::process::exit(1);
        }
        return;
    }

    if bar {
        if !json || temperatures || raw || print.is_some() || !tab.is_empty() || !ask.is_empty() || !host.is_empty() {
            eprintln!("Use matrix monitor --bar --json for this machine");
            std::process::exit(2);
        }
        if demo {
            println!("{}", demo::bar());
            return;
        }
        return bar::stream();
    }

    // A local panel needs only the sensor files. Do not start the fleet or other collectors.
    if temperatures {
        if !json || raw || demo || print.is_some() || !tab.is_empty() || !ask.is_empty() || !host.is_empty() {
            eprintln!("Use matrix monitor --temperatures --json for this machine");
            std::process::exit(2);
        }
        let mut s = proto::Sys::default();
        agent::sys::Sensors::discover().sample(&mut s);
        println!("{}", serde_json::json!({"cpu": s.temp, "gpu": s.gpu_temp, "battery": s.battery_temp}));
        return;
    }

    // The demo has machines of its own, so it looks the same everywhere.
    let fleet = if demo { demo::fleet() } else { config::Fleet::load() };
    let mode = if demo { hub::Mode::Demo } else { hub::Mode::Live };

    if !ask.is_empty() {
        std::process::exit(ask_one(&fleet, mode, &host, &ask));
    }

    if json && tab == "files" {
        if raw || print.is_some() || !host.is_empty() {
            eprintln!("Use matrix monitor --tab files --json [--demo] for all machines");
            std::process::exit(2);
        }
        return files::stream(fleet, mode);
    }

    if json {
        if tab != "commands" || raw || print.is_some() || !host.is_empty() || !(0.0..=300.0).contains(&wait) {
            eprintln!("Use matrix monitor --tab commands --json [--wait 0..300] for all machines");
            std::process::exit(2);
        }
        println!("{}", command_list(fleet, mode, Duration::from_secs_f64(wait)));
        return;
    }

    if raw {
        let (hub, rx) = hub::Hub::start(&fleet, mode);
        let names: Vec<String> = fleet.devices.iter().map(|d| d.name.clone()).collect();
        while let Ok(ev) = rx.recv() {
            match ev {
                hub::Event::Msg(h, m) => println!("{}\t{}", names[h], proto::to_line(&m)),
                hub::Event::Link(h, s) => println!("{}\t{{\"t\":\"link\",\"state\":\"{:?}\"}}", names[h], s),
            }
        }
        hub.shutdown();
        return;
    }

    if let Some(tab) = print {
        let (hub, rx) = hub::Hub::start(&fleet, mode);
        let mut st = state::State::new(fleet.clone());
        let mut a = app::App::new(app::Tab::parse(&tab).unwrap_or(app::Tab::Overview), st.hosts.len());
        a.host = fleet.by_name(&host).unwrap_or(0);
        if let Some(k) = panel {
            a.focus = k;
        }
        a.zoom = full;
        let until = Instant::now() + Duration::from_secs_f64(wait);
        // Ask for what the tab shows as soon as each machine can answer.
        let mut next_ask = Instant::now();
        while Instant::now() < until {
            while let Ok(ev) = rx.try_recv() {
                st.apply(ev);
            }
            if Instant::now() >= next_ask {
                let _ = a.ask_for_tab(&mut st, &hub, 30.0);
                next_ask = Instant::now() + Duration::from_millis(500);
            }
            a.tick(&mut st, &hub);
            std::thread::sleep(Duration::from_millis(50));
        }
        while let Ok(ev) = rx.try_recv() {
            st.apply(ev);
        }
        print!("{}", app::print_frame(&mut a, &mut st, size.0, size.1));
        hub.shutdown();
        return;
    }

    let start_tab = app::Tab::parse(&tab).unwrap_or(app::Tab::Overview);
    let start_host = fleet.by_name(&host).unwrap_or(0);
    if let Err(e) = app::run(fleet, mode, start_tab, start_host) {
        eprintln!("matrix monitor: {e}");
        std::process::exit(1);
    }
}

/// Ask the same agents as the Commands tab. Stop early once every machine
/// has replied or is unavailable. A slow link never hides another host.
fn command_list(fleet: config::Fleet, mode: hub::Mode, wait: Duration) -> serde_json::Value {
    let (hub, rx) = hub::Hub::start(&fleet, mode);
    let mut st = state::State::new(fleet);
    let mut app = app::App::new(app::Tab::Commands, st.hosts.len());
    let until = Instant::now() + wait;
    while Instant::now() < until {
        while let Ok(ev) = rx.try_recv() {
            st.apply(ev);
        }
        // A link can report Online just before its command channel is ready.
        app.ask_for_tab(&mut st, &hub, wait.as_secs_f64());
        if st.hosts.iter().all(|h| match h.link {
            hub::LinkState::Connecting => false,
            hub::LinkState::Lost(_) => true,
            hub::LinkState::Online { .. } => !h.full() || h.actions.at > 0.0,
        }) {
            break;
        }
        let left = until.saturating_duration_since(Instant::now());
        if let Ok(ev) = rx.recv_timeout(left.min(Duration::from_millis(100))) {
            st.apply(ev);
        }
    }
    hub.shutdown();
    command_json(&st)
}

fn command_json(st: &state::State) -> serde_json::Value {
    use serde_json::json;
    let commands: Vec<_> = ui::commands::all(st).into_iter().map(|(i, row)| json!({
        "host": st.name(i), "id": row.id, "title": row.title, "group": row.group,
        "words": row.words, "now": row.now, "sets": row.sets, "already": row.already(),
        "risk": row.risk.word(), "info": row.info, "as": row.runs_as,
    })).collect();
    let unavailable: Vec<_> = st.hosts.iter().filter(|h| !h.full() || h.actions.data.is_none())
        .map(|h| &h.dev.name).collect();
    json!({"commands": commands, "unavailable": unavailable})
}

/// `--ask <health|shield> --host <name>`: connect to that machine alone,
/// ask, print the answer's JSON. 0 when it answered, 1 when it did not.
fn ask_one(fleet: &config::Fleet, mode: hub::Mode, host: &str, what: &str) -> i32 {
    let Some(i) = fleet.by_name(host) else {
        eprintln!("matrix monitor: no machine called {host:?} (--host <name>)");
        return 1;
    };
    let (hub, rx) = hub::Hub::start(fleet, mode);
    let until = Instant::now() + Duration::from_secs(90);
    let mut asked: Option<u64> = None;
    let mut online = false;
    while Instant::now() < until {
        match rx.recv_timeout(Duration::from_millis(200)) {
            Ok(hub::Event::Link(h, hub::LinkState::Online { .. })) if h == i => online = true,
            Ok(hub::Event::Link(h, hub::LinkState::Lost(why))) if h == i => {
                eprintln!("matrix monitor: {host}: {why}");
                hub.shutdown();
                return 1;
            }
            Ok(hub::Event::Msg(h, proto::Msg::Reply(r))) if h == i && Some(r.id) == asked => {
                hub.shutdown();
                if r.ok {
                    println!("{}", serde_json::to_string_pretty(&r.data).unwrap_or_default());
                    return 0;
                }
                eprintln!("matrix monitor: {host}: {}", r.err);
                return 1;
            }
            _ => {}
        }
        if online && asked.is_none() {
            asked = hub.ask(i, what);
        }
    }
    hub.shutdown();
    eprintln!("matrix monitor: {host} gave no answer in time");
    1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_export_matches_the_tab_and_omits_disconnected_hosts() {
        let mut st = state::State::new(demo::fleet());
        for (i, h) in st.hosts.iter_mut().enumerate() {
            h.link = hub::LinkState::Online { agent: "full".into(), note: String::new() };
            h.actions.data = Some(demo::linux_actions(i == 1));
        }
        st.hosts[2].link = hub::LinkState::Lost("offline".into());
        let export = command_json(&st);
        assert_eq!(export["unavailable"], serde_json::json!([st.name(2)]));
        let commands = export["commands"].as_array().unwrap();
        assert!(commands.iter().any(|r| r["host"] == st.name(0)));
        assert!(commands.iter().any(|r| r["host"] == st.name(1)));
        assert!(!commands.iter().any(|r| r["host"] == st.name(2)));
        let rows = ui::commands::all(&st);
        assert_eq!(rows.len(), commands.len());
        for ((i, row), item) in rows.iter().zip(commands) {
            assert_eq!(item["host"], st.name(*i));
            assert_eq!(item["id"], row.id);
            assert_eq!(item["already"], row.already());
            assert_eq!(item["risk"], row.risk.word());
            assert!(item.get("how").is_none());
        }
    }
}
