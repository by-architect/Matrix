// attempts — who failed to get in: the Security tab's two lists.
//
//   Inside   at the machines themselves, and between the ones that trust
//            each other: a wrong password or PIN, a refused sudo, a login
//            that failed, an app Magisk refused root. Each with when and who.
//   Outside  from anywhere that is not trusted: an address off the tailnet,
//            or a machine on it that may not reach the one it tried
//            (matrix.machine.access in its host file). What it tried over
//            SSH, and the ports the firewall turned it away from.
//
// A machine that may reach another is left out of Outside whatever it did:
// the phone's own checks, for one, read the PCs' SSH greeting and leave.

use std::net::IpAddr;

use serde_json::Value;

use crate::state::{Ev, Role, State};
use crate::util::{self, field};

/// May this address connect to machine `to`: that machine itself, or one on
/// the tailnet whose access names it.
pub fn trusted(st: &State, ip: &str, to: usize) -> bool {
    // A phone's logins all come through its own Tailscale, which lets in only
    // the machines that may reach it.
    if ip == "tailnet" || util::is_loopback(ip) {
        return true;
    }
    util::is_tailnet(ip) && st.host_of_ip(ip).is_some_and(|from| st.fleet.may_reach(from, to))
}

// --- inside --------------------------------------------------------------------------

pub struct Inside {
    pub host: usize,
    /// The last time, and the first of the same in a row.
    pub at: f64,
    since: f64,
    pub times: usize,
    pub who: String,
    pub what: String,
    pub role: Role,
    pub live: bool,
    pub arrived: f64,
}

/// An sshd line about a login that failed: who, from where, and whether the
/// machine has such a user. A wrong key leaves only "Connection closed by
/// authenticating user …".
fn ssh_failure(m: &str) -> Option<(String, String, bool)> {
    let after = |w: &str, n: usize| m.split(w).nth(1).and_then(|r| r.split_whitespace().nth(n)).unwrap_or("").to_string();
    if m.starts_with("Failed ") && m.contains(" invalid user ") {
        Some((after(" invalid user ", 0), after(" from ", 0), false))
    } else if m.starts_with("Failed ") {
        Some((after(" for ", 0), after(" from ", 0), true))
    } else if m.starts_with("Invalid user ") {
        Some((after("Invalid user ", 0), after(" from ", 0), false))
    } else if m.starts_with("User ") && m.contains(" not allowed because") {
        Some((after("User ", 0), after(" from ", 0), true))
    } else if m.contains(" authenticating user ") {
        Some((after(" authenticating user ", 0), after(" authenticating user ", 1), true))
    } else {
        None
    }
}

/// "sam : 3 incorrect password attempts ; TTY=… ; COMMAND=/…/nixos-rebuild
/// switch": who, and what sudo refused to run. A program that asked without
/// a password to give (sudo -n) typed nothing wrong.
fn sudo_refusal(m: &str) -> Option<(String, String)> {
    let (user, rest) = m.split_once(" : ")?;
    let program = util::base(rest.split("COMMAND=").nth(1)?.split_whitespace().next()?).to_string();
    let why = rest.split(" ; ").next()?;
    if why.starts_with("TTY=") || why.starts_with("PWD=") || why.contains("a password is required") {
        return None;
    }
    let why = match why.split_whitespace().next().and_then(|n| n.parse::<u32>().ok()) {
        Some(1) => "1 wrong password".to_string(),
        Some(n) => format!("{n} wrong passwords"),
        None if why.contains("NOT in sudoers") => "may not use sudo".into(),
        None => why.to_string(),
    };
    Some((user.trim().to_string(), format!("sudo refused {program}, {why}")))
}

