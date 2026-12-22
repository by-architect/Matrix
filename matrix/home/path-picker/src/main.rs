// matrix-path-picker-tui — the keyboard file dialog. The portal launcher
// (path-picker-script.nix) opens a fullscreen terminal running this; it can
// also run in any terminal by hand:
//
//   matrix-path-picker-tui --mode save --suggested ~/report.pdf
//
// It prints (or writes to --out) the chosen paths, one per line, and exits 0;
// a cancel exits 1 with nothing written. A path on another machine is where
// that machine is mounted here (machines.rs), which every app can open. It
// draws on the terminal itself, not on stdout, so it works inside a pipe:
//
//   matrix-path-picker | xargs -r -d '\n' -n1 xdg-open
//
// With --job it is the worker of a copy, move or delete the picker started
// (jobs.rs), and draws nothing.

mod adb;
mod app;
mod config;
mod devices;
mod fct;
mod graphics;
mod input;
mod jobs;
mod keys;
mod listing;
mod machines;
mod mounts;
mod ops;
mod pane;
mod player;
mod preview;
mod search;
mod state;
mod tasks;
mod thumbs;
mod ui;
mod util;

use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result};
use crossbeam_channel::RecvTimeoutError;
use crossterm::event::{
    DisableBracketedPaste, DisableMouseCapture, EnableBracketedPaste, EnableMouseCapture, KeyboardEnhancementFlags,
    PopKeyboardEnhancementFlags, PushKeyboardEnhancementFlags,
};
use crossterm::terminal::{EnterAlternateScreen, LeaveAlternateScreen, SetTitle, disable_raw_mode, enable_raw_mode};
use crossterm::{cursor, execute, queue};
use ratatui::Terminal;
use ratatui::backend::CrosstermBackend;

use crate::app::{App, AppEvent, Channels, Start};
use crate::config::{Args, Config, Goal};
use crate::graphics::{Kitty, Picture, Protocol};
use crate::machines::Machine;
use crate::state::Saved;
use crate::ui::{PicSource, Shown};

static STOP: AtomicBool = AtomicBool::new(false);
static KEYBOARD_PUSHED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

/// The screen: the terminal itself, not stdout, so the chosen paths can go
/// to stdout while `f=$(matrix-path-picker --here)` still shows the picker.
fn screen() -> std::io::Result<std::fs::File> {
    std::fs::OpenOptions::new().write(true).open("/dev/tty")
}

fn restore_terminal() {
    let Ok(mut out) = screen() else { return };
    let _ = Kitty::clear_all(&mut out);
    if KEYBOARD_PUSHED.swap(false, Ordering::Relaxed) {
        let _ = execute!(out, PopKeyboardEnhancementFlags);
    }
    let _ = execute!(out, DisableBracketedPaste, DisableMouseCapture, LeaveAlternateScreen, cursor::Show);
    let _ = disable_raw_mode();
}

/// Where the dialog starts, and (for a save) the name the app suggested.
/// --start wins over everything (a run by hand starts in the folder the
/// shell is in); then where the last pick was, so each dialog goes on where
/// the one before ended; then startPath, when set, wins over the app: apps
/// otherwise open wherever they last felt like.
fn start(cfg: &Config, args: &Args, machines: &[Machine], last: Option<&str>) -> Start {
    let mut dir = None;
    let mut name = String::new();
    if let Some(s) = &args.suggested {
        if s.is_dir() {
            dir = Some(s.clone());
        } else {
            dir = s.parent().map(PathBuf::from);
            if args.goal == Goal::Save {
                name = util::file_name(s);
            }
        }
    }
    if let Some(sp) = cfg.start_path.as_deref().map(|s| util::expand(s, util::home())).filter(|p| p.is_dir()) {
        dir = Some(sp);
    }
    let told = args.start.as_ref().filter(|p| p.is_dir());
    if let Some(s) = told {
        dir = Some(s.clone());
    }
    let dir = dir
        .filter(|d| d.is_dir())
        .unwrap_or_else(|| util::home().to_path_buf());
    let last = if told.is_some() { None } else { last.and_then(|place| last_pick(machines, place)) };
    Start { dir: std::fs::canonicalize(&dir).unwrap_or(dir), last, name }
}

