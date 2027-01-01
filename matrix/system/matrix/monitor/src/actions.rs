// actions — what the Commands tab can do on each machine: restart it, put it
// to sleep, turn its Wi-Fi, Bluetooth, hotspot or location on and off, dark
// mode, night light, caffeine, do not disturb, record its screen, say where
// it is, and more.
//
// Two lists, one per kind of machine, one line per command: its name, the
// words it is found by, the switch it moves and to where (so the list says
// where the machine is now, and a command that would change nothing stands
// out), what the machine needs to have for it to be listed, whether it asks
// first, and what it runs there.
//
//   a NixOS machine   its own agent (agent/actions.rs) looks at what it has
//                     — NetworkManager, BlueZ, logind, DankMaterialShell and
//                     its ScreenCatcher plugin, Niri, PipeWire, a
//                     backlight, power profiles, the VPN and Tor — answers with the
//                     commands it has and where each switch is, and runs one
//                     when asked by its name: sh, as the user the agent runs
//                     as, in that user's desktop session. Nothing but these
//                     names can be asked of it.
//   a phone           the screen sends the commands (hub.rs) and the phone's
//                     agent runs them as root, in Android's own view: svc,
//                     cmd, settings, input, screenrecord. Where its switches
//                     are comes from Android's settings (android.sh, "state").
//
// The Android lines were checked against Android 16's own help on the phone.
// Two have no shell command behind them and go around it: the hotspot asks
// Android's tethering service directly (`cmd wifi start-softap` makes a
// hotspot that shares no mobile data, and there is no `cmd tethering`), then
// looks whether it came up; the flashlight lights the camera's LED through
// the kernel.

use std::collections::{HashMap, HashSet};

use serde_json::{Value, json};

use crate::proto::Reply;
use crate::util;

/// Whether a command asks before it runs, and why.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Risk {
    /// It runs at once.
    #[default]
    None,
    /// It asks first: a key press does not take it back.
    Ask,
    /// It asks first: the machine may drop off the monitor (its network goes).
    Cut,
    /// It asks first: the machine goes down, restarts or sleeps.
    Power,
}

impl Risk {
    pub fn word(self) -> &'static str {
        match self {
            Risk::None => "",
            Risk::Ask => "ask",
            Risk::Cut => "cut",
            Risk::Power => "power",
        }
    }

    pub fn parse(s: &str) -> Risk {
        match s {
            "ask" => Risk::Ask,
            "cut" => Risk::Cut,
            "power" => Risk::Power,
            _ => Risk::None,
        }
    }
}

/// One command of a list.
#[derive(Clone, Copy, Debug)]
pub struct Def {
    /// What the screen asks for: `act <id>`.
    pub id: &'static str,
    pub title: &'static str,
    pub group: &'static str,
    /// Other words it is found by.
    pub words: &'static str,
    /// The switch it moves ("wifi") and where to ("on"): the list shows
    /// where the machine is now and dims a command that would change
    /// nothing. A level with nowhere to go (brightness) is only shown.
    pub feature: &'static str,
    pub sets: &'static str,
    /// What the machine must have for it to be listed: a name its agent
    /// finds (agent/actions.rs, android_now below); empty for always.
    pub needs: &'static str,
    pub risk: Risk,
    /// What it does, in a sentence.
    pub info: &'static str,
    /// What runs: sh on a NixOS machine (after LINUX_PRELUDE), sh as root
    /// on a phone.
    pub run: &'static str,
}

const fn c(id: &'static str, title: &'static str, group: &'static str, needs: &'static str, run: &'static str) -> Def {
    Def { id, title, group, words: "", feature: "", sets: "", needs, risk: Risk::None, info: "", run }
}

impl Def {
    const fn words(mut self, words: &'static str) -> Def {
        self.words = words;
        self
    }

    const fn sets(mut self, feature: &'static str, to: &'static str) -> Def {
        self.feature = feature;
        self.sets = to;
        self
    }

    const fn risk(mut self, risk: Risk) -> Def {
        self.risk = risk;
        self
    }

    const fn info(mut self, info: &'static str) -> Def {
        self.info = info;
        self
    }
}

pub const POWER: &str = "Power";
pub const NETWORK: &str = "Network";
pub const LOCATION: &str = "Location";
pub const SCREEN: &str = "Screen";
pub const SOUND: &str = "Sound";
pub const MEDIA: &str = "Media";
pub const BATTERY: &str = "Battery";
pub const DEBUGGING: &str = "Debugging";
pub const SYSTEM: &str = "System";

/// The order the groups are listed in.
const GROUPS: [&str; 9] = [POWER, NETWORK, LOCATION, SCREEN, SOUND, MEDIA, BATTERY, DEBUGGING, SYSTEM];

pub fn group_rank(group: &str) -> usize {
    GROUPS.iter().position(|g| *g == group).unwrap_or(GROUPS.len())
}

// --- a NixOS machine -----------------------------------------------------------------

/// What every NixOS command starts with: its errors go into the answer too,
/// and the helpers the lines below use.
pub const LINUX_PRELUDE: &str = r#"exec 2>&1
# can <CanReboot|CanPowerOff|CanSuspend|CanHibernate>: whether logind lets
# this user do it here; said in words when it does not.
can() {
  a=$(busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager "$1" 2> /dev/null)
  case $a in
    *'"yes"'*) return 0 ;;
    *'"challenge"'*) echo "logind wants a password for this here: over SSH, a polkit rule has to allow it (the agent-host module adds one)" ;;
    *'"na"'*) echo "this machine cannot do that" ;;
    *) echo "logind does not allow it: ${a:-no answer}" ;;
  esac
  return 1
}
# later <command…>: in 3 seconds, in a session of its own, so this answer
# gets back over SSH before the machine goes.
later() {
  if command -v setsid > /dev/null 2>&1; then
    setsid sh -c "sleep 3; $*" > /dev/null 2>&1 < /dev/null &
  else
    (sleep 3; "$@") > /dev/null 2>&1 < /dev/null &
  fi
  echo "in 3 seconds"
}
# shell <target> <function> …: DankMaterialShell's own commands.
shell() { dms ipc call "$@"; }
# said <command…>: run it, and fail when it says it failed (bluetoothctl
# answers 0 either way).
said() {
  out=$("$@" 2>&1)
  code=$?
  printf '%s\n' "$out"
  case $out in *[Ff]ailed* | *rror*) return 1 ;; esac
  return $code
}
"#;

const L_HOTSPOT_ON: &str = r#"ssid="$(cat /proc/sys/kernel/hostname)-hotspot"
nmcli device wifi hotspot con-name matrix-hotspot ssid "$ssid" > /dev/null || exit 1
echo "the hotspot \"$ssid\" is on; its password: $(nmcli -s -g 802-11-wireless-security.psk connection show matrix-hotspot)""#;

const L_SCREENSHOT: &str = r#"d="$HOME/Pictures/Screenshots"
mkdir -p "$d"
f="$d/matrix-$(date +%Y-%m-%d_%H-%M-%S).png"
grim "$f" && echo "saved $f""#;

