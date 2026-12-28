// checks — every machine's health, sorted into the same groups on each.
//
// `matrix health` names its rows after the part of this repo that made them,
// and the PCs check the phones too, so one machine's answer holds rows about
// several. Here each row goes to the machine it is about, under a plain
// name, into a group that means the same on a laptop, a server and a phone.
// Some rows are on every machine, in the same place, known or not: the last
// build, the system, its updates, whether it waits for a restart, whether it
// is online, its battery.
//
// What says the same many times over (dozens of folders with the right
// owner) is one row while nothing is wrong, and a row for each that is.
// Secrets and keys that expire are only in the Secrets panel.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::hub::LinkState;
use crate::services;
use crate::state::{Role, State, disk_label, os_name};
use crate::ui::outcome_role;
use crate::util;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Group {
    Build,
    Connection,
    Disks,
    Hardware,
    Services,
    Sync,
    Security,
    Folders,
    Apps,
    Tools,
}

impl Group {
    pub const ALL: [Group; 10] = [
        Group::Build, Group::Connection, Group::Disks, Group::Hardware, Group::Services,
        Group::Sync, Group::Security, Group::Folders, Group::Apps, Group::Tools,
    ];

    pub fn title(self) -> &'static str {
        match self {
            Group::Build => "Build and updates",
            Group::Connection => "Connection",
            Group::Disks => "Disks",
            Group::Hardware => "Hardware and restarts",
            Group::Services => "Services",
            Group::Sync => "Sync and backups",
            Group::Security => "Security",
            Group::Folders => "Folder owners and permissions",
            Group::Apps => "Apps and settings",
            Group::Tools => "Logs and tools",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Check {
    pub group: Group,
    pub name: String,
    /// Ok, Warn, Fail, or Muted: it does not apply, or is not known.
    pub role: Role,
    pub detail: String,
    /// On every machine's page, known or not.
    pub always: bool,
}

/// One row of a `matrix health` answer.
struct Row<'a> {
    service: &'a str,
    check: &'a str,
    detail: &'a str,
    role: Role,
}

fn rows(st: &State, i: usize) -> impl Iterator<Item = Row<'_>> {
    st.hosts[i].health.data.as_ref().and_then(|d| d.get("rows")).and_then(|r| r.as_array()).into_iter().flatten().map(|r| Row {
        service: word(r, "service"),
        check: word(r, "check"),
        detail: word(r, "detail"),
        role: outcome_role(word(r, "outcome")),
    })
}

fn word<'a>(r: &'a Value, k: &str) -> &'a str {
    r.get(k).and_then(|v| v.as_str()).unwrap_or("")
}

/// What the other machines found out about this one (a PC's rows about a
/// phone are "<phone>/<area>"), the newest answer first.
fn seen(st: &State, i: usize) -> Vec<(usize, Row<'_>)> {
    let name = st.name(i);
    let mut from: Vec<usize> = (0..st.hosts.len()).filter(|j| *j != i).collect();
    from.sort_by(|a, b| st.hosts[*b].health.at.total_cmp(&st.hosts[*a].health.at));
    from.into_iter()
        .flat_map(|j| rows(st, j).filter_map(move |r| Some((j, Row { service: r.service.strip_prefix(name)?.strip_prefix('/')?, ..r }))))
        .collect()
}

/// Whether anything is known about a machine: its own answer, or another's.
pub fn known(st: &State, i: usize) -> bool {
    st.hosts[i].health.data.is_some() || !seen(st, i).is_empty()
}