/// Who and what, when a record is a failure inside.
fn inside_words(st: &State, e: &Ev) -> Option<(String, String, Role)> {
    let near = |ip: &str| ip.is_empty() || trusted(st, ip, e.host);
    let (who, what, role) = match e.kind.as_str() {
        "password" => {
            let via = e.data_field("via");
            if via == "sshd" && !near(&e.data_field("from")) {
                return None;
            }
            let what = match via.as_str() {
                "fingerprint" => "unknown fingerprint",
                "lock-screen" => "wrong PIN, lock screen",
                "sudo" | "sudo-i" => "wrong password for sudo",
                "su" | "su-l" => "wrong password for su",
                "polkit-1" => "wrong password, admin prompt",
                "sshd" => "wrong password over SSH",
                "login" | "greetd" | "sddm" | "gdm-password" | "lightdm" => "wrong password, login screen",
                v if v.contains("lock") || v == "dankshell" || v == "quickshell" => "wrong password, lock screen",
                _ => "wrong password",
            };
            // One typed before the watcher ran says when: "… (at 14:03)".
            let late = e.log.rfind(" (at ").map_or("", |i| &e.log[i..]);
            (e.name.clone(), format!("{what}{late}"), e.role())
        }
        "root" => (e.name.clone(), "Magisk refused it root".into(), Role::Fail),
        "login" => {
            let m = if e.log.is_empty() { &e.data } else { &e.log };
            if let Some((user, from, real)) = ssh_failure(m) {
                if !near(&from) {
                    return None;
                }
                let from = match st.host_of_ip(&from) {
                    Some(k) => st.name(k).to_string(),
                    None if from == "tailnet" => "the tailnet".into(),
                    None => from,
                };
                (user, format!("{}, from {from}", if real { "SSH login refused" } else { "SSH login, no such user" }), Role::Fail)
            } else {
                let (user, what) = sudo_refusal(m)?;
                (user, what, Role::Fail)
            }
        }
        _ => return None,
    };
    Some((if who.is_empty() || who == "from" { "someone".into() } else { who }, what, role))
}

/// Every failure inside, newest first. The same thing again and again (an
/// app that keeps asking for root) is one row that counts it.
pub fn inside(st: &State) -> Vec<Inside> {
    let mut out: Vec<Inside> = Vec::new();
    for e in st.events.iter().rev() {
        let Some((who, what, role)) = inside_words(st, e) else { continue };
        match out.iter_mut().rev().take(6).find(|x| x.host == e.host && x.who == who && x.what == what && x.since - e.epoch < 3600.0) {
            Some(x) => {
                x.times += 1;
                x.since = e.epoch;
            }
            None => out.push(Inside { host: e.host, at: e.epoch, since: e.epoch, times: 1, who, what, role, live: e.live, arrived: e.arrived }),
        }
    }
    out
}

// --- outside -------------------------------------------------------------------------

/// A packet's destination and the Ethernet hop observed at the receiving card.
#[derive(Default, PartialEq)]
pub struct KnockLink {
    pub via: String,
    pub dst: String,
    pub src_mac: String,
    pub dst_mac: String,
}

/// One address that is not trusted, and what it tried on one machine.
pub struct Outside {
    pub host: usize,
    pub ip: String,
    /// The machine or device it is, when known.
    pub who: String,
    pub place: &'static str,
    pub logged_in: u64,
    refused: u64,
    unknown: u64,
    greeted: u64,
    users: Vec<String>,
    ports: Vec<(u16, u64)>,
    pub links: Vec<KnockLink>,
    pub last: f64,
}

impl Outside {
    /// Red, but for the local network: a printer or a guest's phone looks
    /// around on its own.
    pub fn role(&self) -> Role {
        if self.logged_in == 0 && self.place == LOCAL { Role::Warn } else { Role::Fail }
    }

