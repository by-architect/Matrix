// app — the screen's own state (which tab, which panel has the focus, what
// is selected, what is filtered), the keys, and the loop: read what the
// agents sent, draw about ten times a second, answer keys in between.
//
// It also decides when to ask the machines the slow questions. Health,
// security and the sync configuration are asked once each machine is
// connected, then again as they age (health every 15 minutes, security
// every 5 and after each security update, sync every 10);
// `r` asks again right away. While the Machines tab shows a machine, it
// asks that machine for every process (not only the busiest), every 10
// seconds.
//
// Keys that work everywhere: Alt+h / Alt+l move the focus between a tab's
// panels, Alt+j / Alt+k go to the tab on the left / right, Enter makes the
// focused panel fill the screen (and, filling it, opens the selected row's
// details), Esc goes back. In a details window, c copies all it says. On the
// Machines tab, x stops the selected process (after a yes): the machine's
// agent sends it the signal.
//
// On the Commands tab the list has the keyboard: what is typed searches it,
// Enter runs the selected command on its machine (after a yes when it can
// cut the machine off or take it down). While the tab is on screen, each
// machine is asked what it can do every half minute, and again just after a
// command ran there.

use std::collections::{HashMap, VecDeque};
use std::io::stdout;
use std::time::{Duration, Instant};

use ratatui::Terminal;
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{self, DisableMouseCapture, EnableMouseCapture, Event as TermEvent, KeyCode, KeyEvent, KeyEventKind, KeyModifiers, MouseButton, MouseEventKind};
use ratatui::crossterm::execute;
use ratatui::layout::Rect;
use ratatui::text::Line;

use crate::actions::{Risk, Row};
use crate::config::Fleet;
use crate::hub::{Hub, Mode};
use crate::proto::Reply;
use crate::state::State;
use crate::ui;
use crate::util::{self, now};

#[derive(Clone, Copy, PartialEq, Eq, Debug, Hash)]
pub enum Tab {
    Overview,
    Network,
    Machines,
    Health,
    Security,
    Sync,
    Files,
    History,
    Commands,
}

impl Tab {
    pub const ALL: [Tab; 9] = [Tab::Overview, Tab::Network, Tab::Machines, Tab::Health, Tab::Security, Tab::Sync, Tab::Files, Tab::History, Tab::Commands];

    pub fn title(self) -> &'static str {
        match self {
            Tab::Overview => "Overview",
            Tab::Network => "Network",
            Tab::Machines => "Machines",
            Tab::Health => "Health",
            Tab::Security => "Security",
            Tab::Sync => "Sync",
            Tab::Files => "Files",
            Tab::History => "History",
            Tab::Commands => "Commands",
        }
    }

    pub fn parse(s: &str) -> Option<Tab> {
        let s = s.to_ascii_lowercase();
        // Network was called Live.
        if s == "live" {
            return Some(Tab::Network);
        }
        Tab::ALL.into_iter().find(|t| t.title().to_ascii_lowercase() == s || (s.len() >= 2 && t.title().to_ascii_lowercase().starts_with(&s)))
    }

    pub fn index(self) -> usize {
        Tab::ALL.iter().position(|t| *t == self).unwrap_or(0)
    }
}

pub struct HistFilter {
    /// 0 is every kind; otherwise an index into ui::history::kinds().
    pub kind: usize,
    pub errors: bool,
    pub search: String,
    pub typing: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ProcSort {
    Cpu,
    Memory,
}

/// How the Machines tab lists processes: by what, and filtered by what.
pub struct ProcView {
    pub sort: ProcSort,
    pub search: String,
    pub typing: bool,
}

/// A process x was pressed on, waiting for a yes.
pub struct KillAsk {
    pub host: usize,
    pub pid: u32,
    pub name: String,
    pub user: String,
}

pub struct Detail {
    pub title: String,
    pub lines: Vec<Line<'static>>,
    pub scroll: u16,
}

impl Detail {
    /// All of it as plain text, what is scrolled out of view too, without
    /// the coloured bars before a machine's name.
    fn text(&self) -> String {
        let lines = self.lines.iter().map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect::<String>().replace('▌', ""));
        let mut out = format!("{}\n\n", self.title);
        for l in lines {
            out.push_str(l.trim_end());
            out.push('\n');
        }
        out
    }
}

/// A command Enter was pressed on that asks first: on which machine, and
/// what it is.
pub struct RunAsk {
    pub host: usize,
    pub row: Row,
}

/// A command sent, waiting for its answer.
struct Run {
    host: usize,
    title: String,
    /// "Open location": the place opens on a map here once it comes.
    open_map: bool,
    at: f64,
}

/// A command that ran (or still runs), for the Ran panel.
pub struct Ran {
    /// The question's id, which its answer carries.
    pub id: u64,
    pub at: f64,
    pub host: usize,
    pub title: String,
    /// None while it runs.
    pub ok: Option<bool>,
    pub text: String,
    pub secs: f64,
}

pub struct App {
    pub tab: Tab,
    pub frame: u64,
    /// The machine the Machines, Health and Security tabs show.
    pub host: usize,
    /// The panel that has the focus on this tab.
    pub focus: usize,
    /// Each tab's focus, kept while another tab is on screen.
    focus_of: HashMap<Tab, usize>,
    /// The focused panel fills the screen.
    pub zoom: bool,
    /// The selected row (or scroll) of each panel, by tab and panel.
    pub sel: HashMap<(Tab, usize), usize>,
    pub help: bool,
    pub detail: Option<Detail>,
    /// Text for the clipboard: c was pressed, and the loop copies it.
    copy: Option<String>,
    /// Stop this process? (y, f, or anything else for no)
    pub confirm: Option<KillAsk>,
    /// Kills sent, by question id: (machine, pid, name), to say how each went.
    kills: HashMap<u64, (usize, u32, String)>,
    pub paused: bool,
    /// Network, Files and History show every machine, or this one.
    pub only: Option<usize>,
    pub hist: HistFilter,
    pub procs: ProcView,
    pub problems_only: bool,
    pub show_local: bool,
    pub ticker: bool,
    pub tab_rects: Vec<(Rect, Tab)>,
    /// Where each panel was drawn last, for the mouse.
    pub panel_rects: Vec<(Rect, usize)>,
    pub quit: bool,
    pub flash: Option<(f64, String)>,
    pub mode: Mode,
    /// When each machine was last asked for every process.
    procs_asked: HashMap<usize, f64>,
    /// What is typed into the Commands tab's search.
    pub query: String,
    /// Run this command? (y or Enter, anything else for no)
    pub run_ask: Option<RunAsk>,
    /// Commands sent, by question id.
    runs: HashMap<u64, Run>,
    /// What ran, newest first.
    pub ran: VecDeque<Ran>,
    /// When to ask a machine what it can do again: just after a command ran
    /// there, its switches moved.
    actions_due: HashMap<usize, f64>,
}

impl App {
    pub fn new(tab: Tab, hosts: usize) -> Self {
        App {
            tab,
            frame: 0,
            host: 0,
            focus: ui::default_focus(tab, hosts),
            focus_of: HashMap::new(),
            zoom: false,
            sel: Default::default(),
            help: false,
            detail: None,
            copy: None,
            confirm: None,
            kills: HashMap::new(),
            paused: false,
            only: None,
            hist: HistFilter { kind: 0, errors: false, search: String::new(), typing: false },
            procs: ProcView { sort: ProcSort::Cpu, search: String::new(), typing: false },
            problems_only: false,
            show_local: false,
            ticker: true,
            tab_rects: Vec::new(),
            panel_rects: Vec::new(),
            quit: false,
            flash: None,
            mode: Mode::Live,
            procs_asked: HashMap::new(),
            query: String::new(),
            run_ask: None,
            runs: HashMap::new(),
            ran: VecDeque::new(),
            actions_due: HashMap::new(),
        }
    }

    pub fn sel(&self, panel: usize) -> usize {
        self.sel.get(&(self.tab, panel)).copied().unwrap_or(0)
    }

    pub fn set_sel(&mut self, panel: usize, v: usize) {
        self.sel.insert((self.tab, panel), v);
    }

    fn say(&mut self, text: impl Into<String>) {
        self.flash = Some((now(), text.into()));
    }

