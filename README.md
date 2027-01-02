# Modules

<details>
<summary><h2>Services</h2></summary>

<details>
<summary><h3>agent-host</h3></summary>

</details>

<details>
<summary><h3>agent-tools</h3></summary>

</details>

<details>
<summary><h3>anythingllm</h3></summary>

</details>

<details>
<summary><h3>assistant</h3></summary>

Use the existing assistant room, speak from Logos or open `matrix shell assistant` on mjolnir. All three use the same [personal assistant skill](matrix/shell-skills/personal-assistant/SKILL.md). Each room, voice session and the terminal keep separate histories. Send `!help` or `!reset` in the room. In the terminal, use `assistant reset`.

The assistant asks when a name, number, app or destination is unclear. It can read and send messages in rooms your Synapse account has joined, including bridged mail and SMS. End-to-end encrypted messages and attachments need a client with the decryption keys. Sending a text to a new number waits for the SMS bridge to confirm the room. Delivery can still be pending on the phone.

Nextcloud supplies contacts, calendars, tasks and files. New events go to **Reminders** and new tasks to **Main** unless you name another list. Weather and prayer times default to Istanbul. AlAdhan calculates the prayer times with the Turkish Diyanet method (13). Times may differ from the published timetable.

Try these commands on mjolnir after applying the host settings.

```sh
matrix shell status assistant
matrix shell assistant assistant ask "When is the next prayer?"
matrix shell assistant
# Inside the shell
assistant tools
assistant ask "What is on my calendar tomorrow?"
assistant call tasks '{"op":"list"}'
logos media pause
logos apps vlc
logos search fdroid VLC
files list nebuchadnezzar:Documents
files du logos:Download
files copy nebuchadnezzar:Documents/notes.txt logos:Download/notes-copy.txt
```

**Phone and files**

- `logos call NUMBER` starts a call on Logos. `logos search play QUERY` and `logos search fdroid QUERY` return package names. `logos install STORE PACKAGE` and `logos remove PACKAGE` change the phone immediately. Play or Aurora Store may need you to finish on the phone. Removal asks Android to keep app data. The next strict Logos rebuild can reverse manual app changes.
- `logos media play|pause|next|previous|stop` sends a media key to the active Android player. The server keeps the phone's Android debugging connection. The assistant's `mpc` command is available only while Logos has MPD enabled.
- `files` reads files and copies files or folders to unused names in existing folders. Use `mjolnir:` or `nebuchadnezzar:` for home folders, `storage:` for the server's storage disk, `logos:` for shared phone storage, `card:` for its memory card and `work:` for `/sandbox/work`. Remote devices need to be online. Host home folders stay outside the shell. Hidden paths, links, known credential names and private service directories are excluded. Keep secrets in the designated private folders.
- Use `du`, `rsync --ignore-existing`, `fct cp`, `fct rsync`, `fct status` and `fct log` in the writable work area. Nextcloud file commands also enforce new names and block moves, deletion and sharing links.
- `curl` goes through a public web proxy on ports 80 and 443. `gh` uses the gateway's GitHub sign-in. **Programs in this shell can use the assistant's tools and GitHub permissions.** Only run trusted commands here.

**Setup**