    /// What it did, in words.
    pub fn did(&self) -> String {
        let n = |n: u64, one: &str, many: &str| if n == 1 { format!("1 {one}") } else { format!("{n} {many}") };
        let mut parts = Vec::new();
        if self.logged_in > 0 {
            parts.push(format!("LOGGED IN {}", n(self.logged_in, "time", "times")));
        }
        if self.refused > 0 {
            parts.push(n(self.refused, "login refused", "logins refused"));
        }
        if self.unknown > 0 {
            parts.push(n(self.unknown, "unknown user", "unknown users"));
        }
        if self.greeted > 0 {
            parts.push(n(self.greeted, "SSH knock", "SSH knocks"));
        }
        if !self.ports.is_empty() {
            let list: Vec<String> = self.ports.iter().take(6).map(|(p, times)| if *times > 1 { format!("{p} ×{times}") } else { p.to_string() }).collect();
            let more = if self.ports.len() > 6 { format!(" and {} more", self.ports.len() - 6) } else { String::new() };
            parts.push(format!("turned away at port{} {}{more}", if self.ports.len() == 1 { "" } else { "s" }, list.join(", ")));
        }
        if !self.users.is_empty() {
            parts.push(format!("as {}", self.users.join(", ")));
        }
        parts.join(" · ")
    }
}

const LOCAL: &str = "the local network";

fn sources<'a>(st: &'a State, i: usize, part: &str) -> impl Iterator<Item = &'a Value> {
    st.hosts[i].shield.data.as_ref().and_then(|d| d.get(part)).and_then(|d| d.get("sources")).and_then(|s| s.as_array()).into_iter().flatten()
}

/// The machine or device an address off the tailnet is: one of the machines
/// (by its own network cards), or a device with a name.
fn local_name(st: &State, ip: &str) -> String {
    let same = |a: &str| a.split('/').next().unwrap_or(a).parse::<IpAddr>().is_ok_and(|x| x.to_string() == ip);
    let card = |h: &crate::state::HostState| h.sys.as_ref().is_some_and(|s| s.nets.iter().any(|n| n.addrs.iter().any(|a| same(a))));
    if let Some(h) = st.hosts.iter().find(|h| card(h)) {
        return h.dev.name.clone();
    }
    st.hosts
        .iter()
        .filter_map(|h| h.shield.data.as_ref()?.get("devices")?.as_array())
        .flatten()
        .find(|d| field(d, "ip") == ip && !field(d, "name").is_empty())
        .map(|d| field(d, "name"))
        .unwrap_or_default()
}

/// Every address that is not trusted and tried something this week, the
/// newest first.
pub fn outside(st: &State) -> Vec<Outside> {
    let mut out: Vec<Outside> = Vec::new();
    for i in 0..st.hosts.len() {
        for src in sources(st, i, "logins").chain(sources(st, i, "knocks")) {
            // The kernel writes an IPv6 address out in full.
            let ip = field(src, "ip");
            let ip = ip.parse::<IpAddr>().map(|x| x.to_string()).unwrap_or(ip);
            if trusted(st, &ip, i) {
                continue;
            }
            let k = out.iter().position(|o| o.host == i && o.ip == ip).unwrap_or_else(|| {
                let (place, who) = if util::is_tailnet(&ip) {
                    ("the tailnet", st.host_of_ip(&ip).map(|m| st.name(m).to_string()).unwrap_or_default())
                } else if util::is_private(&ip) {
                    (LOCAL, local_name(st, &ip))
                } else {
                    ("the internet", String::new())
                };
                out.push(Outside { host: i, ip: ip.clone(), who, place, logged_in: 0, refused: 0, unknown: 0, greeted: 0, users: vec![], ports: vec![], links: vec![], last: 0.0 });
                out.len() - 1
            });
            let n = |k: &str| src.get(k).and_then(|x| x.as_u64()).unwrap_or(0);
            let o = &mut out[k];
            o.logged_in += n("accepted");
            o.refused += n("failed");
            o.unknown += n("invalid");
            o.greeted += n("probes");
            o.last = o.last.max(src.get("last").and_then(|x| x.as_f64()).unwrap_or(0.0));
            o.users.extend(src.get("users").and_then(|u| u.as_array()).into_iter().flatten().filter_map(|u| u.as_str().map(String::from)));
            for link in src.get("links").and_then(Value::as_array).into_iter().flatten() {
                let dst = field(link, "dst");
                let link = KnockLink {
                    via: field(link, "via"),
                    dst: dst.parse::<IpAddr>().map(|a| a.to_string()).unwrap_or(dst),
                    src_mac: field(link, "srcMac"),
                    dst_mac: field(link, "dstMac"),
                };
                if !o.links.contains(&link) {
                    o.links.push(link);
                }
            }
            // Older agents report only the list of receiving interfaces.
            for via in src.get("via").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
                if !via.is_empty() && !o.links.iter().any(|l| l.via == via) {
                    o.links.push(KnockLink { via: via.into(), ..Default::default() });
                }
            }
            for p in src.get("ports").and_then(|p| p.as_array()).into_iter().flatten() {
                let get = |k: &str| p.get(k).and_then(|x| x.as_u64()).unwrap_or(0);
                o.ports.push((get("port") as u16, get("count")));
            }
        }
    }
    out.sort_by(|a, b| b.last.total_cmp(&a.last));
    out
}