    /// Ask each connected machine the slow questions when their answers are
    /// missing or old. Called every frame; cheap when there is nothing to do.
    pub fn tick(&mut self, st: &mut State, hub: &Hub) {
        let t = now();
        for i in 0..st.hosts.len() {
            let link_since = st.hosts[i].link_since;
            // An answer that never came stops being waited for: a check can
            // take minutes, what a machine can do only seconds.
            for (which, wait) in [("health", 400.0), ("shield", 400.0), ("sync", 400.0), ("actions", 40.0)] {
                let d = st.hosts[i].demand_mut(which);
                if d.asked.is_some_and(|(_, at)| t - at > wait) {
                    d.asked = None;
                    d.err = "no answer in time".into();
                    d.at = t;
                }
            }
            if !st.hosts[i].full() {
                continue;
            }
            let up = t - link_since;
            let plan = [("sync", 2.0, 600.0), ("shield", 5.0, 300.0), ("health", 10.0, 900.0)];
            for (which, after, every) in plan {
                // A phone runs no sync-backup-manager: the machines' pairs
                // that reach it are in their own config.
                if which == "sync" && st.hosts[i].android() {
                    continue;
                }
                let d = st.hosts[i].demand(which);
                let due = if d.at == 0.0 { up > after } else { d.age() > every };
                if (due || d.refresh) && !d.pending() {
                    ask(st, hub, i, which);
                }
            }
        }
        // The Commands tab: what each machine can do, asked while it is on
        // screen — when it never said, every half minute, and just after a
        // command ran there.
        if self.tab == Tab::Commands {
            for i in 0..st.hosts.len() {
                let d = &st.hosts[i].actions;
                if !st.hosts[i].full() || d.pending() {
                    continue;
                }
                let after_run = self.actions_due.get(&i).is_some_and(|due| t >= *due);
                if (d.at == 0.0 || d.age() > 30.0 || after_run) && ask(st, hub, i, "actions") {
                    self.actions_due.remove(&i);
                }
            }
        }
        // How the commands went; one with no answer for a minute and a half
        // went down with its machine, or its network.
        for (_, r) in std::mem::take(&mut st.act_replies) {
            if let Some(run) = self.runs.remove(&r.id) {
                self.finish_run(run, r, st);
            }
        }
        let lost: Vec<u64> = self.runs.iter().filter(|(_, r)| t - r.at > 90.0).map(|(id, _)| *id).collect();
        for id in lost {
            if let Some(run) = self.runs.remove(&id) {
                let err = "no answer in a minute and a half: the machine (or its network) may have gone with it".to_string();
                self.finish_run(run, Reply { id, cmd: String::new(), ok: false, data: serde_json::Value::Null, err, secs: 90.0 }, st);
            }
        }
        // Every process of the machine on screen, while it is on screen.
        if self.tab == Tab::Machines && self.host < st.hosts.len() && st.hosts[self.host].full() {
            let last = self.procs_asked.get(&self.host).copied().unwrap_or(0.0);
            if t - last > 10.0 && hub.ask(self.host, "procs").is_some() {
                self.procs_asked.insert(self.host, t);
            }
        }
        // How the kills went.
        for (i, r) in std::mem::take(&mut st.kill_replies) {
            let Some((host, pid, name)) = self.kills.remove(&r.id) else { continue };
            let msg = if r.ok {
                format!("{name} ({pid}) on {} was told to stop", st.name(host))
            } else {
                format!("{name} ({pid}) on {}: not stopped — {}", st.name(i), r.err.trim())
            };
            self.say(msg);
        }
        if let Some((at, _)) = &self.flash {
            if t - at > 6.0 {
                self.flash = None;
            }
        }
    }

    /// What the current tab shows on demand, asked now (`r`, and --print),
    /// unless an answer younger than `fresh` seconds is already here.
    pub fn ask_for_tab(&mut self, st: &mut State, hub: &Hub, fresh: f64) -> usize {
        let which: &[&str] = match self.tab {
            Tab::Health => &["health"],
            Tab::Security | Tab::Network => &["shield"],
            Tab::Sync => &["sync"],
            Tab::Overview => &["health", "shield", "sync"],
            Tab::Commands => &["actions"],
            _ => &[],
        };
        if which.is_empty() {
            return 0;
        }
        let mut n = 0;
        for i in 0..st.hosts.len() {
            if !st.hosts[i].full() {
                continue;
            }
            for w in which {
                if *w == "sync" && st.hosts[i].android() {
                    continue;
                }
                let d = st.hosts[i].demand(w);
                if !d.pending() && d.age() > fresh && ask(st, hub, i, w) {
                    n += 1;
                }
            }
        }
        n
    }