/// Where the last pick was, as a path here, when the dialog can open there.
/// On this machine: the path, or the folder it was in when it is gone; None
/// when neither is there. On another machine it is not looked at yet: that
/// machine opens first, and says so when it cannot.
fn last_pick(machines: &[Machine], place: &str) -> Option<PathBuf> {
    let (m, p) = machines::resolve(machines, place)?;
    if !machines[m].local {
        return Some(p);
    }
    // Asked with a time limit: a drive that went away (an automount waiting
    // for it) would otherwise keep the dialog from showing at all.
    match util::metadata_within(&p, Duration::from_secs(1))? {
        Ok(_) => Some(p),
        Err(_) => p.parent().filter(|d| d.is_dir()).map(PathBuf::from),
    }
}

fn draw(terminal: &mut Terminal<CrosstermBackend<std::fs::File>>, app: &mut App) -> Result<()> {
    // Synchronized output: the terminal shows the frame whole, pictures and
    // all, never half drawn.
    terminal.backend_mut().write_all(b"\x1b[?2026h")?;
    if let Some(title) = app.take_title() {
        queue!(terminal.backend_mut(), SetTitle(title))?;
    }
    let mut shown = Shown::default();
    terminal.draw(|f| shown = ui::draw(f, app))?;
    if app.proto == Protocol::Kitty {
        let want = match (app.areas.picture, shown.preview) {
            (Some(r), PicSource::Frame) => app.preview.frame.as_ref().map(|p| (p, r)),
            (Some(r), PicSource::Preview) => app.preview.shown.as_ref().and_then(|s| s.picture.as_ref()).map(|p| (p, r)),
            _ => None,
        };
        app.kitty.sync(terminal.backend_mut(), want)?;
        let tiles: Vec<(&Picture, ratatui::layout::Rect)> = shown.tiles.iter().map(|(p, r)| (p.as_ref(), *r)).collect();
        app.tiles.sync(terminal.backend_mut(), &tiles)?;
    }
    terminal.backend_mut().write_all(b"\x1b[?2026l")?;
    terminal.backend_mut().flush()?;
    Ok(())
}

/// `--preview-text PATH`: the preview as plain text, and how long it took.
/// For checking a file type without the window.
fn preview_text(path: &str) -> Result<i32> {
    let cfg = Config::default();
    let req = preview::Request {
        seq: 1,
        path: PathBuf::from(path),
        fit: graphics::Fit { cols: 90, rows: 40, cell_w: 10, cell_h: 22, proto_kitty: false },
        hidden: false,
        theme: config::Theme::from_hex(&cfg.theme),
    };
    let t = std::time::Instant::now();
    let p = preview::build(&req);
    let took = t.elapsed();
    let text = |l: &ratatui::text::Line| l.spans.iter().map(|s| s.content.as_ref()).collect::<String>();
    for l in &p.head {
        println!("{}", text(l));
    }
    if let Some(pic) = &p.picture {
        println!("[picture {}x{} cells]", pic.cols, pic.rows);
    }
    if let Some(m) = &p.media {
        println!("[{:?} {:.1}s, plays {:?}]", m.kind, m.duration, m.segments);
    }
    for l in p.body.iter().take(60) {
        println!("{}", text(l));
    }
    eprintln!("-- built in {took:?}");
    Ok(0)
}

