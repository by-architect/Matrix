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
mod checks;
mod config;
mod demo;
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
    let mut ask = String::new();
    let mut panel: Option<usize> = None;
    let mut full = false;

    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        let next = || args.get(i + 1).cloned().unwrap_or_default();
        match a {
            "--agent" => agent::run_stdio(),
            "--demo" => demo = true,
            "--raw" => raw = true,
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

    // The demo has machines of its own, so it looks the same everywhere.
    let fleet = if demo { demo::fleet() } else { config::Fleet::load() };
    let mode = if demo { hub::Mode::Demo } else { hub::Mode::Live };

    if !ask.is_empty() {
        std::process::exit(ask_one(&fleet, mode, &host, &ask));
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