/// The machines that answered but keep no record of knocks: not rebuilt with
/// it yet.
pub fn deaf(st: &State) -> Vec<usize> {
    (0..st.hosts.len())
        .filter(|i| {
            let h = &st.hosts[*i];
            let logged = h.shield.data.as_ref().map(|d| d.get("knocks").and_then(|k| k.get("logged")).and_then(|l| l.as_bool()) == Some(true));
            !h.android() && logged == Some(false)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{Device, Fleet};
    use crate::hub::Event;
    use crate::proto::{Iface, Msg, Rec, Reply, Sys};
    use serde_json::json;

    /// A laptop and a server that reach every machine, and a test phone that
    /// reaches none.
    fn state() -> State {
        let d = |name: &str, last: u8, reaches: &[&str]| Device {
            name: name.into(),
            ip: format!("100.64.0.{last}"),
            port: 2422,
            user: "sam".into(),
            nixos: name != "guest",
            local: name == "laptop",
            platform: if name == "guest" { "android".into() } else { "linux".into() },
            reaches: Some(reaches.iter().map(|s| s.to_string()).collect()),
        };
        State::new(Fleet { devices: vec![d("laptop", 11, &["server", "guest"]), d("server", 12, &["laptop", "guest"]), d("guest", 14, &[])] })
    }

    fn shield(st: &mut State, i: usize, data: Value) {
        st.apply(Event::Msg(i, Msg::Reply(Reply { id: 1, cmd: "shield".into(), ok: true, data, err: String::new(), secs: 1.0 })));
    }

    fn rec(st: &mut State, i: usize, kind: &str, ago: f64, r: Value) {
        let mut r = r;
        r["epoch"] = json!(util::now() - ago);
        st.apply(Event::Msg(i, Msg::Rec(Rec { kind: kind.into(), backlog: true, r })));
    }

    #[test]
    fn only_who_is_not_trusted_is_outside() {
        let mut st = state();
        let tried = |ip: &str| json!({"ip": ip, "accepted": 0, "failed": 0, "invalid": 0, "probes": 3, "users": [], "last": 100});
        let knocked = |ip: &str, last: u64| json!({"ip": ip, "count": 2, "ports": [{"proto": "tcp", "port": 2422, "count": 2}], "last": last});
        // The server may reach the laptop; the guest may not, over SSH or not.
        shield(&mut st, 0, json!({
            "logins": {"sources": [tried("100.64.0.12"), tried("100.64.0.11"), tried("127.0.0.1"), tried("203.0.113.9")]},
            "knocks": {"logged": true, "sources": [knocked("100.64.0.14", 300), knocked("203.0.113.9", 200), knocked("100.64.0.99", 50)]},
        }));
        // Everybody may reach the guest.
        shield(&mut st, 2, json!({"logins": {"sources": [tried("100.64.0.12"), tried("tailnet")]}}));
        let list = outside(&st);
        assert_eq!(list.iter().map(|o| (o.host, o.ip.as_str(), o.who.as_str(), o.place)).collect::<Vec<_>>(), [
            (0, "100.64.0.14", "guest", "the tailnet"),
            (0, "203.0.113.9", "", "the internet"),
            (0, "100.64.0.99", "", "the tailnet"),
        ]);
        assert_eq!(list[1].did(), "3 SSH knocks · turned away at port 2422 ×2");
        assert!(list.iter().all(|o| o.role() == Role::Fail));
        assert!(deaf(&st).is_empty(), "the server has not answered, and a phone keeps no such record");
        shield(&mut st, 1, json!({"logins": {"sources": []}}));
        assert_eq!(deaf(&st), [1]);
    }

    #[test]
    fn the_local_network_is_yellow_and_named() {
        let mut st = state();
        st.apply(Event::Msg(1, Msg::Sys(Sys { nets: vec![Iface { addrs: vec!["192.168.1.7/24".into()], ..Default::default() }], ..Default::default() })));
        let knock = |ip: &str, last: u64| json!({"ip": ip, "ports": [{"port": 22000, "count": 1}], "last": last});
        shield(&mut st, 0, json!({
            "devices": [{"ip": "192.168.1.89", "name": "printer"}],
            "knocks": {"logged": true, "sources": [knock("192.168.1.7", 3), knock("192.168.1.89", 2), knock("fe80:0000:0000:0000:0000:0000:0000:0001", 1)]},
        }));
        let list = outside(&st);
        assert_eq!(list.iter().map(|o| (o.who.as_str(), o.ip.as_str(), o.role())).collect::<Vec<_>>(), [("server", "192.168.1.7", Role::Warn), ("printer", "192.168.1.89", Role::Warn), ("", "fe80::1", Role::Warn)]);
    }

    #[test]
    fn inside_says_who_failed_at_what() {
        let mut st = state();
        let log = |m: &str| json!({"service": "systemd", "command": "x", "status": "success", "log": m});
        rec(&mut st, 1, "login", 90.0, log("riley : 3 incorrect password attempts ; TTY=pts/3 ; PWD=/ ; USER=root ; COMMAND=/run/current-system/sw/bin/nixos-rebuild switch"));
        rec(&mut st, 1, "login", 80.0, log("riley : TTY=pts/3 ; PWD=/ ; USER=root ; COMMAND=/run/current-system/sw/bin/true"));
        rec(&mut st, 1, "login", 75.0, log("riley : a password is required ; TTY=unknown ; PWD=/ ; USER=root ; COMMAND=list"));
        rec(&mut st, 1, "login", 70.0, log("Connection closed by authenticating user riley 100.64.0.11 port 5 [preauth]"));
        rec(&mut st, 1, "login", 65.0, log("Connection closed by 100.64.0.11 port 5 [preauth]"));
        rec(&mut st, 1, "login", 60.0, log("Invalid user admin from 203.0.113.9 port 7"));
        rec(&mut st, 0, "password", 50.0, json!({"service": "security-manager", "command": "password", "status": "fail", "name": "sam", "data": "via=sudo program=sudo", "log": "Wrong password for sam at a sudo prompt (at 14:03)"}));
        for ago in [40.0, 30.0, 20.0] {
            rec(&mut st, 2, "root", ago, json!({"service": "magisk", "command": "su", "status": "fail", "name": "some app"}));
        }
        st.events();
        let got: Vec<(usize, String, String, usize)> = inside(&st).into_iter().map(|x| (x.host, x.who, x.what, x.times)).collect();
        let want = |h: usize, who: &str, what: &str, n: usize| (h, who.to_string(), what.to_string(), n);
        assert_eq!(got, [
            want(2, "some app", "Magisk refused it root", 3),
            want(0, "sam", "wrong password for sudo (at 14:03)", 1),
            want(1, "riley", "SSH login refused, from laptop", 1),
            want(1, "riley", "sudo refused nixos-rebuild, 3 wrong passwords", 1),
        ]);
    }
}
