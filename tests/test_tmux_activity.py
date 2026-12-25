"""Exercise the generated tmux settings and watcher on a private socket."""
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import termios
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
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
                  f"import sys; sys.path.insert(0, {str(ROOT / 'modules/server/t3code')!r}); "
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

    def test_codex_image_paste_follows_the_attached_ssh_client(self):
        # Start the pane without a login. A subsequent attach supplies the
        # desktop, even after a second client changes the session environment.
        def attach(address):
            master, slave = os.openpty()
            self.addCleanup(os.close, master)
            self.addCleanup(os.close, slave)
            termios.tcsetwinsize(slave, (24, 100))
            env = dict(self.env, TERM="xterm-256color", SSH_CONNECTION=f"{address} 1234 192.0.2.2 22")
            client = self.enterContext(sp.Popen(["tmux", "-S", self.socket, "attach", "-t", "test"],
                                                env=env, stdin=slave, stdout=slave, stderr=slave))
            self.addCleanup(client.terminate)
            self.wait_for(lambda: str(client.pid) in self.tmux("list-clients", "-F", "#{client_pid}").split())
            return master, os.ttyname(slave), client

        for tool, script in {
            "ssh": r"""printf '%s' "${@: -2:1}" >> desktop
printf '\211PNG\r\n\032\nimage'""",
            "openshell": 'cp "${@: -2:1}" uploaded && printf "%s" "${@: -1}" > destination',
        }.items():
            path = self.home / tool
            path.write_text("#!/usr/bin/env bash\n" + script)
            path.chmod(0o700)
        receiver = ("import os, tty, pathlib; tty.setraw(0); print('ready', flush=True); "
                    "pathlib.Path('received').write_bytes(os.read(0, 4096))")
        self.tmux("new-window", "-c", str(self.home), sys.executable, "-I", "-B", "-c",
                  f"import os, sys; sys.path.insert(0, {str(ROOT / 'modules/server/t3code')!r}); "
                  "import shell_clipboard; os.environ['PATH'] = os.getcwd() + ':' + os.environ['PATH']; "
                  f"shell_clipboard.terminal([sys.executable, '-c', {receiver!r}], 'host', "
                  "lambda: 'sample', 'codex', {'laptop': '192.0.2.1', 'other': '192.0.2.3'})")
        self.wait_for(lambda: "ready" in self.tmux("capture-pane", "-p"))
        keyboard, _, _ = attach("192.0.2.1")
        _, other_tty, other = attach("192.0.2.3")
        os.write(keyboard, b"\x16")
        self.wait_for(lambda: "Attach one SSH client" in self.tmux("capture-pane", "-p"))
        self.assertFalse((self.home / "desktop").exists())
        self.tmux("detach-client", "-t", other_tty)
        other.wait(timeout=3)
        os.write(keyboard, b"\x16")
        self.wait_for(lambda: (self.home / "received").exists() and (self.home / "received").stat().st_size)
        self.assertEqual((self.home / "desktop").read_text(), "laptop")
        self.assertEqual((self.home / "uploaded").read_bytes(), b"\x89PNG\r\n\x1a\nimage")
        dest = (self.home / "destination").read_bytes()
        self.assertRegex(dest, rb"^/tmp/pm-[a-f0-9]{32}-clipboard\.png$")
        self.assertEqual((self.home / "received").read_bytes(), b"\x1b[200~" + dest + b"\x1b[201~")

    def test_split_priority_and_codex_bell(self):
        self.tmux("bind-key", "-n", "M-n", "display-message", "old")
        self.watch()
        self.assertFalse(self.tmux("list-keys", "-T", "root", "M-n"))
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