/// Every command a NixOS machine can have; each is listed where the machine
/// has what it needs (agent/actions.rs). Two with the same title are one
/// command done two ways: the first the machine can do is listed.
pub static LINUX: &[Def] = &[
    // Power
    c("reboot", "Restart", POWER, "logind:CanReboot", "can CanReboot && later systemctl reboot")
        .words("reboot")
        .risk(Risk::Power)
        .info("Restarts the machine: it is back on the screen once it has booted."),
    c("shutdown", "Shut down", POWER, "logind:CanPowerOff", "can CanPowerOff && later systemctl poweroff")
        .words("power off poweroff halt")
        .risk(Risk::Power)
        .info("Powers the machine off: it stays off until someone turns it on."),
    c("sleep", "Sleep", POWER, "logind:CanSuspend", "can CanSuspend && later systemctl suspend")
        .words("suspend standby")
        .risk(Risk::Power)
        .info("Suspends it to memory: a key, the lid or its power button wakes it — the network does not."),
    c("hibernate", "Hibernate", POWER, "logind:CanHibernate", "can CanHibernate && later systemctl hibernate")
        .words("suspend to disk")
        .risk(Risk::Power)
        .info("Saves its memory to disk and powers off: it comes back where it was."),
    c("lock", "Lock the screen", POWER, "dms", "shell lock lock")
        .words("lock screen")
        .info("Locks the desktop: everything keeps running behind the lock screen."),
    c("logout", "Log out", POWER, "niri", "niri msg action quit --skip-confirmation")
        .words("exit sign out session niri")
        .risk(Risk::Ask)
        .info("Ends the desktop session: every window closes, and what was not saved is lost."),
    // Network
    c("wifi-on", "Wi-Fi on", NETWORK, "wifi", "nmcli radio wifi on")
        .sets("wifi", "on")
        .words("wifi wlan wireless")
        .info("Turns Wi-Fi on: it joins a network it knows by itself."),
    c("wifi-off", "Wi-Fi off", NETWORK, "wifi", "nmcli radio wifi off")
        .sets("wifi", "off")
        .words("wifi wlan wireless")
        .risk(Risk::Cut)
        .info("Turns Wi-Fi off: reached over Wi-Fi, the machine drops off the monitor."),
    c("mobile-data-on", "Mobile data on", NETWORK, "wwan", "nmcli radio wwan on")
        .sets("mobile-data", "on")
        .words("wwan modem cellular lte sim")
        .info("Turns the mobile broadband modem on."),
    c("mobile-data-off", "Mobile data off", NETWORK, "wwan", "nmcli radio wwan off")
        .sets("mobile-data", "off")
        .words("wwan modem cellular lte sim")
        .risk(Risk::Cut)
        .info("Turns the mobile broadband modem off: reached over it, the machine drops off the monitor."),
    c("airplane-on", "Airplane mode on", NETWORK, "wifi", "nmcli radio all off && { bluetoothctl power off > /dev/null 2>&1; echo 'Wi-Fi, mobile broadband and Bluetooth are off'; }")
        .sets("airplane", "on")
        .words("plane flight mode radios offline")
        .risk(Risk::Cut)
        .info("Turns every radio off — Wi-Fi, mobile broadband, Bluetooth: without a cable, the machine drops off the monitor."),
    c("airplane-off", "Airplane mode off", NETWORK, "wifi", "nmcli radio all on && echo 'Wi-Fi and mobile broadband are on; Bluetooth stays as it is'")
        .sets("airplane", "off")
        .words("plane flight mode radios")
        .info("Turns Wi-Fi and mobile broadband back on; Bluetooth stays as it is."),
    c("hotspot-on", "Hotspot on", NETWORK, "wifi", L_HOTSPOT_ON)
        .sets("hotspot", "on")
        .words("tether share internet access point ap")
        .risk(Risk::Cut)
        .info("Makes a Wi-Fi hotspot named after the machine and says its password: its Wi-Fi leaves the network it is on to do it."),
    c("hotspot-off", "Hotspot off", NETWORK, "wifi", "nmcli connection down matrix-hotspot")
        .sets("hotspot", "off")
        .words("tether share internet access point ap")
        .info("Stops the hotspot: Wi-Fi joins a network it knows again."),
    c("bluetooth-on", "Bluetooth on", NETWORK, "bluetooth", "rfkill unblock bluetooth > /dev/null 2>&1; said bluetoothctl power on")
        .sets("bluetooth", "on")
        .words("bt headphones")
        .info("Turns Bluetooth on: devices paired before connect by themselves."),
    c("bluetooth-off", "Bluetooth off", NETWORK, "bluetooth", "said bluetoothctl power off")
        .sets("bluetooth", "off")
        .words("bt headphones")
        .info("Turns Bluetooth off: headphones and other devices disconnect."),
    c("tor-on", "Tor for everything on", NETWORK, "tor", r#""$MATRIX" security shield tor on"#)
        .sets("tor", "on")
        .words("onion anonymous privacy")
        .risk(Risk::Ask)
        .info("Sends everything but the tailnet and the local networks through Tor, now and at every start (matrix security shield tor on)."),
    c("tor-off", "Tor for everything off", NETWORK, "tor", r#""$MATRIX" security shield tor off"#)
        .sets("tor", "off")
        .words("onion anonymous privacy direct")
        .risk(Risk::Ask)
        .info("Back to the direct way (matrix security shield tor off)."),
    c("tor-first", "Tor before the VPN", NETWORK, "tor", r#""$MATRIX" security shield tor first"#)
        .words("onion order chain vpn")
        .info("This machine → Tor → VPN → internet: the VPN connects through Tor, with its TCP servers only (matrix security shield tor first)."),
    c("tor-last", "Tor after the VPN", NETWORK, "tor", r#""$MATRIX" security shield tor last"#)
        .words("onion order chain vpn")
        .info("This machine → VPN → Tor → internet: Tor connects through the VPN (matrix security shield tor last)."),
    c("vpn-auto-on", "VPN auto-connect on", NETWORK, "vpn-auto", r#""$MATRIX" security shield vpn autoconnect on"#)
        .sets("vpn-auto", "on")
        .words("proton wireguard automatic autoconnect wifi")
        .risk(Risk::Cut)
        .info("Connect Proton on untrusted Wi-Fi now and after reboot. Block direct traffic on those networks."),
    c("vpn-auto-off", "VPN auto-connect off", NETWORK, "vpn-auto", r#""$MATRIX" security shield vpn autoconnect off"#)
        .sets("vpn-auto", "off")
        .words("proton wireguard automatic autoconnect wifi direct")
        .risk(Risk::Cut)
        .info("Stop automatic Proton connections and allow direct traffic on untrusted Wi-Fi, even after reboot. Manual connections stay on."),
    c("vpn-up", "VPN connect", NETWORK, "proton", r#""$MATRIX" security shield vpn connect"#)
        .sets("vpn", "on")
        .words("proton wireguard tunnel")
        .risk(Risk::Cut)
        .info("Connect Proton VPN on this machine, including on trusted networks, until disconnect or reboot."),
    c("vpn-down", "VPN disconnect", NETWORK, "vpn", r#""$MATRIX" security shield vpn down"#)
        .sets("vpn", "off")
        .words("proton wireguard openvpn tunnel")
        .risk(Risk::Cut)
        .info("Disconnect the VPN. With automatic Proton protection, untrusted Wi-Fi stays blocked until reconnect or a network change."),
    // Location
    c("location", "Get location", LOCATION, "curl", "curl -fsS --max-time 10 -H 'Accept: application/json' https://ipinfo.io/json")
        .words("where position gps map ip city")
        .info("Where the machine is, roughly: from its public address (ipinfo.io), so the city, not the street."),
    // Screen
    c("dark-on", "Dark mode on", SCREEN, "dms", "shell theme dark")
        .sets("dark", "on")
        .words("theme night")
        .info("Switches the desktop's theme to dark."),
    c("dark-off", "Dark mode off (light)", SCREEN, "dms", "shell theme light")
        .sets("dark", "off")
        .words("light theme day")
        .info("Switches the desktop's theme to light."),
    c("nightlight-on", "Night light on", SCREEN, "dms", "shell night enable")
        .sets("nightlight", "on")
        .words("warm blue light filter redshift night mode")
        .info("Warms the screen's colors, easier on the eyes at night."),
    c("nightlight-off", "Night light off", SCREEN, "dms", "shell night disable")
        .sets("nightlight", "off")
        .words("warm blue light filter redshift night mode")
        .info("Back to the screen's own colors."),
    c("caffeine-on", "Caffeine on", SCREEN, "dms", "shell inhibit enable")
        .sets("caffeine", "on")
        .words("keep awake stay on idle inhibit")
        .info("Keeps the screen on and the machine awake while nobody touches it."),
    c("caffeine-off", "Caffeine off", SCREEN, "dms", "shell inhibit disable")
        .sets("caffeine", "off")
        .words("keep awake stay on idle inhibit")
        .info("The screen locks and turns off when idle again."),
    c("screen-on", "Screen on", SCREEN, "niri", "niri msg action power-on-monitors")
        .sets("screen", "on")
        .words("display monitor wake dpms")
        .info("Turns the display back on."),
    c("screen-off", "Screen off", SCREEN, "niri", "niri msg action power-off-monitors")
        .sets("screen", "off")
        .words("display monitor blank dpms")
        .info("Turns the display off: a key or the mouse turns it back on."),
    c("brightness-up", "Brightness up", SCREEN, "backlight", "brightnessctl -m set 10%+")
        .sets("brightness", "")
        .words("screen light brighter")
        .info("One step brighter."),
    c("brightness-down", "Brightness down", SCREEN, "backlight", "brightnessctl -m set 10%-")
        .sets("brightness", "")
        .words("screen light dim darker")
        .info("One step darker."),
    c("screenshot", "Screenshot", SCREEN, "screencatcher", "shell screenCatcher shotFullscreen")
        .words("screen capture picture print")
        .info("The whole screen, as ScreenCatcher is set up: saved in Pictures and copied."),
    c("screenshot-grim", "Screenshot", SCREEN, "grim", L_SCREENSHOT)
        .words("screen capture picture print")
        .info("The whole screen, saved in ~/Pictures/Screenshots."),
    c("record-start", "Screen record start", SCREEN, "screencatcher", "shell screenCatcher recordFullscreen")
        .sets("record", "on")
        .words("record video capture screencast")
        .info("Records the whole screen (ScreenCatcher, with sound as set up there): it is saved when stopped."),
    c("record-stop", "Screen record stop", SCREEN, "screencatcher", "shell screenCatcher stop")
        .sets("record", "off")
        .words("record video capture screencast")
        .info("Stops the screen recording and saves it."),
    // Sound
    c("dnd-on", "Do not disturb on", SOUND, "dms", "shell notifications enableDoNotDisturbIndefinitely")
        .sets("dnd", "on")
        .words("dnd silent quiet notifications zen")
        .info("Notifications stop popping up until it is off again; they still collect."),
    c("dnd-off", "Do not disturb off", SOUND, "dms", "shell notifications disableDoNotDisturb")
        .sets("dnd", "off")
        .words("dnd silent quiet notifications zen")
        .info("Notifications pop up again."),
    c("mute", "Mute", SOUND, "audio", "wpctl set-mute @DEFAULT_AUDIO_SINK@ 1")
        .sets("sound", "off")
        .words("sound off silence speaker volume")
        .info("Silences the speakers (the default output)."),
    c("unmute", "Unmute", SOUND, "audio", "wpctl set-mute @DEFAULT_AUDIO_SINK@ 0")
        .sets("sound", "on")
        .words("sound on speaker volume")
        .info("The speakers play again."),
    c("volume-up", "Volume up", SOUND, "audio", "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 10%+ && wpctl get-volume @DEFAULT_AUDIO_SINK@")
        .sets("volume", "")
        .words("louder sound")
        .info("10% louder."),
    c("volume-down", "Volume down", SOUND, "audio", "wpctl set-volume @DEFAULT_AUDIO_SINK@ 10%- && wpctl get-volume @DEFAULT_AUDIO_SINK@")
        .sets("volume", "")
        .words("quieter sound")
        .info("10% quieter."),
    c("mic-off", "Microphone off", SOUND, "mic", "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ 1")
        .sets("mic", "off")
        .words("mic mute")
        .info("Mutes the microphone (the default input)."),
    c("mic-on", "Microphone on", SOUND, "mic", "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ 0")
        .sets("mic", "on")
        .words("mic unmute")
        .info("The microphone hears again."),
    // Media
    c("play-pause", "Play or pause", MEDIA, "player", "playerctl play-pause")
        .words("music song resume")
        .info("Plays or pauses what plays (any player that says so: browsers, mpd, …)."),
    c("next", "Next track", MEDIA, "player", "playerctl next")
        .words("music song skip")
        .info("Skips to the next track."),
    c("previous", "Previous track", MEDIA, "player", "playerctl previous")
        .words("music song back")
        .info("Goes back a track."),
    // Battery
    c("profile-performance", "Power profile: performance", BATTERY, "profiles", "powerprofilesctl set performance")
        .sets("profile", "performance")
        .words("power mode fast")
        .info("Full speed; it draws more power."),
    c("profile-balanced", "Power profile: balanced", BATTERY, "profiles", "powerprofilesctl set balanced")
        .sets("profile", "balanced")
        .words("power mode")
        .info("The default, between the two."),
    c("profile-saver", "Power profile: power saver", BATTERY, "profiles", "powerprofilesctl set power-saver")
        .sets("profile", "power-saver")
        .words("battery saver low power energy")
        .info("Slower and cooler: the battery lasts longer."),
    // System
    c("restart-bar", "Restart the bar (DankMaterialShell)", SYSTEM, "dms", "systemctl --user restart dms && echo 'the bar starts again'")
        .words("dms shell panel quickshell reload")
        .info("Restarts the bar, notifications and launcher, for when they hang."),
];

// --- a phone ---------------------------------------------------------------------------

/// Restart and the rest: two seconds later, in a session of its own, so the
/// answer gets back first.
const A_REBOOT: &str = "setsid sh -c 'sleep 2; reboot' > /dev/null 2>&1 < /dev/null &\necho 'in 2 seconds'";
const A_SHUTDOWN: &str = "setsid sh -c 'sleep 2; reboot -p' > /dev/null 2>&1 < /dev/null &\necho 'in 2 seconds'";
const A_RECOVERY: &str = "setsid sh -c 'sleep 2; reboot recovery' > /dev/null 2>&1 < /dev/null &\necho 'in 2 seconds'";
const A_BOOTLOADER: &str = "setsid sh -c 'sleep 2; reboot bootloader' > /dev/null 2>&1 < /dev/null &\necho 'in 2 seconds'";

/// The hotspot the way its switch does it: startTethering (call 4 of
/// android.net.ITetheringConnector) for Wi-Fi, without the carrier's check,
/// with the phone's saved hotspot; the 28 bytes are its request (type Wi-Fi,
/// no addresses, exempt, no screen, scope global), the caller root. Then a
/// look whether Android tethers its Wi-Fi now.
const A_HOTSPOT_ON: &str = r#"service call tethering 4 i32 1 i32 28 i32 0 i32 0 i32 0 i32 1 i32 0 i32 1 s16 root i32 -1 null > /dev/null
for i in 1 2 3 4 5 6 7 8 9 10; do
  sleep 1
  if dumpsys tethering | grep -qE '^ *(wlan|softap|ap_br_wlan|ap_br_softap)[0-9]+ - TetheredState'; then
    echo "the hotspot is on, with the phone's own name and password"
    exit 0
  fi
done
echo 'Android did not start the hotspot'
exit 1"#;

/// stopTethering (call 5) for Wi-Fi, and a look that it stopped.
const A_HOTSPOT_OFF: &str = r#"service call tethering 5 i32 0 s16 root i32 -1 null > /dev/null
for i in 1 2 3 4 5; do
  sleep 1
  if ! dumpsys tethering | grep -qE '^ *(wlan|softap|ap_br_wlan|ap_br_softap)[0-9]+ - TetheredState'; then
    echo 'the hotspot is off'
    exit 0
  fi
done
echo 'Android did not stop the hotspot'
exit 1"#;

/// What android_location reads: the phone's uptime, every location Android
/// knows, and whether location is on.
const A_LOCATION: &str = r#"cat /proc/uptime
dumpsys location | grep -E 'Location\['
echo "enabled=$(cmd location is-location-enabled)""#;

/// Caffeine keeps the screen's own timeout, to put it back.
const A_CAFFEINE_ON: &str = r#"t=$(settings get system screen_off_timeout)
case $t in '' | *[!0-9]*) t=30000 ;; esac
[ "$t" -lt 86400000 ] && echo "$t" > /data/local/tmp/matrix-caffeine
settings put system screen_off_timeout 2147483647 && echo 'the screen stays on'"#;

const A_CAFFEINE_OFF: &str = r#"t=$(cat /data/local/tmp/matrix-caffeine 2> /dev/null)
case $t in '' | *[!0-9]*) t=30000 ;; esac
settings put system screen_off_timeout "$t" && rm -f /data/local/tmp/matrix-caffeine && echo "the screen turns off after $((t / 1000)) seconds again""#;

/// The camera's LED: a "flashlight" LED where the kernel has one, else
/// Qualcomm's torch and the switch that lights it.
const A_TORCH_ON: &str = r#"if [ -e /sys/class/leds/flashlight/brightness ]; then
  echo 255 > /sys/class/leds/flashlight/brightness
else
  for l in /sys/class/leds/led:torch_*; do echo 100 > "$l/brightness"; done
  echo 255 > /sys/class/leds/led:switch_0/brightness
fi && echo 'the flashlight is on'"#;

const A_TORCH_OFF: &str = r#"if [ -e /sys/class/leds/flashlight/brightness ]; then
  echo 0 > /sys/class/leds/flashlight/brightness
else
  echo 0 > /sys/class/leds/led:switch_0/brightness
fi && echo 'the flashlight is off'"#;

const A_SCREENSHOT: &str = r#"d=/storage/emulated/0/Pictures/Screenshots
mkdir -p "$d"
f="$d/Screenshot_$(date +%Y%m%d-%H%M%S)_matrix.png"
screencap -p "$f" && echo "saved $f""#;

const A_RECORD_START: &str = r#"if pidof screenrecord > /dev/null; then echo 'it is recording already'; exit 0; fi
f="/storage/emulated/0/Movies/matrix-$(date +%Y%m%d-%H%M%S).mp4"
setsid screenrecord --time-limit 0 "$f" > /dev/null 2>&1 < /dev/null &
sleep 1
if pidof screenrecord > /dev/null; then echo "recording into $f"; else echo 'screenrecord did not start'; exit 1; fi"#;

const A_RECORD_STOP: &str = r#"if ! pidof screenrecord > /dev/null; then echo 'nothing is recording'; exit 0; fi
pkill -INT screenrecord
sleep 1
echo 'saved in Movies'"#;

/// Every command a phone can have (Nixup's Android, run as root).
pub static ANDROID: &[Def] = &[
    // Power
    c("reboot", "Restart", POWER, "", A_REBOOT)
        .words("reboot")
        .risk(Risk::Power)
        .info("Restarts the phone: it is back on the screen once it has booted and its SSH is up."),
    c("shutdown", "Shut down", POWER, "", A_SHUTDOWN)
        .words("power off poweroff halt")
        .risk(Risk::Power)
        .info("Powers the phone off: it stays off until its power button is held."),
    c("reboot-recovery", "Restart into recovery", POWER, "", A_RECOVERY)
        .words("reboot twrp rom flash")
        .risk(Risk::Power)
        .info("Restarts into recovery, to flash or wipe: the phone is off the monitor until it starts Android again."),
    c("reboot-bootloader", "Restart into the bootloader", POWER, "", A_BOOTLOADER)
        .words("reboot fastboot rom flash")
        .risk(Risk::Power)
        .info("Restarts into the bootloader (fastboot): the phone is off the monitor until it starts Android again."),
    // Network
    c("wifi-on", "Wi-Fi on", NETWORK, "", "svc wifi enable")
        .sets("wifi", "on")
        .words("wifi wlan wireless")
        .info("Turns Wi-Fi on: it joins a network it knows by itself."),
    c("wifi-off", "Wi-Fi off", NETWORK, "", "svc wifi disable")
        .sets("wifi", "off")
        .words("wifi wlan wireless")
        .risk(Risk::Cut)
        .info("Turns Wi-Fi off: with mobile data the phone stays on the monitor, without it it drops off."),
    c("mobile-data-on", "Mobile data on", NETWORK, "mobile", "svc data enable")
        .sets("mobile-data", "on")
        .words("cellular lte 4g 5g sim internet")
        .info("Turns mobile data on."),
    c("mobile-data-off", "Mobile data off", NETWORK, "mobile", "svc data disable")
        .sets("mobile-data", "off")
        .words("cellular lte 4g 5g sim internet")
        .risk(Risk::Cut)
        .info("Turns mobile data off: away from Wi-Fi, the phone drops off the monitor."),
    c("airplane-on", "Airplane mode on", NETWORK, "", "cmd connectivity airplane-mode enable")
        .sets("airplane", "on")
        .words("plane flight mode radios offline")
        .risk(Risk::Cut)
        .info("Turns every radio off: the phone drops off the monitor until airplane mode is turned off on the phone itself."),
    c("airplane-off", "Airplane mode off", NETWORK, "", "cmd connectivity airplane-mode disable")
        .sets("airplane", "off")
        .words("plane flight mode radios")
        .info("The radios come back as they were."),
    c("hotspot-on", "Hotspot on", NETWORK, "", A_HOTSPOT_ON)
        .sets("hotspot", "on")
        .words("tether share internet access point ap")
        .risk(Risk::Cut)
        .info("The phone's own hotspot, with its saved name and password, sharing mobile data: asked of Android's tethering service, then checked. On a Wi-Fi network, the phone may leave it."),
    c("hotspot-off", "Hotspot off", NETWORK, "", A_HOTSPOT_OFF)
        .sets("hotspot", "off")
        .words("tether share internet access point ap")
        .info("Stops the phone's hotspot: what was on it loses its connection."),
    c("bluetooth-on", "Bluetooth on", NETWORK, "", "svc bluetooth enable")
        .sets("bluetooth", "on")
        .words("bt headphones")
        .info("Turns Bluetooth on: devices paired before connect by themselves."),
    c("bluetooth-off", "Bluetooth off", NETWORK, "", "svc bluetooth disable")
        .sets("bluetooth", "off")
        .words("bt headphones")
        .info("Turns Bluetooth off: headphones and watches disconnect."),
    c("data-saver-on", "Data saver on", NETWORK, "", "cmd netpolicy set restrict-background true")
        .sets("data-saver", "on")
        .words("background data limit metered")
        .info("Apps in the background stop using mobile data."),
    c("data-saver-off", "Data saver off", NETWORK, "", "cmd netpolicy set restrict-background false")
        .sets("data-saver", "off")
        .words("background data limit metered")
        .info("Apps may use mobile data in the background again."),
    // Location
    c("location-on", "Location on", LOCATION, "", "cmd location set-location-enabled true")
        .sets("location", "on")
        .words("gps position")
        .info("Turns location on: apps, and Get location, can find where the phone is."),
    c("location-off", "Location off", LOCATION, "", "cmd location set-location-enabled false")
        .sets("location", "off")
        .words("gps position")
        .info("Turns location off."),
    c("location", "Get location", LOCATION, "", A_LOCATION)
        .words("where position gps map find")
        .info("Where the phone last knew it was, from Android's location service: it needs location on."),
    // Screen
    c("screen-on", "Screen on", SCREEN, "", "input keyevent KEYCODE_WAKEUP")
        .sets("screen", "on")
        .words("wake display")
        .info("Wakes the screen (it stays locked)."),
    c("screen-off", "Screen off (sleep)", SCREEN, "", "input keyevent KEYCODE_SLEEP")
        .sets("screen", "off")
        .words("sleep lock display")
        .info("Turns the screen off: the phone locks and keeps running."),
    c("dark-on", "Dark mode on", SCREEN, "", "cmd uimode night yes")
        .sets("dark", "on")
        .words("theme night")
        .info("Switches Android to its dark theme."),
    c("dark-off", "Dark mode off (light)", SCREEN, "", "cmd uimode night no")
        .sets("dark", "off")
        .words("light theme day")
        .info("Switches Android to its light theme."),
    c("nightlight-on", "Night light on", SCREEN, "", "settings put secure night_display_activated 1")
        .sets("nightlight", "on")
        .words("warm blue light filter night mode")
        .info("Warms the screen's colors, easier on the eyes at night."),
    c("nightlight-off", "Night light off", SCREEN, "", "settings put secure night_display_activated 0")
        .sets("nightlight", "off")
        .words("warm blue light filter night mode")
        .info("Back to the screen's own colors."),
    c("caffeine-on", "Caffeine on", SCREEN, "", A_CAFFEINE_ON)
        .sets("caffeine", "on")
        .words("keep awake stay on screen timeout")
        .info("The screen stays on until caffeine is off again: its own timeout is kept, and put back then."),
    c("caffeine-off", "Caffeine off", SCREEN, "", A_CAFFEINE_OFF)
        .sets("caffeine", "off")
        .words("keep awake stay on screen timeout")
        .info("The screen turns off after its own timeout again."),
    c("rotate-on", "Auto-rotate on", SCREEN, "", "settings put system accelerometer_rotation 1")
        .sets("rotate", "on")
        .words("rotation orientation landscape portrait")
        .info("The screen turns with the phone."),
    c("rotate-off", "Auto-rotate off", SCREEN, "", "settings put system accelerometer_rotation 0")
        .sets("rotate", "off")
        .words("rotation orientation landscape portrait")
        .info("The screen stays as it is."),
    c("auto-brightness-on", "Auto brightness on", SCREEN, "", "settings put system screen_brightness_mode 1")
        .sets("auto-brightness", "on")
        .words("adaptive brightness light sensor")
        .info("The brightness follows the light around the phone."),
    c("auto-brightness-off", "Auto brightness off", SCREEN, "", "settings put system screen_brightness_mode 0")
        .sets("auto-brightness", "off")
        .words("adaptive brightness light sensor")
        .info("The brightness stays where it is set."),
    c("brightness-up", "Brightness up", SCREEN, "", "input keyevent KEYCODE_BRIGHTNESS_UP")
        .words("screen light brighter")
        .info("One step brighter."),
    c("brightness-down", "Brightness down", SCREEN, "", "input keyevent KEYCODE_BRIGHTNESS_DOWN")
        .words("screen light dim darker")
        .info("One step darker."),
    c("flashlight-on", "Flashlight on", SCREEN, "torch", A_TORCH_ON)
        .sets("flashlight", "on")
        .words("torch light lamp led")
        .info("Lights the camera's LED, through the kernel."),
    c("flashlight-off", "Flashlight off", SCREEN, "torch", A_TORCH_OFF)
        .sets("flashlight", "off")
        .words("torch light lamp led")
        .info("Puts the camera's LED out."),
    c("screenshot", "Screenshot", SCREEN, "", A_SCREENSHOT)
        .words("screen capture picture")
        .info("The whole screen, saved in Pictures/Screenshots on the phone."),
    c("record-start", "Screen record start", SCREEN, "", A_RECORD_START)
        .sets("record", "on")
        .words("record video capture screencast")
        .info("Records the screen, without sound and without a time limit, into Movies on the phone: it is saved when stopped."),
    c("record-stop", "Screen record stop", SCREEN, "", A_RECORD_STOP)
        .sets("record", "off")
        .words("record video capture screencast")
        .info("Stops the screen recording and saves it."),
    // Sound
    c("dnd-on", "Do not disturb on", SOUND, "", "cmd notification set_dnd on")
        .sets("dnd", "on")
        .words("dnd silent quiet notifications zen")
        .info("Calls and notifications stop making a sound until it is off again."),
    c("dnd-off", "Do not disturb off", SOUND, "", "cmd notification set_dnd off")
        .sets("dnd", "off")
        .words("dnd silent quiet notifications zen")
        .info("Calls and notifications make their sounds again."),
    c("volume-up", "Volume up", SOUND, "", "input keyevent KEYCODE_VOLUME_UP")
        .words("louder sound")
        .info("One step louder, as its volume key does."),
    c("volume-down", "Volume down", SOUND, "", "input keyevent KEYCODE_VOLUME_DOWN")
        .words("quieter sound")
        .info("One step quieter, as its volume key does."),
    c("mute", "Mute or unmute", SOUND, "", "input keyevent KEYCODE_VOLUME_MUTE")
        .words("sound silence speaker")
        .info("Mutes the sound, or brings it back."),
    c("vibrate", "Vibrate (find it)", SOUND, "", "cmd vibrator_manager synced -f oneshot 2000 && echo 'it vibrated for 2 seconds'")
        .words("find ring buzz locate lost")
        .info("Vibrates for two seconds, even in do not disturb: to find it."),
    // Media
    c("play-pause", "Play or pause", MEDIA, "", "input keyevent KEYCODE_MEDIA_PLAY_PAUSE")
        .words("music song resume")
        .info("Plays or pauses what plays on the phone, as a media key does."),
    c("next", "Next track", MEDIA, "", "input keyevent KEYCODE_MEDIA_NEXT")
        .words("music song skip")
        .info("Skips to the next track."),
    c("previous", "Previous track", MEDIA, "", "input keyevent KEYCODE_MEDIA_PREVIOUS")
        .words("music song back")
        .info("Goes back a track."),
    // Battery
    c("saver-on", "Battery saver on", BATTERY, "", "cmd power set-mode 1")
        .sets("saver", "on")
        .words("power save low power energy")
        .info("Android's battery saver: less in the background, the battery lasts longer."),
    c("saver-off", "Battery saver off", BATTERY, "", "cmd power set-mode 0")
        .sets("saver", "off")
        .words("power save low power energy")
        .info("Turns the battery saver off."),
    // Debugging
    c("usb-debugging-on", "USB debugging on", DEBUGGING, "", "settings put global adb_enabled 1")
        .sets("usb-debugging", "on")
        .words("adb developer debug usb")
        .info("Turns adb on (Developer options' USB debugging)."),
    c("usb-debugging-off", "USB debugging off", DEBUGGING, "", "settings put global adb_enabled 0")
        .sets("usb-debugging", "off")
        .words("adb developer debug usb")
        .risk(Risk::Ask)
        .info("Stops adb over USB and the network. The laptop's volume keys still work over SSH."),
    c("wireless-debugging-on", "Wireless debugging on", DEBUGGING, "", "settings put global adb_wifi_enabled 1")
        .sets("wireless-debugging", "on")
        .words("adb wifi wireless pair debug developer")
        .info("Android's wireless debugging (pair in Developer options): it needs Wi-Fi."),
    c("wireless-debugging-off", "Wireless debugging off", DEBUGGING, "", "settings put global adb_wifi_enabled 0")
        .sets("wireless-debugging", "off")
        .words("adb wifi wireless pair debug developer")
        .info("Turns wireless debugging off."),
    c("adb-network-on", "adb over network on (port 5555)", DEBUGGING, "", "setprop service.adb.tcp.port 5555 && stop adbd && start adbd && echo 'adb listens on port 5555'")
        .sets("adb-network", "on")
        .words("adb tcp network debug 5555")
        .info("adb listens on port 5555 too, for `adb connect`."),
    c("adb-network-off", "adb over network off", DEBUGGING, "", "setprop service.adb.tcp.port -1 && stop adbd && start adbd && echo 'adb is on USB only'")
        .sets("adb-network", "off")
        .words("adb tcp network debug 5555")
        .risk(Risk::Ask)
        .info("Stops adb on port 5555. USB debugging stays available."),
];

/// A phone's command by its name.
pub fn android(id: &str) -> Option<&'static Def> {
    ANDROID.iter().find(|d| d.id == id)
}

pub fn android_caffeine(timeout: &str) -> Option<bool> {
    timeout.trim().parse::<u64>().ok().map(|t| t >= 86_400_000)
}

/// Where a phone's switches are, from what android.sh's "state" said (the
/// settings behind them and a few more, as key=value), and what it has.
pub fn android_now(kv: &HashMap<String, String>) -> (HashMap<String, String>, HashSet<String>) {
    let get = |k: &str| kv.get(k).map(|v| v.trim()).unwrap_or("");
    let num = |k: &str| get(k).parse::<i64>().ok();
    let flag = |k: &str| kv.contains_key(k).then(|| get(k) != "0");
    let onoff = |on: Option<bool>| on.map(|on| if on { "on" } else { "off" });
    let mut has: HashSet<String> = HashSet::new();
    let mut now: HashMap<String, String> = HashMap::new();
    let mut put = |feature: &str, at: Option<&str>| {
        if let Some(at) = at {
            now.insert(feature.to_string(), at.to_string());
        }
    };
    put("wifi", onoff(flag("wifi_on")));
    put("bluetooth", onoff(flag("bluetooth_on")));
    put("airplane", onoff(flag("airplane_mode_on")));
    put("dnd", onoff(flag("zen_mode")));
    put("location", onoff(flag("location_mode")));
    put("nightlight", onoff(flag("night_display_activated")));
    put("rotate", onoff(flag("accelerometer_rotation")));
    put("auto-brightness", onoff(flag("screen_brightness_mode")));
    put("saver", onoff(flag("low_power")));
    put("usb-debugging", onoff(flag("adb_enabled")));
    put("wireless-debugging", onoff(flag("adb_wifi_enabled")));
    // Mobile data is a setting per SIM (mobile_data1, …): on when any is.
    let sims: Vec<&String> = kv.keys().filter(|k| k.starts_with("mobile_data")).collect();
    if !sims.is_empty() {
        has.insert("mobile".into());
        put("mobile-data", onoff(Some(sims.iter().any(|k| get(k) == "1"))));
    }
    // 2 is dark, 1 light, anything else Android's own schedule.
    put("dark", match get("ui_night_mode") {
        "2" => Some("on"),
        "1" => Some("off"),
        "" => None,
        _ => Some("auto"),
    });
    put("caffeine", onoff(android_caffeine(get("screen_off_timeout"))));
    put("adb-network", onoff(kv.contains_key("adb_tcp_port").then(|| num("adb_tcp_port").unwrap_or(0) > 0)));
    put("hotspot", onoff(num("hotspot").map(|n| n > 0)));
    let saver = get("data_saver").to_lowercase();
    put("data-saver", onoff(if saver.contains("enabled") { Some(true) } else if saver.contains("disabled") { Some(false) } else { None }));
    let screen = get("screen");
    put("screen", onoff(if screen.contains("Awake") { Some(true) } else if screen.contains("Asleep") || screen.contains("Dozing") { Some(false) } else { None }));
    put("record", onoff(kv.contains_key("recording").then(|| !get("recording").is_empty())));
    if kv.contains_key("torch") {
        has.insert("torch".into());
        put("flashlight", onoff(Some(num("torch").unwrap_or(0) > 0)));
    }
    (now, has)
}

/// A phone's answer to `actions`.
pub fn android_listing(kv: &HashMap<String, String>) -> Value {
    let (now, has) = android_now(kv);
    listing(ANDROID, &|n| has.contains(n), &now, &HashMap::new(), "root")
}

/// A phone's reply to `act <name>` as its agent sent it (what the commands
/// printed, and how they ended), made into what the screen shows: a failure
/// says its last line, and "location" becomes a place.
pub fn finish_android(mut r: Reply) -> Reply {
    let text = r.data.get("text").and_then(|t| t.as_str()).unwrap_or("").trim().to_string();
    if r.ok && r.cmd == "act location" {
        match android_location(&text) {
            Ok(v) => r.data = v,
            Err(e) => {
                r.ok = false;
                r.err = e;
                r.data = Value::Null;
            }
        }
    } else if !r.ok && r.err.is_empty() {
        let code = r.data.get("code").and_then(|c| c.as_i64()).unwrap_or(-1);
        r.err = last_line(&text).unwrap_or_else(|| format!("it failed (exit {code})"));
    }
    r
}

// --- what both answer --------------------------------------------------------------

/// The answer to `actions`: every command of `defs` the machine has, with
/// where its switch is now. `has` says whether it has what a command needs,
/// `notes` adds a sentence to a command (logind's word on it), `runs_as` is
/// who runs them there.
pub fn listing(defs: &[Def], has: &dyn Fn(&str) -> bool, now: &HashMap<String, String>, notes: &HashMap<&str, String>, runs_as: &str) -> Value {
    let mut titles: HashSet<&str> = HashSet::new();
    let mut rows = Vec::new();
    for d in defs {
        if !(d.needs.is_empty() || has(d.needs)) || !titles.insert(d.title) {
            continue;
        }
        let info = match notes.get(d.id) {
            Some(n) => format!("{} {n}", d.info).trim().to_string(),
            None => d.info.to_string(),
        };
        rows.push(json!({
            "id": d.id,
            "title": d.title,
            "group": d.group,
            "words": d.words,
            "sets": d.sets,
            "now": now.get(d.feature).cloned().unwrap_or_default(),
            "risk": d.risk.word(),
            "info": info,
            "how": d.run,
            "as": runs_as,
        }));
    }
    json!({ "actions": rows })
}

/// A command as a machine listed it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Row {
    pub id: String,
    pub title: String,
    pub group: String,
    pub words: String,
    /// Where it puts its switch, and where the switch is now.
    pub sets: String,
    pub now: String,
    pub risk: Risk,
    pub info: String,
    /// What it runs, and as whom.
    pub how: String,
    pub runs_as: String,
}

impl Row {
    /// The machine is already where this would put it.
    pub fn already(&self) -> bool {
        !self.sets.is_empty() && self.sets == self.now
    }
}

/// The rows of an `actions` answer.
pub fn rows(v: &Value) -> Vec<Row> {
    let Some(list) = v.get("actions").and_then(|a| a.as_array()) else { return Vec::new() };
    list.iter()
        .map(|r| Row {
            id: util::field(r, "id"),
            title: util::field(r, "title"),
            group: util::field(r, "group"),
            words: util::field(r, "words"),
            sets: util::field(r, "sets"),
            now: util::field(r, "now"),
            risk: Risk::parse(&util::field(r, "risk")),
            info: util::field(r, "info"),
            how: util::field(r, "how"),
            runs_as: util::field(r, "as"),
        })
        .filter(|r| !r.id.is_empty() && !r.title.is_empty())
        .collect()
}

/// The last line something printed, which is where a command says why it
/// failed.
pub fn last_line(text: &str) -> Option<String> {
    text.lines().rev().map(str::trim).find(|l| !l.is_empty()).map(|l| util::trunc(l, 200))
}

// --- where a machine is ------------------------------------------------------------

/// A map of a place, in the browser: OpenStreetMap, with a pin on it.
pub fn map_url(lat: f64, lon: f64, zoom: u8) -> String {
    format!("https://www.openstreetmap.org/?mlat={lat:.6}&mlon={lon:.6}#map={zoom}/{lat:.6}/{lon:.6}")
}

/// A phone's answer to "location": its uptime, the locations Android's
/// location service knows (`Location[fused 41.012345,28.987654 hAcc=12.0
/// et=+2d3h4m5s678ms …]`, et being when, since it started), and whether
/// location is on. The newest fix wins.
pub fn android_location(text: &str) -> Result<Value, String> {
    let uptime: f64 = text.lines().next().and_then(|l| l.split_whitespace().next()).and_then(|v| v.parse().ok()).unwrap_or(0.0);
    let enabled = text.lines().find_map(|l| l.trim().strip_prefix("enabled=")).map(|v| v.trim() == "true");
    let mut best: Option<Fix> = None;
    for line in text.lines() {
        let mut rest = line;
        while let Some(at) = rest.find("Location[") {
            rest = &rest[at + "Location[".len()..];
            let end = rest.find(']').unwrap_or(rest.len());
            if let Some(fix) = parse_fix(&rest[..end]) {
                if best.as_ref().is_none_or(|b| fix.et > b.et) {
                    best = Some(fix);
                }
            }
            rest = &rest[end..];
        }
    }
    let Some(f) = best else {
        return Err(match enabled {
            Some(false) => "location is off on the phone: turn it on (Location on), then ask again".into(),
            _ => "Android knows no location yet: open a map on the phone, or wait for a fix".into(),
        });
    };
    let age = (uptime > 0.0 && f.et > 0.0).then(|| (uptime - f.et).max(0.0));
    let mut said = format!("{:.6}, {:.6}", f.lat, f.lon);
    if let Some(a) = f.acc {
        said.push_str(&format!(" · ±{a:.0} m"));
    }
    said.push_str(&format!(" · {} fix", f.provider));
    if let Some(a) = age {
        said.push_str(&format!(" from {} ago", util::dur(a)));
    }
    if enabled == Some(false) {
        said.push_str(" (location is off now: this is the last one)");
    }
    Ok(json!({
        "text": said,
        "lat": f.lat,
        "lon": f.lon,
        "acc": f.acc,
        "age": age,
        "source": f.provider,
        "map": map_url(f.lat, f.lon, 16),
    }))
}

struct Fix {
    provider: String,
    lat: f64,
    lon: f64,
    acc: Option<f64>,
    /// When, in seconds since the phone started.
    et: f64,
}

/// "fused 41.012345,28.987654 hAcc=12.0 et=+2d3h4m5s678ms alt=…"
fn parse_fix(body: &str) -> Option<Fix> {
    let mut words = body.split_whitespace();
    let provider = words.next()?.to_string();
    let (lat, lon) = words.next()?.split_once(',')?;
    let (lat, lon): (f64, f64) = (lat.parse().ok()?, lon.parse().ok()?);
    if !(-90.0..=90.0).contains(&lat) || !(-180.0..=180.0).contains(&lon) {
        return None;
    }
    let mut acc = None;
    let mut et = 0.0;
    for w in words {
        // hAcc since Android 12, acc before.
        if let Some(v) = w.strip_prefix("hAcc=").or_else(|| w.strip_prefix("acc=")) {
            acc = v.parse().ok();
        } else if let Some(v) = w.strip_prefix("et=") {
            et = android_duration(v);
        }
    }
    Some(Fix { provider, lat, lon, acc, et })
}

/// Android's durations, +1d2h3m4s567ms, as seconds.
fn android_duration(s: &str) -> f64 {
    let mut total = 0.0;
    let mut num = String::new();
    let mut chars = s.trim_start_matches('+').chars().peekable();
    while let Some(ch) = chars.next() {
        if ch.is_ascii_digit() || ch == '.' {
            num.push(ch);
            continue;
        }
        let n: f64 = num.parse().unwrap_or(0.0);
        num.clear();
        match ch {
            'd' => total += n * 86400.0,
            'h' => total += n * 3600.0,
            'm' if chars.peek() == Some(&'s') => {
                chars.next();
                total += n / 1000.0;
            }
            'm' => total += n * 60.0,
            's' => total += n,
            _ => {}
        }
    }
    total
}

/// ipinfo.io's answer: where the machine's public address is.
pub fn ipinfo_location(text: &str) -> Result<Value, String> {
    let v: Value = serde_json::from_str(text.trim()).map_err(|_| format!("ipinfo.io answered something else: {}", util::trunc(text.trim(), 120)))?;
    let loc = util::field(&v, "loc");
    let (lat, lon) = loc
        .split_once(',')
        .and_then(|(a, b)| Some((a.trim().parse::<f64>().ok()?, b.trim().parse::<f64>().ok()?)))
        .ok_or("ipinfo.io knows no place for this address")?;
    let mut place: Vec<String> = Vec::new();
    for k in ["city", "region", "country"] {
        let p = util::field(&v, k);
        if !p.is_empty() && !place.contains(&p) {
            place.push(p);
        }
    }
    let mut said = place.join(", ");
    if !said.is_empty() {
        said.push_str(" · ");
    }
    said.push_str(&format!("{lat:.4}, {lon:.4} · from its public address {}", util::field(&v, "ip")));
    let org = util::field(&v, "org");
    if !org.is_empty() {
        said.push_str(&format!(" ({org})"));
    }
    said.push_str(", so the city, not the street");
    Ok(json!({ "text": said, "lat": lat, "lon": lon, "source": "ip", "map": map_url(lat, lon, 12) }))
}

/// Base64, to send a phone its commands on one line.
pub fn b64(data: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b = [chunk[0], chunk.get(1).copied().unwrap_or(0), chunk.get(2).copied().unwrap_or(0)];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for k in 0..4 {
            if k <= chunk.len() {
                out.push(T[((n >> (18 - 6 * k)) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_command_says_what_it_is() {
        for (list, name) in [(LINUX, "linux"), (ANDROID, "android")] {
            let mut ids = HashSet::new();
            for d in list {
                assert!(ids.insert(d.id), "{name}: {} twice", d.id);
                assert!(!d.title.is_empty() && !d.run.trim().is_empty() && !d.info.is_empty(), "{name}: {} is not complete", d.id);
                assert!(group_rank(d.group) < GROUPS.len(), "{name}: {} has no known group", d.id);
                assert!(d.id.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'), "{name}: {} cannot go over the phone's stdin", d.id);
                // A switch's on and off are both there.
                if matches!(d.sets, "on" | "off") {
                    let other = if d.sets == "on" { "off" } else { "on" };
                    assert!(list.iter().any(|o| o.feature == d.feature && o.sets == other), "{name}: {} has no other half", d.id);
                }
            }
        }
    }

    fn kv(lines: &str) -> HashMap<String, String> {
        lines.lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    #[test]
    fn a_phones_settings_say_where_its_switches_are() {
        // What the phone said on 2026-11-14.
        let state = kv("adb_enabled=1\nadb_wifi_enabled=0\nairplane_mode_on=0\nbluetooth_on=0\nlow_power=1\nmobile_data1=1\nmobile_data=0\nwifi_on=0\nzen_mode=0\n\
location_mode=0\nnight_display_activated=1\nui_night_mode=2\naccelerometer_rotation=0\nscreen_brightness_mode=1\nscreen_off_timeout=30000\n\
adb_tcp_port=5555\nhotspot=0\ndata_saver=Restrict background status: disabled\nscreen=  mWakefulness=Awake\nrecording=\ntorch=0");
        let (now, has) = android_now(&state);
        let at = |f: &str| now.get(f).map(String::as_str).unwrap_or("?");
        assert_eq!((at("wifi"), at("mobile-data"), at("bluetooth"), at("airplane")), ("off", "on", "off", "off"));
        assert_eq!((at("dark"), at("nightlight"), at("rotate"), at("caffeine")), ("on", "on", "off", "off"));
        assert_eq!((at("saver"), at("usb-debugging"), at("adb-network"), at("hotspot")), ("on", "on", "on", "off"));
        assert_eq!((at("data-saver"), at("screen"), at("record"), at("flashlight")), ("off", "on", "off", "off"));
        assert!(has.contains("mobile") && has.contains("torch"));
        let rows = rows(&android_listing(&state));
        let wifi_off = rows.iter().find(|r| r.id == "wifi-off").expect("Wi-Fi off");
        assert!(wifi_off.already() && wifi_off.risk == Risk::Cut && wifi_off.runs_as == "root");
        // A phone without a torch LED has no flashlight.
        let (_, has) = android_now(&kv("wifi_on=1"));
        assert!(!has.contains("torch") && !has.contains("mobile"));
    }

    #[test]
    fn a_machine_lists_only_what_it_has() {
        let has = |n: &str| ["dms", "wifi"].contains(&n);
        let now: HashMap<String, String> = [("wifi".to_string(), "on".to_string())].into();
        let v = listing(LINUX, &has, &now, &HashMap::from([("wifi-off", "A note.".to_string())]), "sam");
        let rows = rows(&v);
        assert!(rows.iter().any(|r| r.id == "dark-on") && rows.iter().all(|r| r.id != "reboot"), "logind did not say yes or no: no restart");
        let on = rows.iter().find(|r| r.id == "wifi-on").unwrap();
        assert!(on.already() && on.runs_as == "sam");
        assert!(rows.iter().find(|r| r.id == "wifi-off").unwrap().info.ends_with("A note."));
        // Two ways to a screenshot: the first the machine can do.
        let both = |n: &str| ["screencatcher", "grim", "dms"].contains(&n);
        let shots: Vec<Row> = rows_of(listing(LINUX, &both, &HashMap::new(), &HashMap::new(), "sam")).into_iter().filter(|r| r.title == "Screenshot").collect();
        assert_eq!(shots.len(), 1);
        assert_eq!(shots[0].id, "screenshot");
    }

    fn rows_of(v: Value) -> Vec<Row> {
        rows(&v)
    }

    #[test]
    fn the_newest_fix_is_where_the_phone_is() {
        let text = "5000.00 9000.00\n\
    last location=Location[network 41.010000,28.970000 hAcc=800.0 et=+1h0m0s0ms {Bundle[mParcelledData.dataSize=96]}]\n\
    last location=Location[fused 41.012345,28.987654 hAcc=12.5 et=+1h23m10s500ms alt=90.0 vel=0.0]\n\
    last coarse location=Location[fused 41.01,28.98 hAcc=2000 et=+1h20m0s0ms]\n\
enabled=true";
        let v = android_location(text).unwrap();
        assert_eq!((v["lat"].as_f64(), v["lon"].as_f64(), v["source"].as_str()), (Some(41.012345), Some(28.987654), Some("fused")));
        assert!((v["age"].as_f64().unwrap() - (5000.0 - 4990.5)).abs() < 0.01);
        assert!(v["map"].as_str().unwrap().contains("mlat=41.012345"), "{v}");
        assert!(android_location("100 200\n        last location=null\nenabled=false").unwrap_err().contains("location is off"));
        assert!(android_location("100 200\nenabled=true").unwrap_err().contains("no location yet"));
        assert!((android_duration("+2d3h4m5s678ms") - (2.0 * 86400.0 + 3.0 * 3600.0 + 4.0 * 60.0 + 5.678)).abs() < 1e-6);
    }

    #[test]
    fn a_public_address_is_a_city() {
        let v = ipinfo_location(r#"{"ip":"1.2.3.4","city":"Istanbul","region":"Istanbul","country":"TR","loc":"41.0138,28.9497","org":"AS9121 Turk Telekom"}"#).unwrap();
        assert_eq!((v["lat"].as_f64(), v["lon"].as_f64()), (Some(41.0138), Some(28.9497)));
        assert!(v["text"].as_str().unwrap().starts_with("Istanbul, TR · 41.0138, 28.9497"), "{v}");
        assert!(ipinfo_location("<html>").is_err());
        assert!(ipinfo_location(r#"{"ip":"10.0.0.1","bogon":true}"#).is_err());
    }

    #[test]
    fn a_phones_failure_says_why() {
        let r = Reply { id: 1, cmd: "act wifi-off".into(), ok: false, data: json!({"code": 1, "text": "something\ncmd: Failure calling service wifi\n"}), err: String::new(), secs: 0.0 };
        assert_eq!(finish_android(r).err, "cmd: Failure calling service wifi");
        let r = Reply { id: 2, cmd: "act location".into(), ok: true, data: json!({"code": 0, "text": "100 1\nenabled=false"}), err: String::new(), secs: 0.0 };
        let r = finish_android(r);
        assert!(!r.ok && r.err.contains("location is off"));
    }

    #[test]
    fn base64_is_base64() {
        assert_eq!(b64(b""), "");
        assert_eq!(b64(b"M"), "TQ==");
        assert_eq!(b64(b"Ma"), "TWE=");
        assert_eq!(b64(b"Man"), "TWFu");
        assert_eq!(b64(b"svc wifi disable\n"), "c3ZjIHdpZmkgZGlzYWJsZQo=");
    }
}
