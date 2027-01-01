"""Exercise independent shell services without contacting Docker or a real gateway."""

from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/openshell"))
import clean_shells
import matrix_shell
import standalone_shell as shell


class DockerNetworkTest(unittest.TestCase):
    targets = {
        "matrix-server-openshell": "bridge",
        "matrix-server-metabase": "bridge",
        "matrix-server-synapse-postmoogle": "synapse-net",
    }

    @classmethod
    def setUpClass(cls):
        # Run each module's pre-start command as a function with a stand-in Docker client.
        cls.scripts = json.loads(subprocess.check_output([
            "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", r"""
              let
                args = {
                  pkgs.writeShellApplication = app: app;
                  lib.getExe = app: "check_network() {\n" + app.text + "\n}\ncheck_network";
                  lib.escapeShellArgs = builtins.concatStringsSep " ";
                  lib.mkAfter = value: value;
                  config = {};
                };
                check = name: module: builtins.head
                  module.config.systemd.services.${"docker-" + name}.serviceConfig.ExecStartPre;
              in builtins.mapAttrs check {
                matrix-server-openshell = import ./openshell (args // { pkgs-unstable = {}; });
                matrix-server-metabase = import ./metabase args;
                matrix-server-synapse-postmoogle = import ./synapse/postmoogle.nix args;
              }
            """], cwd=Path(shell.__file__).parents[1], text=True))

    def check_networks(self, containers="", code=0, disconnect=False, error="", suffix=""):
        docker = r"""
          docker() {
            [[ $DOCKER_HOST == unix:///run/docker.sock && -z ${DOCKER_CONTEXT:-} ]] || exit 91
            case "$*" in
              "network inspect $expected_network")
                if [[ $error == inspect ]]; then return 41; fi
                echo "$snapshot" ;;
              "container ls --all --no-trunc --format {{.ID}} {{.Names}}")
                if [[ $containers == offline ]]; then return 42; fi
                echo "$containers" ;;
              "network disconnect --force $expected_network $expected_name")
                echo disconnect
                if [[ $error == gone ]]; then snapshot='[{"Containers":{}}]'; fi
                [[ -z $error ]] ;;
              *) exit 90 ;;
            esac
          }
        """
        for name, network in self.targets.items():
            with self.subTest(container=name):
                entries = {"ep-orphan": {"Name": name + suffix}, "other": {"Name": "unrelated"}}
                if error == "duplicate":
                    entries["another"] = {"Name": name}
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", docker + self.scripts[name]],
                    env=dict(matrix_shell.os.environ, expected_network=network, expected_name=name,
                             snapshot=json.dumps([{"Containers": entries}]), containers=containers.format(name),
                             error=error, DOCKER_CONTEXT="other", DOCKER_HOST="ssh://example.invalid"),
                    capture_output=True, text=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(result.stdout.splitlines().count("disconnect"), int(disconnect))

    def test_disconnect_only_the_named_orphan_on_its_own_network(self):
        self.check_networks("offline", suffix="-other")
        self.check_networks("other unrelated", disconnect=True)

    def test_leave_existing_and_renamed_containers_alone(self):
        self.check_networks("other {}", code=1)
        self.check_networks("ep-orphan renamed", code=1)

    def test_failed_or_ambiguous_lookup_never_disconnects(self):
        self.check_networks(error="inspect", code=41)
        self.check_networks("offline", code=42)
        self.check_networks(error="duplicate", code=5)

    def test_failed_disconnect_can_continue_only_if_docker_already_removed_the_endpoint(self):
        self.check_networks(error="gone", disconnect=True)
        self.check_networks(error="busy", disconnect=True, code=1)


class StandaloneShellTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.enterContext(patch.dict(matrix_shell.os.environ, WAYLAND_DISPLAY=""))
        self.enterContext(patch.object(Path, "home", return_value=self.home))
        self.spec = dict(name="notes", gateway="here", image="localhost/notes:1", policy="/policy.yaml",
                         environment={}, paths=[], providers=[], command=[])
        self.cli = ("openshell", "-g", "here", "--workspace", "default", "sandbox")
        self.ls = (*self.cli, "list", "-o", "json", "--page-token")
        self.calls = []
        self.sandboxes = []
        self.volumes = {}
        self.enterContext(patch.object(shell, "run", self.run_command))

    def run_command(self, *args):
        self.calls.append(args)
        if args[:-1] == self.ls:
            return json.dumps({"sandboxes": self.sandboxes})
        if args[:3] == ("docker", "volume", "create"):
            def fields(flag):
                return dict(args[i + 1].split("=", 1) for i, arg in enumerate(args) if arg == flag)

            self.volumes.setdefault(args[-1], dict(Driver="local", Options=fields("--opt"), Labels=fields("--label")))
        elif args[:3] == ("docker", "volume", "inspect"):
            return json.dumps([self.volumes[args[-1]]])
        elif args == (*self.cli, "delete", "notes"):
            self.sandboxes.clear()
        elif args[:len(self.cli)] != self.cli:
            self.fail(f"Unexpected command {args}")

    def existing(self, phase):
        name = self.spec["name"]
        self.sandboxes = [dict(name=name, phase=phase, labels={
            "matrix-shell": name, "matrix-shell-revision": shell.digest(self.spec)
        })]

    def test_cleanup_offers_only_retired_projects_and_unconfigured_shells(self):
        state = self.home / ".local/state/matrix/project-shell"
        state.mkdir(parents=True)
        key = "pm-sample-123456789"
        (state / (key + ".retired")).write_text("old\nrunning\nonline\n")
        (state / (key + ".online")).write_text("online")
        self.sandboxes = [
            dict(name=name, id=name, phase=phase, labels={"matrix-project": key})
            for name, phase in [("old", "Completed"), ("running", "Ready"), ("online", "Stopped"),
                                ("current", "Stopped"), (key, "Stopped")]
        ] + [
            dict(name="notes", id="old", phase="Stopped", labels={"matrix-shell": "notes"}),
            dict(name="reserved", id="system", phase="Stopped", labels={"matrix-shell": "reserved"}),
            dict(name="other", id="other", phase="Stopped", labels={}),
            dict(name="removed", id="new", phase="Stopped", labels={"matrix-shell": "removed"}),
            dict(name="mixed", id="bad", phase="Stopped", labels={"matrix-shell": "mixed", "matrix-project": key}),
            dict(name="unsafe", id="bad", phase="Stopped", labels={"matrix-project": "../bad"}),
            dict(name="--all", id="bad", phase="Stopped", labels={"matrix-shell": "--all"}),
        ]
        protected = ["notes", "reserved"]
        with redirect_stdout(io.StringIO()) as out, patch("builtins.input", side_effect=AssertionError):
            clean_shells.review("here", protected, dry_run=True)
        self.assertEqual([row.split()[0] for row in out.getvalue().splitlines()[1:]], ["old", key, "removed"])
        self.assertEqual(self.calls, [(*self.ls, "")])
        self.assertFalse((state / "names.lock").exists())

    def review(self, *answers, tty=True):
        with redirect_stdout(io.StringIO()) as out, patch.object(sys.stdin, "isatty", return_value=tty), \
                patch.object(out, "isatty", return_value=tty), patch("builtins.input", side_effect=answers):
            clean_shells.review("here", [], dry_run=False)
        return out.getvalue()

    def test_cleanup_requires_explicit_names_and_confirmation(self):
        self.sandboxes = [dict(name="notes", id="one", phase="Stopped", labels={"matrix-shell": "notes"})]
        self.review("")
        self.review("notes", "no")
        with self.assertRaisesRegex(ValueError, "interactive"):
            self.review(tty=False)
        for answer in ("notes notes", "notes unknown", "--all"):
            with self.assertRaisesRegex(ValueError, "listed names"):
                self.review(answer)
        self.assertTrue(all(args[:-1] == self.ls for args in self.calls))
        self.assertFalse((self.home / ".local").exists())

    def test_cleanup_checks_the_same_stopped_environment_after_confirmation(self):
        entry = dict(name="notes", id="one", phase="Stopped", labels={"matrix-shell": "notes"})
        for change in (dict(phase="Ready"), dict(id="another"), dict(labels={})):
            with self.subTest(change=change), patch.object(shell, "sandboxes", side_effect=[
                    [entry], [{**entry, **change}]]), self.assertRaisesRegex(ValueError, "changed"):
                self.review("notes", "delete")
        self.assertEqual(self.calls, [])

    def test_cleanup_uses_only_selected_names_across_pages(self):
        def respond(*args):
            if args[:-1] == self.ls:
                name = "notes" if args[-1] else "other"
                entry = dict(name=name, id=name, phase="Stopped", labels={"matrix-shell": name})
                return json.dumps(dict(sandboxes=[entry], next_page_token="" if args[-1] else "next"))
            self.calls.append(args)
            return "Deleted notes"

        with patch.object(shell, "run", side_effect=respond):
            self.assertIn("Deleted notes", self.review("notes", "delete"))
        self.assertEqual(self.calls, [(*self.cli, "delete", "notes")])

    def matrix(self, *args):
        spec = self.home / "notes.json"
        spec.write_text(json.dumps(dict(self.spec, name="notes")))
        registry = {"notes": dict(spec=str(spec), packages=["vim"], network=False, skills=["example"])}
        if self.spec["name"] == "config":
            config = self.home / "config.json"
            config.write_text(json.dumps(self.spec))
            registry["config"] = dict(spec=str(config), packages=["git"], network=False)
        with redirect_stdout(io.StringIO()) as stdout:
            matrix_shell.main(registry, list(args))
        return stdout.getvalue()

    def test_list_is_local_and_only_reports_configured_names(self):
        self.assertIn("Missing", self.matrix("list"))
        self.existing("Ready")
        self.sandboxes.append(dict(name="unrelated", phase="Ready"))
        output = self.matrix("list")
        self.assertIn("notes", output)
        self.assertIn("Ready", output)
        self.assertNotIn("unrelated", output)
        self.assertEqual(self.calls, [(*self.ls, ""), (*self.ls, "")])

    def test_config_views_are_offline_and_never_edit_settings(self):
        self.spec.update(environment={"EDITOR": "vim"}, providers=["example"])
        config = json.loads(self.matrix("config", "notes"))
        self.assertEqual(config["packages"], ["vim"])
        self.assertEqual(config["skills"], ["example"])
        self.assertFalse(config["network"])
        self.assertNotIn("image", config)
        for action, field in [("package", "packages"), ("env", "environment"),
                              ("provider", "providers"), ("path", "paths")]:
            self.assertEqual(json.loads(self.matrix(action, "list", "notes")), config[field])
            self.assertEqual(json.loads(self.matrix(field, "notes")), config[field])
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.matrix(action, "add", "notes")
        self.assertEqual(self.calls, [])

    def config_project(self):
        root = self.home / "Storage/Projects/Matrix"
        (root / "branches/debug branch/modules").mkdir(parents=True)
        (root / "assets").mkdir()
        (self.home / "Matrix/hosts").mkdir(parents=True)
        self.spec.update(name="config", paths=[
            dict(source=str(self.home / "Matrix"), target="/sandbox/Matrix", readOnly=True),
            dict(source=str(root), target="/sandbox/Projects/Matrix", readOnly=False),
        ])
        self.existing("Ready")
        return root

    def test_config_keeps_the_project_root_and_assets_directory(self):
        root = self.config_project()
        with patch.object(matrix_shell.os, "execvp") as execute:
            for folder in (root, root / "assets"):
                path = str(folder.relative_to(root.parent))
                expected = ["--workdir", "/sandbox/Projects/" + path, "--", "pwd"]
                with patch.object(Path, "cwd", return_value=folder):
                    self.matrix("config", "pwd")
                    self.assertEqual(execute.call_args.args[1][-4:], expected)
                self.matrix("config", "--path", path, "pwd")
                self.assertEqual(execute.call_args.args[1][-4:], expected)

    def test_config_opens_the_current_checkout_and_preserves_command_arguments(self):
        root = self.config_project()
        path = "Matrix/branches/debug branch/modules"
        folder = root / "branches/debug branch/modules"
        with patch.object(Path, "cwd", return_value=folder), patch.object(matrix_shell.os, "execvp") as execute, \
                patch.object(matrix_shell, "choose", return_value="config"):
            for prefix in [("config",), ("open", "config"), ("--pick",)]:
                self.matrix(*prefix)
                self.assertEqual(execute.call_args.args[1][-6:],
                                 ["--workdir", "/sandbox/Projects/" + path, "--tty", "--", "/bin/bash", "-i"])
            for command in [["codex", "resume", "--last", "--path", "a b", ""],
                            ["system-helper", "--host", "peer", "journalctl", "-b"],
                            ["matrix", "build", "--log"], ["claude", "--help"]]:
                self.matrix("config", *command)
                args = execute.call_args.args[1]
                self.assertEqual(args[args.index("--workdir") + 1], "/sandbox/Projects/" + path)
                self.assertEqual(args[args.index("--") + 1:], command)
            for explicit in [path, str(folder)]:
                with patch.object(Path, "cwd", return_value=self.home):
                    self.matrix("config", "--path", explicit, "pwd")
                self.assertEqual(execute.call_args.args[1][-4:], ["--workdir", "/sandbox/Projects/" + path, "--", "pwd"])
            self.matrix("exec", "config", "--", "pwd")
            self.assertIn("/sandbox/Projects/" + path, execute.call_args.args[1])
            with patch.object(Path, "cwd", return_value=self.home / "Matrix/hosts"):
                self.matrix("config", "pwd")
                self.assertIn("/sandbox/Matrix/hosts", execute.call_args.args[1])
            self.spec.update(name="notes")
            self.existing("Ready")
            self.matrix("notes", "pwd")
            self.assertEqual(execute.call_args.args[1][-4:], ["--workdir", "/sandbox", "--", "pwd"])

    def test_vm_enabled_config_marks_the_owning_process_without_starting_a_vm(self):
        self.config_project()
        self.spec["paths"].append(dict(source="/var/lib/matrix-test-control", target="/sandbox/.matrix-test",
                                       readOnly=True))
        self.existing("Ready")
        with patch.object(matrix_shell.os, "execvp") as execute:
            self.matrix("config", "codex", "resume", "a b")
        args = execute.call_args.args[1]
        self.assertEqual(args[args.index("--") + 1:],
                         ["/bin/bash", "-c", 'export MATRIX_TEST_OWNER=$$; exec "$@"',
                          "matrix-test-owner", "codex", "resume", "a b"])

    def test_config_keeps_settings_views_and_rejects_paths_outside_the_shares(self):
        root = self.config_project()
        (root.parent / "Other").mkdir()
        (root / "link").symlink_to(self.home)
        (root / "file").touch()
        with patch.object(matrix_shell.os, "execvp") as execute, \
                patch.object(matrix_shell, "choose", return_value="notes"):
            for name in ("notes", "--pick"):
                self.assertEqual(json.loads(self.matrix("config", name))["packages"], ["vim"])
            self.assertEqual(json.loads(self.matrix("config", "config"))["packages"], ["git"])
            for path in ["", self.home, root / "..", root / "missing", root / "link", root / "file",
                         root.parent / "Other", "Other", "Matrix/../Other", "Matrix/branches/../assets"]:
                with self.subTest(path=path), self.assertRaises(ValueError):
                    self.matrix("config", "--path", str(path), "pwd")
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.matrix("system-helper")
            self.assertEqual(self.calls, [])
            execute.assert_not_called()

    def test_missing_optional_project_keeps_diagnostics_and_changes_revision_on_arrival(self):
        source = self.home / "Projects/Matrix"
        live = self.home / "Matrix"
        live.mkdir()
        self.spec.update(name="config", paths=[
            dict(source=str(live), target="/sandbox/Matrix", readOnly=True),
        ])
        self.existing("Ready")
        self.spec["paths"].append(dict(source=str(source), target="/sandbox/Projects/Matrix",
                                       readOnly=False, optional=True))
        with patch.object(Path, "cwd", return_value=self.home), patch.object(matrix_shell.os, "execvp") as execute:
            self.matrix("config", "system-helper", "report")
            self.assertEqual(execute.call_args.args[1][-5:], ["--workdir", "/sandbox", "--", "system-helper", "report"])
            source.mkdir(parents=True)
            self.assertIn("Outdated", self.matrix("status", "config"))
            with self.assertRaisesRegex(ValueError, "restart matrix-openshell-shell-config"):
                self.matrix("config")
        self.sandboxes.clear()
        shell.manage(shell.read_spec(self.home / "config.json"), "start")
        args = self.calls[-1]
        deployed, project = json.loads(args[args.index("--driver-config-json") + 1])["docker"]["mounts"]
        self.assertTrue(deployed["read_only"])
        self.assertFalse(project["read_only"])
        self.assertEqual(project["target"], "/sandbox/Projects/Matrix")
        self.assertEqual(self.volumes[project["source"]]["Options"]["device"], str(source))

    def test_optional_shares_reject_links_and_release_removed_files(self):
        file = self.home / "file"
        file.symlink_to(self.home)
        spec = self.home / "optional.json"
        share = dict(source=str(file), target="/sandbox/file", readOnly=True)
        spec.write_text(json.dumps(dict(self.spec, paths=[dict(share, optional=True)])))
        with self.assertRaisesRegex(ValueError, "symbolic links"):
            shell.manage(shell.read_spec(spec), "start")
        file.unlink()
        file.touch()
        shell.manage(shell.read_spec(spec), "start")
        item = self.home / "shares" / shell.volume_name("notes", share) / "item"
        self.assertTrue(item.samefile(file))
        file.unlink()
        shell.manage(shell.read_spec(spec, stopping=True), "stop")
        self.assertFalse(item.exists())

    def test_exec_preserves_arguments_and_open_starts_a_stopped_shell(self):
        self.spec["environment"] = {"NOTE": "$HOME; echo no"}
        self.existing("Ready")
        command = ["cat", "file name", "--help", "--verbose", "--pick", "--", "*", "$(false)", ""]
        base = [*self.cli, "exec", "-n", "notes", "--no-login-shell", "--workdir", "/sandbox",
                "--env", "NOTE=$HOME; echo no"]
        with patch.object(matrix_shell.os, "execvp") as execute:
            self.matrix("exec", "notes", "--", *command)
            execute.assert_called_once_with("openshell", [*base, "--", *command])
            self.matrix("notes", *command)
            execute.assert_called_with("openshell", [*base, "--", *command])
            with patch.object(sys.stdin, "isatty", return_value=True), patch.object(sys.stdout, "isatty", return_value=True):
                matrix_shell.session(self.spec, "exec", ["codex"])
                execute.assert_called_with("openshell", [*base, "--tty", "--", "codex"])
            self.existing("Stopped")
            for args in [("open", "notes"), ("notes",)]:
                self.matrix(*args)
                self.assertEqual(self.calls[-1], (*self.cli, "start", "notes"))
                execute.assert_called_with("openshell", [*base, "--tty", "--", "/bin/bash", "-i"])

    def test_explicit_shell_and_its_environment_apply_to_interactive_and_direct_commands(self):
        self.spec["environment"] = {"HOME": "/sandbox", "SHELL": "/bin/sh", "XDG_CONFIG_HOME": "/sandbox/.config"}
        self.existing("Ready")
        with patch.object(matrix_shell.os, "execvp") as execute:
            for args, command in [((), ["/bin/sh", "-i"]), (("git", "status"), ["git", "status"])]:
                self.matrix("notes", *args)
                argv = execute.call_args.args[1]
                self.assertEqual(argv[argv.index("--") + 1:], command)
                for key, value in self.spec["environment"].items():
                    self.assertIn(f"{key}={value}", argv)

    def test_clipboard_shortcuts_only_wrap_interactive_shells_and_codex(self):
        self.existing("Ready")
        spec = self.home / "notes.json"
        spec.write_text(json.dumps(self.spec))
        registry = {"notes": {"spec": str(spec)}}
        with patch.dict(matrix_shell.os.environ, WAYLAND_DISPLAY="desktop"), \
                patch.object(sys.stdin, "isatty", return_value=True) as interactive, \
                patch.object(sys.stdout, "isatty", return_value=True), \
                patch.object(matrix_shell, "choose", return_value="notes"), \
                patch.object(matrix_shell.shell_clipboard, "terminal") as terminal, \
                patch.object(matrix_shell.os, "execvp") as execute:
            for args, mode, command in [
                (["notes"], "open", ["/bin/bash", "-i"]),
                (["open", "notes"], "open", ["/bin/bash", "-i"]),
                (["notes", "codex", "resume", "--last"], "codex", ["codex", "resume", "--last"]),
                (["exec", "notes", "--", "/bin/codex"], "codex", ["/bin/codex"]),
                (["--pick", "codex", "my prompt"], "codex", ["codex", "my prompt"]),
            ]:
                with self.subTest(args=args):
                    matrix_shell.main(registry, args)
                    terminal.assert_called_once()
                    argv, host, name, action, _ = terminal.call_args.args
                    self.assertEqual((host, name(), action), ("here", "notes", mode))
                    self.assertEqual(argv, [*self.cli, "exec", "-n", "notes", "--no-login-shell",
                                            "--workdir", "/sandbox", "--tty", "--", *command])
                    terminal.reset_mock()
            execute.assert_not_called()
            matrix_shell.main(registry, ["notes", "cat", "codex"])
            self.assertEqual(execute.call_args.args[1][-4:], ["--tty", "--", "cat", "codex"])
            interactive.return_value = False
            matrix_shell.main(registry, ["notes", "codex", "exec", "-"])
            self.assertNotIn("--tty", execute.call_args.args[1])
            self.assertEqual(execute.call_count, 2)
            terminal.assert_not_called()

    def test_codex_preferences_refresh_before_open_and_exec_without_host_access_settings(self):
        self.spec.update(syncCodex=True, environment={"CODEX_HOME": "/sandbox/.codex"}, providers=["codex"])
        self.existing("Ready")
        (self.home / ".codex").mkdir()
        with patch.object(matrix_shell.os, "execvp") as execute, patch.object(matrix_shell.subprocess, "run") as merge:
            merge.return_value.returncode = 0
            for model, command in [("one", ()), ("two", ("codex", "exec", "some task"))]:
                (self.home / ".codex/config.toml").write_text(f"""
model = "{model}"
model_reasoning_effort = "high"
model_provider = "host"
sandbox_mode = "workspace-write"
notify = ["host-hook"]
[model_providers.host.auth]
command = "host-only"
[projects."/home/project"]
trust_level = "trusted"
[tui]
vim_mode_default = true
alternate_screen = "always"
notifications = false
[tui.keymap.global]
copy = ["ctrl-shift-c", "alt-y"]
[tui.keymap.chat]
edit_queued_message = ["alt-enter", "alt-up"]
[tui.keymap.vim_normal]
redo = ["ctrl-r"]
""")
                self.matrix("notes", *command)
                self.assertEqual(merge.call_args.args[0], [
                    *self.cli, "exec", "-n", "notes", "--no-login-shell", "--workdir", "/sandbox",
                    "--env", "CODEX_HOME=/sandbox/.codex", "--no-tty", "--", "/etc/openshell/merge-codex"])
                self.assertEqual(json.loads(merge.call_args.kwargs["input"]), {
                    "model": model, "model_reasoning_effort": "high",
                    "tui": {"vim_mode_default": True, "alternate_screen": "always", "notifications": False,
                            "keymap": {"global": {"copy": ["ctrl-shift-c", "alt-y"]},
                                       "chat": {"edit_queued_message": ["alt-enter", "alt-up"]},
                                       "vim_normal": {"redo": ["ctrl-r"]}}},
                })
                argv = execute.call_args.args[1]
                self.assertEqual(argv[argv.index("--") + 1:], list(command) or ["/bin/bash", "-i"])
            self.assertEqual(merge.call_count, 2)

    def test_no_preference_transfer_for_unselected_tools_or_management_actions(self):
        self.existing("Ready")
        with patch.object(matrix_shell, "codex_preferences") as read, patch.object(matrix_shell.os, "execvp"):
            self.matrix("notes")
            self.spec["syncCodex"] = True
            self.existing("Ready")
            for action in ("config", "status", "start", "stop"):
                self.matrix(action, "notes")
            read.assert_not_called()

    def test_absent_or_unreadable_preferences_do_not_block_launch(self):
        self.spec["syncCodex"] = True
        self.existing("Ready")
        with patch.object(matrix_shell.os, "execvp") as execute, patch.object(matrix_shell.subprocess, "run") as merge:
            self.matrix("notes", "codex")
            (self.home / ".codex").mkdir()
            (self.home / ".codex/config.toml").write_text("[invalid")
            with redirect_stderr(io.StringIO()):
                self.matrix("notes")
            merge.assert_not_called()
            self.assertEqual(execute.call_count, 2)

    def test_failed_codex_refresh_warns_and_still_opens_the_shell(self):
        self.spec["syncCodex"] = True
        self.existing("Ready")
        with patch.object(matrix_shell, "codex_preferences", return_value={"model": "test"}), \
                patch.object(matrix_shell.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)), \
                patch.object(matrix_shell.os, "execvp") as execute, redirect_stderr(io.StringIO()) as stderr:
            self.matrix("notes")
            self.assertIn("could not refresh Codex", stderr.getvalue())
            self.assertEqual(execute.call_args.args[1][-2:], ["/bin/bash", "-i"])

    def test_pick_chooses_only_configured_shells_and_preserves_command_flags(self):
        self.existing("Ready")
        with patch.object(matrix_shell.subprocess, "run") as pick, patch.object(matrix_shell.os, "execvp") as execute:
            pick.return_value = subprocess.CompletedProcess([], 0, stdout="notes\n")
            for args in [("--pick",), ("open", "--pick")]:
                self.matrix(*args)
                self.assertEqual(execute.call_args.args[1][-4:], ["--tty", "--", "/bin/bash", "-i"])
            pick.assert_called_with(["fzf", "--reverse", "--prompt", "Shell > "],
                                    input="notes", text=True, stdout=subprocess.PIPE)
            self.matrix("--pick", "gh", "issue", "list", "--help")
            self.assertEqual(execute.call_args.args[1][-5:], ["--", "gh", "issue", "list", "--help"])
            self.assertEqual(json.loads(self.matrix("config", "--pick"))["name"], "notes")
            self.assertEqual(json.loads(self.matrix("package", "list", "--pick")), ["vim"])
            execute.reset_mock()
            self.calls.clear()
            pick.return_value = subprocess.CompletedProcess([], 130, stdout="")
            with self.assertRaises(SystemExit) as cancelled:
                self.matrix("--pick")
            self.assertEqual(cancelled.exception.code, 130)
            pick.return_value = subprocess.CompletedProcess([], 0, stdout="foreign\n")
            with self.assertRaises(ValueError):
                self.matrix("--pick")
            with self.assertRaisesRegex(ValueError, "No shells"):
                matrix_shell.main({}, ["--pick"])
            execute.assert_not_called()
            self.assertEqual(self.calls, [])

    def test_start_and_stop_do_not_create_or_replace_a_sandbox(self):
        self.existing("Stopped")
        self.matrix("start", "notes")
        self.existing("Ready")
        self.matrix("stop", "notes")
        self.assertEqual(self.calls, [(*self.ls, ""), (*self.cli, "start", "notes"),
                                      (*self.ls, ""), (*self.cli, "stop", "notes")])

    def test_unknown_missing_stale_and_foreign_shells_cannot_be_used(self):
        with redirect_stderr(io.StringIO()):
            for args in [("open", "other"), ("exec", "notes", "--"), ("stop", "other")]:
                with self.assertRaises(SystemExit):
                    self.matrix(*args)
        self.assertEqual(self.calls, [])
        with patch.object(matrix_shell.os, "execvp") as execute:
            with self.assertRaisesRegex(ValueError, "missing"):
                self.matrix("start", "notes")
            self.existing("Ready")
            self.spec["environment"]["EDIT"] = "changed"
            self.assertIn("Outdated", self.matrix("status", "notes"))
            with self.assertRaisesRegex(ValueError, "out of date"):
                self.matrix("exec", "notes", "--", "pwd")
            self.existing("Ready")
            self.sandboxes[0]["labels"]["matrix-project"] = "pm-notes"
            self.assertIn("Name in use", self.matrix("list"))
            for action in ("open", "start", "stop"):
                with self.assertRaisesRegex(ValueError, "another sandbox"):
                    self.matrix(action, "notes")
            execute.assert_not_called()
        self.assertTrue(all(call == (*self.ls, "") for call in self.calls))

    def test_login_has_no_implicit_grants(self):
        shell.manage(self.spec, "start")
        self.assertEqual(self.calls, [(*self.ls, ""),
            (*self.cli, "create", "--name", "notes", "--detach", "--no-auto-providers",
             "--from", "localhost/notes:1", "--policy", "/policy.yaml",
             "--label", "matrix-shell=notes", "--label", "matrix-shell-revision=" + shell.digest(self.spec))])

    def test_opt_in_values_are_literal_and_limited_to_this_shell(self):
        folder = self.home / "Work folder"
        folder.mkdir()
        file = self.home / "one.txt"
        file.write_text("hello")
        self.spec.update(
            environment={"NOTES": "$HOME/notes = $(echo hello)", "EMPTY": ""},
            command=["/bin/my-tool", "a b", "--version"], providers=["model"],
            paths=[dict(source=str(folder), target="/sandbox/work", readOnly=False),
                   dict(source=str(file), target="/sandbox/file", readOnly=True)])
        shell.manage(self.spec, "start")
        args = self.calls[-1]
        self.assertEqual(args[args.index("--env"):args.index("--driver-config-json")],
                         ("--env", "NOTES=$HOME/notes = $(echo hello)", "--env", "EMPTY=", "--provider", "model"))
        self.assertEqual(list(args[args.index("--") + 1:]), self.spec["command"])
        work, item = json.loads(args[args.index("--driver-config-json") + 1])["docker"]["mounts"]
        self.assertFalse(work["read_only"])
        self.assertEqual(work["target"], "/sandbox/work")
        self.assertEqual(self.volumes[work["source"]]["Options"], dict(device=str(folder), type="none", o="bind"))
        self.assertTrue(item["read_only"])
        self.assertEqual(item["subpath"], "item")
        volume = self.volumes[item["source"]]
        self.assertEqual(volume["Labels"]["openshell.ai/sandbox-attachable-workspace"], "default")
        self.assertEqual(volume["Labels"]["openshell.ai/sandbox-attachable"], "true")
        self.assertEqual(volume["Options"]["o"], "bind,ro")
        shared = Path(volume["Options"]["device"])
        self.assertEqual(list(shared.iterdir()), [shared / "item"])
        self.assertTrue((shared / "item").samefile(file))
        self.existing("Ready")
        shell.manage(self.spec, "stop")
        self.assertFalse((shared / "item").exists())
        self.assertEqual(file.read_text(), "hello")
        self.existing("Stopped")
        shell.manage(self.spec, "start")
        self.assertTrue((shared / "item").samefile(file))
        self.assertEqual(self.calls[-1], (*self.cli, "start", "notes"))

    def test_reuse_restart_and_shutdown(self):
        for phase, actions in [("Ready", []), ("Completed", ["start"]), ("Stopped", ["start"]),
                               ("Error", ["stop", "start"])]:
            with self.subTest(phase=phase):
                self.existing(phase)
                self.calls.clear()
                shell.manage(self.spec, "start")
                self.assertEqual(self.calls[1:], [(*self.cli, action, "notes") for action in actions])
        self.existing("Ready")
        shell.manage(self.spec, "stop")
        self.assertEqual(self.calls[-1], (*self.cli, "stop", "notes"))

    def test_replace_only_after_settings_change(self):
        self.existing("Stopped")
        self.spec["environment"]["COLOR"] = "blue"
        shell.manage(self.spec, "start")
        self.assertEqual(self.calls[1:3], [(*self.cli, "delete", "notes"), (*self.ls, "")])
        self.assertIn("COLOR=blue", self.calls[-1])
        self.assertIn("matrix-shell-revision=" + shell.digest(self.spec), self.calls[-1])

    def test_agent_homes_survive_replacement_and_get_current_instructions_and_skills(self):
        self.enterContext(patch.object(shell.os, "chown"))
        self.spec.update(agentHomes=["codex", "claude"], uid=str(shell.os.getuid()))
        images = self.home / "image"
        for agent, rules in [("codex", "AGENTS.md"), ("claude", "CLAUDE.md")]:
            src = images / ("." + agent)
            (src / "skills").mkdir(parents=True)
            (src / "skills/old").symlink_to("/sandbox/skills/old")
            (src / rules).write_text("first")

        def simulate(*args):
            if args[:2] != ("docker", "run"):
                return self.run_command(*args)
            self.assertIn("none", args)
            volume = args[args.index("-v") + 1].split(":")[0]
            dest = self.volumes[volume]["Options"]["device"]
            src = images / Path(args[-3]).name
            subprocess.run(["bash", "-ec", args[-5], args[-4], src, dest, args[-1]], check=True)

        def open_shell():
            with patch.object(shell, "run", side_effect=simulate):
                shell.manage(self.spec, "start")
            args = self.calls[-1]
            mounts = json.loads(args[args.index("--driver-config-json") + 1])["docker"]["mounts"]
            self.assertTrue(all(not m["read_only"] for m in mounts))
            return {m["target"]: Path(self.volumes[m["source"]]["Options"]["device"]) for m in mounts}

        homes = open_shell()
        codex, claude = homes["/sandbox/.codex"], homes["/sandbox/.claude"]
        self.assertNotEqual(codex, claude)
        for home, folder in [(codex, "sessions"), (claude, "projects")]:
            (home / folder).mkdir()
            (home / folder / "chat.jsonl").write_text(folder)
            (home / "skills/local").mkdir()
        (images / ".codex/AGENTS.md").write_text("second")
        (images / ".codex/skills/old").unlink()
        (images / ".codex/skills/new").symlink_to("/sandbox/skills/new")
        self.existing("Stopped")
        self.spec["image"] = "localhost/notes:2"
        self.assertEqual(open_shell(), homes)
        self.assertEqual((codex / "sessions/chat.jsonl").read_text(), "sessions")
        self.assertEqual((claude / "projects/chat.jsonl").read_text(), "projects")
        self.assertEqual((codex / "AGENTS.md").read_text(), "second")
        self.assertFalse((codex / "skills/old").is_symlink())
        self.assertEqual(str((codex / "skills/new").readlink()), "/sandbox/skills/new")
        self.assertTrue((codex / "skills/local").is_dir())
        self.spec["name"] = "other"
        self.assertTrue(set(homes.values()).isdisjoint(open_shell().values()))

    def test_upgrade_copies_old_chats_before_delete_and_retries_on_failure(self):
        self.enterContext(patch.object(shell.os, "chown"))
        self.existing("Ready")
        self.sandboxes[0]["id"] = "old-id"
        self.spec.update(agentHomes=["codex"], uid=str(shell.os.getuid()))
        folder = self.home / "shells/notes/codex"
        container = "f" * 64

        def simulate(*args):
            if args[:2] == ("docker", "ps"):
                self.assertIn("label=openshell.ai/sandbox-id=old-id", args)
                return container
            if args[:2] == ("docker", "inspect"):
                return "[]"
            if args[:2] == ("docker", "run"):
                return
            if args == (*self.cli, "delete", "notes"):
                self.assertEqual((folder / "sessions/year/chat.jsonl").read_text(), "chat")
            return self.run_command(*args)

        def copy(args, stdout, **kwargs):
            self.assertEqual(args, ["docker", "cp", container + ":/sandbox/.codex", "-"])
            with tarfile.open(fileobj=stdout, mode="w") as archive:
                for path in ["sessions/year/chat.jsonl", "archived_sessions/old.jsonl", "history.jsonl",
                             "state_5.sqlite-wal", "session_index.jsonl", "auth.json", "sessions/../../escape"]:
                    item = tarfile.TarInfo(".codex/" + path)
                    item.size = 4
                    archive.addfile(item, io.BytesIO(b"chat"))
                link = tarfile.TarInfo(".codex/sessions/link")
                link.type, link.linkname = tarfile.SYMTYPE, "/etc"
                archive.addfile(link)
            return subprocess.CompletedProcess(args, 0)

        error = subprocess.CompletedProcess(["docker", "cp"], 1, stderr="read failed")
        with patch.object(shell, "run", side_effect=simulate):
            with patch.object(subprocess, "run", return_value=error), self.assertRaises(subprocess.CalledProcessError):
                shell.manage(self.spec, "start")
            self.assertIn((*self.cli, "stop", "notes"), self.calls)
            self.assertNotIn((*self.cli, "delete", "notes"), self.calls)
            self.assertFalse(folder.exists())
            with patch.object(subprocess, "run", side_effect=copy):
                shell.manage(self.spec, "start")
        self.assertEqual({p.name for p in folder.rglob("*") if not p.is_dir()},
                         {"chat.jsonl", "old.jsonl", "history.jsonl", "state_5.sqlite-wal", "session_index.jsonl"})
        self.assertFalse((folder.parent / "escape").exists())

    def test_upgrade_does_not_import_a_share_or_guess_which_container_to_read(self):
        current = dict(name="notes", id="old-id")
        container = "a" * 64
        with patch.object(subprocess, "run") as copy:
            for target in ["/sandbox/.codex", "/sandbox/.codex/sessions"]:
                mounts = json.dumps([dict(Destination=target)])
                with patch.object(shell, "run", side_effect=[container, mounts]):
                    shell.import_history(current, "codex", self.home)
            for result in ["", container + "\n" + "b" * 64]:
                with patch.object(shell, "run", return_value=result), self.assertRaises(ValueError):
                    shell.import_history(current, "claude", self.home)
            copy.assert_not_called()

    def test_claude_upgrade_keeps_conversations_but_skips_settings(self):
        with io.BytesIO() as data:
            with tarfile.open(fileobj=data, mode="w") as archive:
                for path in ["projects/example/chat.jsonl", "history.jsonl", "settings.json"]:
                    item = tarfile.TarInfo(".claude/" + path)
                    item.size = 4
                    archive.addfile(item, io.BytesIO(b"chat"))
            data.seek(0)
            with tarfile.open(fileobj=data, mode="r|") as archive:
                shell.copy_history(archive, "claude", self.home)
        self.assertEqual((self.home / "projects/example/chat.jsonl").read_text(), "chat")
        self.assertEqual((self.home / "history.jsonl").read_text(), "chat")
        self.assertFalse((self.home / "settings.json").exists())

    def test_existing_shell_on_later_page_is_left_running(self):
        self.existing("Ready")
        pages = [json.dumps({"sandboxes": [], "next_page_token": "more"}),
                 json.dumps({"sandboxes": self.sandboxes})]
        with patch.object(shell, "run", side_effect=pages) as run:
            shell.manage(self.spec, "start")
            self.assertEqual([call.args for call in run.call_args_list], [(*self.ls, ""), (*self.ls, "more")])

    def test_foreign_names_and_failed_lookups_never_change_a_sandbox(self):
        for action in ("start", "stop"):
            for labels in ({}, {"matrix-project": "pm-123"}, {"matrix-shell": "another"}):
                self.sandboxes = [dict(name="notes", phase="Ready", labels=labels)]
                with self.assertRaisesRegex(ValueError, "another sandbox"):
                    shell.manage(self.spec, action)
        self.assertTrue(all(call == (*self.ls, "") for call in self.calls))
        with patch.object(shell, "run", side_effect=subprocess.CalledProcessError(1, "openshell")) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                shell.manage(self.spec, "start")
            run.assert_called_once()

    def test_missing_paths_links_and_unexpected_volumes_fail_before_replacement(self):
        self.existing("Ready")
        source = self.home / "folder"
        share = dict(source=str(source), target="/sandbox/folder", readOnly=True)
        self.spec["paths"] = [share]
        with self.assertRaises(FileNotFoundError):
            shell.manage(self.spec, "start")
        source.symlink_to(self.home)
        with self.assertRaisesRegex(ValueError, "symbolic links"):
            shell.manage(self.spec, "start")
        source.unlink()
        source.mkdir()
        self.volumes["matrix-shell-notes-" + shell.digest(share)] = dict(Driver="local", Options={}, Labels={})
        with self.assertRaisesRegex(ValueError, "volume"):
            shell.manage(self.spec, "start")
        self.assertNotIn((*self.cli, "delete", "notes"), self.calls)
