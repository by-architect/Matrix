// A panel needs just one switch. Keep one read-only link to the requested
// device, without starting the full fleet or polling every Android setting.
use std::io::{self, BufRead, BufReader, Write};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde_json::json;

use crate::{actions, agent, config, hub};

// Each line on stdin requests one reading. EOF closes the remote loop too.
// Like android.sh, use Android's own mount namespace when available.
const ANDROID: &str = r#"
if su -mm -c true </dev/null >/dev/null 2>&1; then SU='su -mm'; else SU=su; fi
while read -r tick; do
    state=$(timeout 5 $SU -c 'settings get system screen_off_timeout' </dev/null 2>/dev/null) || state=
    printf '%s\n' "$state"
done"#;

const DESKTOP: &str = r#"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
while read -r tick; do
    state=$(timeout 5 dms ipc call inhibit status </dev/null 2>/dev/null) || state=
    printf '%s\n' "$state"
done"#;

fn target(fleet: &config::Fleet, name: &str) -> Option<usize> {
    let i = fleet.by_name(name)?;
    let dev = &fleet.devices[i];
    (fleet.may_reach(0, i) && (dev.nixos || dev.platform == "android")).then_some(i)
}

pub fn stream(name: &str, demo: bool) -> io::Result<()> {
    let fleet = if demo { crate::demo::fleet() } else { config::Fleet::load() };
    let i = target(&fleet, name).ok_or_else(|| io::Error::other("unknown or unreachable device"))?;
    let dev = &fleet.devices[i];
    let android = dev.platform == "android";
    let mut out = io::stdout().lock();
    let report = |state: Option<bool>| json!({"host": dev.name, "caffeine": state});
    if demo {
        return writeln!(out, "{}", report((android || dev.local).then_some(true)));
    }
    let script = if android { ANDROID } else { DESKTOP };
    let mut cmd = if dev.local {
        let mut cmd = Command::new("sh");
        cmd.envs(agent::actions::session_env(&agent::Ctx::detect())).args(["-c", script]);
        cmd
    } else {
        // The login shell may be fish. Run the fixed probe in POSIX sh.
        let mut cmd = hub::ssh_base(dev);
        cmd.arg(format!("sh -c '{}'", script.replace('\'', "'\\''")));
        cmd
    };
    let mut child = cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let mut input = child.stdin.take().unwrap();
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    while writeln!(input, "status").is_ok() {
        let Some(Ok(line)) = lines.next() else { break };
        let state = if android { actions::android_caffeine(&line) } else { agent::actions::caffeine(&line) };
        if writeln!(out, "{}", report(state)).and_then(|_| out.flush()).is_err() {
            break;
        }
        std::thread::sleep(Duration::from_secs(8));
    }
    drop(input);
    child.wait().map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_reachable_devices_in_the_registry() {
        let mut fleet = crate::demo::fleet();
        assert_eq!(target(&fleet, "nebuchadnezzar"), Some(0));
        assert_eq!(target(&fleet, "logos"), Some(2));
        assert_eq!(target(&fleet, "unknown"), None);
        fleet.devices[0].reaches = Some(vec![]);
        assert_eq!(target(&fleet, "logos"), None);
    }

    #[test]
    fn unrecognized_replies_never_light_the_badge() {
        assert_eq!(agent::actions::caffeine("Idle inhibit is enabled indefinitely"), Some(true));
        assert_eq!(agent::actions::caffeine("Idle inhibit is enabled for 2 more minutes"), Some(true));
        assert_eq!(agent::actions::caffeine("Idle inhibit is disabled"), Some(false));
        assert_eq!(agent::actions::caffeine("service not enabled"), None);
        assert_eq!(actions::android_caffeine("2147483647"), Some(true));
        assert_eq!(actions::android_caffeine("86400000"), Some(true));
        assert_eq!(actions::android_caffeine("30000"), Some(false));
        assert_eq!(actions::android_caffeine("null"), None);
    }
}