    fn handle_key(&mut self, k: KeyEvent, st: &mut State, hub: &Hub) {
        if k.kind != KeyEventKind::Press {
            return;
        }
        let ctrl = k.modifiers.contains(KeyModifiers::CONTROL);
        let alt = k.modifiers.intersects(KeyModifiers::ALT | KeyModifiers::META);
        if ctrl && matches!(k.code, KeyCode::Char('c') | KeyCode::Char('q')) {
            self.quit = true;
            return;
        }
        if self.help {
            self.help = false;
            return;
        }
        if let Some(ask) = self.confirm.take() {
            match k.code {
                KeyCode::Char('y') | KeyCode::Enter => self.send_kill(ask, "TERM", st, hub),
                KeyCode::Char('f') => self.send_kill(ask, "KILL", st, hub),
                _ => self.say(format!("{} left running", ask.name)),
            }
            return;
        }
        if let Some(ask) = self.run_ask.take() {
            match k.code {
                KeyCode::Char('y') | KeyCode::Enter => self.run_command(ask.host, ask.row, st, hub),
                _ => self.say(format!("{} on {}: left as it is", ask.row.title, st.name(ask.host))),
            }
            return;
        }
        if let Some(d) = &mut self.detail {
            match k.code {
                KeyCode::Up | KeyCode::Char('k') if !alt => d.scroll = d.scroll.saturating_sub(1),
                KeyCode::Down | KeyCode::Char('j') if !alt => d.scroll = d.scroll.saturating_add(1),
                KeyCode::PageUp => d.scroll = d.scroll.saturating_sub(10),
                KeyCode::PageDown => d.scroll = d.scroll.saturating_add(10),
                KeyCode::Char('c') if !alt => self.copy = Some(d.text()),
                _ => self.detail = None,
            }
            return;
        }
        if self.hist.typing {
            match k.code {
                KeyCode::Esc => {
                    self.hist.typing = false;
                    self.hist.search.clear();
                }
                KeyCode::Enter => self.hist.typing = false,
                KeyCode::Backspace => {
                    self.hist.search.pop();
                }
                KeyCode::Char(c) if !alt && !ctrl => self.hist.search.push(c),
                _ => {}
            }
            self.set_sel(1, 0);
            return;
        }
        if self.procs.typing {
            match k.code {
                KeyCode::Esc => {
                    self.procs.typing = false;
                    self.procs.search.clear();
                }
                KeyCode::Enter => self.procs.typing = false,
                KeyCode::Backspace => {
                    self.procs.search.pop();
                }
                KeyCode::Char(c) if !alt && !ctrl => self.procs.search.push(c),
                _ => {}
            }
            self.set_sel(ui::machines::PROCS, 0);
            return;
        }

        // Alt: panels and tabs, on every tab.
        if alt {
            match k.code {
                KeyCode::Char('h') | KeyCode::Left => self.move_focus(-1, st),
                KeyCode::Char('l') | KeyCode::Right => self.move_focus(1, st),
                KeyCode::Char('j') => self.switch(Tab::ALL[(self.tab.index() + Tab::ALL.len() - 1) % Tab::ALL.len()], st),
                KeyCode::Char('k') => self.switch(Tab::ALL[(self.tab.index() + 1) % Tab::ALL.len()], st),
                _ => {}
            }
            return;
        }
        // The Commands tab's list takes what is typed.
        if self.tab == Tab::Commands && self.focus == ui::commands::LIST && self.commands_key(k, st, hub) {
            return;
        }

        let hosts = st.hosts.len().max(1);
        match k.code {
            KeyCode::Char('q') => self.quit = true,
            KeyCode::Char('?') | KeyCode::F(1) => self.help = true,
            KeyCode::Char(c @ '1'..='9') => self.switch(Tab::ALL[(c as usize) - ('1' as usize)], st),
            KeyCode::Tab => self.switch(Tab::ALL[(self.tab.index() + 1) % Tab::ALL.len()], st),
            KeyCode::BackTab => self.switch(Tab::ALL[(self.tab.index() + Tab::ALL.len() - 1) % Tab::ALL.len()], st),
            KeyCode::Char('p') | KeyCode::Char(' ') => {
                self.paused = !self.paused;
                let msg = if self.paused { "paused — the screen holds still; p to go on" } else { "live again" };
                self.say(msg);
            }
            KeyCode::Char('R') => {
                hub.reconnect_all();
                self.say("connecting to every machine again");
            }
            KeyCode::Char('r') => {
                let n = self.ask_for_tab(st, hub, 5.0);
                let msg = match (self.tab, n) {
                    (Tab::Machines | Tab::Files | Tab::History, _) => "this tab is live already — nothing to ask".to_string(),
                    (_, 0) => "nothing to ask: answers are fresh, or no machine has the full agent".to_string(),
                    (_, n) => format!("asked {n} time(s) — answers arrive as each machine finishes"),
                };
                self.say(msg);
            }
            KeyCode::Char('t') => self.ticker = !self.ticker,
            KeyCode::Char('H') => {
                self.only = match self.only {
                    None => Some(0),
                    Some(i) if i + 1 < hosts => Some(i + 1),
                    _ => None,
                };
                let msg = match self.only {
                    Some(i) => format!("showing {} only", st.name(i)),
                    None => "showing every machine".into(),
                };
                self.say(msg);
                self.set_sel(self.focus, 0);
            }
            KeyCode::Left | KeyCode::Char('h') => self.side(-1, st),
            KeyCode::Right | KeyCode::Char('l') => self.side(1, st),
            KeyCode::Up | KeyCode::Char('k') => self.scroll(-1, st),
            KeyCode::Down | KeyCode::Char('j') => self.scroll(1, st),
            KeyCode::PageUp => self.scroll(-10, st),
            KeyCode::PageDown => self.scroll(10, st),
            KeyCode::Home | KeyCode::Char('g') => self.set_sel(self.focus, 0),
            KeyCode::End | KeyCode::Char('G') => self.set_sel(self.focus, usize::MAX / 2),
            KeyCode::Enter | KeyCode::Char('z') => {
                if !self.zoom {
                    self.zoom = true;
                } else if let Some(d) = self.details(st) {
                    self.detail = Some(d);
                } else {
                    self.zoom = false;
                }
            }
            KeyCode::Char('i') => match self.details(st) {
                Some(d) => self.detail = Some(d),
                None => self.say("nothing to explain in this panel — i works on processes, records, pairs and backups"),
            },
            KeyCode::Esc => {
                if self.zoom {
                    self.zoom = false;
                } else if self.tab == Tab::History && !self.hist.search.is_empty() {
                    self.hist.search.clear();
                } else if self.tab == Tab::Machines && !self.procs.search.is_empty() {
                    self.procs.search.clear();
                }
            }
            KeyCode::Char('o') if self.tab == Tab::Overview => self.switch(Tab::Machines, st),
            KeyCode::Char('/') if self.tab == Tab::History => {
                self.focus = 1;
                self.hist.typing = true;
                self.hist.search.clear();
            }
            KeyCode::Char('/') if self.tab == Tab::Machines => {
                self.focus = ui::machines::PROCS;
                self.procs.typing = true;
                self.procs.search.clear();
            }
            KeyCode::Char('c') if self.tab == Tab::Machines => {
                self.procs.sort = ProcSort::Cpu;
                self.say("processes by CPU");
            }
            KeyCode::Char('x') if self.tab == Tab::Machines => {
                let host = self.host.min(st.hosts.len().saturating_sub(1));
                let picked = (self.focus == ui::machines::PROCS)
                    .then(|| st.hosts.get(host).and_then(|h| ui::machines::shown_procs(self, h).get(self.sel(ui::machines::PROCS)).map(|p| (p.pid, p.name.clone(), p.user.clone()))))
                    .flatten();
                match picked {
                    Some((pid, name, user)) => self.confirm = Some(KillAsk { host, pid, name, user }),
                    None => self.say("pick a process first: alt+l to the processes, ↑↓ to one, then x"),
                }
            }
            KeyCode::Char('m') if self.tab == Tab::Machines => {
                self.procs.sort = ProcSort::Memory;
                self.say("processes by memory");
            }
            KeyCode::Char('e') if self.tab == Tab::History => {
                self.hist.errors = !self.hist.errors;
                self.set_sel(1, 0);
            }
            KeyCode::Char('f') if self.tab == Tab::History => {
                self.hist.kind = (self.hist.kind + 1) % (ui::history::kinds(st).len() + 1);
                self.set_sel(1, 0);
            }
            KeyCode::Char('F') if self.tab == Tab::History => {
                let n = ui::history::kinds(st).len() + 1;
                self.hist.kind = (self.hist.kind + n - 1) % n;
                self.set_sel(1, 0);
            }
            KeyCode::Char('f') if self.tab == Tab::Health => self.problems_only = !self.problems_only,
            KeyCode::Char('a') if self.tab == Tab::Network => {
                self.show_local = !self.show_local;
                let msg = if self.show_local { "showing this-machine-only ports too" } else { "hiding this-machine-only ports" };
                self.say(msg);
            }
            _ => {}
        }
    }

    /// Ask the process's machine to send it a signal: TERM asks it to stop,
    /// KILL ends it at once.
    fn send_kill(&mut self, ask: KillAsk, signal: &str, st: &State, hub: &Hub) {
        let Some(h) = st.hosts.get(ask.host) else { return };
        if !h.full() {
            self.say(format!("{} has no agent that can stop processes (rebuild it)", h.dev.name));
            return;
        }
        match hub.ask(ask.host, &format!("kill {} {signal}", ask.pid)) {
            Some(id) => {
                self.say(format!("asking {} to stop {} ({signal})…", h.dev.name, ask.name));
                self.kills.insert(id, (ask.host, ask.pid, ask.name));
            }
            None => self.say(format!("{} is not connected", h.dev.name)),
        }
    }

    /// Go to a tab: its panel with the focus as it was left.
    fn switch(&mut self, tab: Tab, st: &State) {
        if self.tab != tab {
            self.focus_of.insert(self.tab, self.focus);
            self.tab = tab;
            self.focus = self.focus_of.get(&tab).copied().unwrap_or_else(|| ui::default_focus(tab, st.hosts.len()));
            self.zoom = false;
            // A card's focus follows the machine that was picked elsewhere.
            if matches!(tab, Tab::Overview | Tab::Health) && self.focus < st.hosts.len() {
                self.focus = self.host;
            }
        }
    }

    /// Alt+h / Alt+l: the panel before or after; full screen stays full
    /// screen, on the next panel.
    fn move_focus(&mut self, d: i64, st: &State) {
        let n = ui::panels(self.tab, st).len().max(1) as i64;
        self.focus = ((self.focus as i64 + d).rem_euclid(n)) as usize;
        // On Overview and Health the first panels are the machines' cards.
        if matches!(self.tab, Tab::Overview | Tab::Health) && self.focus < st.hosts.len() {
            self.host = self.focus;
        }
    }

    /// ←/→: the machine on tabs about one machine, the panel elsewhere.
    fn side(&mut self, d: i64, st: &State) {
        let hosts = st.hosts.len().max(1) as i64;
        match self.tab {
            Tab::Overview | Tab::Machines | Tab::Health | Tab::Security => {
                self.host = ((self.host as i64 + d).rem_euclid(hosts)) as usize;
                if matches!(self.tab, Tab::Overview | Tab::Health) && self.focus < st.hosts.len() {
                    self.focus = self.host;
                }
            }
            Tab::Network | Tab::Sync | Tab::Files | Tab::History | Tab::Commands => self.move_focus(d, st),
        }
    }

    fn scroll(&mut self, d: i64, st: &State) {
        // The machine list on the Machines tab picks the machine.
        if self.tab == Tab::Machines && self.focus == ui::machines::LIST {
            let hosts = st.hosts.len().max(1) as i64;
            self.host = ((self.host as i64 + d.signum()).rem_euclid(hosts)) as usize;
            return;
        }
        let cur = self.sel(self.focus) as i64;
        self.set_sel(self.focus, (cur + d).max(0) as usize);
    }

