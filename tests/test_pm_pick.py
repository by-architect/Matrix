"""Run the host pm and real tmux on private sockets with a stand-in SSH peer."""
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import tempfile
import termios
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
PM = r"""
let
  module = import ./matrix/home/project-manager {
    lib = import <nixpkgs/lib>;
    config.services.project-manager = { projectsRoot = "$HOME/Projects"; pmc.enable = false; };
    osConfig = {
      networking.hostName = "one";
      services.t3code.projectHosts = [ "one" "two" "offline" ];
    };
    pkgs = {
      writeText = _: text: "<<'HELP'\n${text}\nHELP\n";
      writeShellApplication = args: args.text;
    };
  };
in builtins.head module.config.home.packages
"""


class PickerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script = sp.check_output(["nix-instantiate", "--store", "dummy://", "--eval", "--raw", "-E", PM],
                                 cwd=ROOT, text=True)
        cls.script = re.sub(r"/\S+-pm_pick.py", str(ROOT / "matrix/home/project-manager/pm_pick.py"), script)

    def setUp(self):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.local, self.remote = tmp / "one", tmp / "two"
        self.name = "App.test 'demo' #{session_name}"
        self.session = self.name.replace(".", "_")
        self.env = dict(HOME=str(self.local), PATH=f"{tmp}:{os.environ['PATH']}", LANG="C.UTF-8",
                        TERM="xterm-256color", SHELL=shutil.which("bash"), PEER=str(self.remote))
        for home in (self.local, self.remote):
            (home / "Projects" / self.name / "branches/main").mkdir(parents=True)
            self.addCleanup(sp.run, ["tmux", "-S", home / "socket", "kill-server"], stderr=sp.DEVNULL)
        self.folder = self.local / "Projects" / self.name
        for path in ("branches/develop", "branches/.hidden", "branches-api/main"):
            (self.folder / path).mkdir(parents=True)
        (self.folder / "branches/link").symlink_to(tmp)
        (self.local / "Projects/link").symlink_to(self.folder)
        (self.local / "Projects/Empty").mkdir()
        for name, body in {
            "pm": self.script,
            "tmux": f'exec {shutil.which("tmux")} -S "$HOME/socket" -f /dev/null "$@"',
            "nvim": 'exec sleep 60',
            "matrix-project-shell": 'echo "$PWD $*" >> "$HOME/agents"',
            "ssh": r'''
                [[ ${@: -2:1} == two ]] || exit 1
                [[ $1 == -T && ${!#} == "pm --pick --list" || $1 == -t ]] || exit 2
                export HOME="$PEER"
                exec bash -c "${!#}"
            ''',
            "fzf": r'''
                cat > "$HOME/rows"
                [[ -n $CHOICE ]] || exit 130
                grep -Fx "$CHOICE" "$HOME/rows"
            ''',
        }.items():
            tool = tmp / name
            tool.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body)
            tool.chmod(0o700)

    def tmux(self, home, *args):
        return sp.check_output(["tmux", *args], env=dict(self.env, HOME=str(home)), text=True).rstrip()

    def attach(self, host, home):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        termios.tcsetwinsize(slave, (24, 100))
        env = dict(self.env, CHOICE=f"{host}\t{self.name}")
        client = self.enterContext(sp.Popen(["pm", "--pick"], env=env, stdin=slave, stdout=slave, stderr=sp.PIPE))
        self.addCleanup(client.terminate)
        deadline = time.monotonic() + 5
        while not (home / "socket").exists() or not self.tmux(home, "list-clients"):
            if client.poll() is not None:
                self.fail(client.stderr.read().decode())
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.03)
        self.tmux(home, "detach-client", "-s", self.session)
        self.assertEqual(client.wait(timeout=3), 0)

    def test_layout_and_reattach_leave_existing_windows_alone(self):
        home = self.local
        self.tmux(home, "new-session", "-d", "-s", self.session + "-long")
        self.attach("one", home)
        windows = self.tmux(home, "list-windows", "-t", self.session,
                            "-F", "#{window_index} #{window_name} #{window_panes} #{window_active}")
        self.assertEqual(windows.splitlines(), ["1 EDITOR 1 0", "2 build 1 0", "3 main 2 1",
                                               "4 develop 2 0", "5 branches-api-main 2 0"])
        main = self.folder / "branches/main"
        paths = [main, self.folder / "branches/develop", self.folder / "branches-api/main"]
        panes = self.tmux(home, "list-panes", "-s", "-t", self.session, "-F", "#{pane_current_path}")
        self.assertEqual(panes.splitlines(), list(map(str, [main, main, *[p for p in paths for _ in range(2)]])))
        for number in (3, 4, 5):
            left, right = self.tmux(home, "list-panes", "-t", f"{self.session}:{number}",
                                    "-F", "#{pane_left} #{pane_start_command}").splitlines()
            self.assertTrue(left.startswith("0 ") and "pm shell codex resume --last" in left)
            self.assertGreater(int(right), 0)
        self.tmux(home, "rename-window", "-t", self.session + ":2", "mine")
        self.attach("one", home)
        self.assertEqual(self.tmux(home, "list-windows", "-t", self.session, "-F", "#{window_name}"),
                         "EDITOR\nmine\nmain\ndevelop\nbranches-api-main")
        self.assertCountEqual((home / "agents").read_text().splitlines(),
                              [f"{p} codex resume --last" for p in paths])

    def test_ssh_runs_the_remote_copy_in_its_own_projects_folder(self):
        self.attach("two", self.remote)
        self.assertFalse((self.local / "socket").exists())
        self.assertEqual(self.tmux(self.remote, "display-message", "-p", "#{pane_current_path}"),
                         str(self.remote / "Projects" / self.name / "branches/main"))
        self.attach("two", self.remote)
        self.assertEqual(self.tmux(self.remote, "list-windows", "-F", "#{window_name}"), "EDITOR\nbuild\nmain")

    def test_cancel_after_listing_skips_offline_peers_and_invalid_projects(self):
        result = sp.run(["pm", "--pick"], env=dict(self.env, CHOICE=""), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("skipping offline", result.stderr)
        self.assertEqual((self.local / "rows").read_text().splitlines(),
                         [f"one\t{self.name}", f"two\t{self.name}"])
        self.assertFalse((self.local / "socket").exists())


if __name__ == "__main__":
    unittest.main()
