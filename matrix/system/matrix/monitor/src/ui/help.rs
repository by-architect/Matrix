// help — `?`: every key, every symbol and color, and what each tab is
// for, in plain words. Any key closes it.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::widgets::{Block, BorderType, Borders, Clear, Padding, Paragraph, Wrap};

use crate::app::App;
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;

pub fn draw(f: &mut Frame, area: Rect, app: &App) {
    let th = t();
    let r = super::popup(area, 90, 90);
    f.render_widget(Clear, r);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(th.accent))
        .title(Line::from(sb(" matrix monitor — how to read it ", th.accent2)))
        .title_bottom(Line::from(dim(" any key closes ")).right_aligned())
        .padding(Padding::new(2, 2, 1, 0))
        .style(Style::new().bg(th.surface));
    let inner = block.inner(r);
    f.render_widget(block, r);
    let [left, mid, right] = Layout::horizontal([Constraint::Percentage(34), Constraint::Percentage(33), Constraint::Percentage(33)]).areas(inner);

    let k = |key: &str, what: &str| Line::from(vec![sb(format!("{key:<11}"), th.accent2), s(what.to_string(), th.fg)]);
    let head = |text: &str| Line::from(sb(text.to_string(), th.ok));
    let mut keys = vec![
        head("Keys"),
        k("Alt+h  l", "focus the panel before / after"),
        k("Alt+j  k", "the tab on the left / right"),
        k("Enter", "the panel fills the screen"),
        k("Esc", "back out of it"),
        k("i", "everything the selected row says"),
        k("c", "copy it, in that window"),
        k("1 … 9", "go to a tab (Tab, Shift+Tab too)"),
        k("← →", "pick a machine (or a panel)"),
        k("↑ ↓", "move / scroll (PgUp PgDn, g G: ends)"),
        k("H", "one machine only, or all"),
        k("r", "ask again now (health…)"),
        k("R", "connect to every machine again"),
        k("p", "pause: hold the screen still"),
        k("t", "hide/show the events line"),
        k("q", "quit"),
        Line::from(""),
        head("Machines"),
        k("c  m", "processes by CPU / memory"),
        k("/", "search processes"),
        k("x", "stop the selected process"),
        Line::from(""),
        head("History"),
        k("f  F", "next / previous kind"),
        k("e", "only what failed or warned"),
        k("/", "search every field"),
        Line::from(""),
        head("Commands"),
        k("type", "search (q, ? and digits too)"),
        k("Enter", "run it; ! asks first"),
        k("Esc  ^U", "clear the search"),
        k("Ctrl+R", "ask every machine again"),
        k("F1 ^C", "help / quit from the list"),
        Line::from(""),
        head("Others"),
        k("Network: a", "also this-machine-only ports"),
        k("Health: f", "problems only"),
        k("Overview: o", "open the machine in Machines"),
    ];

    let sym = |g: &str, c, what: &str| Line::from(vec![s(format!(" {g:<5}"), c), s(what.to_string(), th.fg)]);
    let symbols = vec![
        head("Symbols"),
        sym("●", pulse(app.frame, th.ok), "connected, full view (it breathes)"),
        sym("●", pulse(app.frame, th.info), "connected, basic view"),
        sym("○", th.fail, "cannot be reached"),
        sym("✓", th.ok, "worked / passed"),
        sym("!", th.warn, "worth a look"),
        sym("✗", th.fail, "failed"),
        sym(spinner(app.frame), th.accent2, "running right now"),
        sym("↻", th.warn, "failed, will try again"),
        sym("→", th.dim, "goes that way, through what is between"),
        sym("← →", th.dim, "two machines, linked both ways"),
        sym("●─•▶", th.accent2, "something moving that way"),
        sym("▮", th.ok, "a run that hour (Sync)"),
        sym("─▶", th.ok, "Sync: a pair (rsync)"),
        sym("◀─▶", th.accent, "Sync: a shared Syncthing folder"),
        sym("─▶", th.warn, "Sync: a borg backup"),
        sym("NEW", th.warn, "a port opened just now"),
        sym("▌", theme::host(0), "the machine a row is about"),
        Line::from(""),
        head("Colors"),
        Line::from(vec![s(" ███ ", th.ok), s("fine   ", th.fg), s("███ ", th.warn), s("getting full / busy   ", th.fg), s("███ ", th.fail), s("too full / failed", th.fg)]),
        Line::from(vec![s(" Each machine keeps its own color: ", th.fg), s("one ", theme::host(0)), s("two ", theme::host(1)), s("three", theme::host(2))]),
        Line::from(""),
        head("Where it comes from"),
        Line::from(dim(" Each machine measures itself: this one in this program, the others with `matrix monitor --agent` over SSH. The phone gets an Android agent, sent over SSH each time: it runs Android's own commands as root, in Android's own view of the phone (every process, every disk), and the screen reads them. A NixOS machine not rebuilt yet gets a basic view: CPU, memory, disks, network, battery.")),
    ];

    let tab = |n: &str, what: &str| Line::from(vec![sb(format!("{n:<10}"), th.accent2), s(what.to_string(), th.fg)]);
    let mut tabs = vec![
        head("Tabs"),
        tab("Overview", "every machine at a glance, what needs you, the last hour, what moves now"),
        Line::from(""),
        tab("Network", "traffic between machines and the internet; how each one gets out (Tor, VPN, DNS), red on a Wi-Fi you do not trust with no VPN or Tor; ports and the cards they answer on; the devices on each local network, on which Wi-Fi and who saw them"),
        Line::from(""),
        tab("Machines", "one machine in depth: graphs, cores, disks, every process (sort, search), timers, containers, services (full screen says what each does)"),
        Line::from(""),
        tab("Health", "the same checks on every machine: last build, updates, disks…; secrets and keys counting down"),
        Line::from(""),
        tab("Security", "every machine side by side; Inside: wrong passwords, refused sudo, logins and root; Outside: who tried from anywhere not trusted; packages with a known problem and no fix yet"),
        Line::from(""),
        tab("Sync", "every disk and the folders on it, with an arrow for each pair, backup and shared Syncthing folder, moving while it runs; every pair and backup hour by hour; Syncthing"),
        Line::from(""),
        tab("Files", "copies, syncs and downloads as they run, what arrived in each download folder, every file copied, moved, deleted or changed"),
        Line::from(""),
        tab("History", "every record from every machine, as `matrix log` reads them, with filters and search"),
        Line::from(""),
        tab("Commands", "every command each machine can run — restart, sleep, Wi-Fi, Bluetooth, hotspot, location, dark mode, caffeine, do not disturb, screen recording… — found by typing, run with Enter"),
    ];

    // A short window has no room for the blank lines: all of it, closer together.
    if r.height < 48 {
        keys.retain(|l| l.width() > 0);
        tabs.retain(|l| l.width() > 0);
    }
    f.render_widget(Paragraph::new(keys), left);
    f.render_widget(Paragraph::new(symbols).wrap(Wrap { trim: true }), mid);
    f.render_widget(Paragraph::new(tabs).wrap(Wrap { trim: true }), right);
}