    /// Everything the focused panel's selected row says, where it has one.
    fn details(&mut self, st: &mut State) -> Option<Detail> {
        match (self.tab, self.focus) {
            (Tab::History, 1) => ui::history::detail(self, st),
            (Tab::Sync, 0) => ui::sync::scheme_detail(self, st),
            (Tab::Sync, 1 | 2) => ui::sync::detail(self, st),
            (Tab::Machines, ui::machines::PROCS) => ui::machines::proc_detail(self, st),
            (Tab::Commands, ui::commands::RAN) => ui::commands::ran_detail(self, st),
            _ => None,
        }
    }

    /// A key on the Commands tab's list, which takes what is typed as its
    /// search. False when the key is not one of its own.
    fn commands_key(&mut self, k: KeyEvent, st: &mut State, hub: &Hub) -> bool {
        let ctrl = k.modifiers.contains(KeyModifiers::CONTROL);
        let list = ui::commands::LIST;
        match k.code {
            KeyCode::Char('r') if ctrl => {
                let t = now();
                for i in 0..st.hosts.len() {
                    self.actions_due.insert(i, t);
                }
                self.say("asking every machine what it can do again");
            }
            KeyCode::Char('u') if ctrl => self.search(String::new()),
            KeyCode::Char('w') if ctrl => {
                let q = self.query.trim_end();
                let cut = q.rfind(' ').map(|i| i + 1).unwrap_or(0);
                self.search(q[..cut].to_string());
            }
            KeyCode::Char('p' | 'k') if ctrl => self.scroll(-1, st),
            KeyCode::Char('n' | 'j') if ctrl => self.scroll(1, st),
            KeyCode::Char(c) if !ctrl => self.search(format!("{}{c}", self.query)),
            KeyCode::Backspace => {
                let mut q = self.query.clone();
                q.pop();
                self.search(q);
            }
            KeyCode::Up => self.scroll(-1, st),
            KeyCode::Down => self.scroll(1, st),
            KeyCode::PageUp => self.scroll(-10, st),
            KeyCode::PageDown => self.scroll(10, st),
            KeyCode::Home => self.set_sel(list, 0),
            KeyCode::End => self.set_sel(list, usize::MAX / 2),
            KeyCode::Enter => self.pick_command(st, hub),
            KeyCode::Esc if !self.query.is_empty() => self.search(String::new()),
            KeyCode::Esc if self.zoom => self.zoom = false,
            _ => return false,
        }
        true
    }

    /// A new search: the best match is the one selected.
    fn search(&mut self, q: String) {
        self.query = q;
        self.set_sel(ui::commands::LIST, 0);
    }

    /// Enter on the Commands tab: the selected command runs, or asks first.
    fn pick_command(&mut self, st: &State, hub: &Hub) {
        let shown = ui::commands::shown(self, st);
        let Some(pick) = shown.get(self.sel(ui::commands::LIST)) else {
            self.say(if self.query.is_empty() { "no command yet: each machine says what it can do once it is connected" } else { "no command matches: Esc clears the search" });
            return;
        };
        let (host, row) = (pick.host, pick.row.clone());
        if row.risk == Risk::None {
            self.run_command(host, row, st, hub);
        } else {
            self.run_ask = Some(RunAsk { host, row });
        }
    }

    /// Send a command to its machine; the answer comes in tick().
    fn run_command(&mut self, host: usize, row: Row, st: &State, hub: &Hub) {
        let Some(h) = st.hosts.get(host) else { return };
        if !h.full() {
            self.say(format!("{} is not connected with its agent: nothing can run there now", h.dev.name));
            return;
        }
        let open_map = row.id == ui::commands::OPEN_LOCATION;
        let name = if open_map { "location" } else { row.id.as_str() };
        match hub.ask(host, &format!("act {name}")) {
            Some(id) => {
                self.say(format!("asking {}: {}…", h.dev.name, row.title));
                self.runs.insert(id, Run { host, title: row.title.clone(), open_map, at: now() });
                self.ran.push_front(Ran { id, at: now(), host, title: row.title, ok: None, text: String::new(), secs: 0.0 });
                self.ran.truncate(100);
            }
            None => self.say(format!("{} is not connected", h.dev.name)),
        }
    }

    /// A command's answer: into the Ran panel and the footer, and for "Open
    /// location", the place on a map here.
    fn finish_run(&mut self, run: Run, r: Reply, st: &State) {
        let mut text = reply_text(&r);
        if r.ok && run.open_map {
            if let Some(url) = r.data.get("map").and_then(|m| m.as_str()) {
                if !util::open(url) {
                    text.push_str("\n(xdg-open did not start here: open the link above)");
                }
            }
        }
        let why = if r.ok { text.lines().next().map(String::from) } else { crate::actions::last_line(if r.err.trim().is_empty() { &text } else { &r.err }) };
        if let Some(e) = self.ran.iter_mut().find(|e| e.id == r.id) {
            e.ok = Some(r.ok);
            e.text = text;
            e.secs = r.secs;
        }
        let mark = if r.ok { "✓" } else { "✗" };
        self.say(format!("{mark} {}: {} — {}", st.name(run.host), run.title, util::trunc(why.as_deref().unwrap_or(""), 90)));
        // Its switches moved: ask where they are now.
        self.actions_due.insert(run.host, now() + 1.5);
    }

    fn handle_mouse(&mut self, m: ratatui::crossterm::event::MouseEvent, st: &State) {
        let inside = |r: &Rect| m.column >= r.x && m.column < r.x + r.width && m.row >= r.y && m.row < r.y + r.height;
        match m.kind {
            MouseEventKind::Down(MouseButton::Left) => {
                if self.help {
                    self.help = false;
                    return;
                }
                if self.detail.is_some() {
                    self.detail = None;
                    return;
                }
                // A click is not a yes.
                if let Some(ask) = self.run_ask.take() {
                    self.say(format!("{} on {}: left as it is", ask.row.title, st.name(ask.host)));
                    return;
                }
                if let Some(t) = self.tab_rects.iter().find(|(r, _)| inside(r)).map(|(_, t)| *t) {
                    self.switch(t, st);
                    return;
                }
                // A click gives a panel the focus; on the focused one, it
                // fills the screen.
                if let Some(k) = self.panel_rects.iter().rev().find(|(r, _)| inside(r)).map(|(_, k)| *k) {
                    if k == self.focus {
                        self.zoom = !self.zoom;
                    } else {
                        self.focus = k;
                        if matches!(self.tab, Tab::Overview | Tab::Health) && k < st.hosts.len() {
                            self.host = k;
                        }
                    }
                }
            }
            MouseEventKind::ScrollUp => {
                if let Some(d) = &mut self.detail {
                    d.scroll = d.scroll.saturating_sub(3);
                } else {
                    self.scroll(-3, st)
                }
            }
            MouseEventKind::ScrollDown => {
                if let Some(d) = &mut self.detail {
                    d.scroll = d.scroll.saturating_add(3);
                } else {
                    self.scroll(3, st)
                }
            }
            _ => {}
        }
    }
}

fn ask(st: &mut State, hub: &Hub, i: usize, which: &str) -> bool {
    match hub.ask(i, which) {
        Some(id) => {
            let d = st.hosts[i].demand_mut(which);
            d.asked = Some((id, now()));
            d.refresh = false;
            true
        }
        None => false,
    }
}

/// What a command's answer says, for a person: what it printed (or why it
/// failed), and the map of a place.
fn reply_text(r: &Reply) -> String {
    let said = r.data.get("text").and_then(|t| t.as_str()).unwrap_or("").trim().to_string();
    let err = r.err.trim();
    let mut text = if r.ok || err.is_empty() || said.contains(err) {
        said
    } else if said.is_empty() {
        err.to_string()
    } else {
        format!("{said}\n{err}")
    };
    if text.is_empty() {
        text = if r.ok { "done".into() } else { "it failed".into() };
    }
    if let Some(map) = r.data.get("map").and_then(|m| m.as_str()) {
        text.push('\n');
        text.push_str(map);
    }
    text
}

