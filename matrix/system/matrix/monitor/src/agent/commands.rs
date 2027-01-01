// commands — what the screen asks an agent, answered by the matrix command
// itself, on this machine. The monitor never re-implements a check: the
// Health tab is `matrix health check-all --json`, the Security tab is
// `matrix security shield … --json`, the Sync tab `matrix sync … --json`,
// each run where it is true. `procs` is the agent's own: it sends every
// process for a while; and `kill <pid> <TERM|KILL>` stops one, as the user
// the agent runs as may. `actions` lists what the Commands tab can do here,
// and `act <name>` does one of them (actions.rs).

use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::agent::Ctx;
use crate::proto::{Cmd, Reply};
use crate::util;

const ENV: [(&str, &str); 3] = [("NO_COLOR", "1"), ("MATRIX_COLOR", "never"), ("MATRIX_PAGER", "cat")];

/// Run `matrix <args>` and read its stdout as JSON. A non-zero exit with a
/// JSON answer is still an answer (`matrix health` exits 1 when a check
/// failed, which is exactly when the screen wants the rows).
pub(crate) fn matrix_json(ctx: &Ctx, args: &[&str], secs: u64) -> Result<Value, String> {
    let Some((out, code)) = util::run_env(&ctx.matrix, args, &ENV, Duration::from_secs(secs)) else {
        return Err(format!("`matrix {}` did not finish in {secs}s", args.join(" ")));
    };
    let text = out.trim();
    serde_json::from_str::<Value>(text).map_err(|_| {
        let first = text.lines().next().unwrap_or("").trim();
        // An older matrix says "unknown …" to an option it does not have yet
        // (on stderr, so stdout is empty and the exit is non-zero).
        if text.is_empty() && code == 1 && args.contains(&"--json") && args.first() == Some(&"health") {
            return "this machine's matrix has no `health --json` yet — rebuild it".to_string();
        }
        if first.is_empty() {
            format!("`matrix {}` printed nothing (exit {code})", args.join(" "))
        } else {
            format!("`matrix {}`: {}", args.join(" "), util::trunc(first, 120))
        }
    })
}

/// `kill <pid> <TERM|KILL>`: a signal to one process. TERM asks it to stop
/// (it may tidy up first), KILL ends it at once.
fn kill(ctx: &Ctx, cmd: &str) -> Result<Value, String> {
    let mut w = cmd.split_whitespace().skip(1);
    let pid: i32 = w.next().and_then(|p| p.parse().ok()).filter(|p| *p > 1).ok_or("no such process")?;
    let (sig, name) = match w.next() {
        Some("KILL") => (libc::SIGKILL, "KILL"),
        _ => (libc::SIGTERM, "TERM"),
    };
    if pid as u32 == std::process::id() {
        return Err("that is the monitor's own agent".into());
    }
    if unsafe { libc::kill(pid, sig) } == 0 {
        return Ok(json!({ "pid": pid, "signal": name }));
    }
    let e = std::io::Error::last_os_error();
    Err(match e.raw_os_error() {
        Some(libc::EPERM) => format!("not allowed: it is another user's process, and the agent runs as {}", ctx.user),
        Some(libc::ESRCH) => "it had already ended".to_string(),
        _ => e.to_string(),
    })
}

pub fn run(ctx: &Ctx, cmd: &Cmd) -> Reply {
    let start = Instant::now();
    let result: Result<Value, String> = match cmd.cmd.as_str() {
        "health" => matrix_json(ctx, &["health", "check-all", "--json"], 300),
        "shield" => {
            // Its questions, asked side by side: the slowest decides.
            let jobs: Vec<(&str, Vec<&str>)> = vec![
                ("general", vec!["security", "shield", "general", "--json"]),
                ("ports", vec!["security", "shield", "port", "--json"]),
                ("logins", vec!["security", "shield", "login", "--json", "--since", "7d"]),
                ("knocks", vec!["security", "shield", "knock", "--json", "--since", "7d"]),
                ("sudo", vec!["security", "shield", "sudo", "--json", "--since", "7d"]),
                ("system", vec!["security", "shield", "system", "--json"]),
                ("packages", vec!["security", "shield", "packages", "--json"]),
                ("devices", vec!["security", "network", "list", "--json", "--no-pager"]),
                ("wifi", vec!["security", "network", "wifi", "--json"]),
                // How old the packages are, and where each NixOS release stands.
                ("version", vec!["health", "check-version", "--json"]),
            ];
            let handles: Vec<_> = jobs
                .into_iter()
                .map(|(name, args)| {
                    let matrix = ctx.matrix.clone();
                    let args: Vec<String> = args.into_iter().map(String::from).collect();
                    std::thread::spawn(move || {
                        let c = Ctx::for_matrix(matrix);
                        let a: Vec<&str> = args.iter().map(|s| s.as_str()).collect();
                        (name, matrix_json(&c, &a, 120))
                    })
                })
                .collect();
            let mut out = serde_json::Map::new();
            let mut errors = serde_json::Map::new();
            for h in handles {
                if let Ok((name, r)) = h.join() {
                    match r {
                        Ok(v) => {
                            out.insert(name.into(), v);
                        }
                        Err(e) => {
                            errors.insert(name.into(), Value::String(e));
                        }
                    }
                }
            }
            if out.is_empty() {
                Err(errors.values().filter_map(|v| v.as_str()).next().unwrap_or("security-manager answered nothing").to_string())
            } else {
                out.insert("errors".into(), Value::Object(errors));
                Ok(Value::Object(out))
            }
        }
        "sync" => {
            let config = matrix_json(ctx, &["sync", "config", "--json"], 60);
            let drives = matrix_json(ctx, &["sync", "drives", "--json"], 60);
            match (config, drives) {
                (Err(e), Err(_)) => Err(e),
                (c, d) => Ok(json!({
                    "config": c.unwrap_or(Value::Null),
                    "drives": d.unwrap_or(Value::Null),
                })),
            }
        }
        "netdev" => matrix_json(ctx, &["security", "network", "list", "--json", "--no-pager"], 60),
        "actions" => crate::agent::actions::list(ctx),
        c if c.starts_with("act ") => crate::agent::actions::act(ctx, c["act ".len()..].trim()),
        // Every process, not only the busiest, for the next half minute:
        // the screen asks again while it shows them.
        c if c.starts_with("kill ") => kill(ctx, c),
        "procs" => {
            ctx.procs_until.store((util::now() + 30.0) as u64, std::sync::atomic::Ordering::Relaxed);
            Ok(json!({ "seconds": 30 }))
        }
        other => Err(format!("this agent does not know `{other}`")),
    };
    let secs = start.elapsed().as_secs_f64();
    match result {
        Ok(data) => Reply { id: cmd.id, cmd: cmd.cmd.clone(), ok: true, data, err: String::new(), secs },
        Err(err) => Reply { id: cmd.id, cmd: cmd.cmd.clone(), ok: false, data: Value::Null, err, secs },
    }
}