Apply the updated configurations with `matrix build logos` and `matrix build mjolnir` once the changes are on main. Logos installs the [Dicio voice client](#dicio) and supplies the shared storage links, music player and SMS bridge. Mjolnir runs the shell and connects the existing room and voice services. The assistant stays available when nebuchadnezzar is off. Files on that computer need it online.

The room, voice, terminal and photos share `services.agent.model` in `matrix config mjolnir modules/server/agent`. It is set to `gpt-6.3-astra(high)`. CLIProxyAPI lists the model as `gpt-6.3-astra` and reads `(high)` as the reasoning level. Use `codex debug models` on mjolnir to check the available models and levels.

The first usage limit stops the request without retrying or changing models. Check any earlier actions before repeating a request. Use `systemctl status matrix-openshell-shell-assistant matrix-server-agent-tools matrix-server-assistant matrix-server-voice` on mjolnir to check startup.

</details>

<details>
<summary><h3>audio-share</h3></summary>

</details>

<details>
<summary><h3>boot-watch</h3></summary>

</details>

<details>
<summary><h3>deemix</h3></summary>

</details>

<details>
<summary><h3>dpi-proxy</h3></summary>

</details>

<details>
<summary><h3>drive-automount</h3></summary>

</details>

<details>
<summary><h3>drive-owner</h3></summary>

</details>

<details>
<summary><h3>drive-recover</h3></summary>

</details>

<details>
<summary><h3>fct-watch</h3></summary>

</details>

<details>
<summary><h3>focalboard</h3></summary>

</details>

<details>
<summary><h3>freshrss</h3></summary>

</details>

<details>
<summary><h3>git-sync</h3></summary>

`mjolnir` and `nebuchadnezzar` keep the `main` branch of [Matrix](https://github.com/by-architect/Matrix) in `~/Matrix`. The `git-sync-Matrix` timer checks every 30 minutes. It skips other branches and stops if updating would require merging local commits.

`matrix build` and `matrix update` use the same repository as the timer and clone it if `~/Matrix` is missing. On these hosts, `matrix update` also pushes the lock file update to that repository, even if the checkout still points to an older address.

If `~/Matrix` still contains a previous repository with unrelated history, keep that folder as a private backup under another name. The next sync or rebuild can then clone Matrix into `~/Matrix`.

</details>

<details>
<summary><h3>inotify</h3></summary>

</details>

<details>
<summary><h3>karakeep</h3></summary>

On `mjolnir`, the [room collector](modules/server/synapse/karakeep-links.nix) bookmarks **private Nextcloud links** for new pictures, videos, audio and documents in selected Matrix rooms. Open the bookmark while signed in to Nextcloud with access to the file. Karakeep gets the filename, caption and room tag. Web links in the message still get their own bookmarks.

The collector reuses the copy under `Pictures/Unconfigured/synapse`. For selected rooms outside the logged bridges it saves the file under `matrix/` there. It indexes just that file and retries if the file or Nextcloud is unavailable. It never creates a public share or uploads the attachment to Karakeep. Encrypted attachments and existing bookmarks stay untouched.

Set `services.synapse.karakeepLinks.nextcloudUrl` to the local Nextcloud address to use this on another host. The archive must be visible in one Nextcloud account's Files. With the setting left at `null`, the original Karakeep upload behavior remains available.

</details>

<details>
<summary><h3>kdeconnect</h3></summary>

</details>

<details>
<summary><h3>log-reporter</h3></summary>

</details>

<details>
<summary><h3>mailserver</h3></summary>

</details>

<details>
<summary><h3>matrix</h3></summary>

#### Copy to your group’s clipboards

Use `matrix-copy` to send the same input to every available clipboard in your group.

```sh
ls | matrix-copy
matrix-copy < file.md
ls | xsel --clipboard --input
```

The group includes this machine and peers that allow each other access through `matrix.machine.access`. The command never connects to public hosts or machines with only one-way access.

On Matrix hosts, ordinary copies through `wl-copy`, `xclip`, `xsel`, `termux-clipboard-set` and `pbcopy` also use `matrix-copy`. This includes **one-time codes** copied by programs such as `gh auth refresh --clipboard`. These commands are on the session's `PATH`, so scripts can find them too. Programs that call a clipboard tool by its absolute path keep using that tool.

Pasting, clearing and special modes such as `wl-copy --paste-once` stay local. For a local Wayland copy of sensitive text, use `wl-copy --sensitive`.

You can run the command on a server without a desktop. It uses the SSH names configured by `matrix/home/ssh` and waits for each peer to find a clipboard tool before sending the input. The receiving machine does not need `matrix-copy` installed.

- Wayland needs `wl-copy` in a running desktop session.
- X11 needs `xclip` or `xsel` in a running desktop session.
- Android can receive text when `termux-clipboard-set` works over SSH.

Offline hosts and missing clipboards are skipped. The command succeeds quietly if at least one clipboard accepts the input.

#### Copy from Vim

Select text with `v` or whole lines with `V`, then type `"+y`. To copy the current line, type `"+yy`. Plain `y` and deletes stay inside Vim.

Vim copies to the local Wayland or X11 clipboard without sharing the text with the group. Over SSH and in project or named shells, it uses the terminal's clipboard instead. The terminal must allow OSC 52 clipboard writes.

#### Build and clean a host

Run these commands from any folder. Leave off the host name to work on the current machine.

| Command | What runs on the selected host |
| --- | --- |
| `matrix build [host]` | Pull the latest `main` in `~/Matrix`, refresh the vault and switch to the new NixOS system. |
| `matrix update [host]` | Pull `main`, run `nix flake update`, commit changes to `flake.lock` alone and push to the configured repository. Then refresh the vault and build. |
| `matrix security-update [host]` | Check the running system for known security problems and apply a tested Nixpkgs update when one is available. |
| `matrix clean [host]` | Collect unreachable Nix files, deduplicate the store, apply system temporary-file rules and clean up Docker. |
| `matrix clean [host] --deep` | Also remove unused tagged images, old Nix generations and archived logs. Local runs **permanently empty your home Trash**. |
| `matrix clean [host] --openshell` | Review obsolete OpenShell environments and remove only the ones you select and confirm. |
| `matrix clean [host] --dry-run` | Preview cleanup candidates without deleting anything. Also works with `--deep` or `--openshell`. |
| `matrix clean [host] --report` | Show storage use for the system disk, Nix store, temporary directories, journals, Docker and local home Trash. |

Routine cleanup keeps all Nix generations, tagged images, archived journals and Trash. Deduplicating the Nix store can cause heavy disk activity. The system's temporary-file rules decide what expires. If Docker is running, Matrix removes dangling images and eligible build cache older than seven days. Later builds may take longer. Docker errors appear in the log and the rest of cleanup continues.

Run `matrix clean --deep --dry-run` before a deep cleanup to review the effects. **Deep cleanup can remove rollback options and diagnostic history.** It removes eligible system and user generations older than 30 days. It removes archived journal files older than 14 days, then trims the archives to 1G. Active logs can keep total usage above that limit. Docker removes all images unused by running or stopped containers, including locally built Matrix images. You may need to download or rebuild them. Neither routine nor deep cleanup prunes containers, volumes or networks.

Only a **local** `matrix clean --deep` empties the current user's `~/.local/share/Trash` (or `$XDG_DATA_HOME/Trash`) inside the home folder on the system disk. It skips redirected Trash folders and leaves mounted drives alone. Running `matrix clean mjolnir --deep` from another machine leaves both machines' Trash untouched.

Use `matrix clean --openshell --dry-run` to list retired project environments and shells removed from the host settings. Only stopped or completed environments qualify. Run `matrix clean --openshell` in a terminal, enter the exact names separated by spaces, then type `delete` to confirm. Press Enter at the first prompt to cancel. Removing an environment permanently discards its private files. Shared volumes stay intact. This mode runs separately from routine and deep cleanup.

Previews, reports and OpenShell review run in the foreground without replacing the cleanup log. Previews show current candidates and retention rules. Docker and Nix decide what can be freed when cleanup runs.

**During a build, update, security update, NixOS activation or Docker image import**, routine and deep cleanup exit with code 75 without deleting anything. Retry a manual cleanup when the operation ends. The automatic timer checks again on its own. Matrix uses the same lock for Docker imports and both prune commands.

Before a build, Matrix checks for 15 GiB free on the Nix store filesystem and 2 GiB on `/tmp`. Set `services.matrix.minBuildFreeGiB` to change the store minimum. If space is low, Matrix collects unreferenced Nix files once and checks again. This step keeps generations, Docker data and Trash. If the check still fails, free space on the named filesystem and rerun the command.

Matrix sets separate resource limits for the build clients and the system Nix daemon. Each group starts reclaiming memory and slowing allocations above its own soft threshold. Their usage adds up.

| Group | Soft RAM threshold | Hard RAM limit | Swap limit |
| --- | --- | --- | --- |
| `pmc.slice` for build clients and their tools | 25% | Inherited from the user session | 4 GiB |
| `nix-daemon.service` for local Nix builders | 25% | 40% | 4 GiB |

Nix defaults to two simultaneous builds requesting four cores each. The daemon has lower CPU and I/O priority and a combined CPU quota of eight logical CPUs (`800%`). These settings apply to manual builds and other clients of the system daemon too. A build that exhausts the daemon's memory budget can fail. Override `nix.settings` or `systemd.services.nix-daemon.serviceConfig` in `matrix config workstation main/host`. The `--memory` option on `pmc build` and `pmc limited` only changes the client group's soft threshold.

On hosts that import earlyoom, the defaults prefer closing compiler and linker processes when available RAM falls below 15% **and** free swap falls below 90%. Check `matrix config workstation earlyoom` for saved values of `freeMemThreshold`, `freeSwapThreshold` and `preferPattern`. Existing settings take precedence over new defaults.

If Nix reports `Truncated tar archive detected` during `matrix update` or `matrix security-update`, Matrix waits two seconds and retries `nix flake update` once with the same inputs. A second failure stops the job before it builds or publishes any changes.

For example, run `matrix build mjolnir` on nebuchadnezzar. The build runs on mjolnir and its log streams back over SSH. **Ctrl+C or closing the terminal stops watching**. The work continues. Running `build`, `update` or `security-update` while the host is busy shows the running log, including automatic security updates. The second command returns the running job's result and is never queued. A result other than `exit 0` is shown in red.

Add `--stop` to any of the four commands to stop whichever job is running on the selected host. For example, `matrix build --stop` stops a local update, and `matrix update mjolnir --stop` stops a build on mjolnir. This works for automatic jobs and phone builds too. Naming a phone limits the stop to that phone’s build.

The stopped job cleans up, releases its locks and reports `exit 130`. A new job can start right away. Stopping cleanup cannot restore files it already deleted.

`--stop` refuses to interrupt installation. For a phone, this protection starts when Matrix sends the files. If an installation is stuck, use `--stop-force` with the original action and host, for example `matrix build mjolnir --stop-force`. **This can leave the system partly configured.** Both machines need the updated command for a remote stop with `--stop-force`.

On NixOS, Matrix keeps the installation in its own worker so a forced stop reaches it. An older build can leave `nixos-rebuild-switch-to-configuration.service` running after its worker exits. Matrix checks for another installation before building and again before changing the default system. If it finds one, run `systemctl list-jobs` on the target host to see what is holding it up. Retry the build once that installation ends.

During activation the build log lists systemd jobs every 30 seconds. Look for a running service ahead of a waiting target. On project hosts, Matrix starts `matrix-project-shell-image.service` **after activation**. A failed import fails the Matrix command and leaves the new system active. Read `journalctl -b -u matrix-project-shell-image.service` for the import log. After fixing the error, run `sudo systemctl start matrix-project-shell-image.service` to retry just that image. A boot timer and `pm shell` also check the image before use.

The shared loader checks Docker storage before loading a missing image. It budgets twice the archive size or the size of the Nix files that make up the image, plus 1 GiB. That allows room for temporary files and unpacking. It is an estimate. The loader allows 25 minutes including lock waits and one retry for a missing lease, connection reset or deadline error. Each image service has a 30-minute startup limit. A failed stream or importer stops the other process and logs the error. Disk exhaustion ends the import immediately.

The gateway waits for `matrix-openshell-images.service`. A named shell such as `notes` waits for `matrix-openshell-image-notes.service`. These image jobs run separately so that restarting a gateway or retrying a provider sign-in cannot repeatedly restart a failed import. Check the image unit's journal when a dependent service fails to start.

Both stop options let Git finish changing the checkout. Stopping an update restores `flake.lock` unless the change is already committed. In that case the commit stays and the next `matrix update` pushes it.

After you stop an automatic cleanup, it waits until disk usage drops to the limit or the host restarts. Automatic security updates try again at their next scheduled time.

These commands run without a sudo password for the main user on each NixOS host. Matrix grants permission to build and switch that host from `~/Matrix` and clean old generations and unused files. Git, vault access and log viewing run as the user. **Anyone with access to that account can change the whole system** by editing the configuration and rebuilding. Remote commands still require an authorized SSH key.

Each host keeps the last three completed build and update logs, including failures, under `~/.local/state/matrix/builds/`. Cleanup has a separate log. Run `matrix build --log` to print the last build log, or `matrix build mjolnir --log` for another host. It also works with `update`, `security-update`, `clean` and phone builds. If the job is still running, it prints the log so far. `--log` never starts a job. A failed pull, update, commit or push stops the build.

Each NixOS host needs the updated `matrix` command, `pmc` and vault access. Hosts without a sync entry for `~/Matrix` need an existing checkout on `main` with a configured upstream. To install the commands and permissions, run `pmc limited ~/Matrix/scripts/install.sh --update` once on each existing host. This first rebuild may ask for the current sudo password. The installer pulls and rebuilds the checkout without updating the flake inputs.

For Android, `matrix build logos` and `matrix build samsung` run Nixup in the background on the computer and apply the result to the phone. With only the intended phone connected by USB and authorized, use `matrix build samsung adb` for Samsung. The worker selects the USB device even when other phones are connected over the network. With several USB phones, run `adb devices` and pass the desired serial, for example `matrix build samsung adb:SERIAL`.

Restarting Tailscale can interrupt SSH while the phone continues applying changes. If the build exits with 255 after sending the configuration, run `matrix health check-android` when the phone reconnects. Check the generation time, last apply and services before retrying. If Logos needs another build once the switch has stopped, connect it by USB and run `matrix build logos adb`.

Logos restarts every day at **03:00 local time**, even when asleep. In `matrix config logos daily-reboot`, change `services.daily-reboot.time` to another 24-hour time or set `services.daily-reboot.enable` to `false`, then run `matrix build logos`. A missed restart waits until the next day. After a restart, unlock the phone once so apps such as Element can receive messages.

#### Automatic cleanup

On mjolnir, nebuchadnezzar and osiris, the main user's `matrix-auto-clean.timer` checks `/` every minute. At **more than 94% used**, it runs routine `matrix clean` on that host. It keeps home Trash, Nix generations, tagged images, archived journals and OpenShell environments. A full backup drive cannot trigger cleanup.

After a successful cleanup, the timer waits for usage to drop to 94% or less before it can clean again. A deferred or failed cleanup leaves the timer ready to retry the next minute. After a successful or failed build, it cleans only if the disk is still too full. Each boot starts with a fresh check.

Set `services.matrix.cleanAbovePercent = 94;` in a NixOS host's configuration to use this threshold. The default is `null`, which leaves automatic cleanup off. Run `journalctl --user -u matrix-auto-clean.service` on that host to see the results.

#### Local connections

Run `matrix connections --json` in the desktop session to list Wi-Fi networks, Bluetooth devices, audio outputs and inputs, and Tailscale status. Each available group has an `on` flag. A missing service or device returns `null`. The command reads local NetworkManager, BlueZ, PipeWire, WirePlumber and Tailscale state using the current user's permissions.

| Command | Result |
| --- | --- |
| `matrix connections --json --scan wifi` | Request a Wi-Fi rescan. Read the list again for the results. |
| `matrix connections --json --scan bluetooth` | Turn on Bluetooth and discover nearby devices for six seconds. |
| `matrix connections --json --select wifi ID` | Connect using the access point ID from the list. If the response contains `passwordRequired`, retry with `--password-stdin` and provide one line through a private pipe. |
| `matrix connections --json --select bluetooth ID` | Ask BlueZ to connect. Some devices require a pairing agent. |
| `matrix connections --json --select speaker ID` | Set the default output. Use `mic` for an input. |
| `matrix connections --json --toggle wifi` | Switch Wi-Fi. Other choices are `bluetooth`, `speaker`, `mic` and `tailscale`. Audio switches toggle mute. |

Switching off Wi-Fi or Tailscale can interrupt remote sessions. Tailscale requires an existing sign-in and permission to change the connection.

#### Desktop panel

Run `matrix monitor --bar --json` to stream one JSON object every two seconds. The stream stays on the current machine and stops when the reader closes the pipe. It works without starting the fleet monitor or connecting to other hosts.

Each line includes the host, temperatures in Celsius, disks with used and total bytes, and the busiest processes with names, PIDs and CPU percentages (100% is one core). Process rates need two samples. The stream also reports the sync pause flag, sound bridge endpoints, connected Wi-Fi networks with their trust status and active VPNs. A running build, update, security update or cleanup includes its action and target. A saved log alone does not count as a running job.

The `securityUpdates` field reports whether automatic security updates are paused. During a pause, `until` is the expiry time in Unix seconds. Once the pause expires or is cleared, `paused` is false and `until` is null. An unreadable deadline gives a null `paused` value. When the automatic timer is disabled in the host configuration, `securityUpdates` is null. Run `matrix monitor --bar --json --demo` for one sample showing a pause alongside a running security update.

Disk, Wi-Fi and sound information refreshes separately about every five seconds. A missing reading or unknown trust status is `null`. Empty lists indicate no reported entries.

Run `matrix monitor --caffeine --host logos --json` to follow one device. Matrix checks DMS idle inhibition on desktops and the screen timeout on Android every eight seconds. It reads the current device locally and uses one SSH connection for a permitted remote device. Each JSON line contains `host` and `caffeine` (`true`, `false` or `null` when unavailable). Clear the indicator when the stream ends. Add `--demo` for one offline sample.

#### File activity across machines

Run `matrix monitor --tab files --json` to follow FCT on this machine and permitted NixOS hosts over Matrix's SSH connections. Use `matrix monitor --tab files --json --demo` for an offline preview. The local `--bar` stream remains independent.

Each JSON line contains `running` jobs and `changes`, the latest new file event per machine for four seconds. The stream follows configured file and file-watch logs from their current end. It skips historical records and clears jobs when their host disconnects.

Each job identifies the initiating `host`, source `from` and destination `to`. All three can differ for a relay. Phones and mounted machines can be endpoints. A local operation has the same source and destination machine. The panel receives the filename, command, rate, ETA and percentage when known. Native scp can report both endpoints without a percentage, so `percent` can be `null`.

#### Machine temperatures

Open `matrix monitor --tab machines` to see the selected machine's CPU, GPU and battery temperatures when available. Linux reports the hottest sensor in each group. A sleeping GPU or a machine running an older agent may have fewer readings.

Use `matrix monitor --temperatures --json` for a local panel. This reads only the current machine's sensors and returns Celsius values, such as `{"cpu":58.0,"gpu":47.0,"battery":null}`. A missing or unreadable sensor produces `null`.

#### Search commands on every machine

Run `matrix monitor --tab commands --json` for the same list as the Commands tab. Each item in `commands` includes the host, command ID, title, group, search words, switch state and confirmation risk. Match on both the host and ID when choosing a command. A nonempty `risk` means the monitor asks for confirmation.

The monitor waits up to six seconds for the agents. Increase this with `--wait 15` for slower links. Hosts without a command list appear in `unavailable`. To try the output with fictional machines, use `matrix monitor --demo --tab commands --json`.

#### Automatic security updates

The active NixOS hosts enable automatic security updates. The Matrix module also enables them by default on new NixOS hosts. The main user's `matrix-security-update.timer` runs `matrix security-update` at 40 minutes past each hour, with up to ten minutes of delay to spread out the requests. It catches up after downtime. The host settings are `services.matrix.securityUpdates.enable` and `services.matrix.securityUpdates.calendar`. Each host needs working vault access and permission to push to `main` without a prompt.

| To check | Run on the host |
| --- | --- |
| Next scheduled check | `systemctl --user list-timers matrix-security-update.timer` |
| Last scheduled run | `journalctl --user -u matrix-security-update.service -n 80` |
| Which hosts started installing security fixes and for which packages | `matrix log security-update` |
| Check now or follow a running job | `matrix security-update` |
| Pause automatic checks for one hour | `matrix security-update --pause` |
| Pause automatic checks for four hours on another host | `matrix security-update mjolnir --pause 4` |
| See when the pause expires | `matrix security-update --status` |
| Clear the pause early | `matrix security-update --resume` |
| Packages with a known problem and no fix yet | `matrix security shield packages`, or the Security tab of `matrix monitor` |

The pause applies to future scheduled checks on the selected host. It survives reboots. Repeating `--pause` sets a new deadline from now. Use a positive whole number of hours. The timer stays armed and checks resume at the next scheduled time after the pause expires or you run `--resume`. A skipped check writes its deadline to the service journal and leaves previous build logs intact. Manual checks still work. An existing job continues until it finishes or you stop it with `matrix security-update --stop`.

The three most recent checks have their own `~/.local/state/matrix/builds/security-*.log` files. During an automatic update, `matrix build` and `matrix update` both follow that same log. Run the original command again after the job finishes if you still need it.

**Scheduled runs can defer.** Matrix checks for at least 15% available RAM before scanning and again before building. Where Linux exposes pressure stall information, the timer also waits if the ten-second `some` average reaches 50% for CPU, 10% for memory or 20% for I/O.

Before building, the timer asks Nix for a dry run. It defers if the plan is unreadable, requires more than 100 local builds or includes a known expensive local build such as the kernel, Qt WebEngine, Quickshell, Matrix Monitor or the path picker. Cached downloads do not count. This estimate cannot predict every build's cost. Once a build starts, the system resource limits continue to apply.

Run `matrix security-update --log` to see the reason for exit 75. The timer retries the same candidate at its next scheduled check. Locally packaged software may never enter a binary cache. If an update keeps waiting, run `matrix security-update` manually when the host is free. This skips the scheduling checks and keeps the security verification below.

1. Matrix checks the packages and dependencies reachable from `/run/current-system`. Matching happens locally. The first scan downloads several years of vulnerability data. Old generations, standalone user profiles, Android apps and packages inside containers are outside this check.
2. When it finds a match, Matrix pulls `main` in `~/Matrix` and tries `nix flake update nixpkgs nixpkgs-unstable` in a temporary copy. It stops on local edits, unpublished commits or changes to other inputs. It skips revisions already running and avoids rebuilding a rejected candidate while the inputs and findings stay the same.
3. Matrix refreshes the vault, builds the proposed system and checks it again. At least one affected package must change and lose a reported problem. A new package and vulnerability match blocks the update. A failed scan or build stops the job.
4. Matrix commits and pushes only the tested `flake.lock` change, pulls it into `~/Matrix` and switches the local system. A failed push or a different revision on `main` stops the switch. If another host has already published the fix, Matrix can apply it without another commit. Just before the switch, the **Matrix** room gets the host and the names of the packages whose security reports cleared. The message announces the start. The build log shows whether the switch succeeded.

Each successful scan refreshes `~/.local/state/matrix/security-open.json`, even when the package revisions are unchanged. A clean scan clears the list for that system. If a scan fails, Matrix keeps the last good report and shows the failure.

Open `matrix monitor --tab security` and use **←/→** to select a machine. The **No fix yet** panel refreshes when that machine finishes a scheduled or manual security check. It shows packages still waiting for a fix in the configured Nixpkgs branches, worst first. Select the panel and press **Enter** for the individual reports and when each package was first flagged. Fixes found in an update that could not be installed appear separately as **held back**.

Press **End** in that panel to see **Last updated** at the bottom. Green rows show the 20 most recent packages updated by `matrix security-update`, newest first. Expand the panel to see the old and new versions and when each update was installed. History starts with the first successful switch to a checked system after this feature is installed. Later scans keep the installation times.

In **Outside**, a port knock shows the destination IP and receiving interface when recorded. **Now** names the network currently on that interface. **Hop MAC** shows the source and destination MAC addresses on the local link. For internet traffic the source MAC usually belongs to the router. Tailscale drops have no Ethernet header. For local addresses without a recorded MAC, the monitor labels neighbour and inventory matches separately because addresses can change.

Nixpkgs pins whole package collections. An update can also move other packages on those branches and apply changes already on `main`. No automatic reboot occurs. A new kernel takes effect on reboot and open applications may need a restart.

**NixOS release upgrades are manual.** The security job compares the Nixpkgs branches in the checkout with the running system's lock file before updating. It also checks the release in both systems' `etc/os-release` before approving a switch. It leaves `flake.nix` alone. [NixOS 26.11 is available and 26.05 stops receiving security updates after December 31, 2026](https://nixos.org/blog/announcements/2026/nixos-2611/).

#### Which security source is fastest?

Publishers can announce a fix first through their own advisories. Among the public feeds checked, the [CVE Program](https://github.com/CVEProject/cvelistV5#cve-list-v5) gave the earliest general notice. A Common Vulnerabilities and Exposures (CVE) record can appear before anyone has mapped it to a Nix package or a fix has reached the configured branch.

| Source | Timing and use |
| --- | --- |
| [CVE List](https://github.com/CVEProject/cvelistV5/releases) | The official repository refreshes about every seven minutes. Matrix reads the hourly batch of changes since midnight and keeps recent reports for 30 days. It uses simple numeric version ranges with explicit affected bounds and matching package names. This early check can miss reports when offline. |
| [National Vulnerability Database](https://nvd.nist.gov/vuln/data-feeds) and [Vulnix](https://github.com/nix-community/vulnix) | Matrix requires a successful Vulnix scan. It matches versions and recognizes patches named for a CVE. The [pinned scanner](https://github.com/nix-community/vulnix/blob/1.12.4/src/vulnix/nvd.py) rechecks its database after two hours. The hourly CVE check can catch problems while product data is still missing here. |
| [Nixpkgs security tracker](https://tracker.security.nixos.org/api/docs/) | The [tracker imports daily](https://github.com/NixOS/nix-security-tracker/blob/main/nix/configuration.nix). Its package and branch assessments help investigate uncertain matches. A report can have an unknown status for a release. |
| [Nixpkgs advisories](https://github.com/NixOS/nixpkgs/security/advisories) and [OSV](https://osv-vulnerabilities.storage.googleapis.com/ecosystems.txt) | Nixpkgs advisories cover project-specific issues, including configuration problems. OSV lists many language ecosystems and lacks a Nixpkgs ecosystem. Neither provides a complete inventory check. |

For example, on December 18, 2026, [the CVE record](https://cveawg.mitre.org/api/cve/CVE-2026-155683) appeared at 14:56 UTC, [the national database entry](https://services.nvd.nist.gov/rest/json/cves/2.0?cveId=CVE-2026-155683) at 15:18 UTC and [the Nixpkgs issue](https://tracker.security.nixos.org/api/v1/issues/NIXPKGS-2026-4086) on December 20.

For a Node.js issue on December 17, 2026, [the CVE record](https://cveawg.mitre.org/api/cve/CVE-2026-143945) appeared at 18:44 UTC, [the national database entry](https://services.nvd.nist.gov/rest/json/cves/2.0?cveId=CVE-2026-143945) at 19:18 and [GitHub's advisory](https://api.github.com/advisories/GHSA-x786-6gw9-p85p) at 21:34. GitHub marked it reviewed the following day. Timing varies. Package names can overlap, patches can be backported and some reports lack version data. A clean scan cannot guarantee that every problem is fixed.

</details>

<details>
<summary><h3>metabase</h3></summary>

On mjolnir, check Metabase with `curl -fsS http://127.0.0.1:8004/api/health`. A healthy server returns `{"status":"ok"}`.

If Docker reports that the endpoint already exists, check `journalctl -u docker-matrix-server-metabase -n 40`. At startup the [network check](modules/server/docker-network-pre-start.nix) clears a leftover `matrix-server-metabase` entry on `bridge` only when no running or stopped container owns its name or ID. If the service hit its start limit, run `sudo systemctl reset-failed docker-matrix-server-metabase` and `sudo systemctl start docker-matrix-server-metabase`.

</details>

<details>
<summary><h3>mpd</h3></summary>

</details>

<details>
<summary><h3>mpd-mpris</h3></summary>

</details>

<details>
<summary><h3>music-gateway</h3></summary>

Use an existing player in **Subsonic or OpenSubsonic mode**. The gateway serves only `/rest/` over Tailscale HTTPS. Navidrome authenticates every account and handles the library, playlists, range requests and transcoding. Its web interface and private API stay on mjolnir's loopback address. There are no public firewall rules or Funnel routes.

**Set up the server**

Finish the [verified SSD copy](#nx-vault) first. Wait for the successful verification and save before unmounting the old location. The music disk must be declared at `/mnt/local-storage-ssd`. Storage Manager must use `Musics/Artists` and `Musics/playlists` on that disk. Keep the original library until you have checked playback.

Once the changes are on main, run these commands from the updated checkout on a signed-in computer. The first command previews the server settings. The second saves them for the next build. Both phases can be repeated after an interruption.

```sh
NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault server
NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault server --apply
matrix build mjolnir
```

On mjolnir, confirm the mount, the administrator setup and the HTTPS URL. The gateway keeps the music disk mounted even when other drives have an idle timeout. After more than two minutes, check that all three services are still active.

```sh
findmnt -T /mnt/local-storage-ssd/Musics/Artists
systemctl is-active navidrome music-gateway music-gateway-tailscale
systemctl show music-gateway-admin -p Result
tailscale serve status
sm music lists login
```

**Sign in with the shared administrator**

On the Matrix vault server, use the username and password from `login-server-admin` in your player. Matrix runs Navidrome's own user commands before opening the gateway. It creates that administrator if missing, updates a matching administrator's password when needed and checks playback access. Other accounts and playlists stay in place. A matching regular user stops setup so you can resolve the name conflict. No separate listener or SSH session is required.

The default `requestUsers` list contains the library owner. On the vault server this also allows the verified shared administrator to search MusicBrainz and request downloads. A custom list allows only its named users. An empty list keeps playback library-only. Edit `matrix config mjolnir music-gateway` and rebuild to change it.

To apply a changed vault password, run `matrix vault pull` on mjolnir and then `sudo systemctl restart music-gateway music-gateway-tailscale`. Check `journalctl -b -u matrix-music-login -u music-gateway-admin` for setup errors. The service can start after reboot with the previously verified account before the vault is pulled again. Back up `/var/lib/matrix-navidrome-key/environment` securely alongside the Navidrome database. Changing its encryption key can invalidate sessions or prevent users from signing in.

The SSH tunnel is optional for web administration. Run `ssh -N -L 14533:127.0.0.1:4533 mjolnir` on another computer and open `http://127.0.0.1:14533` there. Closing the tunnel leaves playback running. A standalone installation without Matrix vault integration uses Navidrome's web setup.

**Try it before retiring MPD**

1. Connect to Tailscale and enter the URL from Serve, such as `https://mjolnir.example.ts.net:4534`, as the server root. Use your Navidrome credentials. Try an existing track, seek through it and check an imported playlist on both Android and desktop.
2. Use a player that sends interactive searches to `search3`. A player that only searches its offline cache sees the synced library. A client that requires Navidrome's private API needs a Subsonic mode. Server search returns local songs first and adds MusicBrainz recordings in the remaining slots. A more specific title or the next page can reveal additional results.
3. In Rufin on Android, select the OpenSubsonic source and choose **Settings → Sources → Search → Live** with **Tracks** enabled. Use global title search. **Full** searches Rufin's own library across sources. Try the artist and title together to bring up exact recordings first.
4. Search for a track you have permission to acquire. Text searches of 2–160 characters go to MusicBrainz for allowed accounts. Empty library syncs stay local. Searching alone writes no audio. The gateway serves available thumbnails from the Cover Art Archive. Players that prefetch a stream or request an offline download can start acquisition.
5. Play a missing result. The worker checks recording links and ISRCs against Deezer using the existing Storage Manager account. For a recording without an ISRC it can match an exact artist and title within three seconds of the expected duration if the candidates identify one recording. If there is no matching source it checks MusicBrainz YouTube links or a unique artist Topic upload matching title and duration. Ambiguous matches and failed downloads leave the library unchanged. The worker tags, decodes and publishes into the SSD without replacing any file. The gateway waits up to 45 seconds for the worker and briefly for indexing. If the player times out, retry after the scan. Concurrent requests share a download. Save a new song to a playlist once Navidrome has indexed it.

When MusicBrainz is busy the gateway retries twice at most. After seven seconds the player gets local results and a later search can use the cached response. Check `journalctl -b -u music-gateway` for the result counts and reasons for local-only searches. If the worker reports `No unambiguous source`, try another release of that track.

Navidrome reads private copies of the MPD playlists. The `music-gateway-playlists` service converts `Artists/…` to `../Artists/…` at startup and when the SSD playlist folder changes. The originals stay unchanged. If previously empty playlists still appear after a rebuild, run a full library scan in Navidrome and refresh Rufin's source.

The gateway stores tags, cached results and request status in `/var/lib/music-gateway`. A missing disk keeps the music services from starting. After reconnecting it, check the mount and run `sudo systemctl restart navidrome music-gateway music-gateway-tailscale`. Use `journalctl -b -u music-gateway -u 'music-gateway-fetch@*' -u navidrome` for diagnostics.

**Retire Logos MPD after both players work**

```sh
NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault retire-mpd
NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault retire-mpd --apply
```

The preview lists only affected hosts and modules. Review any inherited targets it could not identify in `matrix config HOST main/host`. Set `enabled` to false for any remaining Logos rmpc or mpd-mpris module. The script leaves phone files, saved settings, unrelated servers and mirror schedules in place. Rebuild the affected computers including mjolnir, then `matrix build logos`. The assistant and `matrix voice` stop making MPD connections to Logos. The phone can still receive Snapcast audio. Super+Shift+U opens the media panel on desktops without rmpc.

To pause acquisition, set `requestUsers` to an empty list and rebuild mjolnir. To roll back the switch, re-enable the saved Logos MPD and client modules with `matrix config`, restore the Storage Manager MPD settings shown in the preview, then rebuild the affected hosts.

</details>

<details>
<summary><h3>n8n</h3></summary>

</details>

<details>
<summary><h3>netdata</h3></summary>

</details>

<details>
<summary><h3>nextcloud</h3></summary>

</details>

<details>
<summary><h3>nocodb</h3></summary>

</details>

<details>
<summary><h3>ntfy</h3></summary>

</details>

<details>
<summary><h3>ollama</h3></summary>

</details>

<details>
<summary><h3>openshell</h3></summary>

#### Edit Matrix and check a host

Run **`matrix shell config`** anywhere in the Matrix project to edit it and check the running system in one shell. Like `pm shell`, it keeps your current folder, including a subfolder of a branch. Only the `config` shell follows the host folder. Other named shells start in `/sandbox`.

```sh
cd ~/Projects/Matrix/branches/main
matrix shell config
```

From another folder, use `matrix shell config --path Matrix` for the project root or `matrix shell config --path Matrix/branches/main` for a checkout. The path is relative to the machine's projects folder, such as `~/Storage/Projects` on mjolnir. An absolute host path also works. Append a command to run it there, for example `matrix shell config --path Matrix/assets ls`. On hosts with a model relay, use `matrix shell config codex` or `matrix shell config claude`.

The shell and its agents can read and change **the entire Matrix project** at `/sandbox/Projects/Matrix`, including `assets/`, `branches/`, `builds/`, `scripts/` and `secrets/`. Other projects have no writable mount. The [Matrix skill](matrix/skills/matrix/SKILL.md) shares edits with project shells on this machine. Use `pmc limited` for local checks. Run host builds and system changes in your host terminal.

**Read a host file** with `system-helper read` inside the config shell. Pass the absolute path, including a path copied from the Matrix path picker. Keep the device mounted. The command prints the name of a private, read-only copy in the shell's `/tmp`. Open that copy with your usual tools and remove it when finished.

```sh
system-helper read /etc/os-release
system-helper read "/run/user/1000/matrix-path-picker/machines/phone/storage/emulated/0/Pictures/Screenshots/example.png"
```

The shell and its agents can read regular files accessible to the host account, **including private documents and keys**. The reader runs without root privileges. It excludes the Matrix vault directories, devices, sockets and kernel files in `/proc` and `/sys`. It accepts local paths only. It can read an existing phone mount without starting a connection or capturing the screen.

**Public internet access** is available to `curl`, Git over HTTP(S) and `glab` on ports 80 and 443. Use HTTPS repository URLs. The config shell has no automatic GitLab sign-in. The proxy blocks private addresses, and Git over SSH stays disabled. Any process in the shell can run these tools and send files to public websites. Keep private data out of requests.

```sh
curl -fsSI https://example.org/
git ls-remote https://github.com/NixOS/nixpkgs.git HEAD
glab api projects/278964 --jq .path_with_namespace
```

The host's `~/Matrix` stays **read-only** at `/sandbox/Matrix`. Starting there also keeps your current folder. Outside both locations the shell opens in `/sandbox` for diagnostics. If you create the Matrix project folder after the shell starts, finish any work in the shell and run `sudo systemctl restart matrix-openshell-shell-config` on the host to attach it.

#### Reserve a NixOS test environment

Run `matrix-test` from a host terminal or in `matrix shell config` on **mjolnir** or **nebuchadnezzar**. A new shell starts no VM. Ask the agent to use a test environment when you want a guest. For example, “Build this checkout in minimal and show the build log” or “Open Niri, test the shortcut and take a screenshot.”

```sh
matrix-test list
matrix-test build
matrix-test status
matrix-test run id
matrix-test logs build
matrix-test logs -b -u nix-daemon -n 50
matrix-test stop
```

For a new reservation, the client compares available RAM, CPU load and free disk on the local host and configured peers. Unavailable peers are skipped. The host checks capacity again while assigning an idle disk or creating another. The requesting shell keeps the reservation until it stops the guest or exits. A failed launch releases it.

**Find a session.** `matrix-test list` shows resources, saved disks and running sessions across hosts without starting VMs. Each reservation gets an ID such as `nebuchadnezzar-minimal`, `nebuchadnezzar-minimal-1` or `mjolnir-desktop-1`. The counter advances separately for each host and profile. Restarting a saved disk in a new reservation gives it a fresh ID. Use `matrix-test status` for this shell or `matrix-test status ID` for a particular session.

Use `--pick` after an action to select an eligible target. The picker for `view` shows ready desktops on all configured hosts. Guest commands, logs, snapshots and stopping stay with the owning shell. Commands that can start a guest also offer automatic profile selection and stopped disks. `destroy --pick` lists only stopped disks. Press Escape to cancel.

```sh
matrix-test list --pick
matrix-test status --pick
matrix-test run --pick id
matrix-test logs --pick build
matrix-test create review --pick
matrix-test stop --pick
```

| Profile | What starts on request |
| --- | --- |
| `minimal` (default) | One headless NixOS guest for builds and commands |
| `server` | A headless guest with Docker, PostgreSQL, Redis and SQLite tools |
| `desktop` | An Xfce desktop with automatic login |
| `hyprland`, `niri` | The selected Wayland session with software rendering |
| `network` | Two headless guests connected by a private network |

`matrix-test start`, `shell`, `run`, `sync`, `build` and `test` request a guest when needed. Use the profile after the action, as in `matrix-test shell server`. `matrix-test` alone opens a root shell in minimal. Use `run -- COMMAND` to run a program whose name matches a profile. A separate `matrix shell config COMMAND` is a one-command session. Open an interactive shell for work across commands.

**Build and test code.** `sync`, `build` and `test` replace the guest's `/work` with the current Git checkout. The copy includes changed and new files. It skips ignored new files, deleted files, submodule contents, `.git`, `secrets/`, `.ssh/`, `.gnupg/`, `.env` and local `.env` overrides. The checkout is never mounted. Check for other sensitive files before copying. Use fixtures in place of host hardware and vault data. The guest has its own writable Nix store. `run` and `shell` reuse the existing copy.

```sh
matrix-test build server
matrix-test build nixpkgs#hello
matrix-test test visual
matrix-test test network
matrix-test test tests/my-nixos-test.nix
matrix-test start network
matrix-test --node 2 run network ping -c 1 192.168.76.1
matrix-test stop network
```

With no build arguments, `build` builds the selected guest configuration from the Matrix checkout. Additional arguments go to `nix build`. The two [NixOS test examples](tests/matrix-test-scenarios.nix) run inside the headless guest. The visual example launches a nested Xfce machine, checks text with OCR, types into a dialog and copies `matrix-test-visual.png` back to the current folder. The network example checks HTTP between two test machines. Nested tests can be slow without nested KVM. For interactive network work, node 1 uses `192.168.76.1` and node 2 uses `192.168.76.2`.

**Inspect a desktop.** Only graphical profiles provide SPICE, screenshots and input. Wait for the desktop to finish logging in after SSH becomes available. Key names follow QEMU key codes. Click coordinates are percentages of the screen.

```sh
matrix-test start desktop
matrix-test key desktop ctrl alt t
matrix-test click desktop 50 50
matrix-test screenshot desktop screen.png
matrix-test view desktop
```

**Watch an agent's desktop.** In a graphical terminal on either configured host, use any of these commands. The viewer can send keyboard and mouse input. Closing it leaves the reservation with the agent.

```sh
matrix-test view --pick
matrix-test view mjolnir-desktop-1
matrix-test view ui-test
```

The viewer opens quietly in the background. You can close the viewing terminal and keep using the desktop. Keep the shell that started the VM open. Closing that shell releases the guest and disconnects the viewer.

For troubleshooting, add `--log` to any `view` command, for example `matrix-test view --pick --log`. The viewer runs in the foreground, prints its logs in that terminal and returns its exit status.

If an old tmux pane still points to a previous login, the viewer checks the current desktop settings and looks for a single live Wayland socket. If GTK reports `cannot open display`, try `matrix-test view --pick --log` in a fresh terminal opened directly from the desktop.

Use the ID from `list`, a unique saved disk name, or an agent name set by `matrix-test start --agent ui-test desktop`. Use the ID or picker if two agents have the same name. The host account connects through a dedicated socket outside the sandbox. No ticket is needed. The older `share` and `view --ticket` commands still work.

**Guest passwords.** The test desktops log in as `tester`, skip the login keyring and allow unattended sudo and local desktop administration. Xfce's locking screensaver is disabled. Treat access to the desktop or a ticket as administrative access inside the guest. SSH still requires the reservation key. For a password-specific NixOS test, import the desktop profile, set `matrixTest.passwordTests = true;` in the test node and supply test-only credentials.

No host window opens automatically. `logs` reads the guest journal. For startup failures check `system-helper --host NAME journalctl -b -u matrix-test-vm.service -n 30` in the config shell.

**Save and release.** The first start prepares a shared read-only store image for that profile. Each guest has its own growing QCOW2 overlay. `stop desktop` releases one reservation. Plain `stop` and exiting the owning shell release all its guests, keeping the disks, files and build caches. A lost connection also releases the guest after the heartbeat timeout. A later reservation may reuse that disk. Keep private data out of it.

```sh
matrix-test create review desktop
matrix-test snapshot review clean
matrix-test run --env review hostname
matrix-test restore review clean
matrix-test stop review
matrix-test list
```

Snapshots and restores shut down the selected guest or pair, then restart it. Save open work first. **Restoring replaces later disk changes.** Snapshots cover writable disks. The read-only system image follows the current host configuration, so an upgrade can change which system boots with a saved disk. For a specific saved disk use `matrix-test start HOST/NAME` from the list. Use `--env NAME` after `run`, `logs` or `build` for a custom name. **`matrix-test destroy HOST/NAME` deletes a stopped disk and all its snapshots.**

**Add another host.** In `matrix config <name> matrix-test`, set the same local user as OpenShell. The following resource limits are defaults per guest. The network profile counts twice.

```nix
imports = [ ../../matrix/system/matrix-test ];
services.test-vm = {
  inherit user;
  cores = 2;
  memorySize = 4096; # MiB
  diskSize = 65536;  # MiB, sparse
  maxGuests = 4;
  # Optional trusted Matrix host with the same module installed
  # peers.builder = { inherit (net.peers.builder) ip user sshPort; };
};
```

The shell receives a Unix socket. The host relay uses a fixed SSH receiver on explicitly configured peers. Peer access requires the configured user's `~/.ssh/id_rsa` and a known SSH host key for the peer address and port. Only a temporary public key goes into each guest. The guest can fetch build inputs using public DNS. The VM service blocks loopback, private, link-local and Tailscale ranges with systemd IP filters. Host diagnostics remain under `system-helper`.

#### Read-only system help

Every Matrix NixOS host has the `config` shell, even without a development checkout. The [system-helper skill](matrix/shell-skills/system-helper/SKILL.md) guides the agent through checks and suggests commands for live repairs. For direct checks, run `matrix shell config system-helper report` from the host or open `matrix shell config` and run these commands **inside** it. Replace `mjolnir` with a name from the first command.

```sh
system-helper hosts
ls /sandbox/Matrix/matrix/helpers
system-helper report
system-helper systemctl --failed
system-helper journalctl -b -p err -n 80
system-helper --host mjolnir journalctl -b -1 -u sshd.service
system-helper --host mjolnir systemd-analyze critical-chain
system-helper df -h
system-helper du /var/lib
system-helper --host mjolnir du server-data
system-helper --host mjolnir docker system df -v
system-helper gdu /var/log
matrix build --log
matrix update mjolnir --log
```

Use the `system-helper` prefix for host tools. A bare `df` shows the sandbox. Run `system-helper --help` for the supported options and phone commands. Scans stay on one filesystem and skip symbolic links and automatic mounts. Long checks time out and diagnostic output keeps the last 256 KiB. File reads have a 75-second timeout and discard incomplete copies. Logs can contain private information.

**Storage checks** work on the local NixOS host and its allowed NixOS peers. Prefix each command below with `system-helper` or `system-helper --host NAME`. Leave out `sudo`.

| What to check | Commands |
| --- | --- |
| Protected directories | `du /`, `du /var/lib`, `du /var/lib/docker`, `du /var/lib/docker/containerd`, `du /root`, `du /opt` |
| Server application data | `du server-data` uses the selected host user's `~/Storage/Data/AppData/server` |
| Docker disk use | `docker system df`, `docker system df -v`, `docker ps -a --size` |
| Docker images, volumes and build cache | `docker image ls -a`, `docker volume ls`, `docker builder du` |
| Btrfs space and device errors | `btrfs filesystem usage /`, `btrfs filesystem df /`, `btrfs device stats /` |
| Btrfs subvolumes and snapshots | `btrfs subvolume list /`, `btrfs subvolume list -s /` |
| Nix store references and unused paths | `nix-store --gc --print-roots`, `nix-store --gc --print-dead` |
| Installed system generations | `nix-env --list-generations -p /nix/var/nix/profiles/system` |
| Deleted files still open | `lsof +L1` |

The seven size checks accept `du PATH` or `du -xhd1 PATH` and show one level of directories. The server data folder also accepts its full path on the target host. Other allowed `du` paths and all `gdu` scans use ordinary permissions.

Only the host's helper service gets the `matrix-system-helper` group. It sends each request to a separate host service for that tool, which checks the arguments again. The shell gets no administrator rights or direct access to Docker or the Nix daemon. Cleanup, deletion, counter resets and extra options are blocked. Reports can reveal private paths and container details.

The host checks each request against a fixed list. It uses the current machine's outgoing `matrix.machine.access` rules and the trusted host list. Both NixOS peers need the new configuration.

**Android diagnostics** use SSH by default. Use `matrix build PHONE --log` on the computer that built the phone. Check the last generation and apply result before retrying an interrupted job. For example, inside the config shell you can run the following commands.

```sh
matrix build logos --log
system-helper --host logos nixup generation
system-helper --host logos nixup apply
system-helper --host logos nixup log tailnet-routes
system-helper --host logos sm list-volumes all
system-helper --host logos dmesg storage
system-helper --host logos adb devices
system-helper --host logos adb nixup log mpd
```

Insert `adb` after the phone name to use the builder's existing ADB server on loopback port 5037. It must already have an authorized connection. The helper matches the named phone's configured IP and `adbPort` (default 5555). For USB, set the optional `adbSerial` field in the phone's `host-<name>` vault note to the serial from `adb devices -l` on the host, then rebuild the computer running the helper. Only the serial's digest goes into the helper configuration. A matching authorized USB connection takes priority. The helper never starts the ADB server, pairs a phone or selects an unrelated device.

The same fixed checks work over either connection. Nixup logs return the last 350 lines for selected services. The phone must already permit `su` for the selected login to read protected information. See the [command guide](matrix/shell-skills/system-helper/SKILL.md#read-only-android-diagnostics) for allowed checks, manual SSH and ADB equivalents and Linux kernel diagnostics. Keep private logs out of shared reports.

**Android screenshots and launcher checks** are off by default. On the computer hosting the config shell, run `matrix config nebuchadnezzar system-helper` and add `"logos"` to `options.matrix.systemHelper.androidUi`. Keep the module enabled. The usual access rules still apply. Rebuild the computer and reopen the config shell after changing this list.

```sh
system-helper --host logos launcher
system-helper --host logos adb omalauncher files
system-helper --host logos adb omalauncher log
system-helper --host logos adb screenshot
```

`launcher` reports the resolved Home activity for Android user 0, Omalauncher and Kvaesitso versions, and the screen size and density. The Omalauncher checks list configuration paths and show recent warnings and errors for the app's UID. They leave app data alone.

`screenshot` captures the visible display once and prints the path to a private PNG in the shell's `/tmp`. It writes nothing to the phone. Bring the desired page to the foreground first. Notifications and other visible apps can appear in the image. Keep it out of Git and shared logs and delete the temporary file after inspection. Android can hide protected content.

The local host's `~/Matrix` must exist when the shell starts. The shell can read the local checkout’s module definitions and files Git ignores. Check the machine’s saved settings with `matrix config <name>` in a signed-in host terminal.

The diagnostic skill and the helper socket directory are mounted read-only. The local file reader has a separate socket. Remote diagnostics cannot use it. The general network proxy stays outside. The shell's `matrix` command only reads saved build and update logs. It cannot start, join or stop jobs. The public host uses a local gateway without a model account. Even there, `system-helper report` lists failed units, disk use and suggested commands to run yourself.

#### Independent sandboxes at startup

Set `services.openshell.shells` in `matrix config <machine> main/host` to add other shells. NixOS starts each entry after that machine's OpenShell gateway is ready. The list works independently of project shells and T3. A name alone gives you **Bash**, the basic commands in GNU coreutils and `tar` for OpenShell uploads. Scripts can still use `/bin/sh`.

```nix
services.openshell.shells = [
  { name = "scratch"; }
  {
    name = "notes";
    packages = [ pkgs.ripgrep ];
    environment.NOTES = "/sandbox/notes";
    paths = [
      { source = "~/Notes"; target = "/sandbox/notes"; }
      { source = "~/Drafts"; target = "/sandbox/drafts"; readOnly = false; }
    ];
  }
];
```

Use `matrix shell` or `matrix shells` on the machine that owns the sandbox. Both select the local gateway even when the default OpenShell gateway lives elsewhere. On mjolnir, `matrix shells list` shows `assistant`, `config` and `project-manager`. Change settings in Nix and rebuild the host to apply them.

| Command | Result |
| --- | --- |
| `matrix shell --pick` | Choose a local shell with fzf. Plain `matrix shell` also opens the picker in a terminal and lists shells when input is piped. |
| `matrix shell list` or `matrix shell status notes` | Check the state of all configured shells or one shell. |
| `matrix shell notes` or `matrix shell open notes` | Start the shell if stopped and open a new terminal inside it. |
| `pm shell notes ls /sandbox/notes` | Run one command from any host folder. The form `matrix shell notes ls /sandbox/notes` also works. |
| `matrix shell --pick pwd` | Choose a local shell and run a command in it. |
| `matrix shells project-manager codex resume` | Choose a saved conversation in this shell. Add `--last` to continue the latest one. |
| `matrix shell config` | Open the Matrix development shell. The project command `pm shell config` still shows project settings. |
| `matrix shell config notes` or `matrix shell config --pick` | Read a shell's applied settings. Use `matrix shell config config` for the Matrix shell itself. |
| `matrix shell package list notes` | Show the extra packages. Use `path`, `env` or `provider` in place of `package` to see those settings. |
| `matrix shell stop notes` or `matrix shell start notes` | Stop or start the existing sandbox. It starts again at boot. |

| Setting | What to supply |
| --- | --- |
| `name` | A free name of up to 19 lowercase letters or digits with single hyphens between them. |
| `packages` | Extra Nix packages for this sandbox only. |
| `agentInstructions` | Extra instructions appended to the shared rules for Codex and Claude in this shell. Applies only when Matrix manages the agent's home. |
| `skills` | Folders with a `SKILL.md` file. By default the shell, Codex and Claude can edit each attached skill under `/sandbox/skills/<name>`. |
| `readOnlySkills` | Set to `true` for all skills or list the names to mount read-only from the Nix store, such as `[ "system-helper" ]`. Other skills use the shared editable copies. |
| `command` | An optional list containing a long-running program and its arguments. Leave it empty for a login shell. |
| `environment` | Literal strings visible in the Nix store. Keep secrets out of these values. Interactive sessions and direct commands default to `SHELL=/bin/bash`, `HOME=/sandbox` and `XDG_CONFIG_HOME=/sandbox/.config`. |
| `paths` | Host folders or files with distinct targets below `/sandbox`. Use an absolute source or `~/` for the gateway user's home. Shares are read-only unless you set `readOnly = false`. Set `optional = true` to skip a missing source at startup. |
| `autoCredentials` | By default, installed tools such as `glab` get their matching project sign-ins. Set this to `false` to skip those sign-ins. |
| `providers` | Additional OpenShell credential providers to attach by name. |
| `network` | Set to `true` to allow the host proxy at `host.openshell.internal:3129`. This allows access to private services too. Configure clients explicitly, for example with `curl --proxy http://host.openshell.internal:3129`. |
| `tcp` | Named direct connections with an executable path in `binary`, a `host` and a `port`. Each rule permits that program to send raw traffic to that address. The default is empty. |

Extra packages, host shares and providers start empty. Proxy access starts off. Use real paths without symbolic links. For a single file, the service creates a hard link under `services.openshell.dataPath`, so the file must be on the same filesystem. Sharing a folder works across filesystems.

**Conversations survive rebuilds.** Each named shell keeps its managed Codex and Claude Code folders on that machine under `services.openshell.dataPath/cli/shells/<name>/`. The first upgrade copies conversation data still in the old shell before replacing it. Later rebuilds refresh the instructions and selected skills. Plain `codex` and `claude` start new chats. Use `codex resume` or `claude --resume` in the same shell to choose a previous chat.

Removing a shell stops it. Its saved agent folders remain available if you reuse the same name, even after `matrix clean --openshell`. Use a new name for an unrelated shell. If you redirect an agent's home or share any part of it through `paths`, arrange storage for that agent yourself.

**Keep other important files in a shared folder.** Changing a shell's image or settings replaces that sandbox and discards files outside persistent folders. To check startup, run `systemctl status matrix-openshell-shell-notes` for the example above.

#### If shells report a transport error

Check the gateway on its host with `openshell status -g mjolnir` and `sudo journalctl -u docker-matrix-server-openshell -n 30`. Replace `mjolnir` with the gateway name. At startup the gateway checks Docker's bridge for a leftover entry named `matrix-server-openshell`. It removes the entry only if no container owns its name or ID. The service allows three starts in five minutes so repeated failures can surface during a rebuild.

After fixing a startup failure, run `sudo systemctl reset-failed docker-matrix-server-openshell` and `sudo systemctl start matrix-server-openshell-setup`. Check `matrix shells list` and start any missing service with `sudo systemctl start matrix-openshell-shell-notes` for the example above. If a project still reports `Error`, run `pm shell stop` in that project on the host, then reopen it with `pm shell codex`.

#### Working when CLIProxyAPI is offline

Run these commands in a terminal on the computer where your files are stored, outside OpenShell and T3. Each app needs an internet connection and its own local sign-in. The server's logins stay on the server.

| Account | Sign in once on this computer | Start a session |
|---|---|---|
| ChatGPT | `codex-direct login` | `codex-direct` |
| Claude | `claude-direct auth login --claudeai` | `claude-direct` |

The [Codex module](modules/home-manager/apps/codex) adds `codex-direct`. It starts with a GPT model even if you last chose Claude through the proxy. The [base terminal profile](profiles/home/cli-base.nix) adds `claude-direct`. Both commands use the local app's settings and history. Plain `codex` still uses CLIProxyAPI on configured machines, and plain `claude` keeps its usual settings.

#### If Claude Code or Codex cannot sign in

OpenShell starts the configured shells and T3 once the gateway, certificates and providers are ready. With `services.openshell.selfCheck` enabled, a separate service tests Claude Code and Codex in the background. Each successful check stays valid until its image, profile or key changes. A failed check logs a warning and runs again after the next setup.

Read `journalctl -u matrix-server-openshell-check -n 50` on the gateway host. If Claude reports that the organization disallows OAuth, check the account's sign-in permissions with the organization administrator. On mjolnir, review the login in CLIProxyAPI at `http://mjolnir:8017/management.html`. After restoring access, run `sudo systemctl start matrix-server-openshell-check` to retry outstanding checks without restarting the shells.

#### Copy and paste in tmux

`matrix shell`, `matrix shells` and `pm shell <name>` use the same clipboard shortcuts as project shells. Save any private files you need before the first rebuild that adds `tar` to named shells.

| Action | Shortcut |
| --- | --- |
| Paste a screenshot in `matrix shells project-manager codex` or `pm shell codex` | **Ctrl+V** |
| Paste after starting Codex inside `matrix shell project-manager` or `pm shell` | **Alt+V** |
| Attach a cached image after choosing **Copy the path as text** in Clipboard Runner | **Ctrl+Shift+V**, then **Y** |
| Copy part of the Codex prompt to the desktop clipboard | Press **Ctrl+G**, select text in Neovim and type `"+y` |
| Copy the latest Codex reply | **Alt+Y** or `/copy` |
| Copy selected text in Ghostty | Hold **Shift** while selecting, then press **Ctrl+Shift+C** |
| Paste text in Ghostty, including over SSH | **Ctrl+Shift+V** |

On a local Wayland desktop, the image shortcuts also paste text and copied files. Confirm a file list with **Y**. The host reads the clipboard only on the shortcut. It uploads files to unique paths in the selected sandbox's `/tmp`. Codex attaches images and receives other files as paths.

When pasting from clipboard history, paste the Clipboard Runner path by itself. For example, if the entry ends in `dms-clipboard-runner/clipboard-42.png`, check the destination in the tmux status line. **Y** sends that one image from the desktop cache and **N** cancels. A path inside a longer message stays text. If the file has expired, copy the image again and use **Ctrl+V** or **Alt+V**.

Over SSH, image paste supports PNG, JPEG and WebP. Connect from nebuchadnezzar to mjolnir and attach to tmux. Only one client can be attached to the pane when you paste. The host checks the attached client each time and uses SSH back to that desktop to read just the image. The sandbox never gets access to the desktop clipboard.

To configure another server, set `services.openshell.sshClipboardClients.laptop = "192.0.2.10";` with the desktop's SSH name and address. The old `services.t3code.sshClipboardClients` setting still works. The desktop needs `wl-paste` and a user systemd session with `WAYLAND_DISPLAY`.

#### Editing a Codex prompt

Desktop Codex, OpenShell and T3 use `pkgs-unstable.codex` and the [same shortcuts](modules/home-manager/apps/codex/claude-defaults.toml). The package follows the repository's Nixpkgs update without a local patch.

- **Alt+Enter** focuses the next question or edits the last queued message when no questions remain. **Enter** submits your answer.
- In Matrix tmux, press **Esc** for Normal mode, then **Shift+H** to open the agent Command Center full screen. **Shift+L** returns from the task list to your draft. In Insert mode, **Shift+H** and **Shift+L** type `H` and `L`.
- **F6** opens Command Center and **Esc** goes back, including outside tmux. The full-screen layout disables side-by-side workspace panes.
- **Shift+J** lowers reasoning effort and **Shift+K** raises it in both Insert and Normal mode. To enter a capital `J` or `K`, paste it or use **Ctrl+G** to edit the prompt in Neovim.
- Press **Esc** for Normal mode. Use `u` to undo, **Ctrl+R** to redo, `yy` to copy a line inside Codex and `p` to paste it. In Insert mode, **Ctrl+R** searches prompt history.
- For Visual mode, press **Ctrl+G** to open the draft in Neovim. Use `v` for characters or **Shift+V** for lines, then `"+y` to copy to the desktop clipboard. For example, `Vj"+y` copies two lines. Type `:wq` and press **Enter** to return to Codex.

The desktop uses your normal Neovim configuration. Shells use the same editing options, navigation keys, Darcula theme and automatic bracket pairs without downloading plugins at startup.

#### Editing shared skills

Each machine keeps one writable copy of a skill under the gateway user's `~/.local/state/matrix/skills/`. Only the selected skill folders are mounted. For example, run `matrix shell project-manager cat /sandbox/skills/manage-inbox/SKILL.md` to read the same file Codex uses.

To share [matrix](matrix/skills/matrix/SKILL.md) with a PM project, set `skills = [ ../../matrix/skills/matrix ];` on an independent shell and select `matrix` with `pm shell skill` on the same machine. Both shells see edits immediately. Start a new agent session to reload instructions it already read. Skills with the same name from different source folders have separate copies.

**Attach editable skills only to shells you trust with their instructions and scripts.** Any program in one of those shells can change what another shell will read or run. Codex and Claude can improve shared guidance when they verify a correction. Keep private details out. The original files stay unchanged. When a source file changes, the launcher updates an untouched copy and keeps a file edited in a shell. Edits survive restarts and rebuilds.

#### Settings and sign-ins from packages

Adding a supported program to `packages` enables its settings in that shell. Explicit `environment` values take precedence. The gateway gets sign-in keys from the vault and supplies a stand-in to the program. Keep tokens out of Nix and out of `environment`.

| Package | What the shell gets |
| --- | --- |
| `pkgs.neovim`, `pkgs.vim` | The first available editor among `nvim`, `vim` and `nano` sets `EDITOR` and `VISUAL`. Shells with Codex default `VISUAL` to Neovim even when it is missing from the command path. |
| `pkgs.tmux` | The host's shared terminal settings and keys when configured. |
| `pkgs.git` | Git identity, default branch and submodule preferences, plus the delta pager if installed. Host signing keys and credential helpers stay outside. |
| `pkgs.gh`, `pkgs.glab` | Each tool gets the permissions of its account token, including writes, even with `network = false`. GitLab also gets the host selection and display preferences. |
| `config.services.openshell.claudePackage`, `pkgs.codex` | The matching model provider and local relay settings. Selecting `pkgs.codex` installs `services.openshell.codexPackage` so the binary understands the shared shortcuts and model. |
| `pkgs.notmuch` | With `environment.MAILDIR` set to a mail folder inside the shell, Notmuch keeps a private index and refreshes it before searches, counts, address lookups and message display. |

When Codex is installed, opening the shell or running a command through `matrix shell` or `pm shell <name>` refreshes preferences from the local user's `~/.codex/config.toml`. These include the model, reasoning effort, shortcuts, Vim mode, fullscreen and notifications. Codex keeps its own provider, permissions, project trust and history separate from the desktop. If you set a different `CODEX_HOME` or share the shell's `/sandbox/.codex` folder, Matrix leaves that configuration alone.

#### Optional Matrix planner

**The automatic planner is disabled on mjolnir.** Existing Nextcloud events and tasks stay in place. The personal assistant and `project-manager` still handle requests, and the separate `social` service still tracks conversations awaiting a reply.

When enabled, the `planner` shell starts at boot. It watches new mail from configured Postmoogle mailboxes, incoming SMS and the Matrix rooms listed in `services.planner.linkRooms`. It reads the message, links and embedded previews visible to the Matrix account. It never visits linked sites or opens attachments.

| What arrives | Nextcloud destination |
| --- | --- |
| Appointments, meetings and other scheduled events | **Main** calendar |
| Personal tasks, missions, assignments and exams | **Main** task list |
| Project work | **Project** task list |

The first run records the current state and skips old messages and tasks. The planner resumes from there after a restart. It uses the host's time zone, treats date-only events as all-day events and allows an hour for timed events with no stated end. It creates missing destinations on first use. If Main already holds only tasks, the new Main calendar has a separate address.

By default, the planner checks both task lists every minute for new or edited open tasks. When a project is clear, it adds its name as a tag, keeping existing tags and the list you chose. It leaves tag-only edits alone. If you set `services.planner.projectsFolder`, the planner reads project names from its immediate subfolders in Nextcloud every 15 minutes. Add other names with `services.planner.projectTags`.

The host keeps both account logins. A private connection passes one pending item to the shell at a time. **The configured Codex provider receives message text or changed task details and project names.** The shell has no project files, general network proxy or mail-sending command. The host checks the proposed changes before writing. Pending work stays on the host in `/var/lib/matrix-agent-tools/planner.sqlite3`.

Check the results in Nextcloud. Codex can misread a date or describe the same item differently. The planner skips matching titles with the same start or due time in the destination. A Matrix edit can update an entry it created if you have left it unchanged. It never deletes entries or sends replies. Remove cancelled entries yourself.

The [server template](modules/server/TEMPLATE.nix) shows the planner import and the `services.planner` settings for saved-link rooms and project names. Nix attaches [plan-inbox](matrix/shell-skills/plan-inbox/SKILL.md) to `planner` and [manage-inbox](matrix/shell-skills/manage-inbox/SKILL.md) to `project-manager`. Edit the planner skill in an interactive session. Automatic classification stays read-only and picks up edits on the next job. The personal assistant reads its own attached skill on each request.

These commands work on a host with the planner enabled.

| Command | Result |
| --- | --- |
| `matrix shell status planner` | Check the sandbox. |
| `matrix shell planner planner status` | See whether the first Matrix and task scans finished, how many projects are known and how many jobs are pending or failed. |
| `matrix shell planner planner retry-failed` | Retry only jobs that exhausted five attempts. |

#### Managing Nextcloud tasks, issues and mail on mjolnir and nebuchadnezzar

Each machine starts its own `project-manager` shell with Git, GitHub, GitLab, Codex, `matrix tasks` for Nextcloud and `matrix synapse` for the Postmoogle mailbox rooms. **The shell can read every project on that machine, including each project's `secrets/` folder.** The share at `/sandbox/Projects` is read-only and the general network proxy stays off.

| Host | Projects folder | Mail and tasks |
| --- | --- | --- |
| mjolnir | `~/Storage/Projects` | Direct connections to the local services, even while the laptop is off. |
| nebuchadnezzar | `~/Projects` | Separate SSH connections to mjolnir through `matrix-nextcloud-tasks` and `matrix-synapse-mail`. |

Both logins stay on mjolnir. Run `matrix shells project-manager codex` there to open Codex, or use `ssh -t mjolnir matrix shell project-manager codex` from the laptop to work with the server's projects.

##### Nextcloud Tasks

Run `pm shell project-manager codex` on either machine and ask “What tasks are due by Friday?” or “Add a task to review the release notes tomorrow.” Codex uses **Main** for personal tasks and **Project** for project work unless you name another list. The `matrix tasks add` command defaults to **Main**. Use `--list Project` to select the project list directly.

To check the connection without changing anything, run `pm shell project-manager matrix tasks list`. Inside the shell, you can also run the commands directly.

```sh
matrix tasks list --list Main --due-before tomorrow
matrix tasks add "Review release notes" --due tomorrow --priority high
matrix tasks edit "Review release notes" --due friday --notes "Check the upgrade steps"
matrix tasks done "Review release notes"
matrix tasks list --include-done --text "release notes"
```

Use the exact list name with `add --list`. For similar task titles, copy the value after `id=` from the listing in place of the title. Use `matrix tasks edit --help` for the available fields, including `--reopen`. If a connection drops, check the list before repeating a change.

**Any program in this shell can read tasks and change writable lists on the configured account.** The task connection allows listing, adding, editing and completing tasks. It blocks deletion and access to files, events and contacts. To disable it, remove `services.nextcloud.agentTools.shellTasksUser` on mjolnir and rebuild that host.

##### Issues and mail

Use `pm shell project-manager` from any directory on either machine to open a terminal, or add the command and its arguments. Inside the shell, run the command directly, for example `matrix synapse rooms`.

```sh
pm shell project-manager codex
pm shell project-manager gh issue list --repo OWNER/REPO
pm shell project-manager glab issue list --repo GROUP/PROJECT
pm shell project-manager matrix synapse rooms
pm shell project-manager matrix synapse messages --unread
pm shell project-manager matrix synapse messages --room you@example.com --limit 10
pm shell project-manager matrix synapse search "release date"
pm shell project-manager matrix synapse show m:abc234
pm shell project-manager matrix synapse thread m:abc234
```

Use a mailbox address from `rooms` and a message reference from `messages` or `search`. Reading leaves the read markers alone. The timeline includes your own replies. `thread` shows the original message and the latest 20 replies by default. Add `--limit 100` to see more.

**Any program in this shell can send real email.** The following commands send immediately through the selected mailbox or reply in the original thread. Use `--body -` to read text from standard input.

```sh
pm shell project-manager matrix synapse send --from you@example.com --to them@example.org --subject "Release" --body "The build is ready."
pm shell project-manager matrix synapse reply m:abc234 --body "Thanks for confirming."
```

Only the configured Postmoogle mailboxes are available through the mail connection.

</details>

<details>
<summary><h3>oracle</h3></summary>

</details>

<details>
<summary><h3>password-watch</h3></summary>

</details>

<details>
<summary><h3>project-manager</h3></summary>

#### Merge a branch with pm

Run `pm pm main` to fetch and merge `main` from `origin`. Omit the branch to use the current branch's name. A successful merge prints a summary such as `.: merge main success (3 commits merged)`. The count includes only commits the fetched branch added to your history. It excludes the new merge commit and shows zero when you are already up to date. Use `--verbose` to see Git's output too.

#### Prepare and commit changes with pm

Codex and Claude share [the issue and commit rules](matrix/home/project-manager/agent-workflow.md). If you give no issue, they skip the tracker and write an unnumbered title. They never create an issue. For each issue you name, they reopen it if closed, mark it `working on` and switch it to `test waiting` when the work is ready to test. They leave the issue open and preserve its other labels.

The agents prepare `Commit.md` in the root of the checkout and leave committing to you. Start each entry with `[FEATURE]` or `[FIX]` and a title. Prefix it with a number such as `#42` only when the change belongs to that issue. Add a `Files:` list of paths from the root. `pm c` commits each entry in order and leaves the file list out of the message.

```md
#42 [FIX] Keep users signed in

- Keep the session when a request times out.

Files:
- src/login.py
- src/session.py @1,3

[FEATURE] Add a sign-out button

- End the session when the user signs out.

Files:
- src/menu.py
- src/session.py @2
```

1. Run `pm c --hunks src/session.py` to see the numbered edits in a shared file. Each group of adjacent changed lines gets one number.
2. Use a plain path for the whole file or add `@1,3` to take just edits 1 and 3. Use each edit at most once. Only tracked text files with unchanged permissions can be split.
3. Run `pm c --dry-run` to check the draft and preview the file lists.
4. Run `pm c` to commit. Unlisted changes stay as they were. If you rename a file, list both paths in the same entry.

A single entry can omit `Files:` to include all changes in this repository. For several entries, every entry needs a file list. If a listed file has both staged and unstaged edits, resolve that split first. The command also accepts `commit.md` or `commit-changes.md`.

After each success, `pm c` removes that entry and updates the remaining edit numbers. If a commit fails, fix the problem and run `pm c` again. The draft disappears after the last success.

**During a merge**, resolve the text conflicts and list those files in the first entry of `Commit.md`. This example covers a conflict in `src/login.py`.

```md
[FIX] Resolve login changes

Files:
- src/login.py
```

Run `pm c --dry-run` to review the full merge, including changes Git merged automatically. Run `pm c` to finish the merge with the first message and commit the remaining entries separately. If you split a resolved file, assign every edit and put all changes needed for the merge in the first entry.

Leftover conflict markers block the merge. Resolve and stage binary, deletion and other non-text conflicts yourself. List any files you staged yourself in the first entry. If Git has no record of its automatic result, list all staged files. Finish a cherry-pick or revert separately.

Use `pm c "message"` for one manual commit across the checkout and its nested repositories. This leaves drafts in place. Use `pm sent <branch>` to commit the draft, sync with the branch and push, or `pm sent "message" <branch>` for a manual message.

#### Open a project in tmux

Run **`pm --pick`** in a host terminal. Search by project or machine in fzf and press Enter. The list includes local projects and projects on reachable machines in `services.t3code.projectHosts`. Each machine needs the updated `pm` and lists folders with a `branches/main` checkout under its own projects directory. Remote sessions run over SSH.

If the project session already exists, `pm` attaches to it or switches the current tmux client to it. Your windows and running commands stay as you left them. A new session starts on **main** with these windows in order.

| Window | Folder | What opens |
| --- | --- | --- |
| 1. EDITOR | `branches/main` | `nvim .` |
| 2. build | `branches/main` | Host shell |
| 3. main | `branches/main` | `pm shell codex resume --last` on the left and a host shell on the right |
| 4 onward | Each other checkout under `branches*` | The same split in that checkout |

#### OpenShell projects on nebuchadnezzar and mjolnir

**Each machine has one shell and one T3 environment per project.** Run `pm shell` in `~/Projects/Kaizen` or any folder below it. Both `Kaizen/branches/debug2/src` and `Kaizen/assets` open the same `kaizen` sandbox. The terminal keeps your current directory. T3 opens `/sandbox/Projects/Kaizen`. Running `pm shell` in `~/Projects` itself or outside a project exits with a message.

Use `pm shell --pick` to choose a machine and a project explicitly. Use `matrix shell --pick` for independent shells declared in Nix on this machine. The laptop uses `~/Projects` and mjolnir uses `~/Storage/Projects`. The launcher lists the real, visible directories directly below that machine's projects folder. Selecting the other machine runs the launcher there over SSH.

On **mjolnir's shared T3 web page**, open **Project shells**. Filter by machine or project name. **Running** shows active project sandboxes and their live tmux session names. **Create** starts a new shell for that project. **Start** reopens a stopped one. **Reconnect** renews that browser's connection if it was lost. A machine that cannot be reached is reported separately.

Use **the same private web page on desktop and phone**. Sign in once in each browser with a fresh full-access link from the Matrix vault's `key-server-t3code-pairing` entry. Each link works once. Run `matrix vault create-key t3` if you need another. A trusted browser with full access to this page can open **every listed project on both machines**, including its secrets and authorized Android devices.

Run `pm shell`, `pm shell claude` or `pm shell codex` in a folder on either machine. A visible shared page checks for new shells every 15 seconds and also checks when you return to the tab. It uses T3's pairing command and the existing private connections between machines. Each browser saves its own connection. You don't need a per-project key, a T3 Connect account or an external relay. Failed pairings retry automatically, with up to five minutes between attempts. Stopped shells stay stopped until you start them.

Under **Project shells**, **T3 OK** means mjolnir reached the same T3 environment that the project machine found inside the shell. **GitHub** and **GitLab** show whether the shell can read the signed-in account. **Android** shows whether the machine has an authorized device ready. **No device** is normal with no phone attached. The checks return status without account details or device numbers.

Checks run in the background even when the page is closed, about every five minutes when healthy and again after a minute on failure. If the service that connects a running shell to the private network stops, the next check restarts that service. If an older shell shows **Ready** with a **Start** button, choose **Start** once to register it with T3 while keeping it running.

`pm shell` and its agent commands run directly in the current terminal. Your host tmux session keeps its shortcuts and controls the pane. In T3, start a thread with **Current checkout** for a separate terminal in the same sandbox. T3 shares project files and history but cannot take over a command running in the host pane. If you started tmux yourself inside the sandbox, use `tmux attach -t <name>` in T3 to join that session. Two folders can use the same Git branch independently. No checkout is converted to a worktree.

The sidebar shows threads. To find a project with no threads, open **Filter threads by project** next to Search. Pin a project there to keep it visible.

**Before moving from branch shells, finish work in the old terminals.** Run `pm shell stop` once in each affected project on its host. This stops the project and its old branch shells that still have branch directories, including their T3 connections. Run `pm shell` to open the shared project shell. Existing project history and its T3 port stay in use. Old branch histories remain in separate volumes. The launcher leaves any previously paired environments in your browser alone.

#### Project skills

Run `pm shell skill` in the project's **host** terminal. Use **Tab** to mark one or more skills in `fzf` and **Enter** to save. With nothing marked, Enter chooses the highlighted row. **Esc** keeps the previous selection. Run the command again to edit your choices.

**For Android apps**, select [android](matrix/skills/android/SKILL.md). The picker shows the tools, variables, host shares and switches associated with each skill. Use `pm shell config` to check the result. After finishing work in a running project, run `pm shell stop` and reopen it with `pm shell`. This applies to every branch and T3 on the selected machine.

The [Android settings](matrix/skills/android/shell.nix) add `aapt`, `android-tools`, `apksigner`, `bundletool` and `fdroidserver`. They set `ANDROID_HOME` and `ANDROID_SDK_ROOT` to `/sandbox/Opt/Android/Sdk` and enable `builds` and `adb`. **The whole host folder `~/Opt` is readable at `/sandbox/Opt`, and its programs can run there.** The mount is read-only. Both the terminal and T3 can access every device authorized on the host ADB server when networking is on. The skill tells the agent to test on one device you offer and to ask when you haven't chosen one, even if just one is connected.

Explicit project settings take priority. For example, `pm shell config adb off` keeps device access off with Android selected. Run `pm shell config adb reset` to follow the skill again. Removing a skill drops its defaults. Choices you saved separately and defaults from other selected skills stay in effect. If a previous SDK removal blocks the broader share, review it before using `pm shell path reset ~/Opt/Android/Sdk`.

To include Android automatically in `pm shell` and T3, set `services.t3code.projectSkills` in `matrix config <host> t3code` on each development host. The host setting uses the exact project folder name and applies to every branch.

```nix
services.t3code.projectSkills.Matrix = [ "android" ];
```

Run `pm shell skill list` to see which skills come from Nix. The picker and `pm shell skill reset` only change manual selections. After changing the Nix setting, rebuild the host, run `pm shell stop` in the project and reopen with `pm shell`.

The separate [`matrix shell config`](#edit-matrix-and-check-a-host) includes the [Matrix skill](matrix/skills/matrix/SKILL.md) and uses read-only phone checks. To use the Matrix skill in the project shell too, run `pm shell skill` there and choose `matrix`. Codex and Claude link to the [shared copy](#editing-shared-skills) at `/sandbox/skills/matrix/SKILL.md`, including in T3. Editing the skill itself needs no restart.

Both hosts offer the public skills in `services.t3code.skillPool`. To add your own without a rebuild, create `Common/skills/review/SKILL.md` under the host's projects folder. Give the folder and skill the same lowercase name.

```md
---
name: review
description: Review changes to a command and its help text.
---

Check that each new flag appears in the help and has a working example.
```

Keep only public material in a skill. The launcher copies `SKILL.md` and files under `agents/`, `assets/`, `references/` and `scripts/`. It skips hidden files and symbolic links. A packaged skill takes priority over a Common skill of the same name. A skill you installed directly in an agent's home stays in place.

To associate defaults with a skill in either pool, configure its name on the host and apply the host configuration. For example, the following settings give `review` a formatter and read-only tools.

```nix
services.t3code.skillSettings.review = {
  packages = [ "nixfmt" ];
  environment.REVIEW_TOOLS = "/sandbox/review";
  paths = [ { source = "~/review"; target = "/sandbox/review"; mode = "rx"; } ];
};
```

Only the host declares these settings. Editing a skill cannot grant more access. Package names follow `pm shell package add`. The launcher combines packages across selected skills, skips missing shares and rejects conflicting values for the same variable or share. Use `builds = true;` or `adb = true;` only for skills that need those permissions. Keep secrets out of environment defaults.

#### Project settings

Run `pm shell config` in the host pane to see the project's network and build settings, packages, skills, host shares, permissions and environment variables. Entries marked **required** support the shell and T3. To change another project, add `--host mjolnir --project Kaizen` to a settings command. The settings stay on the selected machine.

After changing selected skills, packages, access or environment variables, finish your work and run `pm shell stop` followed by `pm shell` once for the project. The launcher refuses new connections to a shell with outdated access settings. You can use `package`, `skill`, `path` and `env` directly under `pm shell` or under `pm shell config`.

| Command | Result |
| --- | --- |
| `pm shell list` | Show each local project once, including projects with no sandbox yet |
| `pm shell list --host mjolnir` | Show mjolnir's projects and sandbox status |
| `pm shell` | Use this project's shell from the current folder |
| `pm shell claude` or `pm shell codex` | Start an agent in that sandbox |
| `pm shell codex resume --last` | Continue the most recent Codex conversation in the current folder |
| `pm shell codex --host nebuchadnezzar MatrixProject/branches/debug` | Use the named checkout on the laptop |
| `pm shell config` | Show defaults and changes for this project |
| `pm shell config network off` | Keep Claude and Codex model access while blocking other outbound access, including GitHub, GitLab and Android devices |
| `pm shell config network on` | Restore the host's internet proxy and tool sign-ins |
| `pm shell config adb off` | Disable the direct Android device connection independently of the web proxy |
| `pm shell config adb on` | Enable the direct connection when networking is on. The Android skill supplies the client |
| `pm shell config adb reset` | Follow the skill selection. ADB is off without a skill that enables it |
| `pm shell config builds on` | Enable device and system builds through `pmc` and share the host's build memory budget |
| `pm shell config builds off` | Keep local builds and checks available and turn off device and system builds through `pmc` |
| `pm shell config builds reset` | Follow the skill selection. Device and system builds are off without a skill that enables them |
| `pm shell package list` | Show required, default, skill, added and removed packages |
| `pm shell package add nixfmt nixd` | Add the Nix formatter and language server |
| `pm shell package remove firefox nixd` | Remove a default package and an extra package |
| `pm shell package reset firefox` | Restore the default package |
| `pm shell skill` | Choose shared skills and their packages, environment and access |
| `pm shell skill list` | Show saved and available skills on this machine |
| `pm shell skill reset` | Clear manual selections and keep skills configured in Nix |
| `pm shell path list` | Show default and custom shares, their shell locations and permissions |
| `pm shell path a-w ~/Projects/Kaizen` | Make Kaizen read-only in its own shell |
| `pm shell path reset ~/Projects/Kaizen` | Restore the default read and write access |
| `pm shell path remove ~/Opt` | Disable the Android skill's host share |
| `pm shell path add a+rx ~/.mozbuild` | Read the Mozilla tools and run existing executables |
| `pm shell path a+w ~/.mozbuild` | Also allow changes to those host files |
| `pm shell path a-w ~/.mozbuild` | Drop write access while keeping read and execute access |
| `pm shell path add a+r ~/notes.txt /sandbox/notes.txt` | Share one read-only file |
| `pm shell path add a+rw /dev/shm` | Enable private shared memory for build workers |
| `pm shell path remove ~/.mozbuild` | Remove a share |
| `pm shell env set JAVA_HOME=/sandbox/jdk` | Set or replace a non-secret environment variable |
| `pm shell env add LANG` | Copy the current value from the selected machine |
| `pm shell env list` | Show default values and project changes |
| `pm shell env remove JAVA_HOME` | Leave this variable unset, even if it has a default |
| `pm shell env reset JAVA_HOME` | Restore the default for this variable |
| `pm shell add --pick` | Manually pair a project in the browser if needed |
| `pm shell pair --pick` | Choose a project and get a one-time link for **Add environment** in T3 |
| `pm shell t3 --pick` | Start or reopen a paired T3 environment and print its web address |
| `pm shell stop` | Stop this sandbox and its T3 connection while keeping its files and history |

OpenShell allows 19 characters, so the launcher shortens long project names and adds a number if a name is taken or retired. After a settings change, the replacement sandbox uses the same project data and T3 port. Leave the previous sandbox stopped because both use the same data. Network rules approved separately belong to the old sandbox. Use `matrix clean --openshell` to review retired sandboxes before deleting them.

**By default each agent can read and change the entire selected project**, including sibling branches, assets, builds, scripts and secrets. Changes are live. Removing the project share leaves a private project directory inside the sandbox. The private data volume still holds the project's Claude, Codex and T3 history. The launcher copies the machine's global Claude instructions, Codex's own `AGENTS.md` when present and the three project script reference files from Common.

Project shells and their T3 terminals include `pm`, `pmc`, Git, Git LFS, GitHub and GitLab tools, Java, Gradle, Kotlin, Flutter, Node.js, Python with project script libraries, C/C++, Go, Rust and media tools. Gradle keeps its cache with the sandbox's data. Choose the [Android skill](#project-skills) for the SDK, device access and Android-specific commands.

Extras come from the pinned Nix package collection. The host builds the selected tools into an image through `pmc limited` before saving a custom selection. Removing a package removes its commands from the image's program list. Other packages may still need it as a dependency. Use the network and path settings to control access. The host's Nix daemon and private store remain outside the sandbox.

For a Mozilla Android checkout, you can use the following example if the selected machine has these versions installed. Write access lets shell tools change the host's Mozilla tools and caches.

```sh
pm shell path add a+rwx ~/.mozbuild
pm shell path add a+rw /dev/shm
pm shell env set JAVA_HOME=/sandbox/.mozbuild/jdk/jdk-17.0.20.1+1
pm shell env set ANDROID_HOME=/sandbox/.mozbuild/android-sdk-linux ANDROID_SDK_ROOT=/sandbox/.mozbuild/android-sdk-linux
```

Use `a+` to add permissions, `a-` to remove them or `a=` to replace them. Shares always include read access. The `x` flag allows direct execution of host executables. An interpreter can still read a shared script. The launcher leaves host permissions unchanged. A single-file share uses a hard link on the same filesystem as your home directory. If your editor replaces the file, reopen the stopped sandbox to refresh the link. Share a folder for tools that replace files as they save.

Paths under the owner's home map to the same location under `/sandbox`. Other sources default to `/sandbox/shared/<name>`. Give a different target as the last argument if needed. Quote remote paths so the selected machine expands them, for example `pm shell path add a+rx '~/.mozbuild' --host mjolnir --project Kaizen`. The special `/dev/shm` entry uses the sandbox's own memory. The host's systemd user session and desktop sockets stay private.

Use `pm shell env set 'PATH=$HOME/bin:$PATH'` to extend the shell's command search path. The launcher stores values on the owning machine and passes them to OpenShell as visible command arguments. Use providers for passwords and tokens.

**Copy and paste in Codex** uses the [same shortcuts as named shells](#copy-and-paste-in-tmux). Press **Ctrl+V** to attach an image in `pm shell codex` or **Alt+V** if you started Codex inside `pm shell`. Over SSH, use **Ctrl+Shift+V** for text in Ghostty.

If SSH back to the laptop is unavailable, run `pm shell codex --host mjolnir Kaizen/branches/main` directly on the laptop to open a new session with local clipboard access.

**Codex and Claude default to `max` reasoning effort in PM project shells.** Codex keeps the selected machine's model, keyboard shortcuts, Vim mode, fullscreen and notification preferences. Opening the project refreshes the Codex effort setting even if the desktop uses another level. Use `/model` in Codex or `claude --effort high` in the shell to choose a different level for a session. Codex's `/model` lists every model CLIProxyAPI serves, including the Claude models, and then the selected model's effort levels.

Opening a shell refreshes the Matrix tmux colors, status bar, history, pane and window shortcuts, mouse and editing settings. Host plugins, desktop session restore and host project helpers stay on the host. The sandbox keeps its own sign-in setup, permissions and trusted projects. Older images use Neovim if Vim is missing.

**Networking is on by default.** Project shells, the shared T3 server and the default OpenShell image have unrestricted outbound access through the owning machine's proxy. This includes private services and the host's own local services. Tools can send project files and secrets to any destination. The proxy listens only on `127.0.0.1:3129` on each host. Only the connection to this proxy uses OpenShell's uninspected relay. Websites still present their certificates to the client.

With `pm shell config network off`, the project starts without the proxy rule, GitHub and GitLab sign-ins or the Android device connection. Claude and Codex keep their separate model connections. T3 still connects to the project and shows disabled checks as **off**. The shared T3 server and other projects keep their settings. Removing individual proxy variables alone leaves the proxy reachable.

Shells set the standard web proxy variables for HTTP and HTTPS. For other TCP clients, select SOCKS5 with remote name lookup at `socks5h://host.openshell.internal:3129`. There is no list of approved sites. Programs that ignore proxies still use OpenShell's normal rules for direct connections. The proxy does not provide direct UDP or ping. Check a connection with `curl -fsSL https://product-details.mozilla.org/1.0/firefox_versions.json`. On the host, `systemctl --user status matrix-openshell-network` shows whether the proxy is running.

In new project shells, Java downloads go through a relay at `127.0.0.1:3129` inside the shell. It passes traffic to the same host proxy and uses at most 64 of OpenShell's 96 connections. It releases the connection to the host when the server closes, even if Gradle keeps its end open. This leaves room for other tools during builds.

Git uses the Matrix author and branch defaults. The terminal also shares Vim, Neovim and GitLab preferences. With networking on, Codex and Claude can run the installed tools and use the host proxy. OpenShell signs `gh` and `glab` in through the owning machine's vault. **Both tools can do everything their tokens allow**, including posting comments, updating GitHub Projects and deleting data. Any process in the project shell can invoke these tools.

OpenShell supplies each credential only to the configured program at its service's HTTPS address. Additional tools that need credentials require a matching `services.openshell.projectCredentials` entry for the program, vault item, header, variable and destination. Adding a package alone grants no vault access.

Opening an existing project from the host or using **Start**, **Connect** or **Reconnect** in T3 attaches any missing tool providers without stopping the sandbox. OpenShell gives the new settings to fresh sessions. If an older Codex session reports that GitHub is logged out, run `pm shell codex` from the same folder on the **host**. For an older T3 server that started before the providers were attached, finish your work before running `pm shell stop` and `pm shell t3` on the host.

Check GitHub from a fresh project shell with `gh api user --jq .login`. A regular `curl` request to the same site uses the network proxy without the vault token. No manual `gh auth login` is needed.

If reads work but writes return `policy_denied`, apply the updated NixOS configuration on the machine that owns the project shell. OpenShell refreshes the rules even when the vault key stays the same. The following commands test POST requests and GraphQL mutations by rendering Markdown and asking GitHub for a type name. They leave issues and projects unchanged.

```sh
gh api /markdown -f text=check
gh api graphql -f query='mutation Check { __typename }'
glab api -X POST markdown -f text=check
```

With the Android skill and networking enabled, run `adb devices -l` inside the shell to see the devices attached to the **selected machine**. Choosing mjolnir from the laptop uses mjolnir's phones. The launcher starts that machine's local ADB server and lets the packaged and Android SDK copies of `adb` reach it through OpenShell. **Project agents can install apps, debug and control every device authorized on that server.** Approve a new phone's USB debugging prompt on the phone. No ADB key or USB device is mounted in the sandbox.

`pm shell codex` runs the packaged Codex directly. The shared background server runs a copy from writable storage that OpenShell can block. If an older session keeps reconnecting, exit Codex and run `codex --no-daemon` inside the project shell.

**Local builds and checks work by default.** With `builds off`, `pmc` runs them inside the project container. For example, use the following commands in the relevant checkout.

```sh
pmc limited nix flake check
pmc limited nix-instantiate --parse flake.nix
pmc cargo build debug
pmc limited npm run build
pmc limited ./gradlew test
```

Project test scripts work both directly and through `pmc scripts`. Checks that import `<nixpkgs>` use the public source pinned in the shell image. A flake uses its own inputs. Checks that need a machine's private configuration or hardware file still need to run on that machine.

Nix writes results to a private store in the project's data volume. OpenShell filters system calls and blocks Nix from installing a second filter, so the project image disables Nix's extra filter. The host keeps its own settings. Standard binary caches use `/nix/store`, so the private store may need to compile dependencies from source. Use `pmc limited nix flake check --no-build` to check the configuration without building the test packages.

**Device and system builds** start off for each project on each machine. Selecting `android` enables them by default, including Android app builds and installs and NixOS system builds. To enable builds independently of the skill selection for every branch of a project, finish any running work and use these commands in the project's **host terminal**.

```sh
pm shell config builds on
pm shell stop
pm shell
```

The launcher checks the connection when opening the project. Inside the shell, `pmc limited cat /proc/self/cgroup` should show `/pmc.slice/`. For Android, use `pmc build debug` to build or `pmc run debug SERIAL` to build, install and start the app on the chosen device. Device access still depends on networking and the separate `adb` setting. For an offline build, the dependencies must already be available.

**Manage Android repositories from any folder**

`pmc repo manage` lists the apps, version names and Android codes published in `test` and `myrepo`. It checks the public indexes first and labels local copies when offline. Add `--ask` for a menu that confirms each change. Without `--ask`, browsing is read-only and complete edit and removal commands take effect immediately.

```sh
pmc repo manage
pmc repo manage test org.example.app.test
pmc repo manage --ask
pmc repo edit myrepo org.example.app title "Example Reader"
pmc repo edit test org.example.app.test notes test-4 "Fixed login" --lang en-US
pmc repo remove test org.example.app.test test-4
pmc repo remove myrepo org.example.app 61 62
pmc repo remove test org.example.app.test all
```

Copy the app ID from the list. Select a build by version name, `test-N` or Android code. When several builds have the same name, use their codes. Use `all` alone to withdraw the whole app. A missing version stops the command.

Edits can change the `title`, `summary`, `description` or one build's `notes`. They default to `en-US` and persist across uploads. Changes need the machine with the synchronized repository, its signing key and `scripts/publish-fdroid-manage.sh`. The publisher checks the public index again, signs the updated index and uploads it. It keeps withdrawn APKs locally in `cache/withdrawn/` and refreshes test links on the GitHub roadmap.

**Android builds and releases**

Run these commands in the app's branch folder. Missing information stops the command and names the settings to supply. Add `--ask` to answer questions in a terminal. Use `pmc build test` or `pmc build release` when you only need a local file.

```sh
pmc run
pmc test
pmc publish --status
pmc publish github myrepo
pmc publish fdroid --version 2.3.0
pmc publish playstore
pmc publish all
pmc republish github fdroid myrepo --version 2.3.0
```

`pmc run` builds and starts the debug app. `pmc test` uploads one signed ARM64 APK to the test repository. On branch `v2.3.0`, the first test is `2.3.0-test.1` even if the last upload was for 2.2.0. Both `pmc build test` and `pmc test` pass the chosen version and Android code to the build script before it can change folders. A different version inside the APK stops the upload. On branches like `main`, set `PMC_ANSWER_COMING=2.3.0` if the upcoming version is unclear.

If each upcoming version installs as a separate test app, add `# PMC_TEST_PER_VERSION=1` to `scripts/build-apk-test.sh`. On `v2.3.0`, pmc expects `org.example.app.test.v2_3_0` for `org.example.app` and counts its tests separately. A saved answer for another version stops the command before it can reuse or build an APK.

`pmc publish` and `pmc test` reuse a matching APK from the same clean Git commit. For example, after `pmc build test`, run `pmc test` to upload that file with its original test number. The hidden build record in `builds/` lets pmc check the exact files, build options and version before verifying the signature again. Missing or changed files trigger a new build. Play also needs a matching bundle. `pmc republish` always rebuilds.

Each upload to `myrepo` or the test repository keeps the two newest version names for that app ID, ordered by Android version code. Several APKs of one release count as one version. Tests such as `test-3` and `test-4` count separately. The publisher moves older files to `cache/withdrawn/` and removes them from the server. Other apps, listing edits and index repairs are unaffected.

The shared test publisher checks GitHub access before building. It uses the current checkout's GitHub origin. For example, a test of `example/Mobile` creates or reuses **Mobile Roadmap**, adds only the tested version column, and puts a link labelled `test-4` there. A withdrawal replaces the link with the newest remaining download or clears it. Existing cards and other text stay in place.

Use the same updated publisher on every upload machine. It checks the public index and the server's APK files, restores missing tests, verifies their hashes and signatures, and checks for competing uploads. To repair an incomplete index without building, run `PMC_ANSWER_ADD=n PMC_ANSWER_UPLOAD=y pmc scripts publish-apk-test` from the project that owns the shared publisher. This signs and uploads the index and finishes any queued withdrawals.

Keep the original signing key so testers can install updates. If an existing test app's certificate is named `Android Debug`, put `# PMC_APP_ID=org.example.app` and `# PMC_TEST_CERT_SHA256=<64 hex digits>` in `scripts/build-apk-test.sh`. Use the real base app ID and the public certificate fingerprint from a trusted earlier test APK. Check it with `pmc limited apksigner verify --print-certs <apk>`. The key and the finished test APK must match that fingerprint and any signer in the test repository. `pmc` rejects debuggable APKs and never allows `Android Debug` certificates for production.

For a release, use a branch like `v2.3.0` or `release/2.3.0`, or pass `--version 2.3.0`. Before building, pmc requires `<project>/builds/release-2.3.0.json`. Ask the coding assistant to prepare for publishing or copy `~/Projects/Common/templates/release-X.Y.Z.json` and fill in the actual changes. Keep each language to 1–500 characters and include notes for each selected store.

```json
{
  "version": "2.3.0",
  "fdroid": {"en-US": "You can now export bookmarks from Settings."},
  "playstore": {"en-US": "Save a copy of your bookmarks from Settings."}
}
```

pmc checks the selected stores, the project's version and saved build history to choose the Android version code. It also checks the shared repository index when available, even for a GitHub-only release. Older APKs built separately for each processor can have higher codes than the GitHub download. A second store can use the same code for the same version. A correction needs a higher code.

Add `applicationId` or a numeric `versionCode` when pmc cannot infer them. Keep the Android signing settings in `secrets/key.properties` or supply `--key`. Public certificates identify the previous signer. The private key must be available locally.

For Flutter projects, pmc prefers `<project>/tools/flutter/bin/flutter` when available. A release stops if the installed version differs from a numbered version in `.fvmrc`.

| Destination | What pmc sends |
|---|---|
| `github` | One signed ARM64 APK or the complete set of three processor builds, plus any checksum files. Push the source commit first. GitHub notes come from commit titles. |
| `myrepo` | The new APK and `fdroid` notes go straight to the configured repository. Each app needs its `apps/<app>.conf` and `.yml`. |
| `fdroid` | A GitLab merge request on `fdroid/fdroiddata` with the build recipe pinned to the pushed commit. Sign in with `glab`. pmc finds or creates a GitLab fork. Set `PMC_FDROID_FORK_ID` to select one by project number. For a new listing, provide `fdroid/<applicationId>.yml` or `builds/fdroid-<applicationId>.yml` with the build recipe. The manual wizard is available with `pmc fdroid --ask`. |
| `playstore` | A signed Android App Bundle and the `playstore` notes, submitted for review on `production` by default. Set `PMC_PLAY_TRACK` to choose another track. All projects use the shared `key-playstore` vault entry. |
| `all` | Publish to all four destinations. Only a selection that includes Play builds a bundle. |

A project’s `build-apk-release.sh` can produce three APKs for `pmc publish github` or `pmc republish github` even when F-Droid is omitted. Use one filename prefix followed by `-armeabi-v7a.apk`, `-arm64-v8a.apk` and `-x86_64.apk`. For base code 68, pmc checks for codes 681, 682 and 683 respectively, one app, one version and the same release key. The next correction uses base code 69. When selected, myrepo receives the ARM64 APK with code 682 and Play receives the bundle with base code 68.

**Set up Google Play once on the host**

Enable the Google Play Android Developer API in Google Cloud. In Play Console, invite the service account's email and grant it release access to each app it should publish. Save the complete Google Cloud service account JSON file in the project's `secrets/` folder. Keep the Android signing key in its existing location.

Import the JSON on a host signed in to Matrix Vaultwarden. Then check access from the app's branch folder.

```sh
matrix vault key add playstore < ~/Projects/Example/secrets/playstore.json
pmc publish playstore --status
```

To rotate the key, use `matrix vault key edit playstore` with the replacement JSON on standard input. Run `matrix vault pull` on other publishing hosts. After a reboot, pmc tries to refresh a missing vault copy automatically. It reads only the `key` field of `key-playstore` into the Play client at runtime. Existing projects can still use `secrets/playstore.json` when the entry is absent. A duplicate or invalid vault entry stops publication before the build.

**Prepare F-Droid releases**

Put the `fdroid` notes in the app's own `fastlane/metadata/android/<locale>/changelogs/<versionCode>.txt` files before committing. F-Droid reads those files from the app source. Myrepo receives the same notes directly from the release JSON. When updating an open request, pmc removes changelogs added for the old code by earlier versions of pmc.

For Flutter recipes that build three APKs using `10 * %c + 1`, `+ 2` and `+ 3`, set the base code in `pubspec.yaml`. For example, `version: 2.3.0+42` gives ARM32 code 421, ARM64 code 422 and x86_64 code 423. Include `421.txt`, `422.txt` and `423.txt` for each language. Push that commit before publishing. A correction needs a higher base code in the new commit.

Run `pmc publish github fdroid --version 2.3.0` or, for a correction, `pmc republish github fdroid --version 2.3.0`. For these split recipes pmc builds the three signed APKs from the pinned source. It saves the files in `builds/fdroid/` and attaches them to GitHub. Selecting myrepo or Play too runs the usual project build separately with the base code.

Flutter can embed the full build path in `libapp.so`. When the recipe uses `/home/runner/work/<repo>/<repo>`, pmc uses Bubblewrap to show Flutter the same path without creating that directory on the host. Run this build on a host that allows private mounts. A project script that builds a single APK for this recipe must run `run_flutter` from the app's directory in the source copy.

Use `pmc publish fdroid` alone when GitHub already has the matching release. For split releases pmc checks all three public files against the tag, expected processor, version and signing key before submitting the recipe. It also checks the Flutter build path when present in each signed APK, including saved files and GitHub downloads.

`pmc publish --status` reads remote releases, app and test indexes, F-Droid merge requests and pipelines, and Play review states. It checks the GitHub APK for the version code and signing certificate. It reuses a local file with a matching GitHub checksum or downloads the APK to a temporary folder. Google Play can sign the APKs it distributes with a different key from the one used to upload a bundle.

Supply a destination to check just that store. Set `PMC_FDROID_REPO_URL` and `PMC_FDROID_TEST_REPO_URL` to override the public repository base URLs. A failed upload stops the command. Check status before retrying because an earlier destination may already have accepted the release.

`pmc republish` keeps the same version name and notes, uses a higher Android version code and skips Play. GitHub verifies the replacement files before retiring the old ones and moves the version tag to the corrected pushed commit. The release and its notes stay in place. Myrepo replaces that version's build. F-Droid updates the matching open merge request. Use a new release for Google Play.

The compatibility command `pmc [<kind>] build-publish <test|release>` also runs project publishing scripts. Scripts save outputs through `output_dir` or `PMC_OUTPUT` and receive only the current build's paths in `PMC_ANSWER_FILES`.

The host mounts a private socket directory read-only for this project. Its service checks the user and container of the connecting process and its parent, then asks systemd to move the parent into `pmc.slice`. It accepts no command line or process number. Build tools, their output and their children stay inside OpenShell. The host keeps its systemd and Docker sockets private.

With builds on, `pmc` uses the host's memory group when available. Device and system builds require a verified group. If the service is down, local jobs can still run inside the container. The host sets the budget, and sandbox commands cannot change it with `--memory`. The build group has separate CPU and process counts with the same ceilings as the project container.

The switch controls `pmc`. It checks the build kind, project script name and commands passed to `pmc limited`. Direct use of installed tools and commands hidden inside other programs follow the sandbox's existing permissions. Use `pm shell config adb off` to revoke direct device access. Host logins and system switches still belong in the host terminal. To restore the default, run `pm shell config builds off` there, then stop and reopen the shell.

`pm create`, `pm clone` and `pm new <name>` open a tmux session with the editor and a split main window. `pm new branch <name>` opens a new window. Branch creation keeps the existing push to the project's remote. **Alt+G** creates a branch and **Alt+U** opens an existing one. Claude runs in OpenShell on the left and the host shell is on the right.

For checkouts under `Matrix/branches`, those automatic Claude panes use [`matrix shell config`](#edit-matrix-and-check-a-host) when available. **Alt+U** looks for a previous conversation in that shell. The project shell and the former diagnostic shell keep their own histories. Running `pm shell` yourself still opens the project shell.

Automatic discovery runs on the shared web page. For a standalone T3 app, use `pm shell pair` and paste the link into **Add environment** within ten minutes. Opening the direct link by itself takes you to that project's own T3 page. A copy goes into the project's `secrets/` folder. T3 shows the machine and project together. If the sandbox itself stopped during a reboot, use **Start** or `pm shell t3` to reopen it. The laptop uses mjolnir for model requests, so both machines must be online for those requests.

</details>

<details>
<summary><h3>rsshub</h3></summary>

</details>

<details>
<summary><h3>security-manager</h3></summary>

#### Wi-Fi networks you trust

The Network tab of `matrix monitor` shows a machine in red while it is on a Wi-Fi you have not marked as trusted and neither a VPN nor Tor is on. Mark your own once, on any NixOS host.

| Command | What it does |
| --- | --- |
| `matrix security network trust` | Pick a Wi-Fi from the ones your devices were seen on. Add its name to skip the list. |
| `matrix security network untrust` | Take that back |
| `matrix security network wifi` | List every Wi-Fi seen so far and whether you trust it |

Syncthing shares the trust list in `~/.local/share/matrix/security-manager`. The newest decision for each name wins. Ethernet and cellular data need no trust entry. A password-protected hotspot named after a Matrix machine, with or without `-hotspot`, is trusted. Automatic protection treats open Wi-Fi as untrusted even when its name matches a trusted network.

#### Proton VPN on NixOS

On NetworkManager machines with Security Manager, Matrix looks for `key-wireguard-proton-<hostname>` in the vault. Machines importing `matrix/system/openvpn` also have the fallback `key-wireguard-proton-main_free`. Use a separate Proton WireGuard profile for each machine connecting at the same time.

To select the existing main key, run `matrix config <host> matrix/system/security-manager`. Under `options.services.security-manager`, set `"proton-key-vault": "key-wireguard-proton-main_free"`. Save and run `matrix build`. The service reads the key at runtime, including from the older item named `wireguard-proton-main-free`. The next build keeps any selection previously saved as `protonProfile`. Check `matrix security shield vpn status --json` for `"ready": true` before enabling auto-connect.

Use a downloaded Proton WireGuard configuration in the item's hidden `config` field. Matrix also accepts a complete download in `key` or notes, or separate `key`, `pub` (server public key), `host` and `port` fields. Use a numeric IPv4 endpoint. Matrix reads the vault on the host after a pull and keeps only the validated configuration in a root-only file under `/var/lib/matrix-proton` for the next boot.

If `ready` is false, check `profileError` in the JSON status. A key pair alone lacks the server endpoint. On a trusted connection, download the complete WireGuard configuration from Proton and save it as a private file. To keep the existing fields on a Matrix vault note, add the download with the following commands. Substitute your file path and keep the file out of Git.

```sh
matrix vault item edit key-wireguard-proton-main_free config < ~/Downloads/proton.conf
matrix security shield vpn status --json
```

The vault edit refreshes the local copy. Allow a few seconds for the service to import it. Check for `"ready": true` before enabling auto-connect. A successful handshake and route check change the state to `on` after you connect. If the item is a login, use a hidden custom field named `config` in Vaultwarden and run `matrix vault pull`.

With auto-connect on (the default), the firewall starts before NetworkManager. Wi-Fi association and DHCP must work for the tunnel to start. On untrusted Wi-Fi the pre-up hook starts WireGuard and direct Wi-Fi traffic stays blocked, including forwarded traffic, DNS and IPv6. The tunnel carries IPv4 and uses the profile's DNS. A missing profile, a failed connection or a captive portal can leave the machine offline. Use trusted Wi-Fi or Ethernet to fix the profile and run `matrix vault pull`. Automatic connections stop when the machine leaves untrusted Wi-Fi.

In **matrix monitor → Commands → Network**, choose **VPN auto-connect on** or **VPN auto-connect off**. The choice applies immediately on that machine and survives network changes and reboots. **Off allows direct internet access even on untrusted Wi-Fi.** It stops an automatic tunnel and leaves a manually started one running until you choose **VPN disconnect**. **VPN connect** still works with auto-connect off. Changing the VPN remotely can interrupt SSH.

Set `services.security-manager.protonAutoConnect` in `matrix config <host> matrix/system/security-manager` to choose the host default. A switch made in Monitor or the terminal takes precedence until you restore the default.

| Command | Result |
| --- | --- |
| `matrix security shield vpn autoconnect on` | Check the current network and automatically protect untrusted Wi-Fi. |
| `matrix security shield vpn autoconnect off` | Stop automatic protection and allow direct Wi-Fi. |
| `matrix security shield vpn autoconnect default` | Remove the saved choice and apply the host default. |
| `matrix security shield vpn connect` | Keep Proton connected even on trusted networks until disconnect or reboot. |
| `matrix security shield vpn disconnect` | Disconnect. With auto-connect on, untrusted Wi-Fi stays blocked until you reconnect or change networks. |
| `matrix security shield vpn status --json` | Check `autoconnect` for the effective setting and `ready` for a usable profile. The state changes to `on` after a recent handshake and an IPv4 route check. |

The existing `vpn up <file.ovpn>` command is for OpenVPN. Use one VPN at a time. With Tor, use `matrix security shield tor last` so Tor can use WireGuard. Tor cannot carry WireGuard's UDP transport.

</details>

<details>
<summary><h3>simplelogin</h3></summary>

</details>

<details>
<summary><h3>sms-bridge</h3></summary>

</details>

<details>
<summary><h3>snapcast</h3></summary>

</details>

<details>
<summary><h3>social</h3></summary>

On `mjolnir`, [Social](modules/server/social) keeps the **response** list in Nextcloud Tasks. It holds the messages that still need your answer. Each conversation gets one linked task:

- A message from someone else adds the task.
- Your reply checks it, wherever you wrote it. Without a reply, check it by hand.
- A newer message from someone else opens it again and keeps your edits to the task.

Fixed rules decide all of this, without AI. Social never sends replies.

| Source | What adds or reopens a task | What checks it |
| --- | --- | --- |
| Mail | A message in the Inbox of a selected mailbox | Your reply in the mailbox's Sent folder, or one sent from its Matrix room |
| GitHub | Any [notification](https://github.com/notifications) of the account about an issue, pull request, discussion or commit with a new comment, mention, assignment or review request, in any repository | Your comment or review |
| GitLab | An issue, merge request or comment in a project where you are a member. Elsewhere, your own or assigned ones and mentions | Your comment |
| Buy Me a Coffee | A note on a donation or membership | You, by hand. Buy Me a Coffee doesn't report replies |
| Failed builds | A failed GitHub Actions run in a repository under `githubOwners`. A failed GitLab pipeline in your projects or for your open merge requests | You, by hand |

Every source is checked each minute (`services.social.interval`). New mail arrives at once when the mail server supports IMAP IDLE, and so do failures the [GitHub and GitLab watcher](modules/server/synapse/github.nix) sees first. To check everything right away:

```bash
sudo systemctl start matrix-social-check
```

The manual check rereads Inbox and Sent headers back to the date Social was installed. Use it to recover missed mail without clearing saved progress. Replaying the same messages keeps completed tasks checked. Routine checks still pick up only new mail.

**Mail.** A task title looks like `reader@example.invalid · Meeting time`. The description contains the latest incoming email's text. The task's URL points to that exact message in its Matrix room, including replies inside a thread. The link appears when Postmoogle delivers the matching email. Social updates existing tasks in place and keeps fields you edited. Without a Matrix session, the URL opens Gmail or your mail program.

Choose mailboxes with `services.social.mailboxes` in `matrix config mjolnir modules/server/social`, each by account alias, address or the part before `@`. An alias takes priority. If several addresses share the same name before `@`, use an alias or full address to choose just one. Social leaves messages unread and skips newsletters, mailing lists, receipts and no-reply senders unless `skipAutomaticMail` is `false`. For a task it reads up to the first 256 KiB of the email, converts HTML to text when needed and leaves attachments out. The first check after upgrading also fills in older tasks from messages still in the Inbox.

**GitHub.** The notifications need a classic token with the `notifications` or `repo` scope. An empty `githubOwners` list selects the account's own repositories for failed builds. Closing an issue or publishing a release adds nothing.

**Buy Me a Coffee.** To list notes on donations and memberships, run `matrix vault key add buymeacoffee` and enter your [Buy Me a Coffee access token](https://developers.buymeacoffee.com/) at the hidden prompt. Social looks for `key-buymeacoffee` first. If you already use the `token` field on the `buymeacoffee.com` login, you can keep it there.

The [Buy Me a Coffee feeds](https://developers.buymeacoffee.com/#/apireference) don't include the private Messages inbox. Social also checks the selected mailboxes for English alerts such as “Ada sent you a message” from Buy Me a Coffee, even from a no-reply address. These work without a token. The first check after upgrading recovers matching alerts still in the Inbox.

You can rename the list in Nextcloud, because Social remembers which one it uses. Only messages since the service was installed are listed.

The [host setup](matrix/system/social) refreshes a private account file from the vault, with passwords for the selected mailboxes only. Social keeps its progress in `/var/lib/matrix-social`. Check the worker with `systemctl status matrix-server-social.service` and errors with `journalctl -u matrix-social-accounts -u matrix-server-social -u matrix-server-synapse-github`. A lasting problem is logged once, and again when it is solved.

</details>

<details>
<summary><h3>ssh-link</h3></summary>

#### Approve remote sudo with a fingerprint

On Nebuchadnezzar, open `ssh mjolnir` or `ssh-mjolnir` and use sudo as usual.
When sudo needs authentication, the laptop shows **sudo on mjolnir**. Touch the
reader once. A missed scan or a 12-second timeout brings up the server password
prompt. To go straight to the password, connect with `ssh -a mjolnir`.

**Only touch the reader for a request you just made.** Another process running
as your account on the server could also request a scan while the connection
is open. The notification identifies the server but cannot confirm the command.
The laptop checks for an active, unlocked local session and sends a signed
reply. This check sends no fingerprint data or private key over SSH.

After these settings reach `main`, run the following on the laptop in order.

```sh
matrix build
matrix vault create-key fingerprint-sudo
matrix build mjolnir
ssh -t mjolnir 'sudo -k id -u'
```

The last command requests a fresh check and should print `0`. The pairing step
creates a separate key per destination under `/var/lib/matrix-fingerprint-sudo`
and puts only its public half in the vault. Run it again after reinstalling the
laptop or adding a server, then rebuild the destination. Existing keys are reused.

To add another trusted NixOS server, import [fingerprint-sudo](matrix/system/fingerprint-sudo)
on both computers and set `matrix.machine.sudoReaders = [ "nebuchadnezzar" ];`
on the server. The reader needs SSH access, an enrolled finger, desktop
notifications and [the Matrix SSH client settings](matrix/home/ssh). Remove
the reader from the list and rebuild the server to revoke access.

Terminal logins and direct `ssh -t mjolnir 'sudo …'` commands use a separate
connection for fingerprint requests. Background jobs keep using ssh-link.
If a tmux pane outlives its SSH login, open a fresh shell to use the reader again.

</details>

<details>
<summary><h3>stemdeck</h3></summary>

</details>

<details>
<summary><h3>storage-manager</h3></summary>

</details>

<details>
<summary><h3>storage-watch</h3></summary>

</details>

<details>
<summary><h3>superproductivity</h3></summary>

</details>

<details>
<summary><h3>synapse</h3></summary>

#### Matrix

The [Matrix room bridge](modules/server/synapse/matrix.nix) on `mjolnir` alerts the room owners about wrong PINs and passwords, failed SSH logins and suspicious access. Each failure goes ahead of queued routine messages, even when several attempts come from the same address. Logos checks for failed unlocks once a second.

The bridge also mentions the owners when a NixOS host starts applying security fixes. It reads the update event over the same SSH connection settings as a remote build. The host key must be known. This includes public build targets such as osiris for that event alone. No host needs the bot's password to report an update.

The bridge checks [official NixOS announcements](https://nixos.org/blog/announcements-rss.xml) and warns the owners once per newer stable release, including one already available when it starts. It compares the announcement with the release running on `mjolnir`. The notice links to the announcement and makes no changes to any host.

Each log reconnects independently and reads recent entries again to catch failures that happened offline. The bridge remembers which entries it has posted. Delivery still depends on a working connection to the device and to Synapse.

The bridge checks storage on each trusted computer and phone at startup and every minute. It tracks mounted physical disks, internal phone storage and memory cards separately. Each gets an **amber warning at 80% used** and a **red critical alert at 90%**. The message names the host and storage location and shows the percentage used, free space and total size.

Healthy disks stay quiet. If usage stays high, the room repeats the alert every six hours by default. Freeing space resets the alert for the next increase. A device going offline does not reset its alerts or delay checks on other devices. The room uses its own limits, so desktop warnings stay unchanged.

Network scans, newly discovered devices, SSH link updates and routine successful SSH logins stay out of the room. The records remain available through `matrix log network-device`, `matrix log all` and `matrix log login`. Run `matrix-bridge-test` on `mjolnir` to preview the current rules without sending messages.

#### Postmoogle startup

Check `journalctl -u docker-matrix-server-synapse-postmoogle -n 40` if mail stops arriving. Before each start, the [network check](modules/server/docker-network-pre-start.nix) clears a leftover `matrix-server-synapse-postmoogle` entry on `synapse-net` only when no container owns its name or ID. Postmoogle retries every 30 seconds.

#### Email replies

In a mailbox room you can reply to any message of an email conversation. That includes your own earlier replies and the bot's "Email has been sent" notices. The confirmation appears in the thread of the conversation's first message. [Postmoogle](modules/server/synapse/postmoogle.nix) runs with a [patch](modules/server/synapse/postmoogle-replies.patch) for this. Once an upstream image includes the fix, set that image and turn the patch off.

```nix
services.synapse.bridges.postmoogle.package = null;
```

#### Security

On startup the [bridge](modules/server/synapse/security_news.py) creates the private **Security** room once and invites the same owners as **Matrix**. It checks for general security news every ten minutes. Each message has a short description and a link to the advisory. The feed runs independently of host scans and sends no package lists to the news sites.

- [GitHub's reviewed advisories](https://docs.github.com/en/rest/security-advisories/global-advisories#list-global-security-advisories) supply high and critical reports. The bridge checks the latest 100 publications at each level, so a long interruption can leave gaps.
- [CISA's catalog of known attacks](https://github.com/cisagov/kev-data) covers issues confirmed to be in use by attackers, at any severity. Its official mirror normally updates within minutes of the catalog. These messages mention the owners, including when an earlier advisory later becomes a confirmed attack.

The first check posts at most the newest item from each list. Later checks remember delivered items across restarts. Host updates and release warnings stay in **Matrix**. Check `journalctl -u matrix-server-synapse-matrix.service` on mjolnir for feed errors.

#### GitHub

On `mjolnir`, the **GitHub** room also shows issue comments for repositories already on the watch list under your GitHub accounts. The [bridge](modules/server/synapse/github.nix) matches repository owners against `issueCommentOwners`, which uses `githubOwners` from your private settings or your GitHub login when that list is empty.

Each post shows the author, issue number, title when available, a comment excerpt and a link to the comment. The existing `comments = true` setting still includes pull request conversations. An issue followed individually through `follow` sends its comments once through its own timeline.

#### AI models

The [Artificial Analysis bridge](modules/server/synapse/artificial-analysis.nix) sends the **AI models** room one summary of four top 10 lists. After that it mentions the room owners when a language model enters a list. Moving within a list stays quiet. If a model enters several lists at once, the owners get one alert.

| Color | Top 10 | How models are ranked |
| --- | --- | --- |
| Blue | Fastest | Most output tokens per second |
| Green | Cheapest | Lowest cost per million tokens |
| Orange | Best price/performance | Most Intelligence Index points per dollar at one million tokens |
| Purple | Most intelligent | Highest Intelligence Index score |

Prices assume three input tokens for each output token. Free models count toward cheapest and skip the price/performance calculation. Each model gets one spot per list, using its best setting for that measure. The ranks also appear in plain text.

</details>

<details>
<summary><h3>sync-backup-manager</h3></summary>

Logos follows Android’s Data Saver switch. When it is on, file sync pauses even on Wi-Fi. Nebuchadnezzar follows the same switch while connected to the **Logos** hotspot. The Wi-Fi name must match `matrix.machine.sync.hotspotHost` ignoring case.

No other network setting holds sync back. Mobile data and metered Wi-Fi alone do not, so **turn Data Saver on** when a large sync should not use your data plan. Use `matrix config <host> main/matrix` to set stricter rules. `matrix.machine.sync.maxMobileSyncBytes` sets the largest sync allowed on mobile data, in bytes. `matrix.machine.sync.continueOnMobileData = false` stops sync there. Rebuild Logos, Nebuchadnezzar and Mjolnir after changing these settings.

- A running copy checks again every five seconds. If Data Saver turns on or the connection gains a stricter limit, the copy stops and the next scheduled run checks again.
- With a size limit set, scheduled copies skip individual files over it and leave them at the source. If the remaining changes together exceed the limit, the whole run waits. Unchanged files do not count.
- If the phone cannot confirm Data Saver is off, the affected sync waits. Scheduled Git and calendar syncs on the laptop also check Data Saver before starting.

</details>

<details>
<summary><h3>syncthing</h3></summary>

Syncthing follows the same Data Saver switch as scheduled file copies and checks it every five seconds. If a host sets a size limit, it also adds up the pending uploads and downloads for each folder. A folder over the limit waits for an unrestricted connection while smaller folders continue. Syncthing can start moving newly announced changes between checks, so actual data use can exceed the estimate.

</details>

<details>
<summary><h3>taiga</h3></summary>

</details>

<details>
<summary><h3>tailnet-routes</h3></summary>

</details>

<details>
<summary><h3>tmux-activity</h3></summary>

Tabs that match the session's project use the default white text. Orange dots spin while Codex or Claude is working, including in OpenShell. A split window shows the dots if either pane has a working assistant. Codex keeps its usual white completion alert.

The rotating circle marks a foreground command on the host. Leaving a shell, editor, or assistant open keeps the tab quiet.

</details>

<details>
<summary><h3>tmux-branch-open</h3></summary>

</details>

<details>
<summary><h3>tmux-script-run</h3></summary>

</details>

<details>
<summary><h3>tmux-server</h3></summary>

</details>

<details>
<summary><h3>vaultwarden</h3></summary>

The server scripts in `~/Projects/MatrixProject/scripts/` read the following items from the local Matrix vault copy.

| Vault item | What it supplies |
| --- | --- |
| `config-server-vaultwarden-admin` | `domain` and `hash` for the server. The admin token stays in the project’s `secrets/vaultwarden-admin-token.txt`. |
| `login-server-vaultwarden-users` | Vaultwarden account logins. The selected backup source can also supply its Bitwarden client ID and secret in `id` and `key`. |
| `login-server-simplelogin-users` | SimpleLogin account logins. Only a server with SimpleLogin enabled uses this list. |
| `config-server-simplelogin` | The SimpleLogin domain. |
| `login-server-vaultwarden-bitwarden` | The backup destination login, including the Bitwarden website, email, password, `id` and `key`. |

For each account, give its login the exact list name and use its email as the username. Matrix groups multiple logins with the same name. A note with a hidden `users` field containing a JSON object mapping email addresses to passwords also works. Choose one format per list. Missing lists skip account creation. Duplicate email addresses stop it.

Run `setup-server-vaultwarden.sh` to update the domain or rotate the admin token. Rebuild the server after a change. Run `setup-server-vaultwarden-bitwarden.sh` to configure the scheduled copy. A local recovery copy of new destination credentials goes in the project’s `secrets/vaultwarden-bitwarden.txt`.

</details>

<details>
<summary><h3>vdirsyncer-sync</h3></summary>

</details>

<details>
<summary><h3>voice</h3></summary>

After the first install, open Dicio on Logos. In Settings, enter mjolnir’s Tailscale address followed by `:8013` and tap **Test connection**. Allow the microphone when Android asks. The app sends recordings to `/v1/ask`. Mjolnir transcribes Turkish or English, asks the assistant and returns speech and text. Say “next track” or “müziği duraklat” to control the music player on Logos.

Use the same session name for follow-up answers. The service also accepts `/v1/ask-text` for typed input and `/v1/reset` to forget a voice conversation. Only mjolnir and Logos are configured for voice access. Matrix voice messages use the server's transcription service and stay in their room's conversation.

</details>

<details>
<summary><h3>wazuh</h3></summary>

</details>

</details>

<details>
<summary><h2>Apps</h2></summary>

<details>
<summary><h3>abb-akilli-kent</h3></summary>

</details>

<details>
<summary><h3>acode</h3></summary>

</details>

<details>
<summary><h3>adaway</h3></summary>

</details>

<details>
<summary><h3>addy-io</h3></summary>

</details>

<details>
<summary><h3>aftership</h3></summary>

</details>

<details>
<summary><h3>ai-editor</h3></summary>

</details>

<details>
<summary><h3>altos-adventure</h3></summary>

</details>

<details>
<summary><h3>amaze</h3></summary>

</details>

<details>
<summary><h3>ambio</h3></summary>

</details>

<details>
<summary><h3>anythingllm</h3></summary>

</details>

<details>
<summary><h3>app-manager</h3></summary>

</details>

<details>
<summary><h3>audire</h3></summary>

</details>

<details>
<summary><h3>aurora-store</h3></summary>

</details>

<details>
<summary><h3>aves-libre</h3></summary>

</details>

<details>
<summary><h3>bitwarden</h3></summary>

</details>

<details>
<summary><h3>breezy-weather</h3></summary>

</details>

<details>
<summary><h3>bundle</h3></summary>

</details>

<details>
<summary><h3>calendula</h3></summary>

</details>

<details>
<summary><h3>candy-browser</h3></summary>

</details>

<details>
<summary><h3>canva</h3></summary>

</details>

<details>
<summary><h3>chatlaunch</h3></summary>

</details>

<details>
<summary><h3>chess-com</h3></summary>

</details>

<details>
<summary><h3>chrome</h3></summary>

</details>

<details>
<summary><h3>claude</h3></summary>

</details>

<details>
<summary><h3>clint-browser</h3></summary>

</details>

<details>
<summary><h3>contacts</h3></summary>

</details>

<details>
<summary><h3>davx5</h3></summary>

</details>

<details>
<summary><h3>deemix</h3></summary>

</details>

<details>
<summary><h3>deezer</h3></summary>

</details>

<details>
<summary><h3>dejavu</h3></summary>

</details>

<details>
<summary><h3>desktop</h3></summary>

#### Emergency shortcuts

Hyprland, Niri and Umbriel share these [desktop commands](modules/home-manager/desktop/main/commands.nix). The dedicated Sleep key still hibernates.

| Shortcut | Terminal command | Target |
| --- | --- | --- |
| Super+Delete | `emergency-interrupt cpu` | Process that used the most CPU time during a 350 ms sample |
| Super+Shift+Delete | `emergency-interrupt memory` | Process with the largest resident memory use |

**One press sends SIGKILL immediately. Unsaved work in the selected process can be lost, and killing a build worker can fail a build.** Holding the key does not repeat the command. To preview a selection without sending a signal, run `emergency-interrupt cpu --dry-run` or `emergency-interrupt memory --dry-run`. The target can change between samples.

The command considers your processes and eligible Nix workers. It skips the compositor, key session services, its own launch chain and root processes. It reports the selected process and PID in a desktop notification. A CPU sample with no activity leaves everything running.

The system desktop module allows the autologin user to run a fixed helper as a Nix build account. Without autologin, set `programs.desktop.nixInterruptUser` to the desktop login in the system module. The helper checks the worker's owner, start time and Nix daemon cgroup before sending the signal. Workers can belong to any build on the machine. The helper has no root access.

</details>

<details>
<summary><h3>device-info</h3></summary>

</details>

<details>
<summary><h3>dialer</h3></summary>

</details>

<details>
<summary><h3>dicio</h3></summary>

`matrix build logos` installs the custom DicioAndroid release (`com.byarchitect.dicio`). The build computer downloads the exact APK in [release.json](modules/android/apps/dicio/release.json) from GitHub with the vault’s GitHub login or an existing `gh` login. It checks the file against the recorded SHA-256 hash and sends it to Logos through Nixup. GitHub credentials stay on the computer.

Later builds can reuse the checked file in the Nix store. If GitHub is unavailable the builder can also use the identical file in `~/Projects/Matrix/builds/`. A different file stops the build. To update Dicio, verify the new APK’s package and signing certificate, then update the tag, filename and file hash in `release.json`.

The old debug app keeps its own settings. Logos leaves it hidden and uses the release for new installs and backups. See [voice](#voice) for the first connection.

</details>

<details>
<summary><h3>dicio-debug</h3></summary>

This module backs up a manually installed debug copy of DicioAndroid. Logos now uses [dicio](#dicio).

</details>

<details>
<summary><h3>discord</h3></summary>

</details>

<details>
<summary><h3>disky</h3></summary>

</details>

<details>
<summary><h3>display-manager</h3></summary>

</details>

<details>
<summary><h3>docker</h3></summary>

</details>

<details>
<summary><h3>earlyoom</h3></summary>

</details>

<details>
<summary><h3>ecommerce-demo</h3></summary>

</details>

<details>
<summary><h3>e-devlet</h3></summary>

</details>

<details>
<summary><h3>element-classic</h3></summary>

</details>

<details>
<summary><h3>element-x</h3></summary>

</details>

<details>
<summary><h3>emergency-call</h3></summary>

</details>

<details>
<summary><h3>e-nabiz</h3></summary>

</details>

<details>
<summary><h3>espressolab</h3></summary>

</details>

<details>
<summary><h3>etar</h3></summary>

</details>

<details>
<summary><h3>etchdroid</h3></summary>

</details>

<details>
<summary><h3>ezan-vakti</h3></summary>

</details>

<details>
<summary><h3>fct</h3></summary>

</details>

<details>
<summary><h3>f-droid</h3></summary>

</details>

<details>
<summary><h3>fennec</h3></summary>

</details>

<details>
<summary><h3>ffshare</h3></summary>

</details>

<details>
<summary><h3>filester</h3></summary>

</details>

<details>
<summary><h3>firefox</h3></summary>

</details>

<details>
<summary><h3>firefox-focus</h3></summary>

</details>

<details>
<summary><h3>frequent-habits</h3></summary>

</details>

<details>
<summary><h3>game-space</h3></summary>

</details>

<details>
<summary><h3>gboard</h3></summary>

</details>

<details>
<summary><h3>geminiassist</h3></summary>

</details>

<details>
<summary><h3>getir</h3></summary>

</details>

<details>
<summary><h3>ghostty</h3></summary>

</details>

<details>
<summary><h3>git</h3></summary>

</details>

<details>
<summary><h3>github</h3></summary>

</details>

<details>
<summary><h3>glab</h3></summary>

</details>

<details>
<summary><h3>google-translate</h3></summary>

</details>

<details>
<summary><h3>haber-kupu</h3></summary>

</details>

<details>
<summary><h3>hadith</h3></summary>

</details>

<details>
<summary><h3>halkbank</h3></summary>

</details>

<details>
<summary><h3>haven</h3></summary>

</details>

<details>
<summary><h3>hepsiburada</h3></summary>

</details>

<details>
<summary><h3>home-workout</h3></summary>

</details>

<details>
<summary><h3>image-toolbox</h3></summary>

</details>

<details>
<summary><h3>izzyondroid</h3></summary>

</details>

<details>
<summary><h3>jetbrains</h3></summary>

</details>

<details>
<summary><h3>jtx-board</h3></summary>

</details>

<details>
<summary><h3>kde-connect</h3></summary>

</details>

<details>
<summary><h3>kdeconnect</h3></summary>

</details>

<details>
<summary><h3>kentkart</h3></summary>

</details>

<details>
<summary><h3>khal</h3></summary>

</details>

<details>
<summary><h3>kotatsu</h3></summary>

</details>

<details>
<summary><h3>kvaesitso</h3></summary>

</details>

<details>
<summary><h3>kvaesitso-debug</h3></summary>

</details>

<details>
<summary><h3>letgo</h3></summary>

</details>

<details>
<summary><h3>librera</h3></summary>

</details>

<details>
<summary><h3>librespeed</h3></summary>

</details>

<details>
<summary><h3>libretorrent</h3></summary>

</details>

<details>
<summary><h3>lmms</h3></summary>

</details>

<details>
<summary><h3>localsend</h3></summary>

</details>

<details>
<summary><h3>ma-contacts</h3></summary>

</details>

<details>
<summary><h3>magic-tiles</h3></summary>

</details>

<details>
<summary><h3>magisk</h3></summary>

</details>

<details>
<summary><h3>memories</h3></summary>

</details>

<details>
<summary><h3>messaging</h3></summary>

</details>

<details>
<summary><h3>metiq</h3></summary>

</details>

<details>
<summary><h3>mhrs</h3></summary>

</details>

<details>
<summary><h3>miracast</h3></summary>

</details>

<details>
<summary><h3>moovit</h3></summary>

</details>

<details>
<summary><h3>mpd</h3></summary>

</details>

<details>
<summary><h3>native-alpha</h3></summary>

</details>

<details>
<summary><h3>neo-backup</h3></summary>

</details>

<details>
<summary><h3>neo-store</h3></summary>

</details>

<details>
<summary><h3>network</h3></summary>

</details>

<details>
<summary><h3>newpipe</h3></summary>

</details>

<details>
<summary><h3>nextcloud</h3></summary>

</details>

<details>
<summary><h3>ntfy</h3></summary>

</details>

<details>
<summary><h3>nvim</h3></summary>

</details>

<details>
<summary><h3>nx-vault</h3></summary>

Run `matrix vault pull` before using a server script or a manual build. The rebuild commands do this automatically. On a machine without the Matrix command, use `nx-vault pull`. Use `matrix vault status` to check the local copy without displaying passwords.

#### Migrate existing hosts

The fleet is stored in Vaultwarden. A normal checkout has no `hosts/` directory. Edit a machine with [matrix config](#edit-a-host-or-one-module) on a signed-in computer. The [NixOS template](templates/TEMPLATE.nix) and [Android example](templates/ANDROID-TEMPLATE.nix) are references.

The following instructions are for older checkouts that still have `hosts/<name>/default.nix`. The `--all` option scans those directories. For a migrated machine, use its name for the individual repairs below.

Run the [one-time migration script](scripts/migrate-hosts.py) from a trusted checkout on a machine with access to the primary Vaultwarden. The script uses the vault client from that checkout, so you can run it before rebuilding. Builds, updates and vault pulls never start the migration. Each host needs an existing `host-<host>` note in the Matrix folder.

```sh
./scripts/migrate-hosts.py --all
```

To move only selected hosts, pass their names instead of `--all`, for example `./scripts/migrate-hosts.py workstation server`. The script signs in once for the whole batch and verifies each write. If interrupted, rerun the same command. It skips completed hosts and can move an inline ADB public key on an already migrated host without replacing its Nix or module settings. Use `./scripts/migrate-hosts.py workstation --disable server` to migrate both machines and leave the server disabled. This only needs the checkout and Vaultwarden. Neither machine needs to be online. If Vaultwarden reports too many login requests, wait for the limit to clear before retrying.

Migration preserves saved overrides and comments. It copies an existing password or hash to `key-workstation-password` or `key-workstation-hashed-password` and verifies the key before the host starts using it. A conflicting key stops migration. Explicit key choices stay in place. The old login fields remain for rollback. Change the dedicated key for future password updates.

If Synapse shows `null` for watched repositories after an earlier migration, run these commands from the updated checkout on a machine with primary vault access.

```sh
./scripts/migrate-hosts.py mjolnir --module synapse/github
matrix config mjolnir synapse/github
```

Under `options.services.synapse.bridges.github`, `repos` lists repositories and their notification switches. A string such as `"example/app"` uses `defaults`. An object such as `{"repo": "example/library", "issues": true, "commits": "main"}` overrides those switches for one repository. Use `follow` for individual issue and pull request links.

On a migrated host, `--module` limits the repair to one existing module. The script checks each inherited setting before saving and reports the field names without their values. It leaves other modules, keys and host settings alone. Rerun the same command after an interruption. If it finds no matching `null` settings, check the saved module and its bindings in `main/host`. An empty list is an explicit override.

Run `./scripts/migrate-hosts.py mjolnir` to include all supported lists from `config-services.settings` for Synapse GitHub, Karakeep RSS, assistant rooms and reminder calendars. An empty shared GitHub owner list leaves `issueCommentOwners` at `null` so Nix can use the GitHub login. The shared note stays intact. Once copied, the module values take precedence. Edit them through `matrix config` and rebuild the host to apply changes.

The next build uses [configured-host.nix](matrix/helpers/configured-host.nix) to turn the pulled settings into a Nix module. Migrated hosts are discovered from the vault even without a host directory. Unmigrated machines continue to use their checkout files. Keep the original files until you have verified the migrated builds. Editing an old host file after migration has no effect.

#### Local NixOS hardware

The [NixOS loader](matrix/helpers/local-hardware.nix) reads the machine's own files from `/etc/nixos` at build time. Keep a backup of these files when reinstalling. Manual NixOS evaluations need `--impure`.

- Keep drivers, mounts, swap and any hibernation settings together in `hardware-configuration.nix`.
- A disko layout in `disk.nix` brings in disko automatically and can stand alone. If you also generate a hardware file, use `--no-filesystems` to avoid declaring the same mounts twice.

Keep reusable modules such as zram, NVIDIA and fingerprint support in `matrix config <host> --pick` or `--nvim`.

Before the first build with this change, run the following once **on each existing NixOS machine**, as the usual user from the updated checkout.

```sh
./scripts/migrate-hosts.py --local-hardware
```

This uses the local hostname and the primary vault. On nebuchadnezzar, run it even if you already installed a separate `hibernation.nix`. The script backs up `hardware-configuration.nix` beside the original and adds the hibernation settings directly to its `imports` list. An old `hibernation.nix` stays on disk as an inactive copy. On osiris the script installs the disk layout. It asks for sudo to write local files and verifies them before removing matching old imports from `main/host`. It leaves other hosts, module selections and login settings alone.

Edit the installed files for future changes. The files under `scripts/hardware/` are one-time migration sources. **Running `nixos-generate-config` again can overwrite the hibernation settings.** Save any customizations first. Rerun the migration to restore the original hibernation settings, then reapply your changes.

If interrupted, rerun the same command before rebuilding. A different local file or customized hardware block needs manual review. Preserve your changes in the local file and remove the corresponding import or inline block from `main/host` once the file is in place. Leave offline machines until they return.

#### Copy mjolnir’s music to the SSD

Run this one-time migration on mjolnir as its Matrix user. The example assumes the 233 GiB NTFS or ext4 partition is mounted at `/mnt/empty-ssd`. Substitute its current mount point. The preview reads the active Storage Manager paths, checks the disk and validates the proposed settings.

**Switching from NTFS to ext4 erases the entire target partition.** First resolve any USB disconnects and verify that the originals and any other data you need are safe elsewhere. With the SSD connected, record its NTFS UUID and partition UUID before changing it. Match the partition to the current mount entry by device, size and filesystem.

```sh
findmnt --fstab --evaluate -M /mnt/empty-ssd -o SOURCE,TARGET,FSTYPE
lsblk -o NAME,SIZE,FSTYPE,UUID,PARTUUID,MOUNTPOINTS
```

For a dedicated NTFS SSD, leave the partition unmounted. From the development checkout on nebuchadnezzar, run the following with its original mount point from `fstab`. Keep the terminal open for the copy and verification.

```sh
bash scripts/prepare-music-ssd.sh --on-mjolnir /mnt/empty-ssd
```

SSH runs both scripts in a private temporary directory on mjolnir. The remote shell removes the copies on exit, including cancellation and errors. The resumable disk IDs stay in the state directory. If both scripts are already in the checkout on mjolnir, run them there directly.

```sh
bash scripts/prepare-music-ssd.sh /mnt/empty-ssd
```

**Confirming the erase deletes everything on that NTFS partition.** The preparation script checks the original music disk, verifies the NTFS UUID and tests 2 GiB of reads. A short read test cannot guarantee a reliable USB connection. If `mkfs.ext4` is missing, the script gets `e2fsprogs` from Nix for this run without changing the system profile. The script asks for the displayed UUID before formatting the partition as ext4. It records the partition ID and new filesystem UUID under `~/.local/state/matrix/music-ssd`, mounts the disk, previews the settings, pauses music downloads and runs the verified copy. Repeat the command after interruption. It reuses the recorded ext4 volume. After success, go directly to the unmount and build step below.

For manual preparation, `music-ssd.py` itself never formats disks. Preserve the partition table and mount the new ext4 filesystem manually at the old location. Set `old_uuid` and `partuuid` to the recorded values in your shell. Append `--from-ntfs "$old_uuid" "$partuuid"` to the preview and apply commands below, including retries. Matrix checks both IDs and saves the new filesystem UUID after verification. The script leaves `lost+found` alone and creates `Musics` for the Matrix user. A fresh filesystem requires a full copy.

Leave the SSD mounted for both the preview and the copy. If its current path is already in `fstab`, the script disables that mount in `main/host` for the next build and keeps the hardware file intact. It updates matching entries in the automount, ownership and recovery drive lists. A conflicting mount point or multiple entries for the partition stop the migration before copying.

```sh
cd ~/Matrix
NX_VAULT_TOOL="$PWD/scripts/music-ssd.py" nx-vault /mnt/empty-ssd
```

Keep the library idle during the transfer. Pause the music room and list timer and let any running list sync finish. Stay in a terminal that will remain connected. The copy can take hours.

```sh
systemctl --user stop matrix-storage-manager-music-lists.timer matrix-storage-manager-music-room.service
while systemctl --user is-active --quiet matrix-storage-manager-music-lists.service; do sleep 10; done
NX_VAULT_TOOL="$PWD/scripts/music-ssd.py" nx-vault /mnt/empty-ssd --apply
```

The script copies the contents of `/mnt/local-storage/Storage/Voice/Music/` into `Musics/` and leaves the originals in place. It skips existing files, flushes the copy and compares both trees before saving the UUID mount and Storage Manager paths in mjolnir’s host note. Repeat the same command after an interruption. If a comparison fails, inspect the differing files before retrying. To resume the old setup before saving, start the two paused units again.

If the SSD disconnects during a write, stop the transfer and unmount the stale mount. Check the USB connection and repair the NTFS volume before mounting it again at its original configured path. A disconnected mount can still show free space. Check `lsblk -f` and the kernel journal. Never force a dirty NTFS volume to mount.

After filesystem repair, use the following recovery mode only when the source remains authoritative. It replaces differing destination files, including ones with matching sizes and timestamps. The progress counter can stay at zero while rsync reads existing files. The script checks the drive identity again after comparing the trees. It leaves extra files alone and stops if the trees differ.

```sh
NX_VAULT_TOOL="$PWD/scripts/music-ssd.py" nx-vault /mnt/empty-ssd --repair-copy --apply
```

After the script confirms the save, unmount the old location and run `matrix build` on mjolnir. Confirm the new mount and library before restarting the music services.

```sh
sudo umount /mnt/empty-ssd && matrix build
ls -d /mnt/local-storage-ssd/Musics/Artists
findmnt -T /mnt/local-storage-ssd/Musics/Artists
sm music -h
sm music index
systemctl --user start matrix-storage-manager-music-lists.timer matrix-storage-manager-music-room.service
```

#### Edit a host or one module

Run `matrix config <host>` to open the host’s JSONC in Vim. Use `--pick` to search both main sections and every compatible module with fzf. Press Enter to edit or Esc to cancel. Saving writes one hidden `settings` field on the host note. The next build applies the changes.

Builds pull the vault on the machine running the build. All `matrix config` modes reuse that machine’s local copy of the primary vault, so you can browse offline. If the copy is missing, incomplete, from a backup or lacks the original JSONC, Matrix fetches the primary first. Run `matrix vault pull` to see changes made elsewhere. Saving checks the host revision and key references on the primary, then verifies the write and refreshes the local copy.

```sh
matrix config workstation
matrix config workstation --pick
matrix config workstation --nvim
matrix config workstation main/matrix
matrix config workstation main/host
matrix config workstation modules/home-manager/apps/glab
matrix config workstation earlyoom
```

Use `--nvim` to edit several files in one Neovim session. The index lists `main/matrix.jsonc`, `main/host.nix` and every compatible module. The labels show which modules were enabled, disabled or new when you opened the editor.

- Search with `/` and press Enter on a row to edit it. In Normal mode, press **Backspace** or `-` to return to the full list at the same row. Reopening a file keeps unsaved edits.
- Write a new module with `:w` to add it with its defaults. Browsing a file leaves it out of the vault.
- Use `:wqa` to write all changed buffers and exit. Matrix validates the written files together and saves the host note once. If validation fails, you can reopen the files to correct them.
- Use `:cq` to cancel the entire session, including earlier `:w` writes. A normal exit applies written files. Neovim runs without user plugins, swap, backups or persistent undo. Matrix removes the private temporary files on exit.

Use `main/matrix` for the host, user and full `machine` object. The shorter `matrix config workstation` also shows the saved `modules`. These cover the system and architecture, access, battery and network settings, Syncthing folders, sync pairs, backups, named logs and journal targets. The editor fills missing settings on older notes when you open them. Save to keep them in the vault.

The top-level `"enabled": true` applies to the whole host. Older notes default to enabled. Set it to `false` in `matrix config server main/matrix` to keep the configuration while excluding the host from Matrix. You can still edit it and set it back to `true`. The `enabled` flag inside a module only controls that import.

Rebuild the active peers after a change. Their installed commands use the host list from their last build. Disabled hosts disappear from monitor, health checks, logs, remote build targets, SSH links, ADB trust lists and sync jobs. Saved links return when the host is enabled again and peers rebuild. Check any custom Nix that directly names the disabled host or its address. Matrix cannot rewrite arbitrary commands or URLs.

After migration the editor shows `"password-vault": "key-workstation-password"` under `user` for a stored login password. A hash uses `hashedPassword-vault`. An unused field stays `null`. Before migration the same fields may refer to `host-workstation`.

To supply a separate password, run `matrix vault key add workstation-password` and enter it at the hidden prompt. Set `user.password-vault` to `"key-workstation-password"` in `matrix config workstation main/matrix`. For a host that uses `hashedPassword`, store the hash and set `user.hashedPassword-vault` instead. Explicit key references take precedence. Prefer names when using a backup vault, since its item IDs can differ.

For Android debugging, set `"adbKey-vault": "key-workstation-adb"` under `host`. Matrix reads only the item's `pub` field. Use `null` for a machine without an ADB public key. The migration script moves an existing public key into this item and verifies it before switching the reference. Before that move the editor shows `host-workstation` for an existing key. Keep the private `adbkey` file on the computer.

To add a new public key, run the following on the computer whose key Android should trust. Use `item edit` in place of `item add` for a replacement. Rebuild the affected Android devices to update their trust lists.

```sh
matrix vault item add key-workstation-adb pub < ~/.android/adbkey.pub
```

Paths can start with `${home}`, `${homeOf:server}` (replace `server` with another host’s name), or `${cardRoot}` for the phone’s SD card. Matrix resolves these at build time. A saved list or Syncthing folder map replaces the whole corresponding value. Use `[]` or `{}` to clear it. Rebuild peers that read changed shared settings.

After migration, `main/host` contains the root Nix module, any previous extra module and computed settings. The bridge supplies `matrixRoot` for paths in the current checkout. Keep the module and edit its options in place. For example, the following module illustrates how to set a time zone.

```nix
{ lib, ... }:
{
  time.timeZone = lib.mkForce "Europe/Istanbul";
}
```

Matrix checks syntax on save and imports the module at build time. Normal Nix module merging applies. Before migration this is an optional extra module that can be removed by clearing the buffer. Its source stays in the same vault document, hidden from the JSONC editors. A pull writes a private `.nix` file beside the local vault cache. Anyone who can change that host note can supply code to the build. Treat it as trusted source, keep secrets out of it, and use `main/matrix` for settings other machines need before module evaluation.

The module command opens only that module. Each time you open it, Matrix checks the editable options in `~/Matrix` and previews missing defaults alongside your saved values. The header tells you whether the module is saved or new. Some modules only expose `enabled`. Set `MATRIX_CONFIG_REPO` to use another trusted checkout. If a name matches several modules, use a path such as `modules/server/openshell` or `modules/system/apps/openshell`.

A saved `null` leaves the choice to `main/host` or the Nix module. Temporary comments show the module default when available. For example, `"bootBackfill": null /* Default 10 */` in `system/security-manager` still uses a value set in `main/host`. Replace `null` with a number to override it. In `zsh`, `machines` controls SSH shortcuts. Keep `null` to inherit the host's machine map or enter `{}` to clear it. The editor never runs the host's Nix code to compute these hints. Closing without edits leaves saved modules unchanged.

For example, run `matrix vault key add demo` to store a token privately. In `matrix config workstation glab`, use the key’s name or its Vaultwarden item ID in the `-vault` field.

```jsonc
{
  "enabled": true,
  "options": {
    "programs": {
      "glab": {
        "host": "gitlab.com",
        "package": null,
        "token-vault": "key-demo" // The build reads this key.
      }
    }
  }
}
```

- Use `:wq` to save for the next build or `:q!` to discard unsaved changes. The editor accepts line and block comments and trailing commas. You can also pipe in a complete JSONC object for the selected host or module.
- Set `enabled` to `false` to drop the host’s import and its settings while keeping the saved options. Other modules can still require that import. Home Manager modules apply to the main user.
- Migration moves simple module assignments and direct key references into JSONC. A `null` placeholder keeps a computed value from `main/host` or the module’s Nix default. Fill in required options that have neither. Packages, scripts and other Nix expressions stay in Nix.
- Name new vault references `<purpose>-<type>-vault`, for example `proton-key-vault`. Where the purpose is already clear, use the type alone with `-vault`, such as `token-vault` or `pass-vault`. For `publicKey-vault` and `allowedSigningKey-vault`, the key item must have a public half. Keep the secret itself out of the document and comments. A module that writes a resolved secret to the Nix store still has the same exposure.
- Before evaluating the selected host, `matrix build` and `matrix update` compare each saved module with the checkout. They add new options with their defaults and comment out removed options for recovery. They preserve existing values, comments and disabled modules. Only changes trigger a write to the primary Vaultwarden. With a backup or offline cache, Matrix adjusts the local copy and defers the vault update until a build can reach the primary.

#### Manage items and keys

Lists show names from the local copy without revealing values. Run `matrix vault pull` to see changes made elsewhere. Edits check the item revision on the primary Vaultwarden, verify the saved result and refresh the local copy.

| Command | Result |
| --- | --- |
| `matrix vault key list` | See keys and their refresh methods. |
| `matrix vault key add demo --generate hex:64` | Generate a key and save it as `key-demo` with its generation rule. |
| `matrix vault key edit demo --expiry never` | Change the expiry and keep the current key. |
| `matrix vault key edit demo` | Paste a replacement key at a hidden prompt. |
| `matrix vault key remove demo` | Move the key to the trash after confirmation. |
| `matrix vault item list` | See Matrix items and their field names, including host and service notes. |
| `matrix vault item add service-demo key` | Create a note with a hidden field. Use `item edit service-demo key` to change it. |
| `matrix vault item remove service-demo` | Move the item to the trash after confirmation. |
| `matrix vault clipboard --json` | List cached login and card IDs, names, kinds and available fields without their values. |
| `matrix vault clipboard --copy ID password` | Copy one field by ID. Logins support `user` and `password`. Cards support `number`, `code` and `date` (MM/YY). |

Both clipboard commands work offline and skip archived items. Copying sends the value directly to `wl-copy --sensitive`. Clipboard managers can ignore that hint. Replace the clipboard after pasting if needed.

Removing an item asks for confirmation unless you pass `--yes`.

The room list on mjolnir stores the local part of each Matrix room ID, including the leading `!`. The host appends the server name. **An empty list collects from every room.** Rebuild mjolnir after changing this list.

#### Refresh a key

`matrix vault create-key list` shows installed makers and discovers keys by the `key-` prefix, including keys without an expiry or a generation rule. Run `matrix vault create-key demo` or `matrix vault create-key key-demo` to refresh a saved key. An installed maker takes precedence over a short name.

Use `matrix vault renew key-demo` to confirm a replacement and set its expiry. Use the full name from `matrix vault key list` even when the key is stored on a website login. Run `matrix vault renew` without names to review items expiring within 30 days.

**Deezer** — Run `matrix vault renew key-deezer` or `matrix vault create-key deezer`. Sign in to Deezer, copy the value of the `arl` cookie from your browser and paste it at the hidden prompt. Both commands update `key-deezer` or the key field of the older Deezer login. Rebuild the machines that use the cookie, then check with `sm music lists login`.

The `generate` field controls the next refresh. For example, `matrix vault key edit demo --generate https://example.invalid/keys` changes the method and keeps the current key.

| Method | How it works |
| --- | --- |
| `hex:64`, `base64:44`, `base64url:44`, `alnum:32`, `password:32` | Generate the requested number of characters and save them automatically. |
| `uuid`, `sha1`, `sha256`, `sha512`, `wireguard`, `ed25519`, `rsa:4096` | Generate a new value or key pair. |
| `https://example.invalid/keys` | Show the page address and wait for the replacement value. |
| `manual` or no method | Ask for a hidden value. Deezer also shows its sign-in address. |
| `matrix vault create-key t3` | Run a maker registered on this machine. Only installed makers can run. |

An empty reply cancels the change. Saving a key updates Vaultwarden and the local copy. Rebuild machines that read the value at build time. For an external service, change the credential there as well if needed.

#### Import private settings before the first rebuild

Run `~/Projects/MatrixProject/scripts/setup-vault-private.sh` from the updated branch on the machine signed in to Vaultwarden. The script reads `~/Projects/MatrixProject/secrets/vault-private/settings.json` with owner-only permissions. Keep this file and the recovery archive outside the repository.

Press Enter for a local preview. Answer **yes** to import the three notes into the **Matrix** folder. The importer checks all three names on the primary Vaultwarden before writing. It skips matching notes and stops on duplicates or differences. After an interruption, run the script again to create only the remaining notes. It verifies all three notes before refreshing the local vault copy.

| Note | Contents of the hidden `settings` field |
| --- | --- |
| `config-accounts` | Selectors for existing mail, cloud, Git, phone and Nextcloud logins, account aliases and older item names |
| `config-services` | Repository addresses, watched projects, feeds, calendars, room identifiers and storage locations |
| `config-desktop` | Private desktop preferences, coordinates, connection profiles and device identifiers |

The notes refer to existing logins. Keep the original login items. Other machines need a fresh `matrix vault pull` before using these settings. The Matrix repository address comes from each host’s saved Git sync settings. The installer defaults to [Matrix on GitHub](https://github.com/by-architect/Matrix) and accepts `MATRIX_REPO_URL` as an override. Older vault notes can keep their unused `gitUrl` field.

Desktop activation combines [public defaults](modules/home-manager/desktop/dank-material-shell/defaults) with the local vault copy when a settings file is missing. Existing files in `~/.config/dms/` keep local edits. On older installations Matrix uses `~/.config/DankMaterialShell/` until the desktop moves the folder and leaves a compatibility link. Keep that link in place. To restore a file from the vault, move the local file aside and activate the desktop again. Android Studio workspaces and Deemix queues stay local.

Publish only the cleaned branch folder. Keep the project’s `secrets/`, the old checkout and any built systems private. Some services still write credentials into the local Nix store.

#### Organize Vaultwarden names

Every item in the **Matrix** folder starts with what it is. The folder already says it belongs to Matrix, so no name repeats that.

| Start | Use | Examples |
| --- | --- | --- |
| `host-` | A machine, with its own user and password | `host-mjolnir` |
| `login-` | An account a person or a database signs in with | `login-server-admin`, `login-server-synapse-postgres` |
| `ssh-` | SSH keys and known hosts | `ssh-main`, `ssh-agent`, `ssh-known_hosts` |
| `server-` | A part of a server app, such as a Synapse bridge | `server-synapse-bridge-google_classroom` |
| `service-` | A service on the machines | `service-syncthing-logos`, `service-room-analyzer` |
| `key-` | A key or token | `key-github`, `key-server-karakeep-api` |
| `config-` | Settings | `config-wifi`, `config-server-mail` |

A key or token goes in the field `key`, never in the password. Give it an `expiry` (a date, `never` or `unknown`). Add `generate` when a new one can be made, with a web page or a kind such as `hex:64`.

**Before renaming**, rebuild every machine with the updated configuration. It reads the older and the new names, also from a backup that has yet to sync. A machine that still runs an older version cannot find the new names.

`matrix vault organize` previews the changes and prints the matching `--apply` command. It renames the older names, moves a generated secret from the password to `key`, puts a machine's login into its `host-` item and gives a website's API key an item of its own. It works through the [name list](matrix/system/nx-vault/vault-script.nix) and leaves other personal logins alone.

Conflicting names stop the batch before the first change. An approval applies only to the listed items and their current versions. The old copy of a moved secret is removed last, after the new one has been read back. An old machine login goes to the trash. If interrupted, preview again to see what remains. The normal sync handles the Bitwarden backup.

Each machine needs a vault note named `host-<name>`. Until migration, it also needs `hosts/<name>/default.nix`. The note supplies `user`, `fullName`, `ip` and `sshPort`. Use a checkbox for `public` and enable it for a machine exposed to the internet. Other fields are listed in [host-data.nix](matrix/helpers/host-data.nix). A missing note leaves that machine out of the list.

Keep local credentials and recovery copies in `~/Projects/MatrixProject/secrets/`, outside branch folders. Use the project’s `test-vault-settings.sh` script to check the selected branch with sample data. The optional import scripts `setup-vault-hosts.sh` and `setup-vault-lists.sh` read archived files only from `secrets/legacy/hosts/` and `secrets/legacy/apps/` under the project. Running an import can replace current vault settings.

</details>

<details>
<summary><h3>obilet</h3></summary>

</details>

<details>
<summary><h3>obsidian</h3></summary>

</details>

<details>
<summary><h3>obtainium</h3></summary>

</details>

<details>
<summary><h3>omalauncher</h3></summary>

Import `modules/android/apps/omalauncher` to use [Omalauncher](https://github.com/SimonSchubert/omalauncher) as Android's Home app.
Nixup installs stable GitHub releases and checks the developer's signing certificate.
Logos keeps Kvaesitso installed as a fallback. Only one launcher can claim `home`.

Run `matrix config logos omalauncher/logos`, set `"enabled": true` and save. The [Logos launcher module](modules/android/apps/omalauncher/logos.nix) assigns Home to Omalauncher and adds Linkstow from ByArchitect and Rufin from F-Droid. An existing Kvaesitso import can stay. Rebuild Logos to apply the change.

Use `programs.omalauncher.files` to prepare an OWL face or TOML settings.
Each key is a relative path. Values can be Nix strings or files read with `builtins.readFile`.

```nix
programs.omalauncher.files = {
  "widgets/clock.owl" = builtins.readFile ./clock.owl;
  "home/layout.toml" = builtins.readFile ./layout.toml;
  "style/style.toml" = builtins.readFile ./style.toml;
};
```

The base module stages these sources in Nixup's `/etc/omalauncher`. Keep secrets out of the profile.

### Home on Logos

With `services.caldav.enable` and `services.caldav.accounts.nextcloud` configured, the Logos preset applies the layout after unlock and the first launch of Omalauncher. The four pages use OWL and Nixup. They work without Arch.

| From Home | Page |
| --- | --- |
| Swipe right twice | [Matrix](modules/android/apps/omalauncher/logos-matrix.owl) device status and controls |
| Swipe right once | [Nextcloud](modules/android/apps/omalauncher/logos.owl) calendar and tasks |
| Press Home | [Apps, shortcuts, prayer times, weather and media](modules/android/apps/omalauncher/logos-apps.owl) |
| Swipe left | [Fullscreen Search](modules/android/apps/omalauncher/logos-search.owl) with the keyboard |

Pull down at the top of a list or page to open Android notifications. On the Nextcloud page, the calendar and task lists scroll independently. Home scrolls vertically. Its top card keeps three rows of apps, with no native prompt bar, agent, microphone or recent apps.

1. Aurora Store, F-Droid, Neo Store, Nixup, App Manager, Operator
2. Dejavu, Element, Element X
3. Documents (ONLYOFFICE), Nextcloud, Rufin, Linkstow, Aves Libre

The next card has four shortcuts.

- **Lock** sends the same sleep key as Matrix Monitor. The screen turns off immediately. Android's lock delay still applies. This works without enabling Omalauncher's Accessibility service.
- **Caffeine** keeps the display awake until you tap again. Nixup saves the previous screen timeout in a private state directory and restores it when you switch Caffeine off. If another tool set the maximum timeout, choose a timeout in Android's Display settings.
- **Airplane** asks for a second tap within six seconds before enabling airplane mode. It can disconnect calls, wireless ADB and SSH. Tap once to switch it off.
- **WhatsApp** opens the installed app. Both WhatsApp and Aves Libre use the phone's existing packages.

Below the shortcuts, **Prayer times** counts down to the next prayer. Sunrise is shown for reference. After Isha the countdown switches to tomorrow’s Fajr. The phone saves today’s and tomorrow’s schedules for offline use. AlAdhan uses the Turkish Diyanet calculation (method 13), which can differ from the published timetable.

**Weather** shows current conditions, the day’s high and low, rain chance, humidity and wind. Tap the temperature to open Breezy Weather. While Home is visible, the phone checks Open-Meteo when the reading is at least 30 minutes old. If updates fail, the card labels the reading **Cached** and drops it after six hours or at local midnight, whichever comes first.

Both cards follow **Istanbul** by default, even when you travel. To change cities, edit `programs.omalauncher.homeLocation` in `matrix config logos omalauncher/logos`. Set the name, latitude, longitude and IANA time zone together. Use public city coordinates. Nixup stores them in the system profile and sends them and the time zone to Open-Meteo and AlAdhan. The cards do not request GPS access.

Tap a player below the weather to switch sessions. Tap the artwork to open the player. The playback buttons target the selected session. Android identifies sessions by tag, so the switcher skips ambiguous tags. For artwork and seeking on the active player, grant Omalauncher notification access from the media card. This permission also lets the launcher read notifications. Seeking depends on the player.

Use `programs.omalauncher.homeCards` in `matrix config logos omalauncher/logos` to add OWL nodes below the player, in order. They share the Home page and its permissions. Use trusted snippets without a face wrapper. For example, this Nix setting adds a date card.

```nix
programs.omalauncher.homeCards = [
  ''Text { text: fmtTime(tick, "EEEE, d MMMM"); style: title; padding: 16 }''
];
```

### Home search on Logos

Swipe left from Home. The [right-hand page](modules/android/apps/omalauncher/logos-entry.owl) opens Search as a fullscreen OWL app and returns the launcher underneath it to Home. The search field gets keyboard focus. Tap **‹** to close Search. Android Back also closes it once the keyboard is down. Type an app name and press Enter to open the highlighted match. Swipe-up search is disabled. The preset denies microphone and call log access.

Tap a shortcut or type its prefix followed by a space. Enter acts on the highlighted row.

| Search | Result |
| --- | --- |
| `ssh desk` | Open Nixup for an interactive SSH session to the selected Matrix host |
| `tmux desk` or `tmux desk work` | List the host's tmux sessions and attach to the selected one by ID |
| `gg terms`, `dd terms`, `yy terms` | Send the search to Google, DuckDuckGo or YouTube through Android's link handler |
| `app nextcloud` | Search Google Play and F-Droid, then open the selected listing in Aurora Store or F-Droid |
| `call name` | Immediately call the highlighted saved number |

The `app` prefix sends 2–96 characters to **both public catalogs** after a brief pause in typing. The Play and F-Droid filters choose which results to show. The small store badge identifies the source. Omalauncher loads icons from the web. Results stay in a short in-memory cache. If a site blocks search or changes its markup, use the web links. Opening a listing does not install the app.

SSH and tmux open Nixup Terminal directly. A fresh local shell takes the selection once and connects as the phone's login user. **If Nixup reopens an existing tab, tap + within 30 seconds** or run `logos-connect` at an idle local prompt. This leaves any running command alone. Remote logins skip the handoff. Only tmux's numeric session IDs go to the remote command. Session names stay in the results list.

Type `call ` with a trailing space to browse all phone contacts supplied by Omalauncher (up to 5,000). Enter alone at this point does nothing. Continue typing a name or digits to highlight the closest match. **Enter or the keyboard's Send key immediately calls the highlighted number, even if several contacts match.** For a name with multiple numbers, the first saved number is highlighted. Tap any displayed number to call it directly.

To check a match without dialing, tap **Test only**. A successful check says **Ready. No call placed.** It verifies the saved number, permissions, lock state, foreground app and availability of a call handler. This check is optional.

Omalauncher 2.5 allows its own direct call action only on a tap or long press. For Enter, Nixup runs `logos-calls` as a separate user on `127.0.0.1:18762` with its own HTTPS pairing. Contact search stays on the phone. Only a call or test sends the selected contact ID and number to this local service. The root worker `logos-dial` accepts requests over a local Unix socket from that service's UID. It checks the launcher's Contacts and Phone grants and reads user 0's contacts database. Android must report the phone unlocked and Omalauncher in front before the worker requests `ACTION_CALL`. It rejects stale requests, service codes and numbers outside 7–15 digits. Calls have an eight-second cooldown and never retry automatically. Android may still ask which SIM to use.

### Matrix devices on Logos

The Matrix page scrolls independently. It uses the phone's outgoing Matrix access list, existing SSH identity and pinned host keys. Public hosts are excluded. A missing host key disables connections. The phone needs tailnet connectivity and the other machine must allow its SSH login.

Tap a device to expand it. NixOS hosts run `matrix monitor --agent` while the page is active. The page shows resource use, uptime, last build status, service failures, network traffic, privacy settings and available session, Tailscale, Syncthing and container counts. Other peers get basic uptime, memory, disk and battery checks where available. After leaving the page the monitor connections expire. Last readings are marked stale or unreachable when a host stops answering.

Choose **Build**, **Clean**, **Update** or **Security update** on an online NixOS host. Desktop and privacy buttons appear when the agent offers them, including lock, sleep, hibernation, VPN and Tor controls. Check the host and action before confirming. Sleep, hibernation and network changes can interrupt SSH. A lost connection can leave a job running. Check its status before requesting it again.

The local `logos-hub` service listens on `127.0.0.1:18763` over HTTPS. Home, Search and Matrix have separate access tokens. The `logos-control` worker checks the caller's UID and requires an unlocked foreground launcher for changes. The `logos-fleet` service runs SSH as the phone's login user. Confirmations expire and can be used only once.

### Nextcloud calendar and tasks on Logos

The top half shows a read-only month and the selected day's agenda in the phone's time zone. Tap a marked day for its events, use the arrows to browse months or tap **Today**. The calendar checks for changes once a minute. The keyboard hides the calendar to give task editing more room.

Tap **Calendars** under the month, select the calendars to show and tap **Done**. **Show all** resets the selection. Hidden calendars contribute neither events nor day markers. The widget remembers your choices on the phone, even if a calendar is renamed. Task lists and Nextcloud sync settings stay unchanged.

- Tap the list heading to switch lists. Type a title and press **Add** or Return.
- Tap a title to edit it. Choose **Save**, **Cancel** or **Delete**. Deletion needs a second tap.
- Tap the checkbox to complete or reopen a task. **Show completed** switches between open and completed tasks.
- The task list checks Nextcloud every 15 seconds while active. Tap **Sync** for an immediate check. Changes go straight to CalDAV. Other clients, including jtx Board, keep their own sync schedules.
- Offline, the widget keeps the last result in memory. It does not queue writes. If the server did not confirm a change, refresh before retrying. If a task changed elsewhere, cancel the edit and reopen it.

Nixup runs `logos-tasks` as a separate user. It gets the existing account password through `LoadCredential` and serves the widget only on `127.0.0.1:18761`. The installer pairs the pages with local HTTPS services. **Keep the installed OWL files private.** Share the templates from this checkout.

In a root Nixup shell, use `logos-tasks lists` and `logos-tasks list LIST_ID` to check the connection. Run `logos-tasks --help` for the write commands. A task ID identifies one version of one task. List it again after each change.

Omalauncher keeps widgets omitted from the layout. The installer moves the five stock tiles to `widgets/.removed/logos/` and saves the original layout, page preferences and vertical swipe gestures in the app's files. Run `logos-home-restore` from the root Nixup shell to restore them before removing the preset. A subsequent start of the installer reapplies the preset while it remains configured.

</details>

<details>
<summary><h3>omni-browser</h3></summary>

</details>

<details>
<summary><h3>onlyoffice</h3></summary>

</details>

<details>
<summary><h3>openshell</h3></summary>

</details>

<details>
<summary><h3>operator</h3></summary>

</details>

<details>
<summary><h3>organic-maps</h3></summary>

</details>

<details>
<summary><h3>picker</h3></summary>

</details>

<details>
<summary><h3>plymouth</h3></summary>

</details>

<details>
<summary><h3>pojavlauncher-debug</h3></summary>

</details>

<details>
<summary><h3>printing</h3></summary>

</details>

<details>
<summary><h3>proton-mail</h3></summary>

</details>

<details>
<summary><h3>proton-vpn</h3></summary>

</details>

<details>
<summary><h3>python</h3></summary>

</details>

<details>
<summary><h3>qutebrowser</h3></summary>

**Workspaces** (`modules/home-manager/apps/qutebrowser/workspaces`): Zen's spaces, folders, pinned tabs, Essentials and containers, with a sidebar in place of the tab bar, drawn like Zen's.

- **Zen's look**: the sizes, corners and colors of Zen's sidebar (rows, Essentials tiles, folder icons, the space's name, the spaces at the bottom), the page set in with rounded corners and a shadow, and Zen's top row: the menu, hiding the sidebar, back, forward and reload. The page's address sits at the top of the sidebar as Zen shows it (the site alone); a click edits it, its copy button copies it. qutebrowser's bottom bar no longer shows the address while the sidebar is shown.
- **Space colors**: each space has Zen's colors (one color, or a gradient of two or three, and how strong): the sidebar, the frame around the page and the bottom bar take them, with light or dark text to match, the way Zen computes it. Right click the space's name → Colors (Zen's colors, gradients, intensity, your own), or `:ws-color` (`:ws-color 8`, `:ws-color #336699 --opacity 0.6`, `:ws-color 9 --harmony analogous`, `:ws-color none`). Spaces brought from Zen keep their colors and icons (Zen's own space icons too); colors are saved in Zen's theme format, so a sync with Zen later carries them.
- **Licenses**: the plugin is under this repository's GPL 3.0, except Zen's space icons, its folder icon and its color math, which keep Zen's MPL 2.0 (`workspaces/plugin/NOTICE.md`); Zen's own interface icons are not copied.

- **Spaces**: each has its own pinned tabs (loose, or in folders and subfolders up to 5 deep) and normal tabs below them. Switching is instant; the other spaces' tabs wait set aside.
- **Essentials**: up to 12 tabs shown as icons in every space.
- **Pinned tabs** stay when closed: closing one only unloads it and takes it back to the page it was pinned on (`↺` in the sidebar means it is on another page now).
- **Containers**: own cookies, logins and site data. A space opens its new tabs in its container, and a tab opened from a page (a link, a middle click) goes to the space's container too, not the page's. A tab can be reopened in another one with Alt+E (the runner's menu; the runner, Alt+,, has it and the space's container).
- **Temporary containers** (white): a container made for one tab and the tabs opened from it, kept in memory only; its cookies and logins go when its last tab closes. No tab runs without a container: in a space with no container each new tab gets a new temporary one, and so does a saved tab that had none when it opens. Give a space a container to keep its logins after a restart.
- **The space's name** shows its container as a dot in the container's color, white for temporary containers.
- **Closing a tab** shows the next tab that is awake (below it, or above with `:tab-close --prev`, or the last used, as `tabs.select_on_remove` says), skipping sleeping ones, which stay asleep. With no awake tab left, the space shows its empty page, as Zen does: no start page opens. A new space, and a space left empty, show it too (after a restart as well); typing an address there opens it in a new tab of the space.
- **Saved** all the time to `~/.local/share/qutebrowser/workspaces.json`, in the layout of Zen's own session file, with backups in `workspaces-backup/`. After a restart only the selected tab loads; the rest load when selected.
- **From Zen**: `:ws-import-zen` brings the last-used Zen profile's spaces, folders, pinned tabs and containers over (running it again replaces them).
- **Sync with Zen**: the spaces, folders, pinned tabs, Essentials, normal tabs, containers, space colors and order are shared with Zen through Mozilla's own sync, the way Zen's "Spaces" sync shares them between Zens (every device that signs in to the same Mozilla account). `:ws-sync-login` (or the sidebar's ≡ menu) opens Mozilla's sign-in page in a private window (the password, two-step codes and e-mail codes stay on Mozilla's page). Then it asks once whether to send these spaces and tabs to the account: yes makes the account hold exactly what qutebrowser has (its other tabs are deleted there, and so are the ones the Zen profile on this computer still has, so Zen signed in again doesn't bring them back), and nothing in qutebrowser changes. `:ws-sync-join merge` (both together, nothing deleted) and `:ws-sync-join zen` (the account's spaces replace these) join the other ways; the workspaces file is copied to `workspaces-backup/before-sync-join-*.json` first. After that it syncs by itself: at start, every 5 minutes and shortly after a change, changes from Zen coming in and these going out; `:ws-sync` syncs now, `:ws-sync-logout` stops. Zen needs "Spaces" (and "normal tabs") turned on in its sync settings. What qutebrowser can't show (split views, `about:` pages) stays on the server untouched once joined; reopening a tab in another container (Alt+E) makes it a new tab in Zen, as Zen can't move a tab between containers.

Mouse and touchpad, as in Zen: click to select or open/close a folder; the × on a hovered row closes it (the − on a pinned tab unloads it and takes it back to its page; a pinned tab on another page has a slash, and its icon takes it back); middle click closes; right click for a menu (pin, Essentials, folders, spaces, containers, colors, rename, icons); drag tabs and folders around (onto a folder: into it; onto a space's button: to that space). "Clear" at the end of the line closes the normal tabs; the chevron on the space's icon hides its pinned tabs; "+" at the bottom makes a space, folder or tab. Swipe sideways with two fingers over the sidebar to go to the space beside (it follows the fingers); the tilt wheel, Ctrl+wheel, the wheel over the spaces and the mouse's back/forward buttons over the sidebar do the same.

| Keys | Does |
|---|---|
| Ctrl+1 … Ctrl+9 | Show space 1 … 8, the last one |
| Alt+J / Alt+K | Next / previous awake tab the sidebar shows (pinned ones outside closed folders and normal ones; not the sleeping ones, which Ctrl+Alt+J/K reach, nor the Essentials) |
| Ctrl+Tab / Ctrl+Shift+Tab | The tab used before this one, as in Zen: hold Ctrl and press Tab again to go further back through the tabs used last (Shift: the other way), let go of Ctrl to stay there. Awake tabs of the space and the Essentials |
| Alt+1 … Alt+9 | Go to Essential 1 … 8, the last one |
| Ctrl+Alt+J / Ctrl+Alt+K | Mark the next / previous row in the sidebar (folders and sleeping tabs too) without opening it |
| Ctrl+Alt+Enter | Open the marked row: select its tab, or open or close its folder |
| Ctrl+Alt+H / Ctrl+Alt+L | Previous / next space |
| Ctrl+Alt+Shift+J / Ctrl+Alt+Shift+K | Move the tab to the previous / next space, and go there |
| Alt+Shift+S / Alt+Shift+A | Show a space by name / add a space |
| Alt+Shift+F | Find a tab in every space, unloaded ones too |
| Alt+P / Alt+Shift+P | Pin or unpin / add to or remove from Essentials |
| Alt+G / Alt+Shift+G | Pin into a folder (`Work/Docs`) / open or close the folder |
| Alt+Shift+M | Move the tab to another space |
| Alt+Shift+J / Alt+Shift+K | Move the tab a row down / up the sidebar: up from the top normal tab into the pinned tabs (and through their open folders), down from the last pinned row back into the normal tabs |
| Alt+Shift+T | Reopen the last closed tab |
| Alt+U | Take the pinned tab back to the page it was pinned on |
| Alt+E | Reopen the tab in another container, or a new temporary one (pick it) |
| Alt+Shift+E | New private Duck Address (was Alt+E) |
| Alt+Shift+W | Unload the tab |
| Alt+A | Show or hide the sidebar |

Every command starts with `:ws-` (`:ws-new`, `:ws-folder-new`, `:ws-container-new`, …): the full list is at the top of `workspaces/plugin/commands.py`. The sidebar goes to the right with `position="right"` in `workspaces/default.nix`. Tests: `scripts/test-qutebrowser-workspaces.sh` in the project folder.

**VPN, Tor and custom DNS** (`modules/home-manager/apps/qutebrowser/routes`): one tab, or all of qutebrowser, through a VPN, Tor or custom DNS entries, from the runner (Alt+Enter) or a tab's right-click menu ("VPN, Tor and DNS").

- **The VPNs** are OpenVPN `.ovpn` files in `~/.local/share/qutebrowser/ovpn/` (qutebrowser's data folder, next to the workspaces' tabs), each named in the picker as its file is: copied in by hand, or linked there by the host configuration (`routes.ovpnFiles`). One that asks for a user name and password gets them from the vault, set in the host file (`routes.logins.NAME = { user; password; }`, written as `NAME.auth`); without that it is asked once, and keeps them in `NAME.auth` beside it (the user on the first line, the password on the second; 0600).
- **Custom DNS**: entries in `/etc/hosts`' form, `203.0.113.7 example.com` (more names after it; `*.example.com` for every name under it), kept in `~/.local/share/qutebrowser/matrix-hosts` (`routes.hostsFile`; editable by hand too). The runner adds one ("Custom DNS: add an entry": an address alone is for the site of the tab shown), removes one ("…: remove an entry", picked from the list) and lists them ("…: the entries"). Only tabs sent through custom DNS use them: a name with an entry goes to its address, every other name as usual; a change counts from the next page load. The site's certificate is still checked for its name.
- **For this tab**: "VPN for this tab" (pick the VPN), "Tor for this tab", "Custom DNS for this tab", "VPN, Tor and custom DNS off for this tab". The tab opens again in a temporary container of its own that goes that way, and the tabs it opens (links, middle clicks) go the same way; a new tab of your own (`:open -t`) is direct. It keeps its way after a restart.
- **For qutebrowser**: "VPN for qutebrowser: on / off", "Tor for qutebrowser: on / off", "Custom DNS for qutebrowser: on / off". Every tab without a way of its own goes that way; the choice is kept after a restart. "VPN, Tor and DNS: where everything goes" says it all in one line.
- **Marks**: a tab that goes through a VPN has a shield in the sidebar, through Tor an onion: green or purple when connected, yellow while connecting, red when it failed (the tab's tooltip says why), gray while the tab sleeps; with custom DNS a blue globe. A message says when a VPN or Tor connects or fails.
- **How**: qutebrowser sends everything through `matrix-qute-route`, a proxy on this machine (systemd starts it), and each tab's profile logs in to it with its way. A VPN runs in a network namespace of its own (pasta, no root), so only its tabs use it, and they can use nothing else: while it is down their pages fail instead of going direct. Tor is a `tor` of its own. Both start when a tab first wants them and stop a while after none does.
- **Leaks**: a page that goes through a VPN or Tor gets no WebRTC and no DNS prefetch; its downloads stay in qutebrowser (not aria2c), so they go the same way (so do a custom DNS tab's). `.onion` addresses open only through Tor.

Commands: `:ws-tab-route tor|vpn:NAME|dns|off`, `:ws-route tor|vpn:NAME|dns|off` (`--only vpn|tor|dns`: off only when that is on; no way: where everything goes). Tests: `scripts/test-qutebrowser-routes.sh` in the project folder.

</details>

<details>
<summary><h3>rclone</h3></summary>

</details>

<details>
<summary><h3>rmpc</h3></summary>

</details>

<details>
<summary><h3>seraph-manager</h3></summary>

</details>

<details>
<summary><h3>shizuku</h3></summary>

</details>

<details>
<summary><h3>sideraven</h3></summary>

</details>

<details>
<summary><h3>signal</h3></summary>

</details>

<details>
<summary><h3>snapcast</h3></summary>

</details>

<details>
<summary><h3>ssh</h3></summary>

</details>

<details>
<summary><h3>stremio</h3></summary>

</details>

<details>
<summary><h3>telegram</h3></summary>

</details>

<details>
<summary><h3>termux</h3></summary>

</details>

<details>
<summary><h3>theme</h3></summary>

Run `matrix theme --pick` to switch colors while you work. The selection belongs to your user on this machine and survives logins and Home Manager rebuilds. Once the updated modules are installed, switching profiles needs no rebuild.

| Profile | Appearance |
| --- | --- |
| `dark` | The original Matrix palette, 12-point terminal text and the strug prompt |
| `salt` | Muted gray and green, 12-point text and a compact prompt with the working directory and Git branch |
| `presentation` | High contrast, 18-point text and a short prompt that leaves out the path and branch |

```sh
matrix theme list
matrix theme apply salt
matrix theme apply presentation
matrix theme add work --from salt
matrix theme edit work
matrix theme apply work
matrix theme current
matrix theme apply dark
matrix theme remove work
```

`apply` without a name opens fzf. You can also use `apply --pick`, `edit --pick` or `remove --pick`. Escape cancels. `list --pick` prints one name without switching. `add work` copies the current settings and `add work --pick` lets you choose the source.

**Editing a profile**

`matrix theme edit` opens the active profile in `$VISUAL`, `$EDITOR` or Vim. Saving a valid change to the active profile applies it immediately. Personal copies live in `$XDG_CONFIG_HOME/matrix/theme/profiles/`, normally `~/.config/matrix/theme/profiles/`. Editing a built-in creates a personal override. Switch to another profile before removing a copy. Removing an override restores the built-in.

Use `#RRGGBB` for colors in `ui` and `ansi`. Choose a `fontSize` from 6 to 72 and a `prompt` of `strug`, `compact` or `minimal`. To give one app different settings, edit the `modules` section. For example, this changes the tmux accent and makes only Ghostty's font larger.

```json
{
  "modules": {
    "tmux": { "ui": { "accent": "#92c9b1" } },
    "ghostty": { "fontSize": 16 }
  }
}
```

**When apps change**

| Module | When it picks up the profile |
| --- | --- |
| `zsh`, `tmux` | The current or default tmux server reloads colors and notifies its Matrix zsh prompts. Other zsh sessions update at the next prompt. Commands and unfinished input stay in place. |
| `ghostty`, `wezterm` | Ghostty receives a reload request when it supports one. Ctrl+Alt+0 also reloads it. WezTerm watches the theme folder. A new window may be needed for a changed font size. |
| `nvim`, `monitor` | Neovim updates editor highlights over Darcula. Matrix Monitor reads changed colors on redraw. |
| `picker`, `path-picker`, `gtk` | Open the next dialog or relaunch the GTK app. GTK colors apply to widgets that use the theme's named colors. |
| `rmpc` | Matrix requests a theme reload from running players. Reopen the player if needed. |
| `qutebrowser` | Press Alt+0, then reload open pages to update Dark Reader and passkey prompts. Each workspace keeps its own Zen colors. |

**QuickShell and scripts**

```sh
matrix theme list --json
matrix theme current --json
matrix theme apply presentation --json
```

`list --json` returns `current` and a `themes` array of names. `current --json` returns the applied `name`, `ui`, `ansi`, `fontSize`, `prompt` and per-app `modules` overrides. Pass a selected name to `apply` and read `current` again. For changes made elsewhere, watch the `matrix/theme` directory under your config home for replacement of the `current` link, then reread `current/theme.json`. Matrix prepares every app file before replacing that link.

An app registers its own template in [Home Manager](modules/home-manager/apps/TEMPLATE.nix). Its file name begins with the module name. Templates accept `@ui.accent@`, `@ansi.red@`, `@ui.bg:hex@` (without the leading hash), `@fontSize@`, `@prompt@` and `@palette@` for the app's resolved JSON. Edit the profile to keep changes across switches. Files under `current/` are generated.

</details>

<details>
<summary><h3>thunderbird</h3></summary>

</details>

<details>
<summary><h3>tmux</h3></summary>

| Open | Session defaults | Focused directory and environment |
| --- | --- | --- |
| Pane below | **Alt+B** | **Alt+Shift+B** |
| Pane on the right | **Alt+O** | **Alt+Shift+O** |
| Window | **Alt+T** | **Alt+Shift+T** |

With Shift, tmux uses the focused pane’s current directory and the exported variables from its last Matrix zsh or OpenShell Bash prompt. For example, activate a Python virtual environment and press **Alt+Shift+O** to use it in a second pane. A pane without the shell hook supplies its initial environment when available. Each new pane keeps its own terminal and tmux identity.

Press **Alt+0** to reload tmux and reread `.zshrc` in every Matrix zsh shell on that tmux server. A shell running a command waits until you return to the prompt. Unfinished input stays in place.

After installing this shortcut for the first time, press **Alt+0** to load the new binding. In zsh shells that were already open, run `source "${ZDOTDIR:-$HOME}/.zshrc"` once to enable future reloads.

</details>

<details>
<summary><h3>todoman</h3></summary>

</details>

<details>
<summary><h3>tor-browser</h3></summary>

</details>

<details>
<summary><h3>torrent-search</h3></summary>

</details>

<details>
<summary><h3>turk-telekom</h3></summary>

</details>

<details>
<summary><h3>unity-urp-template</h3></summary>

</details>

<details>
<summary><h3>vantage</h3></summary>

</details>

<details>
<summary><h3>vdirsyncer</h3></summary>

</details>

<details>
<summary><h3>vernet</h3></summary>

</details>

<details>
<summary><h3>virt-manager</h3></summary>

</details>

<details>
<summary><h3>virtual-box</h3></summary>

</details>

<details>
<summary><h3>vivaldi</h3></summary>

</details>

<details>
<summary><h3>vlc</h3></summary>

</details>

<details>
<summary><h3>waydroid</h3></summary>

</details>

<details>
<summary><h3>wezterm</h3></summary>

</details>

<details>
<summary><h3>whatsapp</h3></summary>

</details>

<details>
<summary><h3>wizestream</h3></summary>

</details>

<details>
<summary><h3>yandex-maps</h3></summary>

</details>

<details>
<summary><h3>yandex-navigator</h3></summary>

</details>

<details>
<summary><h3>zen</h3></summary>

Zen opens web links and HTML files, sets `$BROWSER` and starts on workspace 10.
With both browsers installed, set `programs.qutebrowser.defaultBrowser = true;`
to use qutebrowser instead.

**Start from Mozilla Sync**

After activating the configuration, quit Zen and qutebrowser. On the desktop,
run `python3 scripts/zen-cloud-start.py` from this checkout before the next login.
It moves `$XDG_CONFIG_HOME/zen` (normally `~/.config/zen`), the older `~/.zen`
directory, the Zen cache and qutebrowser's `zen-sync` directory to siblings
ending in `.before-cloud`. Keep those backups private. This disconnects
qutebrowser locally so its existing tabs cannot sync back. Its workspace file stays in place.

1. Skip browser imports. In Zen's Sync settings, sign in to the intended Mozilla account.
2. Enable **Spaces** and **normal tabs**, sync and check your cloud spaces. Zen uses
   normal two-way sync from sign-in. A fresh profile keeps old local browsing data out.
3. Quit Zen so the script can apply shortcuts. Reopen it to use them.
   If interrupted, run the same command again. It records completed moves in
   `$XDG_STATE_HOME/zen-cloud-start` (normally `~/.local/state/zen-cloud-start`).

If a previous run missed the XDG profile, quit Zen and run
`python3 scripts/zen-cloud-start.py --shortcuts-only` to keep the profile and
apply the checkout's shortcuts without reopening Zen. To set aside that profile
and start fresh, close both browsers and run
`python3 scripts/zen-cloud-start.py --fresh-xdg`. Starting fresh locally
cannot undo changes already sent to Mozilla Sync.

**Shortcuts only**

Quit Zen and run `zen-qute-shortcuts`, optionally passing a profile directory
from `about:profiles`. On Zen 1.28b the command creates or updates
`customKeys.json`. Existing settings are backed up with the suffix
`.before-qute`. Older profiles with only `zen-keyboard-shortcuts.json` still
use that file. Restart Zen and check the bindings in `about:keyboard`.

The command matches Zen actions to the [qutebrowser](#qutebrowser) bindings,
including Alt+T/W for new and close tab, Alt+Shift+T to reopen, Alt+H/L for back
and forward and Ctrl+Alt+H/L for spaces. These take priority over conflicting
bindings, including Zen's Little Window (Alt+L) and horizontal split (Ctrl+Alt+H).
Ctrl+L still focuses the address bar. The command lists assigned and unavailable
keys. Zen 1.28b has no customizable next or previous tab action for Alt+J/K.
qutebrowser's command line, runner, user scripts and normal-mode typing shortcuts
stay in qutebrowser.

</details>

<details>
<summary><h3>zorinconnect</h3></summary>

</details>

<details>
<summary><h3>zsh</h3></summary>

</details>

</details>