pub fn run(fleet: Fleet, mode: Mode, tab: Tab, host: usize) -> Result<(), String> {
    let (hub, rx) = Hub::start(&fleet, mode);
    let mut st = State::new(fleet);
    let mut app = App::new(tab, st.hosts.len());
    app.mode = mode;
    app.host = host;

    let mut terminal = ratatui::init();
    let _ = execute!(stdout(), EnableMouseCapture);
    let _ = execute!(stdout(), ratatui::crossterm::terminal::SetTitle("matrix monitor"));

    let frame = Duration::from_millis(100);
    let result = (|| -> Result<(), String> {
        loop {
            let start = Instant::now();
            if !app.paused {
                // Bounded, so a backlog of thousands of records never makes
                // the screen wait; the rest is taken next frame.
                let mut n = 0;
                while let Ok(ev) = rx.try_recv() {
                    st.apply(ev);
                    n += 1;
                    if n > 25_000 {
                        break;
                    }
                }
                app.frame += 1;
            }
            app.tick(&mut st, &hub);
            terminal.draw(|f| ui::draw(f, &mut app, &mut st)).map_err(|e| e.to_string())?;

            loop {
                let left = frame.saturating_sub(start.elapsed());
                if left.is_zero() {
                    break;
                }
                if !event::poll(left).map_err(|e| e.to_string())? {
                    break;
                }
                match event::read().map_err(|e| e.to_string())? {
                    TermEvent::Key(k) => app.handle_key(k, &mut st, &hub),
                    TermEvent::Mouse(m) => app.handle_mouse(m, &st),
                    _ => {}
                }
                if let Some(text) = app.copy.take() {
                    let n = text.lines().count();
                    // Only the desktop's clipboard says that it took it.
                    app.say(if util::copy(&text) { format!("copied {n} lines") } else { format!("sent {n} lines to this terminal's clipboard") });
                }
                if app.quit {
                    break;
                }
            }
            if app.quit {
                return Ok(());
            }
        }
    })();

    let _ = execute!(stdout(), DisableMouseCapture);
    ratatui::restore();
    hub.shutdown();
    result
}

