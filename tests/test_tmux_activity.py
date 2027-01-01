"""Exercise the generated tmux settings and watcher on a private socket."""
import json
import os
from pathlib import Path
import select
import shutil
import subprocess as sp
import sys
import tempfile
import termios
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
SHELLS = ROOT / "modules/server/openshell"
sys.path.insert(0, str(SHELLS))
import standalone_shell

AGENT = r"[⠋⠙⠸⠴]"
ORANGE_AGENT = rf"#\[fg=#d97757\]{AGENT}#\[default\]"
COMMAND = r"[◐◓◑◒]"

# Render only these modules. No host vault, package builds or desktop restore.
SETTINGS = """
let
  pkgs.writeShellScript = name: script:
    if name == "tmux-session-restore" then "true" else script;
  lib.escapeShellArg = value: value;
  config = {
    home.projectsDirectory = "/nonexistent";
    programs.tmux = (import ./modules/home-manager/apps/tmux { inherit config lib pkgs; }).config.programs.tmux;
  };
  activity = import ./modules/home-manager/services/tmux-activity { inherit config lib pkgs; };
in {
  inherit (config.programs.tmux) sharedConfig extraConfig;
  ghostty = (import ./modules/home-manager/apps/ghostty { inherit config lib pkgs; }).config.programs.ghostty.settings.keybind;
  watcher = activity.config.systemd.user.services.tmux-activity-watcher.Service.ExecStart;
}
"""