/// The checks so far, and the words for a basic one nobody knows.
struct List(Vec<Check>, &'static str);

impl List {
    /// The first word on something counts, so a machine's own row comes
    /// before what another one saw of it.
    fn put(&mut self, group: Group, name: String, role: Role, detail: &str, always: bool) {
        if !self.0.iter().any(|c| c.group == group && c.name == name) {
            let detail = if detail.is_empty() && role == Role::Ok { "works" } else { detail };
            self.0.push(Check { group, name, role, detail: detail.to_string(), always });
        }
    }
    fn add(&mut self, group: Group, name: impl Into<String>, role: Role, detail: &str) {
        self.put(group, name.into(), role, detail, false);
    }
    fn basic(&mut self, group: Group, name: &str, known: Option<(Role, String)>) {
        let (role, detail) = known.unwrap_or_else(|| (Role::Muted, self.1.into()));
        self.put(group, name.into(), role, &detail, true);
    }
}

/// Every check about a machine, group by group.
pub fn of(st: &State, i: usize) -> Vec<Check> {
    let own: Vec<Row> = rows(st, i).collect();
    let seen = seen(st, i);
    let away = matches!(st.hosts[i].link, LinkState::Lost(_));
    let mut out = List(Vec::new(), if away { "not known while it is away" } else { "not known yet" });
    basics(st, i, &own, &seen, &mut out);
    if st.hosts[i].android() {
        own.iter().for_each(|r| phone_row(r, &mut out));
        seen.iter().for_each(|(from, r)| seen_row(st.name(*from), r, &mut out));
    } else {
        machine_rows(st, i, &own, &mut out);
    }
    let mut list = out.0;
    list.sort_by_key(|c| Group::ALL.iter().position(|g| *g == c.group));
    list
}

/// Passed, warned, failed, and the ones that do not apply.
pub fn counts(list: &[Check]) -> (usize, usize, usize, usize) {
    let n = |r: Role| list.iter().filter(|c| c.role == r).count();
    let (ok, warn, fail) = (n(Role::Ok), n(Role::Warn), n(Role::Fail));
    (ok, warn, fail, list.len() - ok - warn - fail)
}

/// The number in "41 days".
fn days(text: &str) -> Option<i64> {
    text[..text.find(" days")?].rsplit(|c: char| !c.is_ascii_digit()).next()?.parse().ok()
}

/// The rows every machine has.
fn basics(st: &State, i: usize, own: &[Row], seen: &[(usize, Row)], out: &mut List) {
    let h = &st.hosts[i];
    let phone = h.android();
    let mine = |service: &str, check: &str| own.iter().find(|r| r.service == service && r.check == check);
    let any = |check: &str| own.iter().find(|r| r.check == check);
    let theirs = |area: &str, check: &str| seen.iter().map(|(_, r)| r).find(|r| r.service == area && r.check == check);
    let said = |r: &Row| (r.role, r.detail.to_string());

    out.basic(Group::Build, "last build", if phone {
        // A build that failed after the last good one is the newer news.
        theirs("nixup", "last build").filter(|r| r.role == Role::Fail).or_else(|| any("last build")).map(said)
            .or_else(|| theirs("nixup", "generation").map(|r| (r.role, format!("generation {}", r.detail))))
    } else {
        let newest = own
            .iter()
            .filter(|r| r.service == "system")
            .filter_map(|r| Some((r.check.strip_prefix("generation ")?.parse::<u64>().ok()?, r)))
            .max_by_key(|(n, _)| *n);
        // One that failed or was stopped left the generation before it running.
        let failed = mine("system", "last build").filter(|r| matches!(r.role, Role::Warn | Role::Fail));
        failed
            .map(|r| (r.role, format!("{}{}", r.detail, newest.map_or(String::new(), |(n, _)| format!(" · generation {n} still runs")))))
            .or_else(|| newest.map(|(n, r)| (r.role, format!("generation {n}, {}", r.detail.split_once(", ").map_or(r.detail, |x| x.1)))))
            .or_else(|| h.hello.as_ref().filter(|x| !x.generation.is_empty()).map(|x| (Role::Ok, format!("generation {}", x.generation))))
    });

    out.basic(Group::Build, "system", h.hello.as_ref().filter(|x| !x.os.is_empty()).map(|x| match st.release(i) {
        Some((role, note)) if !note.is_empty() => (role, format!("{}: {note}", os_name(&x.os))),
        Some((role, _)) => (role, os_name(&x.os)),
        None => {
            // "Android 16 · M2007J20CG": the version, and what builds it.
            let os = x.os.split(" · ").next().unwrap_or(&x.os);
            match any("module installed").filter(|r| r.role == Role::Ok) {
                Some(r) => (Role::Ok, format!("{os} · {}{} {}", r.service[..1].to_uppercase(), &r.service[1..], r.detail.trim_start_matches("version "))),
                None => (Role::Ok, os.to_string()),
            }
        }
    }));

    out.basic(Group::Build, "updates", if phone {
        mine("android", "security patch").map(|r| (r.role, format!("security patch {}", r.detail))).or_else(|| theirs("device", "android").map(said))
    } else {
        mine("flake", "nixpkgs").map(|r| (r.role, match days(r.detail) {
            Some(d) if r.detail.contains("nothing newer") => format!("nothing newer, the packages are {d} days old"),
            Some(d) => format!("the packages are {d} days old"),
            None => r.detail.to_string(),
        }))
    });

    let waits = if phone { theirs("nixup", "update") } else { mine("system", "default generation").or_else(|| mine("system", "kernel").filter(|r| r.role != Role::Ok)) };
    let looked = if phone { !seen.is_empty() && !own.is_empty() } else { !own.is_empty() };
    out.basic(Group::Build, "restart", waits.map(said).or_else(|| looked.then(|| (Role::Ok, "none needed".into()))));

    out.basic(Group::Connection, "online", match &h.link {
        LinkState::Online { .. } => Some((Role::Ok, "connected".into())),
        LinkState::Connecting => None,
        // A phone that is away is no fault. Tailscale knows since when.
        LinkState::Lost(why) => Some(match theirs("tailnet", "online").filter(|r| r.role != Role::Ok) {
            Some(r) => (Role::Warn, r.detail.to_string()),
            None => (if phone { Role::Warn } else { Role::Fail }, why.clone()),
        }),
    });
    out.basic(Group::Connection, "tailscale", if phone {
        mine("tailscale", "connected").or_else(|| theirs("tailscale", "status")).map(said)
    } else {
        h.ts.as_ref().map(|t| if t.state == "Running" { (Role::Ok, t.ip.clone()) } else { (Role::Fail, t.state.clone()) })
    });

    let sys = h.sys.as_ref().filter(|_| h.online());
    out.basic(Group::Hardware, "battery", sys.map(|x| match &x.battery {
        Some(b) => (if b.pct < 15.0 && !b.ac { Role::Warn } else { Role::Ok }, format!("{:.0}%, {}", b.pct, if b.status.is_empty() { "state unknown" } else { &b.status })),
        None => (Role::Muted, "has none".into()),
    }));
    out.basic(Group::Hardware, "temperature", sys.and_then(|x| x.temp).map(|c| (if c >= 90.0 { Role::Warn } else { Role::Ok }, format!("{c:.0}°C"))));
    out.basic(Group::Hardware, "last start", theirs("device", "last start").filter(|r| r.role != Role::Ok).map(said).or_else(|| sys.map(|x| (Role::Ok, format!("up {}", util::dur(x.uptime))))));

    if h.units_at == 0.0 || h.units.failed.is_empty() {
        out.basic(Group::Services, "failed services", (h.units_at > 0.0).then(|| (Role::Ok, "none".into())));
    } else if !phone {
        for u in &h.units.failed {
            let user = if u.scope == "user" { "--user " } else { "" };
            out.put(Group::Services, services::name(&u.unit), Role::Fail, &format!("failed, see journalctl {user}-u {}", u.unit), true);
        }
    }
}

/// A NixOS machine's own rows.
fn machine_rows(st: &State, i: usize, own: &[Row], out: &mut List) {
    let live = st.hosts[i].units_at > 0.0;
    let (mut inputs, mut starts) = (0, 0);
    let (mut folders, mut shared, mut images) = (BTreeSet::new(), BTreeSet::new(), BTreeSet::new());
    for r in own {
        let ok = r.role == Role::Ok;
        if let Some((who, _)) = r.service.split_once('/') {
            // Another machine's: on its own page, unless this screen has none.
            if st.fleet.by_name(who).is_none() {
                out.add(Group::Connection, format!("{who}: {}", r.check), r.role, r.detail);
            }
            continue;
        }
        match (r.service, r.check) {
            // In the Secrets panel, or among the basics.
            ("secret" | "android", _) | ("flake", "nixpkgs") => {}
            ("system", "last build" | "NixOS release" | "kernel" | "default generation" | "this boot") => {}
            ("system", c) if c.starts_with("generation ") || c.starts_with("no failed ") => {}
            ("flake", _) if ok => inputs += 1,
            ("flake", c) => out.add(Group::Build, format!("input {c}"), r.role, r.detail),
            ("system", c) if c.starts_with("boot ") && ok => starts += 1,
            ("system", c) if c.starts_with("boot") => out.add(Group::Hardware, c, r.role, r.detail),
            ("system", c) if c.starts_with("disk") => out.add(Group::Disks, c.strip_prefix("disk ").unwrap_or(c), r.role, r.detail),
            // A failed service: the live list has it, and knows once it is fixed.
            ("system", c) => {
                if !live {
                    out.add(Group::Services, services::name(c), r.role, r.detail);
                }
            }
            ("path", c) if ok => {
                folders.insert(c);
            }
            ("path", c) => out.add(Group::Folders, util::tilde(c), r.role, r.detail),
            // "<path> <owner> <mode>…", a row for each folder of a container.
            ("mount", c) => {
                let (path, rest) = r.detail.split_once(' ').unwrap_or((r.detail, ""));
                if ok {
                    shared.insert(path);
                } else {
                    out.add(Group::Folders, util::tilde(path), r.role, &format!("{}: {rest}", services::name(c)));
                }
            }
            ("image", c) if ok => {
                images.insert(c);
            }
            ("image", c) => out.add(Group::Apps, services::name(c), r.role, r.detail),
            ("logger", c) if c.starts_with("target ") => {
                if !ok {
                    out.add(Group::Tools, format!("log {}", &c["target ".len()..]), r.role, r.detail);
                }
            }
            (service, check) => {
                let (group, name) = plain(service, check);
                out.add(group, name, r.role, r.detail);
            }
        }
    }
    let mut all = |n: usize, group: Group, name: &str, detail: &str| {
        if n > 0 {
            out.add(group, name, Role::Ok, &format!("{n} {detail}"));
        }
    };
    all(inputs, Group::Build, "other inputs", "inputs of the flake, all current");
    all(starts, Group::Hardware, "earlier starts", "ended with a clean shutdown");
    all(folders.len(), Group::Folders, "owners", "folders belong to who the config says");
    all(shared.len(), Group::Folders, "container folders", "folders, each open to its container");
    all(images.len(), Group::Apps, "container versions", "containers, each on a fixed version");
}

/// A service check's group, and its name in plain words.
fn plain(service: &str, check: &str) -> (Group, String) {
    let group = match service {
        "security-manager" => Group::Security,
        "storage-watch" => Group::Disks,
        "vpn" | "tor" | "dpi-proxy" => Group::Connection,
        "sync-backup-manager" | "syncthing" => Group::Sync,
        _ => Group::Tools,
    };
    if check.ends_with(".service") {
        return (group, services::name(check));
    }
    let name = match (service, check) {
        (s, "enabled on this host" | "set up on this host" | "installed") => s,
        ("vpn" | "tor", "connection" | "switch" | "status renders") => service,
        ("dpi-proxy", "discord.com through the proxy") => "Discord through the proxy",
        ("sync-backup-manager", "pairs and backups render") => "list of pairs",
        ("sync-backup-manager", "no failed units") => "last runs",
        ("syncthing", "every folder root exists") => "shared folders",
        ("security-manager", "device list renders") => "list of devices",
        ("security-manager", "state directory is writable") => "saved data",
        ("security-manager", "state files parse") => "saved data is readable",
        ("storage-watch", "status renders") => "disk report",
        ("matrix", "--help renders") => "matrix command",
        ("matrix", "host list parses") => "list of machines",
        ("matrix", "journal readable") => "system journal",
        ("matrix", "every log kind resolves") => "kinds of log",
        ("logger", "log files are being written") => "log files",
        ("fct", "cp copies contents") => "copying files",
        ("fct", "mv moves and leaves nothing behind") => "moving files",
        ("fct", "rm trashes rather than deletes") => "deleting to the trash",
        ("fct", "operations reach the journal") => "record of file changes",
        ("fct", "operations reach the log file") => "log of file changes",
        (_, c) => return (group, c.strip_prefix("repo ").map_or(c.to_string(), |b| format!("backup {b}"))),
    };
    (group, name.to_string())
}

/// What a phone said about itself.
fn phone_row(r: &Row, out: &mut List) {
    let (group, name) = match (r.service, r.check) {
        // Among the basics.
        (_, "last build") | ("tailscale", "connected") | ("android", "security patch") => return,
        (_, "module installed") if r.role == Role::Ok => return,
        (_, "module installed") => (Group::Build, "Nixup".to_string()),
        (_, c) if c.starts_with("service ") => (Group::Services, services::name(&c["service ".len()..])),
        ("ssh", "sshd listens") => (Group::Connection, "ssh".into()),
        ("ssh", "keys only") => (Group::Security, "ssh logins".into()),
        ("storage", c) => (Group::Disks, c.into()),
        ("battery", c) => (Group::Hardware, format!("battery {c}")),
        ("android", "storage encrypted") if r.role == Role::Ok => return out.add(Group::Security, "encryption", r.role, "the storage is encrypted"),
        ("android", "storage encrypted") => (Group::Security, "encryption".into()),
        ("android", "root (Magisk)") => (Group::Security, "root".into()),
        ("android", c) => (Group::Security, c.into()),
        (_, c) => (Group::Tools, c.into()),
    };
    out.add(group, name, r.role, r.detail);
}

/// What a PC (`from`) saw of a phone. What depends on the way between the
/// two says which PC it was.
fn seen_row(from: &str, r: &Row, out: &mut List) {
    let (group, name) = match (r.service, r.check) {
        // Among the basics, in the Secrets panel, or nothing to say.
        ("tailnet", "online" | "key expiry") | ("nixup", "generation" | "update" | "last build") => return,
        ("device", "android" | "battery" | "last start") | ("tailscale", "status") | ("phone", "everything on the phone") => return,
        ("nixup", "last apply") if r.role == Role::Ok => return,
        ("tailnet" | "phone", c) => (Group::Connection, format!("{c} from {from}")),
        ("ssh", _) => (Group::Connection, format!("login from {from}")),
        ("tailscale", _) => (Group::Connection, "tailscale warnings".into()),
        ("device", "selinux") => (Group::Security, "SELinux".into()),
        ("device", c) => match c.strip_prefix("storage ") {
            Some("/data") => (Group::Disks, "phone storage".into()),
            Some(p) => (Group::Disks, disk_label(p)),
            None => (Group::Hardware, c.into()),
        },
        ("nixup", c) => (Group::Build, c.into()),
        ("unit", c) => (Group::Services, services::name(c)),
        ("network", c) if c.ends_with(" by name") || c.ends_with(" by address") => (Group::Connection, format!("reaches {c}")),
        ("network", c @ ("internet" | "network permission" | "the PCs")) => (Group::Connection, c.into()),
        ("network", c) => (Group::Connection, format!("{c} from {from}")),
        ("apps", "installed") => (Group::Apps, "apps".into()),
        ("settings", "as the config says") => (Group::Apps, "settings".into()),
        ("apps" | "settings", c) => (Group::Apps, c.into()),
        (_, c) => (Group::Tools, c.into()),
    };
    out.add(group, name, r.role, r.detail);
}

// --- secrets -------------------------------------------------------------------------

pub struct Secret {
    pub name: String,
    pub detail: String,
    /// Until it expires; negative once it has. None when it never does, or
    /// nobody wrote down when.
    pub days: Option<i64>,
}

/// Days left in "41 days left, until 2026-12-13"; negative when EXPIRED.
fn days_left(detail: &str) -> Option<i64> {
    if detail.starts_with("EXPIRED") {
        // Tailscale only says that a key has expired, not when it did.
        return Some(-days(detail).unwrap_or(1).max(1));
    }
    detail.contains(" days left").then(|| days(detail)).flatten()
}

/// Every secret with what is known of its expiry, and how many never do.
/// The vault is the same on every machine, so its items are listed once. A
/// Tailscale key is each machine's own, a phone's as the PCs see it.
pub fn secrets(st: &State) -> (Vec<Secret>, usize) {
    let mut out: Vec<Secret> = Vec::new();
    let mut never = BTreeSet::new();
    let mut vault = 0;
    for i in 0..st.hosts.len() {
        for r in rows(st, i) {
            let name = match (r.service, r.check) {
                ("secret", "tailscale key expiry") => format!("tailscale key ({})", st.name(i)),
                ("secret", "never expire") => {
                    vault = vault.max(r.detail.split_whitespace().next().and_then(|n| n.parse().ok()).unwrap_or(0));
                    continue;
                }
                ("secret", c) => c.to_string(),
                (s, "key expiry") => match s.strip_suffix("/tailnet") {
                    Some(who) => format!("tailscale key ({who})"),
                    None => continue,
                },
                _ => continue,
            };
            if r.detail.contains("never") || r.detail.contains("disabled") {
                never.insert(name);
            } else if !out.iter().any(|x| x.name == name) {
                out.push(Secret { name, detail: r.detail.to_string(), days: days_left(r.detail) });
            }
        }
    }
    (out, never.len() + vault)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hub::Event;
    use crate::proto::{Hello, Msg, Reply};
    use serde_json::json;

    fn row(outcome: &str, service: &str, check: &str, detail: &str) -> Value {
        json!({"outcome": outcome, "service": service, "check": check, "detail": detail})
    }

    /// The demo's laptop, server and phone, with these answers.
    fn state(answers: Vec<(usize, Vec<Value>)>) -> State {
        let mut st = State::new(crate::demo::fleet());
        for (i, os) in ["NixOS 26.11 (Zokor)", "NixOS 26.05 (Yarara)", "Android 16 · M2007J20CG"].iter().enumerate() {
            st.apply(Event::Msg(i, Msg::Hello(Hello { os: os.to_string(), generation: "7".into(), ..Default::default() })));
        }
        for (i, rows) in answers {
            st.apply(Event::Msg(i, Msg::Reply(Reply { id: 1, cmd: "health".into(), ok: true, data: json!({"rows": rows}), err: String::new(), secs: 1.0 })));
        }
        st
    }

    fn find<'a>(list: &'a [Check], name: &str) -> &'a Check {
        list.iter().find(|c| c.name == name).unwrap_or_else(|| panic!("no {name} in {list:#?}"))
    }

    #[test]
    fn each_check_is_on_the_page_of_the_machine_it_is_about() {
        let st = state(vec![
            (0, vec![
                row("pass", "system", "disk /", "81% used"),
                row("fail", "logos/network", "internet", "no answer"),
                row("pass", "logos/ssh", "login", "casey@100.64.0.13:2422"),
                row("pass", "logos/device", "storage /data", "24.5 GB free"),
                row("warn", "tablet/ssh", "login", "away"),
            ]),
            (1, vec![row("fail", "logos/ssh", "login", "refused")]),
            (2, vec![row("pass", "storage", "phone storage", "78% used"), row("pass", "nixup", "service mpd", "running")]),
        ]);
        let laptop = of(&st, 0);
        assert!(laptop.iter().all(|c| !c.name.contains("logos") && c.name != "internet"), "{laptop:#?}");
        assert_eq!(find(&laptop, "/").group, Group::Disks);
        assert_eq!(find(&laptop, "tablet: login").role, Role::Warn, "a machine this screen has no page for stays");
        let phone = of(&st, 2);
        assert_eq!(find(&phone, "internet").role, Role::Fail);
        assert_eq!((find(&phone, "login from nebuchadnezzar").role, find(&phone, "login from mjolnir").role), (Role::Ok, Role::Fail));
        assert_eq!(find(&phone, "phone storage").detail, "78% used", "its own word comes first");
        assert_eq!(find(&phone, "sound-music").group, Group::Services);
    }

    #[test]
    fn every_machine_has_the_same_first_rows() {
        let st = state(vec![(0, vec![row("pass", "system", "generation 859", "26.11.20261223.a70507a, built 3m ago · running"), row("pass", "system", "generation 98", "26.11, built 9d ago"), row("pass", "flake", "nixpkgs", "nixos/nixpkgs a70507a5bf, 5 days old")])]);
        let always = |i: usize| of(&st, i).into_iter().filter(|c| c.always).map(|c| c.name).collect::<Vec<_>>();
        assert_eq!(always(0)[..6], ["last build", "system", "updates", "restart", "online", "tailscale"]);
        assert_eq!(always(0), always(1));
        assert_eq!(always(0), always(2), "a phone too");
        let laptop = of(&st, 0);
        assert_eq!(find(&laptop, "last build").detail, "generation 859, built 3m ago · running");
        let failed = state(vec![(0, vec![row("pass", "system", "generation 859", "26.11, built 3m ago"), row("fail", "system", "last build", "failed 1m ago, see matrix build --log")])]);
        let last = find(&of(&failed, 0), "last build").clone();
        assert_eq!((last.role, last.detail.as_str()), (Role::Fail, "failed 1m ago, see matrix build --log · generation 859 still runs"));
        assert_eq!(find(&laptop, "updates").detail, "the packages are 5 days old");
        assert_eq!(find(&laptop, "restart").detail, "none needed");
        assert_eq!(find(&of(&st, 2), "updates").detail, "not known yet");
    }

    #[test]
    fn folders_are_one_row_until_one_is_wrong() {
        let mut rows = vec![row("pass", "path", "/var/lib/matrix", "root:root 755"), row("pass", "path", "/var/lib/matrix", "root:root 755"), row("pass", "path", "/run/matrix", "root:root 755")];
        assert_eq!(find(&of(&state(vec![(0, rows.clone())]), 0), "owners").detail, "2 folders belong to who the config says");
        rows.push(row("fail", "path", "/srv/data", "belongs to root, the config says sam"));
        let list = of(&state(vec![(0, rows)]), 0);
        assert_eq!((find(&list, "/srv/data").role, find(&list, "owners").role), (Role::Fail, Role::Ok));
    }

    #[test]
    fn secrets_are_only_in_their_own_panel() {
        let vault = vec![
            row("warn", "secret", "matrix-key-tailscale", "expiry unknown — find out"),
            row("pass", "secret", "gitlab.com", "271 days left, until 2027-09-26"),
            row("fail", "secret", "pairing", "EXPIRED 28 days ago, on 2026-11-30"),
            row("pass", "secret", "tailscale key expiry", "expiry disabled for this node"),
            row("pass", "secret", "never expire", "346 items of the vault (passwords, SSH keys, …)"),
            row("fail", "logos/tailnet", "key expiry", "EXPIRED — log the phone in to Tailscale again"),
        ];
        let st = state(vec![(0, vault.clone()), (1, vault)]);
        for i in 0..3 {
            assert!(of(&st, i).iter().all(|c| !c.name.contains("key") && !c.detail.contains("EXPIRED") && c.name != "gitlab.com"));
        }
        let (list, never) = secrets(&st);
        let got: Vec<(&str, Option<i64>)> = list.iter().map(|s| (s.name.as_str(), s.days)).collect();
        assert_eq!(got, [("matrix-key-tailscale", None), ("gitlab.com", Some(271)), ("pairing", Some(-28)), ("tailscale key (logos)", Some(-1))]);
        assert_eq!(never, 348, "the vault's, and both PCs' own keys");
    }
}