/// One frame drawn into a buffer, as plain text (`--print`).
pub fn print_frame(app: &mut App, st: &mut State, w: u16, h: u16) -> String {
    let mut term = Terminal::new(TestBackend::new(w, h)).expect("a test terminal");
    let _ = term.draw(|f| ui::draw(f, app, st));
    let buf = term.backend().buffer().clone();
    let mut out = String::new();
    for y in 0..h {
        let mut line = String::new();
        let mut skip = 0;
        for x in 0..w {
            if skip > 0 {
                skip -= 1;
                continue;
            }
            let sym = buf[(x, y)].symbol();
            let wdt = crate::util::width(sym);
            if wdt > 1 {
                skip = wdt - 1;
            }
            line.push_str(sym);
        }
        out.push_str(line.trim_end());
        out.push('\n');
    }
    out
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::hub::{Event, LinkState};
    use crate::proto::*;

    /// A state with something in every part of it, without any thread.
    pub fn filled() -> State {
        let fleet = crate::demo::fleet();
        let mut st = State::new(fleet);
        let now = crate::util::now();
        for i in 0..3 {
            st.apply(Event::Link(i, LinkState::Online { agent: if i < 2 { "full".into() } else { "basic".into() }, note: String::new() }));
            for k in 0..3 {
                st.apply(Event::Msg(i, Msg::Sys(Sys {
                    ts: now,
                    uptime: 1000.0,
                    load: vec![1.0, 0.5, 0.2],
                    ncpu: 4,
                    cpu: Some(20.0 + k as f32),
                    cores: vec![10.0, 50.0, 90.0, 30.0],
                    mem_total: 8 << 30,
                    mem_used: 6 << 30,
                    disks: vec![Disk { mount: "/".into(), fs: "ext4".into(), total: 100, used: 95 }],
                    nets: vec![Iface { name: "wlan0".into(), kind: "wifi".into(), rx_bps: 5e5, tx_bps: 1e4, ..Default::default() }],
                    battery: Some(Battery { pct: 10.0, status: "discharging".into(), ac: false }),
                    temp: Some(95.0),
                    ..Default::default()
                })));
            }
            st.apply(Event::Msg(i, Msg::Ops(Ops { items: vec![FctOp { id: "x".into(), command: "cp".into(), percent: 40.0, source: "/home/sam/a".into(), target: "mjolnir:/x".into(), ..Default::default() }] })));
            st.apply(Event::Msg(i, Msg::Net(Net {
                conns: vec![Conn { lip: "10.0.0.2".into(), lport: 4000, rip: "140.82.114.25".into(), rport: 443, process: "firefox".into(), sent: 10, recv: 20, dir: "out".into(), ..Default::default() }],
                listen: vec![Listen { proto: "tcp".into(), addr: "0.0.0.0".into(), port: 2422, process: String::new(), scope: "all".into(), uid: 0, iface: String::new() }],
                neigh: vec![Neigh { ip: "192.168.1.1".into(), mac: "6c:11:ba:a1:1e:e7".into(), dev: "wlan0".into(), state: "reachable".into(), router: true }],
            })));
            let p = |pid: u32, name: &str, cpu: f32, rss: u64| Proc { pid, user: "sam".into(), name: name.into(), cmd: format!("{name} --flag"), cpu, rss, age: 100.0, unit: "app".into() };
            st.apply(Event::Msg(i, Msg::Procs(Procs { top: vec![p(1, "firefox", 30.0, 1 << 30)], jobs: vec![], all: vec![p(1, "firefox", 30.0, 1 << 30), p(2, "syncthing", 2.0, 4 << 30), p(3, "zsh", 0.0, 1 << 20)] })));
            st.apply(Event::Msg(i, Msg::Units(Units {
                units: vec![Unit { unit: "matrix-sync-backup-manager-sync-p.service".into(), scope: "user".into(), active: "activating".into(), sub: "start".into(), desc: String::new(), since: Some(now - 30.0) }],
                failed: vec![Unit { unit: "x.service".into(), scope: "system".into(), active: "failed".into(), sub: "failed".into(), desc: String::new(), since: None }],
                timers: vec![],
            })));
            let home = if i == 2 { "/storage/emulated/0".to_string() } else { format!("/home/{}", st.hosts[i].dev.user) };
            st.apply(Event::Msg(i, Msg::Places(Places { items: vec![Place { path: home.clone(), kind: if i == 2 { "phone".into() } else { "home".into() }, label: "home".into(), mounted: true, total: 100, used: 50, folders: vec!["Documents".into(), "Downloads".into()] }] })));
            st.apply(Event::Msg(i, Msg::Downloads(Downloads { dirs: vec![DlDir { path: format!("{home}/Downloads"), files: vec![DlFile { name: "a.iso.part".into(), size: 10, mtime: now, dir: false }] }] })));
            for k in 0..50 {
                let r = serde_json::json!({"service": "sync-backup-manager", "command": "rsync", "status": if k % 7 == 0 { "fail" } else { "success" }, "name": "p", "log": "a reason", "epoch": (now - k as f64 * 1800.0) as i64});
                st.apply(Event::Msg(i, Msg::Rec(Rec { kind: "sync-backup".into(), backlog: true, r })));
                let r = serde_json::json!({"service": "systemd", "command": "sshd", "status": "success", "log": "Invalid user admin from 1.2.3.4 port 5", "epoch": (now - k as f64 * 600.0) as i64});
                st.apply(Event::Msg(i, Msg::Rec(Rec { kind: "login".into(), backlog: false, r })));
            }
        }
        // A sync configuration, so the Sync tab draws its scheme.
        let data = crate::demo::sync_answer(&st.fleet);
        st.apply(Event::Msg(0, Msg::Reply(Reply { id: 1, cmd: "sync".into(), ok: true, data, err: String::new(), secs: 1.0 })));
        // What the two full machines can do, for the Commands tab.
        for (i, server) in [(0, false), (1, true)] {
            let data = crate::demo::linux_actions(server);
            st.apply(Event::Msg(i, Msg::Reply(Reply { id: 2 + i as u64, cmd: "actions".into(), ok: true, data, err: String::new(), secs: 0.2 })));
        }
        st
    }

    #[test]
    fn every_panel_draws_at_every_size() {
        let mut st = filled();
        for tab in Tab::ALL {
            for (w, h) in [(60, 16), (80, 24), (100, 30), (160, 48), (240, 70), (59, 10)] {
                let mut app = App::new(tab, st.hosts.len());
                app.frame = 37;
                let text = print_frame(&mut app, &mut st, w, h);
                assert_eq!(text.lines().count(), h as usize, "{tab:?} at {w}x{h}");
                // Every panel full screen, and help over it.
                for k in 0..ui::panels(tab, &st).len() {
                    app.zoom = true;
                    app.focus = k;
                    print_frame(&mut app, &mut st, w, h);
                }
                app.help = true;
                print_frame(&mut app, &mut st, w, h);
            }
        }
    }

    /// That many machines, the last of them with a failed check.
    fn crowd(n: usize) -> State {
        let device = |i: usize| crate::config::Device { name: format!("machine-{i:02}"), ip: format!("100.64.1.{i}"), port: 22, user: "sam".into(), nixos: true, local: i == 0, platform: "linux".into(), reaches: None };
        let mut st = State::new(Fleet { devices: (0..n).map(device).collect() });
        for i in 0..n {
            let answer = |cmd: &str, data| Event::Msg(i, Msg::Reply(Reply { id: 1, cmd: cmd.into(), ok: true, data, err: String::new(), secs: 1.0 }));
            let outcome = if i + 1 == n { "fail" } else { "pass" };
            st.apply(Event::Link(i, LinkState::Online { agent: "full".into(), note: String::new() }));
            st.apply(Event::Msg(i, Msg::Sys(Sys { cpu: Some(12.0), mem_total: 100, mem_used: 58, ..Default::default() })));
            st.apply(answer("health", serde_json::json!({"rows": [{"outcome": outcome, "service": "system", "check": "a check", "detail": ""}]})));
            st.apply(answer("shield", serde_json::json!({"general": {"firewall": {"enabled": i + 1 < n, "state": "active"}}})));
        }
        st
    }

    #[test]
    fn the_picked_machine_is_on_screen_however_many_there_are() {
        for n in [1, 4, 9, 30] {
            let mut st = crowd(n);
            for (w, h) in [(80, 24), (160, 48), (195, 43), (240, 70)] {
                for picked in 0..n {
                    let name = format!("machine-{picked:02}");
                    let mut show = |tab: Tab| {
                        let mut app = App::new(tab, n);
                        app.host = picked;
                        let text = print_frame(&mut app, &mut st, w, h);
                        (app, text)
                    };
                    let at = format!("{name} of {n} at {w}x{h}");

                    let (_, text) = show(Tab::Machines);
                    let list = text.lines().map(|l| l.chars().take(24).collect::<String>()).collect::<Vec<_>>();
                    assert!(list.iter().any(|l| l.contains(&name)), "Machines, {at}\n{text}");

                    let (app, text) = show(Tab::Health);
                    let cards: Vec<_> = app.panel_rects.iter().filter(|(_, k)| *k < n).collect();
                    assert!(cards.iter().any(|(_, k)| *k == picked), "Health, {at}");
                    assert!(cards.len() == 1 || cards.iter().all(|(r, _)| r.width >= 34), "a card too narrow to read, {at}");
                    let hidden = cards.len() < n;
                    assert_eq!(text.contains(&format!("of {n} ·")), hidden, "Health, {at}\n{text}");
                    let last_hidden = !cards.iter().any(|(_, k)| *k == n - 1);
                    assert_eq!(text.contains("problems on machine-"), last_hidden, "Health, {at}\n{text}");

                    let (_, text) = show(Tab::Security);
                    assert!(text.contains(&format!("▸ {name}")), "Security, {at}\n{text}");
                }
            }
        }
    }

    #[test]
    fn connections_go_on_past_the_screen_with_many_machines() {
        let mut st = crowd(30);
        st.apply(Event::Link(29, LinkState::Lost("asleep".into())));
        let mut show = |app: &mut App| print_frame(app, &mut st, 195, 43);
        let mut app = App::new(Tab::Network, 30);
        app.focus = 1;
        let text = show(&mut app);
        assert!(text.contains("29 to the internet · 406 between machines"), "{text}");
        app.sel.insert((Tab::Network, 1), usize::MAX / 2);
        let text = show(&mut app);
        assert!(text.contains("machine-29   not connected: asleep"), "the last line is reached\n{text}");
        app.only = Some(7);
        assert!(show(&mut app).contains("1 to the internet · 28 between machines"));
    }

    #[test]
    fn a_phone_that_is_away_shows_what_the_others_know() {
        let mut st = filled();
        st.apply(Event::Link(2, LinkState::Lost("not answering (asleep, offline or off the tailnet)".into())));
        let row = |o: &str, s: &str, c: &str, d: &str| serde_json::json!({"outcome": o, "service": s, "check": c, "detail": d});
        let rows = vec![
            row("warn", "logos/tailnet", "online", "offline, last seen 1d ago"),
            row("fail", "logos/tailnet", "key expiry", "EXPIRED — log the phone in to Tailscale again"),
            row("warn", "logos/ssh", "login", "the phone is away (offline on the tailnet)"),
        ];
        st.apply(Event::Msg(0, Msg::Reply(Reply { id: 1, cmd: "health".into(), ok: true, data: serde_json::json!({"rows": rows}), err: String::new(), secs: 1.0 })));
        let mut show = |host: usize| {
            let mut app = App::new(Tab::Health, st.hosts.len());
            app.host = host;
            print_frame(&mut app, &mut st, 195, 43)
        };
        let phone = show(2);
        assert_eq!(phone.matches("offline, last seen 1d ago").count(), 2, "on its card and its page\n{phone}");
        assert!(phone.contains("not known while it is away") && phone.contains("login from nebuchadnezzar"), "{phone}");
        assert!(phone.lines().any(|l| l.contains("tailscale key (logos)") && l.contains("gone")), "{phone}");
        let laptop = show(0);
        assert!(!laptop.contains("login from") && !laptop.contains("EXPIRED"), "{laptop}");
    }

    #[test]
    fn outside_shows_the_receiving_network_and_the_local_hop() {
        let mut st = filled();
        let mut answer = crate::demo::shield_answer(&st.fleet, true);
        let card = &mut st.hosts[1].sys.as_mut().unwrap().nets[0];
        card.name = "enp3s0".into();
        card.ssid = "Home".into();
        st.hosts[1].shield.data = Some(answer.clone());
        let mut app = App::new(Tab::Security, st.hosts.len());
        app.focus = 2;
        let text = print_frame(&mut app, &mut st, 195, 43);
        assert!(text.contains("to 192.168.1.150 via enp3s0 · now Home"), "{text}");
        assert!(text.contains("hop MAC 4a:5f:f4:32:6b:10 → 3c:a9:f4:00:11:22"), "{text}");
        assert_eq!(text.matches("via enp3s0").count(), 2, "one per source");
        // An older agent only sent the card. Keep inventory data distinct.
        answer["knocks"]["sources"][0]["links"] = serde_json::json!([]);
        st.hosts[1].shield.data = Some(answer);
        app.zoom = true;
        let text = print_frame(&mut app, &mut st, 110, 35);
        assert!(text.contains("via enp3s0 · now Home") && text.contains("last seen MAC 4a:5f:f4:32:6b:10"), "{text}");
        assert!(!text.contains("hop MAC 4a:5f:f4:32:6b:10"));
    }

    #[test]
    fn packages_without_a_fix_have_the_place_of_the_machines_facts() {
        let mut st = filled();
        let mut answer = crate::demo::shield_answer(&st.fleet, false);
        answer["system"]["passwordlessSudo"] = serde_json::json!([
            "/nix/store/lj3h61gy044jxj9d8480ppapkrvwim0a-matrix-system-nebuchadnezzar build",
            "/nix/store/lj3h61gy044jxj9d8480ppapkrvwim0a-matrix-system-nebuchadnezzar switch",
        ]);
        let mut show = |answer: &serde_json::Value, zoom: bool, h: u16| {
            st.apply(Event::Msg(0, Msg::Reply(Reply { id: 1, cmd: "shield".into(), ok: true, data: answer.clone(), err: String::new(), secs: 1.0 })));
            let mut app = App::new(Tab::Security, st.hosts.len());
            (app.focus, app.zoom) = (3, zoom);
            print_frame(&mut app, &mut st, 195, h)
        };
        let text = show(&answer, false, 43);
        let row = |text: &str, name: &str| text.lines().find(|l| l.contains(&format!("│ {name} "))).unwrap_or_else(|| panic!("no {name} in\n{text}")).to_string();
        assert!(row(&text, "no fix yet").contains("3 packages, worst 9.8"), "{text}");
        assert!(row(&text, "root, no pass").contains("matrix-system build/switch"), "{text}");
        assert!(row(&text, "disk").contains("encrypted") && row(&text, "file watching").contains("fct-watch on"), "every row fits\n{text}");
        assert!(text.contains("No fix yet on nebuchadnezzar 3 packages") && text.contains("openssl 3.6.0") && text.contains("2 reports"), "{text}");
        assert!(text.contains("fix held back") && text.contains("curl 8.17.0"), "{text}");
        let (_, recent) = text.split_once("curl 8.17.0").unwrap();
        assert!(recent.contains("Last updated") && recent.contains("✓ libpng 1.6.50 → 1.6.51") && recent.contains("2h ago"), "{text}");
        assert!(!text.contains("SSH keys") && !text.contains("Logged in now") && !text.contains("stuck"), "{text}");
        // Full screen says what each report is about.
        let full = show(&answer, true, 43);
        assert!(full.contains("CVE-2026-31112") && full.contains("A made-up loop"), "{full}");
        assert!(full.contains("✓ zlib 1.3 → 1.3.1") && full.contains("3d ago"), "{full}");
        // A short screen keeps the lists, and the table scrolls.
        assert!(show(&answer, false, 30).contains("more rows with ↑↓"));

        answer["packages"]["run"] = serde_json::json!({"ok": false, "at": 5, "why": "NixOS release upgrades are manual."});
        let text = show(&answer, false, 43);
        assert!(row(&text, "no fix yet").contains("updates stuck") && text.contains("NixOS release upgrades are manual."), "{text}");
        answer["packages"] = serde_json::json!({"checked": null, "packages": []});
        assert!(show(&answer, false, 43).contains("Not checked yet"));
        answer["packages"]["run"] = serde_json::json!({"ok": false, "why": "First scan failed."});
        assert!(show(&answer, false, 43).contains("First scan failed."));
        answer["packages"] = serde_json::json!({"checked": 800, "current": true, "packages": []});
        let text = show(&answer, false, 43);
        assert!(text.contains("no known problem") && !text.contains("openssl"), "{text}");
        answer["packages"]["current"] = serde_json::json!(false);
        assert!(show(&answer, false, 43).contains("before the last switch"));
        answer.as_object_mut().unwrap().remove("packages");
        assert!(show(&answer, false, 43).contains("did not send a package report"));
        answer["errors"]["packages"] = serde_json::json!("Package command failed (exit 126)");
        let text = show(&answer, false, 43);
        assert!(row(&text, "no fix yet").contains("report unavailable") && text.contains("exit 126") && !text.contains("rebuild it"), "{text}");
    }

    #[test]
    fn recent_security_updates_are_green_at_the_end_of_the_list() {
        let mut st = filled();
        let answer = crate::demo::shield_answer(&st.fleet, false);
        st.hosts[0].shield.data = Some(answer);
        let mut app = App::new(Tab::Security, st.hosts.len());
        (app.focus, app.zoom) = (3, true);
        app.set_sel(3, usize::MAX / 2);
        let mut term = Terminal::new(TestBackend::new(100, 16)).unwrap();
        term.draw(|f| ui::draw(f, &mut app, &mut st)).unwrap();
        let buf = term.backend().buffer();
        for pkg in ["✓ libpng", "✓ zlib"] {
            let y = (1..15).find(|y| (2..98).map(|x| buf[(x, *y)].symbol()).collect::<String>().starts_with(pkg)).unwrap();
            assert!((2..98).filter(|x| buf[(*x, y)].symbol() != " ").all(|x| buf[(x, y)].fg == ui::theme::t().ok));
        }
    }

    #[test]
    fn a_finished_security_check_refreshes_only_that_host_even_during_a_request() {
        let mut st = filled();
        let mut app = App::new(Tab::Security, st.hosts.len());
        let (hub, rx) = Hub::start(&st.fleet, Mode::Demo);
        // The demo accepts commands by the time it has sent its backlog.
        while !matches!(rx.recv_timeout(Duration::from_secs(5)).unwrap(), Event::Msg(0, Msg::BacklogDone(_))) {}
        for host in &mut st.hosts {
            host.shield.at = now();
        }
        st.hosts[0].shield.asked = Some((7, now()));
        let msg = parse(&to_line(&Msg::SecurityUpdated)).unwrap();
        st.apply(Event::Msg(0, msg));
        app.tick(&mut st, &hub);
        assert_eq!(st.hosts[0].shield.asked.unwrap().0, 7);
        st.apply(Event::Msg(0, Msg::Reply(Reply { id: 7, cmd: "shield".into(), ok: true, ..Default::default() })));
        app.tick(&mut st, &hub);
        assert!(st.hosts[0].shield.pending() && !st.hosts[0].shield.refresh);
        assert!(!st.hosts[1].shield.pending());
    }

    #[test]
    fn services_say_what_they_do_full_screen() {
        let mut st = filled();
        let unit = |unit: &str, active: &str, sub: &str, desc: &str| Unit { unit: unit.into(), scope: "system".into(), active: active.into(), sub: sub.into(), desc: desc.into(), since: None };
        let gone = unit("vdirsyncer-sync.service", "failed", "failed", "Synchronize calendars");
        st.apply(Event::Msg(0, Msg::Units(Units {
            units: vec![
                unit("matrix-security-manager-network-device-watch.service", "active", "running", "security-manager watcher: network-device"),
                unit("docker-matrix-server-nextcloud.service", "active", "running", "docker-matrix-server-nextcloud.service"),
                unit("matrix-auto-clean.service", "inactive", "dead", "Clean this host"),
                gone.clone(),
            ],
            failed: vec![gone],
            timers: vec![],
        })));
        let mut app = App::new(Tab::Machines, st.hosts.len());
        app.focus = 6;
        app.zoom = true;
        let text = print_frame(&mut app, &mut st, 195, 43);
        let line = |name: &str| text.lines().find(|l| l.contains(name)).unwrap_or_else(|| panic!("no {name} in\n{text}")).to_string();
        let devices = line("security-watch-devices");
        assert!(devices.contains("running") && devices.contains("Records every device on the local network") && devices.contains("matrix-security-manager-network-device-watch.service"), "{devices}");
        assert!(line("server-nextcloud").contains("An app in a container"));
        assert!(line("system-auto-clean").contains("idle"));
        assert!(line("vdirsyncer-sync").contains("Synchronize calendars"));
        assert_eq!(text.matches("vdirsyncer-sync ").count(), 1, "a failed service is listed once\n{text}");
    }

    #[test]
    fn alt_keys_move_between_panels_and_tabs() {
        let mut st = filled();
        let (hub, _rx) = Hub::start(&crate::demo::fleet(), Mode::Demo);
        let mut app = App::new(Tab::Network, st.hosts.len());
        let press = |code: KeyCode, m: KeyModifiers| KeyEvent::new(code, m);
        app.handle_key(press(KeyCode::Char('l'), KeyModifiers::ALT), &mut st, &hub);
        assert_eq!((app.tab, app.focus), (Tab::Network, 1));
        app.handle_key(press(KeyCode::Char('h'), KeyModifiers::ALT), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('h'), KeyModifiers::ALT), &mut st, &hub);
        assert_eq!(app.focus, ui::panels(Tab::Network, &st).len() - 1, "the focus goes round");
        app.handle_key(press(KeyCode::Enter, KeyModifiers::NONE), &mut st, &hub);
        assert!(app.zoom);
        app.handle_key(press(KeyCode::Esc, KeyModifiers::NONE), &mut st, &hub);
        assert!(!app.zoom);
        // j: the tab on the left, k: the one on the right.
        app.handle_key(press(KeyCode::Char('j'), KeyModifiers::ALT), &mut st, &hub);
        assert_eq!(app.tab, Tab::Overview);
        app.handle_key(press(KeyCode::Char('j'), KeyModifiers::ALT), &mut st, &hub);
        assert_eq!(app.tab, Tab::ALL[Tab::ALL.len() - 1], "the tabs go round");
        app.handle_key(press(KeyCode::Char('k'), KeyModifiers::ALT), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('k'), KeyModifiers::ALT), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('k'), KeyModifiers::ALT), &mut st, &hub);
        assert_eq!(app.tab, Tab::Machines);
        hub.shutdown();
    }

    #[test]
    fn c_copies_a_window_and_leaves_it_open() {
        let mut st = filled();
        let (hub, _rx) = Hub::start(&crate::demo::fleet(), Mode::Demo);
        let mut app = App::new(Tab::Sync, st.hosts.len());
        let press = |code: KeyCode| KeyEvent::new(code, KeyModifiers::NONE);
        let long = format!("rsync: {} timed out", "a long path ".repeat(40));
        let run = serde_json::json!({"service": "sync-backup-manager", "command": "rsync", "status": "fail", "name": "logos-camera-to-storage", "log": long, "epoch": crate::util::now() as i64});
        st.apply(Event::Msg(1, Msg::Rec(Rec { kind: "sync-backup".into(), backlog: true, r: run })));
        app.focus = 1;
        app.handle_key(press(KeyCode::Char('i')), &mut st, &hub);
        app.handle_key(press(KeyCode::Down), &mut st, &hub);
        assert!(print_frame(&mut app, &mut st, 160, 48).contains("c copy"));
        app.handle_key(press(KeyCode::Char('c')), &mut st, &hub);
        let text = app.copy.take().expect("the window's text");
        assert!(text.starts_with("sync logos-camera-to-storage\n\nruns on ") && text.contains(&long), "all of it, a line per line\n{text}");
        assert!(app.detail.is_some());
        app.handle_key(press(KeyCode::Char('x')), &mut st, &hub);
        assert!(app.detail.is_none() && app.copy.is_none(), "any other key closes it");
        // A shared folder's window has a bar before each machine: not copied.
        app.detail = Some(Detail { title: "t".into(), lines: vec![Line::from(vec!["▌".into(), "mjolnir   ".into()])], scroll: 0 });
        app.handle_key(press(KeyCode::Char('c')), &mut st, &hub);
        assert_eq!(app.copy.as_deref(), Some("t\n\nmjolnir\n"));
        hub.shutdown();
    }

    #[test]
    fn processes_sort_and_search() {
        let mut st = filled();
        let (hub, _rx) = Hub::start(&crate::demo::fleet(), Mode::Demo);
        let mut app = App::new(Tab::Machines, st.hosts.len());
        let press = |code: KeyCode| KeyEvent::new(code, KeyModifiers::NONE);
        assert_eq!(ui::machines::shown_procs(&app, &st.hosts[0]).first().map(|p| p.name.as_str()), Some("firefox"));
        app.handle_key(press(KeyCode::Char('m')), &mut st, &hub);
        assert_eq!(ui::machines::shown_procs(&app, &st.hosts[0]).first().map(|p| p.name.as_str()), Some("syncthing"), "by memory");
        for c in "/zs".chars() {
            app.handle_key(press(KeyCode::Char(c)), &mut st, &hub);
        }
        app.handle_key(press(KeyCode::Enter), &mut st, &hub);
        let found: Vec<String> = ui::machines::shown_procs(&app, &st.hosts[0]).iter().map(|p| p.name.clone()).collect();
        assert_eq!(found, vec!["zsh".to_string()]);
        let text = print_frame(&mut app, &mut st, 160, 48);
        assert!(text.contains("zsh"), "{text}");
        hub.shutdown();
    }

    #[test]
    fn x_asks_before_it_kills() {
        let mut st = filled();
        let (hub, _rx) = Hub::start(&crate::demo::fleet(), Mode::Demo);
        std::thread::sleep(std::time::Duration::from_millis(500));
        let mut app = App::new(Tab::Machines, st.hosts.len());
        let press = |code: KeyCode| KeyEvent::new(code, KeyModifiers::NONE);
        app.handle_key(press(KeyCode::Char('x')), &mut st, &hub);
        let ask = app.confirm.as_ref().expect("a question first");
        assert_eq!((ask.pid, ask.name.as_str()), (1, "firefox"));
        let text = print_frame(&mut app, &mut st, 120, 40);
        assert!(text.contains("Stop firefox"), "{text}");
        // Anything but y or f leaves it running.
        app.handle_key(press(KeyCode::Char('n')), &mut st, &hub);
        assert!(app.confirm.is_none() && app.kills.is_empty());
        app.handle_key(press(KeyCode::Char('x')), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('y')), &mut st, &hub);
        assert_eq!(app.kills.len(), 1, "sent once the answer was yes");
        hub.shutdown();
    }

    #[test]
    fn commands_are_found_by_typing_and_ask_before_they_cut() {
        let mut st = filled();
        let (hub, _rx) = Hub::start(&crate::demo::fleet(), Mode::Demo);
        std::thread::sleep(std::time::Duration::from_millis(500));
        let mut app = App::new(Tab::Commands, st.hosts.len());
        let press = |code: KeyCode| KeyEvent::new(code, KeyModifiers::NONE);
        let text = print_frame(&mut app, &mut st, 160, 48);
        assert!(text.contains("Restart") && text.contains("Commands"), "{text}");
        // Typing searches: q and digits are letters here, not quit and tabs.
        for c in "nebu wifi offq".chars() {
            app.handle_key(press(KeyCode::Char(c)), &mut st, &hub);
        }
        assert!(!app.quit && app.tab == Tab::Commands);
        assert!(ui::commands::shown(&app, &st).is_empty(), "no command has a q");
        app.handle_key(press(KeyCode::Backspace), &mut st, &hub);
        let found = ui::commands::shown(&app, &st);
        assert_eq!((found[0].host, found[0].row.id.as_str()), (0, "wifi-off"));
        // It can cut the machine off: Enter asks, and anything but y leaves it.
        app.handle_key(press(KeyCode::Enter), &mut st, &hub);
        assert!(app.run_ask.is_some());
        let text = print_frame(&mut app, &mut st, 120, 40);
        assert!(text.contains("Run it?") && text.contains("Wi-Fi off on nebuchadnezzar?"), "{text}");
        app.handle_key(press(KeyCode::Char('n')), &mut st, &hub);
        assert!(app.run_ask.is_none() && app.ran.is_empty());
        app.handle_key(press(KeyCode::Enter), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('y')), &mut st, &hub);
        assert_eq!(app.ran.len(), 1, "sent once the answer was yes");
        // Its answer lands in Ran.
        let id = app.ran[0].id;
        st.apply(Event::Msg(0, Msg::Reply(Reply { id, cmd: "act wifi-off".into(), ok: true, data: serde_json::json!({"text": "done"}), err: String::new(), secs: 0.3 })));
        app.tick(&mut st, &hub);
        assert_eq!((app.ran[0].ok, app.ran[0].text.as_str()), (Some(true), "done"));
        // A harmless one runs at once; Esc clears the search first.
        app.handle_key(press(KeyCode::Esc), &mut st, &hub);
        assert!(app.query.is_empty());
        for c in "dark on".chars() {
            app.handle_key(press(KeyCode::Char(c)), &mut st, &hub);
        }
        assert_eq!(ui::commands::shown(&app, &st)[0].row.id, "dark-on");
        app.handle_key(press(KeyCode::Enter), &mut st, &hub);
        assert!(app.run_ask.is_none() && app.ran.len() == 2);
        // Alt+l goes to Ran, where keys are keys again: i tells all of a run.
        app.handle_key(KeyEvent::new(KeyCode::Char('l'), KeyModifiers::ALT), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('j')), &mut st, &hub);
        app.handle_key(press(KeyCode::Char('i')), &mut st, &hub);
        assert!(app.detail.as_ref().is_some_and(|d| d.title == "Wi-Fi off on nebuchadnezzar"));
        hub.shutdown();
    }

    #[test]
    fn help_is_whole_on_a_laptops_screen() {
        let mut st = filled();
        let mut app = App::new(Tab::Network, st.hosts.len());
        app.help = true;
        for (w, h) in [(195, 43), (240, 70)] {
            let text = print_frame(&mut app, &mut st, w, h);
            // The last line of each column.
            for last in ["open the machine in Machines", "disks, network, battery", "run with Enter"] {
                assert!(text.contains(last), "no {last:?} at {w}x{h}\n{text}");
            }
        }
    }

    #[test]
    fn live_is_network_now() {
        assert_eq!(Tab::parse("live"), Some(Tab::Network));
        assert_eq!(Tab::parse("files"), Some(Tab::Files));
    }

    #[test]
    fn attention_names_the_problems() {
        let st = filled();
        let a = st.attention();
        assert!(a.iter().any(|(_, _, t)| t.contains("x.service has failed")));
        assert!(a.iter().any(|(_, _, t)| t.contains("% full")));
        assert!(a.iter().any(|(_, _, t)| t.contains("battery")));
    }
}