class TmuxActivity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.settings = json.loads(sp.check_output([
            "nix-instantiate", "--eval", "--strict", "--json", "--store", "dummy://", "-E", SETTINGS
        ], cwd=ROOT))

    def tmux(self, *args):
        return sp.check_output(["tmux", "-S", self.socket, *args], env=self.env, text=True).rstrip()

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.socket = str(self.home / "socket")
        self.env = dict(HOME=str(self.home), HISTFILE="/dev/null", LANG="C.UTF-8", PATH=os.environ["PATH"],
                        SHELL=shutil.which("bash"), XDG_RUNTIME_DIR=str(self.home))
        self.tmux("-f", "/dev/null", "new-session", "-d", "-s", "test", "-c", str(self.home),
                  "bash", "--norc", "-i")
        self.addCleanup(self.tmux, "kill-server")
        for key in ("sharedConfig", "extraConfig"):
            (self.home / key).write_text(self.settings[key])
        self.tmux("source-file", self.home / "sharedConfig")

    def watch(self):
        self.tmux("source-file", self.home / "extraConfig")
        pid = self.tmux("display-message", "-p", "#{pid}")
        process = self.enterContext(sp.Popen(["bash", "-c", self.settings["watcher"]],
                                            env=dict(self.env, TMUX=f"{self.socket},{pid},0")))
        self.addCleanup(process.terminate)

    def status(self, pane="%0", fmt="#{T:window-status-format}"):
        return self.tmux("display-message", "-p", "-t", pane, fmt)

    def wait_for(self, predicate):
        deadline = time.monotonic() + 4
        while not predicate():
            if time.monotonic() > deadline:
                self.fail(self.tmux("list-panes", "-a", "-F",
                                    "#{pane_current_command} #{E:@matrix-agent} #{T:window-status-format}"))
            time.sleep(0.05)

    def test_shared_config_without_host_watcher(self):
        self.tmux("send-keys", "echo '* Loading…'", "Enter")
        self.wait_for(lambda: "* Loading…" in self.tmux("capture-pane", "-p"))
        self.tmux("select-pane", "-T", "✳ Claude Code")
        self.assertNotRegex(self.status(), AGENT)
        self.tmux("select-pane", "-T", "⠼ Fix tests | project")
        first = self.status().split()[0]
        self.assertRegex(first, ORANGE_AGENT)
        self.wait_for(lambda: first not in self.status())
        self.assertRegex(self.status(), ORANGE_AGENT)
        self.tmux("select-pane", "-T", "project")
        self.tmux("send-keys", "echo '• Working (2s • esc to interrupt)'", "Enter")
        self.wait_for(lambda: self.status(fmt="#{E:@matrix-agent}") == "codex")
        self.tmux("send-keys", "C-l")
        self.wait_for(lambda: not self.status(fmt="#{E:@matrix-agent}"))

    @unittest.skipUnless(shutil.which("zsh"), "requires zsh")
    def test_zsh_pane_shortcuts(self):
        self.tmux("set-option", "-g", "default-shell", shutil.which("zsh"))
        self.tmux("set-environment", "ZDOTDIR", self.home)
        (self.home / ".zshrc").write_text((ROOT / "modules/home-manager/apps/tmux/pane-env.sh").read_text())
        self.check_pane_shortcuts()

    def test_bash_pane_shortcuts(self):
        self.check_pane_shortcuts()

    def check_pane_shortcuts(self):
        keyboard, _, _ = self.attach()
        work = self.home / "project $HOME 'quoted' #1"
        work.mkdir()
        self.tmux("set-environment", "SAMPLE", "default")
        self.tmux("set-environment", "REMOVE_ME", "default")
        self.tmux("new-window", "-c", work)
        self.wait_for(lambda: self.status("%1", "#{@matrix-env}"))
        self.tmux("send-keys", r"export SAMPLE=$'pane = $HOME\nsecond line'; unset REMOVE_ME", "Enter")
        self.tmux("send-keys", "sleep 30", "Enter")
        self.wait_for(lambda: self.status("%1", "#{pane_current_command}") == "sleep")

        for key in "OoBbTt":
            with self.subTest(key=key):
                self.assertIn(f"alt+shift+{key.lower()}=unbind", self.settings["ghostty"])
                os.write(keyboard, b"\x1b" + key.encode())
                self.wait_for(lambda: self.tmux("display-message", "-p", "#{pane_id}") != "%1")
                pane = self.tmux("display-message", "-p", "#{pane_id}")
                self.wait_for(lambda: self.status(pane, "#{@matrix-env}"))
                self.assertEqual(self.status(pane, "#{pane_current_path}"),
                                 str(work if key.isupper() else self.home))
                self.assertEqual(self.status(pane, "#{window_id}") != self.status("%1", "#{window_id}"),
                                 key.lower() == "t")
                self.assertEqual(int(self.status(pane, "#{pane_left}")) > 0, key.lower() == "o")
                self.assertEqual(int(self.status(pane, "#{pane_top}")) > 0, key.lower() == "b")
                result = self.home / key
                self.tmux("send-keys", f'printf "%s|%s|%s" "$TMUX_PANE" "$SAMPLE" "$REMOVE_ME" > ~/{key}', "Enter")
                self.wait_for(lambda: result.exists() and result.stat().st_size)
                expected = "pane = $HOME\nsecond line|" if key.isupper() else "default|default"
                self.assertEqual(result.read_text(), f"{pane}|{expected}")
                self.tmux("kill-pane", "-t", pane)
                self.tmux("select-pane", "-t", "%1")
                while select.select([keyboard], [], [], 0)[0]:
                    os.read(keyboard, 65536)

    def reload_client(self):
        config = self.home / ".config/tmux/tmux.conf"
        config.parent.mkdir(parents=True)
        config.write_text(self.settings["sharedConfig"] + "\nset -g @reloaded 1\n")
        keyboard, _, _ = self.attach()
        return keyboard

    def test_alt_zero_notifies_only_this_server(self):
        keyboard = self.reload_client()
        prefix = self.status(fmt="#{socket_path},#{pid}")
        pipes = []
        for name in (prefix + ".zsh-1", prefix + ".zsh-2", self.socket + ",other.zsh-3"):
            os.mkfifo(name)
            fd = os.open(name, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, fd)
            pipes.append(fd)
        os.mkfifo(prefix + ".zsh-0")  # A shell exited without cleaning up.
        os.write(keyboard, b"\x1b0")
        self.wait_for(lambda: self.status(fmt="#{@reloaded}") == "1")
        self.wait_for(lambda: len(select.select(pipes, [], [], 0)[0]) >= 2)
        self.assertEqual(select.select(pipes, [], [], 0)[0], pipes[:2])
        for fd in pipes[:2]:
            self.assertEqual(os.read(fd, 100), b"reload\n")

    @unittest.skipUnless(shutil.which("zsh"), "requires zsh")
    def test_alt_zero_reloads_idle_and_busy_zsh(self):
        keyboard = self.reload_client()
        dotdir = self.home / "zsh"
        dotdir.mkdir()
        rc = dotdir / ".zshrc"
        hook = (ROOT / "matrix/home/zsh/tmux-reload.zsh").read_text()
        rc.write_text(hook + '\nPROMPT="before> "\n')
        shell = ["env", f"ZDOTDIR={dotdir}", "zsh", "-i"]
        self.tmux("new-window", "-c", self.home, *shell)
        self.tmux("split-window", "-h", "-c", self.home, *shell)

        def pane(target):
            return self.tmux("capture-pane", "-pt", target)

        self.wait_for(lambda: all("before>" in pane(p) for p in ("%1", "%2")))
        self.tmux("send-keys", "-t", "%1", "read answer", "Enter")
        self.tmux("send-keys", "-t", "%2", "echo unfinished")
        self.wait_for(lambda: "echo unfinished" in pane("%2") and "read answer" in pane("%1"))
        rc.write_text(hook + '\nPROMPT="after> "\n')
        os.write(keyboard, b"\x1b0")
        self.wait_for(lambda: "after> echo unfinished" in pane("%2"))
        self.assertNotIn("after>", pane("%1"))
        self.tmux("send-keys", "-t", "%1", "done", "Enter")
        self.wait_for(lambda: "after>" in pane("%1"))
        rc.write_text(hook + '\nPROMPT="again> "\n')
        os.write(keyboard, b"\x1b0")
        self.wait_for(lambda: "again> echo unfinished" in pane("%2") and "again>" in pane("%1"))

    def test_focus_arrows_follow_pane_selection(self):
        screen, _, _ = self.attach()
        for action, arrow in [
            (("split-window", "-h"), "→"),
            (("select-pane", "-L"), "←"),
            (("split-window", "-v"), "↓"),
            (("select-pane", "-U"), "↑"),
        ]:
            with self.subTest(arrow=arrow):
                self.tmux(*action)
                output = bytearray()

                def drawn():
                    if select.select([screen], [], [], 0)[0]:
                        output.extend(os.read(screen, 65536))
                    return arrow.encode() in output

                self.wait_for(drawn)

    def test_hostname_before_clock(self):
        right = self.status(fmt="#{T:status-right}")
        hostname, _, clock = right.partition(f" {self.status(fmt='#h')} ")
        self.assertRegex(hostname, r"^#\[[^]]*bg=[^]]+\]$")
        self.assertRegex(clock, r"^#\[[^]]+\] \d{2}:\d{2} #\[[^]]+\] \d{2}-\d{2}-\d{4}$")

    def test_codex_command_center_keys(self):
        # Show each prompt through a real tmux client. The foreground process
        # can be a shell bridge, so only the visible mode should matter.
        keyboard, _, _ = self.attach()
        screen = r"""
import sys, tty
tty.setraw(0)
title, footer, size = sys.argv[1:]
print("\033[2J\033[H" + title + "\033[999;1H" + footer, end="", flush=True)
with open("received", "wb") as output:
    output.write(sys.stdin.buffer.read(int(size)))
sys.stdin.buffer.read(1)
"""
        received = self.home / "received"
        for title, footer, keys, expected in [
            ("› draft", "  INSERT", b"HL", b"HL"),
            ("› draft", "  NORMAL", b"H", b"\x1b[17~"),  # F6
            ("  Agent command center", "  ? help · esc back · ↑/↓ move", b"L", b"\x1b"),
            ("  Agent command center", "  Tab sort (Updated) · esc back", b"HL", b"HL"),
            ("another program", "  NORMAL", b"HL", b"HL"),
        ]:
            with self.subTest(title=title, footer=footer):
                received.write_bytes(b"")
                self.tmux("new-window", "-c", str(self.home), sys.executable, "-I", "-c",
                          screen, title, footer, str(len(expected)))
                self.wait_for(lambda: footer in self.tmux("capture-pane", "-p"))
                os.write(keyboard, keys)
                self.wait_for(lambda: received.stat().st_size)
                self.assertEqual(received.read_bytes(), expected)

    def test_project_tab_colors(self):
        self.tmux("set-option", "-w", "@project_match", "1")
        self.assertRegex(self.status(), r"#\[fg=#c6c6c6\]\d+·")
        self.tmux("send-keys", "echo '✻ Thinking… (3s)'", "Enter")
        self.wait_for(lambda: self.status(fmt="#{E:@matrix-agent}") == "claude")
        for fmt in ("#{T:window-status-format}", "#{T:window-status-current-format}"):
            self.assertRegex(self.status(fmt=fmt), rf"{ORANGE_AGENT} #\[fg=#c6c6c6\]\d+·")
        self.tmux("set-option", "-w", "@needs_attention", "1")
        self.assertRegex(self.status(), r"#\[fg=#d18f52\]\d+·")

    def test_idle_programs_and_temporary_job(self):
        for name in ("openshell", "codex", "claude"):
            exe = self.home / name
            exe.symlink_to(shutil.which("bash"))
            self.tmux("new-window", "-d", str(exe), "--norc", "-c", "read -r line")
        # The desktop clipboard bridge stays in the foreground for an entire shell.
        self.tmux("new-window", "-d", sys.executable, "-B", "-c",
                  f"import sys; sys.path.insert(0, {str(SHELLS)!r}); "
                  "import shell_clipboard; shell_clipboard.terminal(['bash', '--norc', '-i'], '', None, 'open')")
        self.tmux("send-keys", "sleep 30", "Enter")
        self.watch()
        self.wait_for(lambda: self.status(fmt="#{@command_running}") == "1")
        self.assertRegex(self.status(), COMMAND)
        self.tmux("send-keys", "C-c")
        self.wait_for(lambda: not self.status(fmt="#{@command_running}"))
        self.assertEqual([self.status(f"%{i}", "#{pane_current_command}") for i in range(1, 4)],
                         ["openshell", "codex", "claude"])
        self.wait_for(lambda: not self.status("%4", "#{@command_running}"))
        self.assertNotRegex(self.tmux("list-panes", "-a", "-F", "#{T:window-status-format}"), COMMAND)
        self.tmux("send-keys", "-t", "%4", "echo '✻ Thinking… (3s)'", "Enter")
        self.wait_for(lambda: self.status("%4", "#{E:@matrix-agent}") == "claude")
        self.assertRegex(self.status("%4"), AGENT)

    def attach(self, address=None):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        termios.tcsetwinsize(slave, (24, 100))
        env = dict(self.env, TERM="xterm-256color")
        if address:
            env["SSH_CONNECTION"] = f"{address} 1234 192.0.2.2 22"
        client = self.enterContext(sp.Popen(["tmux", "-S", self.socket, "attach", "-t", "test"],
                                            env=env, stdin=slave, stdout=slave, stderr=slave))
        self.addCleanup(client.terminate)
        self.wait_for(lambda: str(client.pid) in self.tmux("list-clients", "-F", "#{client_pid}").split())
        return master, os.ttyname(slave), client

    def matrix_shell(self, *command, clients=None):
        # Run the launcher and tmux for real. Stand in for the gateway and desktop.
        spec = dict(name="sample", gateway="host", environment={}, paths=[])
        (self.home / "spec").write_text(json.dumps(spec))
        (self.home / "registry").write_text(json.dumps({"sample": {
            "spec": "spec", "sshClipboardClients": clients or {}}}))
        (self.home / "inventory").write_text(json.dumps({"sandboxes": [
            dict(name="sample", phase="Ready", labels={
                "matrix-shell": "sample", "matrix-shell-revision": standalone_shell.digest(spec)})
        ]}))
        for tool, script in {
            "ssh": r"""printf '%s' "${@: -2:1}" >> desktop
if [[ ${!#} == *dms-clipboard-runner* ]]; then exec bash -c "${!#}"; fi
printf '\211PNG\r\n\032\nimage'""",
            "wl-paste": """echo "$@" >> desktop
case "${*:2}" in
  --list-types) if [[ -f image.png ]]; then echo image/png; else echo text/plain; fi ;;
  "--type text") printf 'hello from Wayland' ;;
  "--type image/png") cat image.png ;;
  *) exit 1 ;;
esac""",
            "openshell": """[[ ${*:1:5} == '-g host --workspace default sandbox' ]] || exit 1
case "$6" in
  list) cat inventory ;;
  exec) exec python3 -I receiver.py ;;
  upload) [[ $8 == sample ]] && cp "$9" uploaded && printf '%s' "${10}" > destination ;;
esac""",
        }.items():
            path = self.home / tool
            path.write_text("#!/usr/bin/env bash\n" + script)
            path.chmod(0o700)
        (self.home / "receiver.py").write_text(r"""
import os, tty, pathlib
tty.setraw(0)
print('\x1b[?2004hready', flush=True)
data = b''
while b'\x1b[201~' not in data and (chunk := os.read(0, 4096)):
    data += chunk
pathlib.Path('received').write_bytes(data)
os.write(1, b'\x1b]52;c;SGVsbG8=\x07')
os.read(0, 1)
""")
        self.tmux("new-window", "-c", str(self.home), "env", f"PATH={self.home}:{self.env['PATH']}",
                  "WAYLAND_DISPLAY=" if clients else "WAYLAND_DISPLAY=desktop",
                  sys.executable, "-B", str(SHELLS / "matrix_shell.py"), "registry", "sample", *command)
        self.wait_for(lambda: "ready" in self.tmux("capture-pane", "-p"))

    def test_matrix_shell_pastes_text_with_alt_v_and_forwards_copy_to_tmux_client(self):
        self.matrix_shell()
        keyboard, _, _ = self.attach()
        self.assertFalse((self.home / "desktop").exists())
        os.write(keyboard, b"\x1bv")
        output = bytearray()

        def copied():
            if select.select([keyboard], [], [], 0)[0]:
                output.extend(os.read(keyboard, 65536))
            return b"\x1b]52;c;SGVsbG8=\x07" in output

        self.wait_for(copied)
        self.assertEqual((self.home / "received").read_bytes(), b"\x1b[200~hello from Wayland\x1b[201~")
        self.assertFalse((self.home / "uploaded").exists())

    def check_image_paste(self, keyboard, image):
        os.write(keyboard, b"\x16")
        self.check_uploaded_image(image)

    def check_uploaded_image(self, image):
        received = self.home / "received"
        self.wait_for(lambda: received.exists() and received.stat().st_size)
        self.assertEqual((self.home / "uploaded").read_bytes(), image)
        dest = (self.home / "destination").read_bytes()
        self.assertRegex(dest, rb"^/tmp/pm-[a-f0-9]{32}-clipboard\.png$")
        self.assertEqual(received.read_bytes(), b"\x1b[200~" + dest + b"\x1b[201~")

    def test_terminal_pastes_local_clipboard_runner_image_after_confirmation(self):
        self.check_cached_image(remote=False)

    def test_terminal_pastes_clipboard_runner_image_from_attached_desktop(self):
        self.check_cached_image(remote=True)

    def check_cached_image(self, remote):
        image = self.home / ".cache/dms-clipboard-runner/clipboard-42.png"
        image.parent.mkdir(parents=True)
        image.write_bytes(b"\x89PNG\r\n\x1a\ncached screenshot")
        self.matrix_shell("codex", clients={"laptop": "192.0.2.1"} if remote else None)
        keyboard, _, _ = self.attach("192.0.2.1" if remote else None)
        os.write(keyboard, b"\x1b[200~" + bytes(image) + b"\x1b[201~")
        output = bytearray()

        def prompted():
            if select.select([keyboard], [], [], 0)[0]:
                output.extend(os.read(keyboard, 65536))
            return b"Send to sample? [y/N]" in output and bytes(image) in output

        self.wait_for(prompted)
        self.assertFalse((self.home / "uploaded").exists())
        self.assertFalse((self.home / "desktop").exists())
        os.write(keyboard, b"y")
        self.check_uploaded_image(image.read_bytes())
        self.assertNotIn("Send to sample?", self.tmux("capture-pane", "-p"))
        if remote:
            self.assertEqual((self.home / "desktop").read_text(), "laptop")

    def test_matrix_shell_pastes_local_image_with_ctrl_v_in_codex(self):
        image = b"\x89PNG\r\n\x1a\n" + bytes(range(256))
        (self.home / "image.png").write_bytes(image)
        self.matrix_shell("codex", "resume", "--last")
        keyboard, _, _ = self.attach()
        self.assertFalse((self.home / "desktop").exists())
        self.check_image_paste(keyboard, image)

    def test_codex_image_paste_follows_the_attached_ssh_client(self):
        # Start the pane without a login. A subsequent attach supplies the
        # desktop, even after a second client changes the session environment.
        self.matrix_shell("codex", clients={"laptop": "192.0.2.1", "other": "192.0.2.3"})
        keyboard, _, _ = self.attach("192.0.2.1")
        _, other_tty, other = self.attach("192.0.2.3")
        os.write(keyboard, b"\x16")
        self.wait_for(lambda: "Attach one SSH client" in self.tmux("capture-pane", "-p"))
        self.assertFalse((self.home / "desktop").exists())
        self.tmux("detach-client", "-t", other_tty)
        other.wait(timeout=3)
        self.check_image_paste(keyboard, b"\x89PNG\r\n\x1a\nimage")
        self.assertEqual((self.home / "desktop").read_text(), "laptop")

    def test_split_priority_and_codex_bell(self):
        self.tmux("bind-key", "-n", "M-n", "display-message", "old")
        self.watch()
        # tmux 3.8 exits with an error when asked for an unbound key by name.
        self.assertNotRegex(self.tmux("list-keys", "-T", "root"), r"\sM-n\s")
        self.tmux("split-window", "-h", "sleep", "30")
        self.wait_for(lambda: self.status(fmt="#{@command_running}") == "1")
        self.tmux("select-pane", "-t", "%0", "-T", "⠸ Working")
        self.assertRegex(self.status("%1", "#{T:window-status-current-format}"), AGENT)
        self.assertNotRegex(self.status("%1"), COMMAND)
        self.tmux("new-window", "bash", "--norc", "-i")
        self.tmux("select-pane", "-t", "%0", "-T", "Done")
        self.tmux("send-keys", "-t", "%0", r"printf '\a'", "Enter")
        self.wait_for(lambda: self.status(fmt="#{window_bell_flag}") == "1")
        self.assertRegex(self.status(), COMMAND)
        self.assertFalse(self.status(fmt="#{@needs_attention}"))
        self.tmux("select-window", "-t", "%0")
        self.assertEqual(self.status(fmt="#{window_bell_flag}"), "0")


if __name__ == "__main__":
    unittest.main()
