// services — what the Machines tab calls each service, and what it does in a
// few plain words.
//
// A unit is named after the module that made it
// (matrix-security-manager-network-device-watch). The screen names it by its
// area and its job (security-watch-devices), so the list sorts into areas
// and a name says enough on its own. Only the screen's words change:
// systemd, `matrix log` and the scripts keep the units' names, which the
// list shows too when it fills the screen.
//
// A new service needs a line in KNOWN only when its own name does not say
// what it does. Without one it keeps its name, and its systemd description
// says the rest.

use crate::state::unit_words;

/// The unit without matrix- and .service, its name here, and what it does.
const KNOWN: [(&str, &str, &str); 54] = [
    ("auto-clean", "system-auto-clean", "Frees space when the system disk is almost full"),
    ("log-reporter", "system-log-reporter", "Sends chosen log lines to Matrix rooms"),
    ("logger", "system-logger", "Copies chosen system logs into files"),
    ("security-update", "system-security-update", "Installs security fixes as they come out"),
    ("proton-guard", "network-proton-guard", "Blocks direct traffic before Wi-Fi connects"),
    ("proton-refresh", "network-proton-profile", "Loads the Proton WireGuard profile from the vault"),
    ("proton-check", "network-proton-check", "Checks Wi-Fi trust and the Proton handshake"),
    ("proton-autoconnect-on", "network-proton-auto-on", "Enables automatic Proton protection on untrusted Wi-Fi"),
    ("proton-autoconnect-off", "network-proton-auto-off", "Allows direct Wi-Fi when no manual VPN is connected"),
    ("proton-autoconnect-default", "network-proton-auto-default", "Restores the configured Proton auto-connect setting"),
    ("proton-connect", "network-proton-connect", "Connects Proton VPN"),
    ("proton-disconnect", "network-proton-disconnect", "Disconnects Proton VPN"),
    ("tor-check", "system-tor-check", "Repairs Tor's rules while Tor is on"),
    ("tor-route", "system-tor", "Sends all traffic through Tor while it is on"),
    ("dpi-proxy", "network-dpi-proxy", "Gets blocked sites like Discord past the provider's filter"),
    ("ssh-link", "network-ssh-links", "Keeps SSH and the folders of the other machines connected"),
    ("security-manager-access-watch", "security-watch-logins", "Reports logins and account changes that are not yours"),
    ("security-manager-boot-watch", "security-watch-starts", "Reports every start, wake-up and crash"),
    ("security-manager-build-watch", "security-watch-builds", "Records each new system build"),
    ("security-manager-network-device-watch", "security-watch-devices", "Records every device on the local network"),
    ("security-manager-password-watch", "security-watch-passwords", "Reports every wrong password"),
    ("security-notify", "security-popups", "Shows security alerts from every machine on this desktop"),
    ("fct-watch", "files-watch-changes", "Records files changed by any program"),
    ("btrfs-balance", "storage-btrfs-balance", "Tidies the btrfs disks in small steps"),
    ("drive-keep-awake", "storage-keep-awake", "Keeps the USB drives from falling asleep"),
    ("storage-notify", "storage-popups", "Shows a popup when a disk on any machine runs low"),
    ("storage-watch", "storage-watch-space", "Records how full every disk is"),
    ("snapcast-source", "sound-send", "Sends this machine's sound to the others"),
    ("snapclient", "sound-receive", "Plays another machine's sound here"),
    ("snapserver-watchdog", "sound-send-check", "Restarts the sound server when it stops answering"),
    ("sync-backup-notify", "sync-popups", "Shows a popup when a sync or backup finishes or fails"),
    ("syncthing-log-tailer", "sync-syncthing-log", "Records what Syncthing moves"),
    ("qute-route", "browser-vpn-tor", "Sends each qutebrowser tab out directly, by VPN or by Tor"),
    ("openshell-certificate", "shell-certificate", "Fetches the certificate that opens the shell server"),
    ("openshell-network", "shell-internet", "Lets the project shells reach the internet"),
    ("openshell-project-credentials", "shell-logins", "Refreshes the project shells' logins from the vault"),
    ("openshell-proxy", "shell-ai-proxy", "Passes the project shells' AI requests to the server"),
    ("project-shell-image", "shell-image", "Loads the image the project shells start from"),
    ("server-openshell-setup", "shell-setup", "Gets the shell server ready"),
    ("synapse-mail", "shell-mail-link", "Connects the project shell to your mail"),
    ("nextcloud-tasks", "shell-tasks-link", "Connects the project shell to your Nextcloud tasks"),
    ("server-t3code-forward", "server-t3code-link", "Opens T3 Code to your other machines"),
    // A phone's, which Nixup names.
    ("sshd", "network-ssh", "Lets your machines log in"),
    ("sshd-storage", "network-ssh-sd-card", "Restarts SSH when an SD card appears, so logins see it"),
    ("tailnet-routes", "network-tailnet-routes", "Lets the phone's apps reach your other machines"),
    ("tailscaled", "network-tailscale", "The private network between your machines"),
    ("tailscaled-up", "network-tailscale-login", "Logs in to the private network"),
    ("boot-watch", "security-watch-starts", "Reports every start of the phone"),
    ("password-watch", "security-watch-pins", "Reports wrong PINs and unknown fingerprints"),
    ("daily-reboot", "system-daily-restart", "Restarts the phone once a day"),
    ("mpd", "sound-music", "Plays the phone's music"),
    ("sms-bridge", "messages-sms", "Brings the phone's texts into Matrix"),
    ("syncthing", "sync-syncthing", "Shares folders between your machines"),
    ("web-share", "network-web-share", "Shares files over the browser"),
];

