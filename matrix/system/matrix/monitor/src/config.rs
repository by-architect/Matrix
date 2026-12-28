// config — which machines there are, and how to reach them.
//
// `matrix monitor` hands over the registries the matrix command already
// has baked in (see cmd_monitor in matrix-script.nix), so the monitor and
// every other matrix view agree on the hosts, their addresses and where
// each log lives:
//
//   MATRIX_HOSTS_JSON      the NixOS hosts this flake builds
//   MATRIX_DEVICES_JSON    every device with a secrets entry, the phone too
//   MATRIX_LOG_PATHS_JSON  [{ name, path, host }] for `matrix log <name>`
//   MATRIX_CURRENT_HOST    this machine's name
//   MATRIX_SELF            the matrix command, for health/security/sync

use serde_json::Value;

#[derive(Clone, Debug)]
pub struct Device {
    pub name: String,
    pub ip: String,
    pub port: u16,
    pub user: String,
    /// A NixOS host of this flake: it has the full agent. Anything else
    /// (the phone) gets the basic one.
    pub nixos: bool,
    /// The machine the monitor runs on: read directly, no SSH.
    pub local: bool,
    /// "android" for a phone (matrix.machine.system = "android" in its host file),
    /// which gets the Android agent; anything else is "linux".
    pub platform: String,
    /// The machines it may reach (matrix.machine.access in its host file).
    /// None when the registry does not say: then it is taken to reach all.
    pub reaches: Option<Vec<String>>,
}

#[derive(Clone, Debug)]
pub struct Fleet {
    pub devices: Vec<Device>,
}

fn read_json(var: &str) -> Option<Value> {
    let path = std::env::var(var).ok()?;
    let text = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&text).ok()
}

pub fn current_host() -> String {
    if let Ok(h) = std::env::var("MATRIX_CURRENT_HOST") {
        if !h.is_empty() {
            return h;
        }
    }
    std::fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|_| "localhost".into())
}

pub fn matrix_bin() -> String {
    if let Ok(p) = std::env::var("MATRIX_SELF") {
        if !p.is_empty() && std::path::Path::new(&p).exists() {
            return p;
        }
    }
    for p in ["/run/current-system/sw/bin/matrix"] {
        if std::path::Path::new(p).exists() {
            return p.to_string();
        }
    }
    "matrix".into()
}

impl Fleet {
    pub fn load() -> Fleet {
        let current = current_host();
        let nixos: Vec<String> = read_json("MATRIX_HOSTS_JSON")
            .and_then(|v| v.as_array().cloned())
            .unwrap_or_default()
            .iter()
            .filter_map(|h| h.get("hostName").and_then(|n| n.as_str()).map(String::from))
            .collect();

        let mut devices: Vec<Device> = read_json("MATRIX_DEVICES_JSON")
            .or_else(|| read_json("MATRIX_HOSTS_JSON"))
            .and_then(|v| v.as_array().cloned())
            .unwrap_or_default()
            .iter()
            .filter_map(|d| {
                let name = d.get("hostName")?.as_str()?.to_string();
                let ssh = d.get("ssh")?;
                Some(Device {
                    ip: ssh.get("ip").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    port: ssh.get("port").and_then(|v| v.as_u64()).unwrap_or(22) as u16,
                    user: d.get("userName").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    nixos: nixos.contains(&name),
                    local: name == current,
                    platform: d.get("system").and_then(|v| v.as_str()).unwrap_or("linux").to_string(),
                    reaches: d.get("reaches").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()),
                    name,
                })
            })
            .collect();

        // Run by hand with no registries: this machine on its own.
        if !devices.iter().any(|d| d.local) {
            devices.insert(0, Device {
                name: current.clone(),
                ip: "127.0.0.1".into(),
                port: 22,
                user: std::env::var("USER").unwrap_or_default(),
                nixos: true,
                local: true,
                platform: "linux".into(),
                reaches: None,
            });
        }

        // This machine first, then NixOS hosts, then the rest, each in the
        // order the secrets declare them.
        devices.sort_by_key(|d| (!d.local, !d.nixos));
        Fleet { devices }
    }

    /// May machine `from` connect to machine `to`?
    pub fn may_reach(&self, from: usize, to: usize) -> bool {
        from == to || self.devices[from].reaches.as_ref().is_none_or(|r| r.contains(&self.devices[to].name))
    }

    /// The device a tailnet address belongs to.
    pub fn by_ip(&self, ip: &str) -> Option<usize> {
        self.devices.iter().position(|d| !d.ip.is_empty() && d.ip == ip)
    }

    pub fn by_name(&self, name: &str) -> Option<usize> {
        let n = name.trim().to_ascii_lowercase();
        self.devices.iter().position(|d| d.name.to_ascii_lowercase() == n)
    }
}

/// The logs this machine keeps, from MATRIX_LOG_PATHS_JSON: (name, path).
pub fn own_logs(host: &str) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    let Some(v) = read_json("MATRIX_LOG_PATHS_JSON") else { return out };
    for e in v.as_array().cloned().unwrap_or_default() {
        let name = e.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let path = e.get("path").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let h = e.get("host").and_then(|v| v.as_str()).unwrap_or("");
        if name.is_empty() || path.is_empty() || !(h.is_empty() || h == host) {
            continue;
        }
        // The first entry for a name wins, like log_path_for in the CLI.
        if out.iter().any(|(n, p)| n == &name || p == &path) {
            continue;
        }
        out.push((name, path));
    }
    out
}