fn run() -> Result<i32> {
    if let Some(i) = std::env::args().position(|a| a == "--preview-text") {
        return preview_text(&std::env::args().nth(i + 1).unwrap_or_default());
    }
    let args = Args::parse()?;
    let cfg = Arc::new(Config::load(args.config.as_ref())?);
    if let Some(id) = &args.job {
        return Ok(jobs::run(&cfg, id));
    }
    // Every machine, and where the others are mounted: paths on them show
    // as "mjolnir:~/Music" from here on.
    let machines = machines::load(&cfg);
    machines::register(&machines);
    let saved = Saved::load();
    let start = start(&cfg, &args, &machines, saved.last.as_deref());

    unsafe {
        for sig in [libc::SIGHUP, libc::SIGTERM, libc::SIGINT] {
            libc::signal(sig, on_signal as *const () as libc::sighandler_t);
        }
    }
    let hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        restore_terminal();
        hook(info);
    }));

    let mut out = screen().context("this needs a terminal")?;
    // While the picker runs, stdout is the terminal too: crossterm writes
    // its terminal queries there, which must not end up in the paths a
    // script reads. The real stdout comes back for the answer.
    let real_stdout = unsafe { libc::dup(1) };
    {
        use std::os::fd::AsRawFd;
        unsafe { libc::dup2(out.as_raw_fd(), 1) };
    }
    enable_raw_mode().context("this needs a terminal")?;
    execute!(out, EnterAlternateScreen, EnableMouseCapture, EnableBracketedPaste)?;
    // The kitty keyboard protocol tells ctrl+enter from enter, and esc from
    // an alt key: Ghostty speaks it.
    if matches!(crossterm::terminal::supports_keyboard_enhancement(), Ok(true)) {
        execute!(out, PushKeyboardEnhancementFlags(KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES))?;
        KEYBOARD_PUSHED.store(true, Ordering::Relaxed);
    }
    let proto = graphics::detect();

    let (tx, rx) = crossbeam_channel::unbounded::<AppEvent>();
    {
        let tx = tx.clone();
        std::thread::Builder::new().name("input".into()).spawn(move || loop {
            match crossterm::event::read() {
                Ok(ev) => {
                    if tx.send(AppEvent::Input(ev)).is_err() {
                        break;
                    }
                }
                Err(_) => {
                    let _ = tx.send(AppEvent::InputClosed);
                    break;
                }
            }
        })?;
    }
    let (search_tx, search_rx) = crossbeam_channel::unbounded();
    {
        let engine = search::Engine::new(cfg.clone(), tx.clone());
        std::thread::Builder::new().name("search".into()).spawn(move || engine.run(search_rx))?;
    }
    let (preview_tx, preview_rx) = crossbeam_channel::unbounded();
    let preview_latest = Arc::new(AtomicU64::new(0));
    let preview_cache = Arc::new(Mutex::new(preview::Cache::default()));
    preview::spawn_workers(2, preview_rx, tx.clone(), preview_cache.clone(), preview_latest.clone());

    let mut terminal = Terminal::new(CrosstermBackend::new(screen()?))?;
    // A job that ends while this is open is said here, not in a
    // notification.
    jobs::mark_open();
    let mut app = App::new(
        cfg,
        args.goal,
        start,
        saved,
        proto,
        Channels { search: search_tx, preview: preview_tx, preview_latest, preview_cache, events: tx },
        machines,
    );

    loop {
        draw(&mut terminal, &mut app)?;
        let wait = if app.animating() { Duration::from_millis(50) } else { Duration::from_millis(400) };
        match rx.recv_timeout(wait) {
            Ok(ev) => {
                app.on_event(ev);
                // Take everything waiting before drawing again.
                for ev in rx.try_iter().take(256) {
                    app.on_event(ev);
                    if app.quit {
                        break;
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => break,
        }
        app.on_tick();
        if STOP.load(Ordering::Relaxed) {
            app.result = None;
            app.quit = true;
        }
        if app.quit {
            break;
        }
    }

    // Stop the sound before anything else: a closing window must be quiet.
    app.player = None;
    jobs::unmark_open();
    restore_terminal();
    if real_stdout >= 0 {
        let _ = std::io::stdout().flush();
        unsafe {
            libc::dup2(real_stdout, 1);
            libc::close(real_stdout);
        }
    }
    let result = app.result.take();
    match (&result, &args.out) {
        (Some(paths), Some(out)) => {
            let text: String = paths.iter().map(|p| format!("{}\n", p.display())).collect();
            std::fs::write(out, text).with_context(|| format!("writing {}", out.display()))?;
        }
        (Some(paths), None) => {
            let mut so = std::io::stdout();
            for p in paths {
                writeln!(so, "{}", p.display())?;
            }
        }
        (None, Some(out)) => {
            let _ = std::fs::write(out, "");
        }
        (None, None) => {}
    }
    Ok(if result.is_some() { 0 } else { 1 })
}

fn main() {
    let code = match run() {
        Ok(c) => c,
        Err(e) => {
            restore_terminal();
            eprintln!("matrix-path-picker: {e:#}");
            2
        }
    };
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn where_it_starts() {
        let tmp = std::env::temp_dir().join(format!("mpp-start-{}", std::process::id()));
        let (a, b, c) = (tmp.join("app"), tmp.join("here"), tmp.join("picked"));
        for d in [&a, &b, &c] {
            std::fs::create_dir_all(d).unwrap();
        }
        let song = c.join("song.mp3");
        std::fs::write(&song, "").unwrap();
        let cfg = Config { start_path: Some(tmp.display().to_string()), ..Config::default() };
        let machines = machines::load(&cfg);
        let args = |suggested: Option<PathBuf>, start: Option<PathBuf>| Args {
            config: None,
            goal: Goal::Save,
            suggested,
            start,
            out: None,
            job: None,
        };
        let place = |p: &PathBuf| p.display().to_string();
        // startPath beats the app's folder, but keeps the app's file name.
        let s = start(&cfg, &args(Some(a.join("new.txt")), None), &machines, None);
        assert_eq!(s.dir, std::fs::canonicalize(&tmp).unwrap());
        assert_eq!(s.last, None);
        assert_eq!(s.name, "new.txt");
        // Where the last pick was beats both; startPath stays for when it
        // does not open.
        let s = start(&cfg, &args(Some(a.join("new.txt")), None), &machines, Some(&place(&song)));
        assert_eq!(s.last, Some(song.clone()));
        assert_eq!(s.dir, std::fs::canonicalize(&tmp).unwrap());
        assert_eq!(s.name, "new.txt");
        assert_eq!(start(&cfg, &args(None, None), &machines, Some(&place(&c))).last, Some(c.clone()));
        // A pick that is gone: the folder it was in, while that is there.
        assert_eq!(start(&cfg, &args(None, None), &machines, Some(&place(&c.join("gone.txt")))).last, Some(c.clone()));
        assert_eq!(start(&cfg, &args(None, None), &machines, Some(&place(&c.join("gone/x.txt")))).last, None);
        // --start beats them all.
        let s = start(&cfg, &args(Some(a.join("new.txt")), Some(b.clone())), &machines, Some(&place(&song)));
        assert_eq!(s.dir, std::fs::canonicalize(&b).unwrap());
        assert_eq!(s.last, None);
        assert_eq!(s.name, "new.txt");
        std::fs::remove_dir_all(&tmp).unwrap();
    }

    #[test]
    fn last_pick_on_another_machine() {
        let m = |name: &str, user: &str| config::MachineConfig {
            name: name.into(),
            user: user.into(),
            address: "100.1.1.1".into(),
            home: format!("/home/{user}"),
            ..Default::default()
        };
        let cfg = Config { machines: vec![m("here", "sam"), m("mjolnir", "riley")], this_machine: "here".into(), ..Config::default() };
        let machines = machines::load(&cfg);
        let mj = machines.iter().find(|m| m.name == "mjolnir").unwrap();
        // Not looked at here (its mount may hang): that machine opens first.
        assert_eq!(last_pick(&machines, "mjolnir:/home/riley/Music/x.mp3"), Some(mj.root.join("home/riley/Music/x.mp3")));
        // A machine that is no longer one of them: nowhere.
        assert_eq!(last_pick(&machines, "gone:/home/x"), None);
    }
}