/// Units made many at a time: how their names start, and how they do here.
const FAMILIES: [(&str, &str); 7] = [
    ("docker-matrix-server-", "server-"),
    ("docker-matrix-", "server-"),
    ("openshell-shell-", "shell-"),
    ("inotify-", "files-"),
    ("openvpn@", "network-vpn "),
    ("drive-", "storage-"),
    ("storage-manager-", ""),
];

fn known(words: &str) -> Option<&'static (&'static str, &'static str, &'static str)> {
    KNOWN.iter().find(|k| k.0 == words)
}

/// matrix-tor-route.service -> system-tor. Takes a unit's name, with or
/// without matrix- and .service.
pub fn name(unit: &str) -> String {
    let words = unit_words(unit);
    if let Some(k) = known(&words) {
        return k.1.to_string();
    }
    match FAMILIES.iter().find_map(|(from, to)| words.strip_prefix(from).map(|rest| format!("{to}{rest}"))) {
        Some(n) => n,
        None => words,
    }
}

/// What a service does: the words above, else its systemd description.
pub fn about(unit: &str, desc: &str) -> String {
    let words = unit_words(unit);
    if let Some(k) = known(&words) {
        return k.2.to_string();
    }
    // A container's unit has only its own name for a description.
    if desc.is_empty() || desc.trim_end_matches(".service") == unit.trim_end_matches(".service") {
        return if words.starts_with("docker-") { "An app in a container".into() } else { String::new() };
    }
    desc.strip_prefix(&format!("{words}: ")).unwrap_or(desc).trim_end_matches('.').to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_start_with_their_area() {
        for (unit, want) in [
            ("matrix-auto-clean.service", "system-auto-clean"),
            ("matrix-tor-route.service", "system-tor"),
            ("matrix-security-manager-network-device-watch.service", "security-watch-devices"),
            ("docker-matrix-server-nextcloud.service", "server-nextcloud"),
            ("matrix-server-synapse-rss.service", "server-synapse-rss"),
            ("matrix-openshell-shell-project-manager.service", "shell-project-manager"),
            ("matrix-inotify-downloads-to-clipboard.service", "files-downloads-to-clipboard"),
            ("matrix-openvpn@work.service", "network-vpn work"),
            // The ones that read well already.
            ("matrix-sync-backup-manager-watch-music-to-mjolnir.service", "sync watch music-to-mjolnir"),
            ("matrix-sync-backup-manager-backup-documents.service", "backup documents"),
            ("vdirsyncer-sync.service", "vdirsyncer-sync"),
        ] {
            assert_eq!(name(unit), want);
        }
        // The process list has the words already.
        assert_eq!(name("fct-watch"), "files-watch-changes");
    }

    #[test]
    fn the_list_is_short_and_plain() {
        const AREAS: [&str; 10] = ["system", "network", "security", "files", "storage", "sound", "sync", "browser", "shell", "server"];
        for (k, (unit, name, about)) in KNOWN.iter().enumerate() {
            let area = name.split('-').next().unwrap_or("");
            assert!(AREAS.contains(&area) || area == "messages", "{name} has no area");
            assert!(about.chars().count() <= 60 && !about.ends_with('.'), "{unit}: {about}");
            assert!(!KNOWN[..k].iter().any(|o| o.0 == *unit), "{unit} is listed twice");
        }
    }

    #[test]
    fn an_unknown_service_says_what_systemd_says() {
        assert_eq!(about("matrix-new-thing.service", "new-thing: does something new."), "does something new");
        assert_eq!(about("docker-matrix-server-x.service", "docker-matrix-server-x.service"), "An app in a container");
        assert_eq!(about("matrix-logger.service", "matrix-logger: file copies"), "Copies chosen system logs into files");
    }
}
