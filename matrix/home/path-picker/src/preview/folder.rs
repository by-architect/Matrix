// folder — a folder previews as `ll` lists it: eza's long view with git
// status, newest first, under a count of what is inside. Also SQLite
// databases: their tables and how each is made.

use std::process::Command;
use std::time::Duration;

use ratatui::style::Style;
use ratatui::text::{Line, Span};

use super::{Preview, Request, kv, note, section};
use crate::util::{ansi_lines, have, human_size, run};

pub fn dir(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let (mut dirs, mut files, mut hidden, mut bytes) = (0usize, 0usize, 0usize, 0u64);
    if let Ok(rd) = std::fs::read_dir(&req.path) {
        for e in rd.flatten() {
            if e.file_name().to_string_lossy().starts_with('.') {
                hidden += 1;
                if !req.hidden {
                    continue;
                }
            }
            match e.metadata() {
                Ok(m) if m.is_dir() => dirs += 1,
                Ok(m) => {
                    files += 1;
                    bytes += m.len();
                }
                Err(_) => files += 1,
            }
        }
    } else {
        p.head.push(note("cannot open this folder", t));
        return;
    }
    let mut what = format!(
        "{dirs} folder{} · {files} file{}",
        if dirs == 1 { "" } else { "s" },
        if files == 1 { "" } else { "s" }
    );
    if files > 0 {
        what.push_str(&format!(" · {} in files here", human_size(bytes)));
    }
    if !req.hidden && hidden > 0 {
        what.push_str(&format!(" · {hidden} hidden (alt+.)"));
    }
    p.head.push(kv("inside", what, t));
    p.head.push(Line::raw(""));
    if dirs + files == 0 {
        p.body.push(note("(empty folder)", t));
        return;
    }
    if have("eza") {
        let mut cmd = Command::new("eza");
        cmd.args(["-l", "--git", "--icons=always", "--color=always", "--sort=modified", "--reverse", "--no-quotes"]);
        if req.hidden {
            cmd.arg("-a");
        }
        cmd.arg("--").arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(4), 1024 * 1024)
            && !out.stdout.is_empty()
        {
            p.body = ansi_lines(&String::from_utf8_lossy(&out.stdout), 600);
            return;
        }
    }
    // No eza: the names, newest first.
    if let Ok(mut v) = crate::listing::read_dir(&req.path, req.hidden) {
        crate::listing::sort(&mut v, crate::state::SortKey::Modified, false);
        for e in v.into_iter().take(600) {
            let (icon, color) = crate::listing::icon(&e.name, e.is_dir, t);
            p.body.push(Line::from(vec![
                Span::styled(format!("{icon} "), Style::new().fg(color)),
                Span::styled(
                    if e.is_dir { format!("{}/", e.name) } else { e.name },
                    Style::new().fg(if e.is_dir { t.accent } else { t.fg }),
                ),
            ]));
        }
    }
}

fn uri(path: &std::path::Path) -> String {
    let s = path.display().to_string();
    let mut out = String::from("file:");
    for c in s.chars() {
        match c {
            '?' => out.push_str("%3f"),
            '#' => out.push_str("%23"),
            '%' => out.push_str("%25"),
            c => out.push(c),
        }
    }
    // Read-only, and without taking a lock a running app holds.
    out.push_str("?mode=ro&immutable=1");
    out
}

pub fn sqlite(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    p.head.push(Line::raw(""));
    if !have("sqlite3") {
        p.body.push(note("sqlite3 is not installed", t));
        return;
    }
    let mut cmd = Command::new("sqlite3");
    cmd.args(["-readonly", "-batch", "-json"])
        .arg(uri(&req.path))
        .arg("SELECT type, name, sql FROM sqlite_master WHERE type IN ('table','view','index') AND name NOT LIKE 'sqlite_%' ORDER BY type DESC, name");
    let rows: Vec<serde_json::Value> = match run(&mut cmd, Duration::from_secs(5), 4 * 1024 * 1024) {
        Ok(out) => serde_json::from_slice(&out.stdout).unwrap_or_default(),
        Err(_) => Vec::new(),
    };
    if rows.is_empty() {
        p.body.push(note("no tables (or the database could not be opened)", t));
        return;
    }
    let get = |r: &serde_json::Value, k: &str| r.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
    let tables = rows.iter().filter(|r| get(r, "type") == "table").count();
    let views = rows.iter().filter(|r| get(r, "type") == "view").count();
    let indexes = rows.iter().filter(|r| get(r, "type") == "index").count();
    p.head.insert(p.head.len() - 1, kv("holds", format!("{tables} tables · {views} views · {indexes} indexes"), t));
    for kind in ["table", "view"] {
        let these: Vec<&serde_json::Value> = rows.iter().filter(|r| get(r, "type") == kind).collect();
        if these.is_empty() {
            continue;
        }
        p.body.push(section(if kind == "table" { "Tables" } else { "Views" }, t));
        for r in these {
            p.body.push(Line::styled(format!("  {}", get(r, "name")), Style::new().fg(t.accent)));
            let sql = get(r, "sql").split_whitespace().collect::<Vec<_>>().join(" ");
            if let (Some(a), Some(b)) = (sql.find('('), sql.rfind(')')) {
                for col in sql[a + 1..b].split(", ").take(40) {
                    p.body.push(Line::styled(format!("      {}", col.trim()), Style::new().fg(t.fg_dim)));
                }
            }
        }
        p.body.push(Line::raw(""));
    }
}
