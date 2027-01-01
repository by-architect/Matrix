"""Project and branch selection, mount scope and lifecycle without real credentials."""
import json
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/t3code"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/openshell"))
import project_shell as shell
import project_portal as portal


class ProjectShellTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.root = self.home / "Projects"
        for path in ["Sample/branches/main", "Sample/branches-web/main",
                     "Sample/branches/.claude", "Sample/assets", "Sample/secrets",
                     "Other Project", ".stfolder"]:
            (self.root / path).mkdir(parents=True)
        (self.root / "Sample/branches/link").symlink_to(self.home)
        self.config = dict(projectRoot=str(self.root), gateway="one", projectHosts=["one", "two"],
                           gitlabHost="gitlab.com",
                           t3Web="http://two.example.test:3773",
                           agentEnv=["CODEX_HOME=/sandbox/data/codex"], cpu="2",
                           dataPath="/sandbox/data", address="127.0.0.1", image="example")
        self.gateway = shell.Gateway(self.config)
        self.enterContext(patch.object(Path, "home", return_value=self.home))

    def test_list_and_t3_only_include_project_roots_and_ignore_old_branches(self):
        self.assertEqual(list(shell.workspaces(self.root)), ["Other Project", "Sample"])
        branch_key = shell.storage_id("one", "Sample/branches/main")
        inventory = {"sample-main": {"phase": "Ready", "labels": {"matrix-project": branch_key}}}
        with patch.object(self.gateway, "inventory", return_value=inventory):
            rows = list(self.gateway.catalog())
        self.assertEqual([row["path"] for row in rows], ["Other Project", "Sample"])
        self.assertTrue(all(row["phase"] == "New" for row in rows))
        old = dict(host="one", path="Sample/branches/main", online=True)
        with patch.object(portal, "invoke", return_value=[*rows, old]):
            self.assertEqual(portal.machine("one")["folders"], rows)
            with self.assertRaises(ValueError):
                portal.request(self.config, dict(action="connect", **old))

    def test_no_implicit_project_outside_projects_or_at_the_parent(self):
        for outside in (self.root, self.home, self.home / "Projects-old/Sample", self.root / ".stfolder"):
            for args in ([], ["t3"], ["claude"], ["config"], ["--host", "two"]):
                with self.subTest(outside=outside, args=args), patch.object(Path, "cwd", return_value=outside), \
                        patch.object(shell, "pick") as pick, patch.object(shell.os, "execvp") as launch, \
                        patch.object(shell.Session, "ensure") as ensure:
                    with self.assertRaises(ValueError):
                        shell.main(self.config, args)
                    pick.assert_not_called()
                    launch.assert_not_called()
                    ensure.assert_not_called()

    def test_only_real_project_paths(self):
        for path in ["../escape", "/tmp", "Sample/branches/link", "Sample/branches/.claude",
                     "Sample/branches/..", "Sample/branches/missing", "Sample/assets"]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                shell.validate(self.root, path)

    def test_names_are_local_readable_and_unique(self):
        paths = [*shell.workspaces(self.root), "SAMPLE", "X" * 200,
                 "123", "Kaizen", "MatrixProject", "Other-Project"]
        names = dict(self.gateway.names({}, paths))
        self.assertEqual(names["Sample"], "sample")
        self.assertEqual(names["SAMPLE"], "sample-2")
        self.assertEqual(names["Other-Project"], "other-project-2")
        self.assertEqual(names["Kaizen"], "kaizen")
        self.assertEqual(names["MatrixProject"], "matrixproject")
        self.assertEqual(len(set(names.values())), len(paths))
        self.assertNotEqual(shell.storage_id("one", "Sample"), shell.storage_id("two", "Sample"))
        for name in names.values():
            self.assertLessEqual(len(name), 19)
            self.assertRegex(name, "^[a-z][a-z0-9-]*[a-z0-9]$")

    def test_removed_retired_name_is_not_reused_and_ignored_on_next_stop(self):
        key = shell.storage_id("one", "Sample")
        (shell.state_dir() / (key + ".retired")).write_text("sample\n")
        names = dict(self.gateway.names({}, ["Sample"]))
        self.assertEqual(names["Sample"], "sample-2")
        inventory = {"sample-2": {"phase": "Stopped", "labels": {"matrix-project": key}}}
        self.assertEqual(dict(self.gateway.names(inventory, ["Sample"])), names)

    def test_current_directory_creates_at_workspace_and_enters_nested_directory(self):
        for checkout, folder in [("Sample/branches-web/main", "src/lib"), ("Sample", "assets/icons")]:
            relative = checkout + "/" + folder
            (self.root / relative).mkdir(parents=True)
            with patch.object(Path, "cwd", return_value=self.root / relative), \
                    patch.object(shell.Gateway, "inventory", return_value={}), \
                    patch.object(shell.Session, "prepare_adb"), patch.object(shell.Session, "prepare_codex"), \
                    patch.object(shell.Session, "wait_ready"), patch.object(shell.Session, "instructions"), \
                    patch.object(shell.Session, "t3") as t3, \
                    patch.object(shell.Session, "create", autospec=True) as create, \
                    patch.object(shell.os, "execvp") as execute:
                shell.main(self.config, [])
                t3.assert_called_once_with("open")
                s = create.call_args.args[0]
                self.assertEqual(s.path, "Sample")
                self.assertEqual(s.workdir, "/sandbox/Projects/Sample")
                self.assertEqual(s.name, "sample")
                args = execute.call_args.args[1]
                self.assertEqual(args[args.index("--workdir")+1], "/sandbox/Projects/" + relative)
                self.assertEqual(args[args.index("-n")+1], s.name)

    def test_sibling_branches_and_t3_reuse_one_running_project_and_registration(self):
        self.config["dnsName"] = "one.example.test"
        inventory = {}
        sessions = [shell.Session(self.gateway, path) for path in
                    ("Sample/branches/main", "Sample/branches-web/main", "Sample")]
        with patch.object(self.gateway, "inventory", return_value=inventory), \
                patch.object(shell.Session, "prepare_adb"), patch.object(shell.Session, "prepare_codex"), \
                patch.object(shell.Session, "read_identity", return_value="one-id"), \
                patch.object(shell.Session, "instructions"), patch.object(shell.Session, "ensure_forward"), \
                patch.object(shell.Session, "create") as create, patch.object(shell.sp, "run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = b'{"environmentId":"one-id"}'
            for s in sessions:
                s.ensure("t3")
                inventory[s.name] = dict(phase="Ready", labels={
                    "matrix-project": s.key, "matrix-revision": s.revision(), "matrix-settings": s.settings_id()})
            create.assert_called_once()
            self.assertEqual({s.name for s in sessions}, {"sample"})
            self.assertEqual(len({s.port for s in sessions}), 1)
            registrations = [call.args[0] for call in run.call_args_list if "project" in call.args[0]]
            self.assertEqual([cmd[-6:] for cmd in registrations],
                             [["t3", "project", "add", "/sandbox/Projects/Sample", "--title", "one / Sample"]])
            self.assertEqual([r["path"] for r in self.gateway.catalog() if r["online"]], ["Sample"])

    def test_unsafe_or_missing_nested_directory(self):
        (self.root / "Sample/assets/link").symlink_to(self.home)
        for path in ["Sample/assets/link", "Sample/assets/../../Other Project",
                     "Sample/branches/main/missing", "Sample//assets", "/tmp"]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                shell.Session(self.gateway, path)

    def test_remote_selection_preserves_subfolder(self):
        with patch.object(Path, "cwd", return_value=self.root / "Sample/assets"), \
                patch.object(shell.os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
            shell.main(self.config, ["--host", "two"])
        self.assertEqual(shlex.split(execute.call_args.args[1][-1])[-1], "Sample/assets")

    def test_remote_selection_is_relative_and_quoted(self):
        with patch.object(shell.os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
            shell.main(self.config, ["t3", "--host", "two", "Other Project"])
        ssh, args = execute.call_args.args
        self.assertEqual(ssh, "ssh")
        self.assertEqual(args[-2], "two")
        self.assertEqual(shlex.split(args[-1]), ["matrix-project-shell", "t3", "--host", "two", "--", "Other Project"])

    def test_add_uses_shared_browser_origin_and_private_fragment(self):
        with patch.dict(shell.os.environ, DISPLAY=":0"), patch.object(shell.sp, "run") as run:
            run.return_value.returncode = 0
            shell.add_environment(self.config["t3Web"], "http://one.example.test:18003/pair#token=test%2Bcode",
                                  "one", "Other Project")
        program, link = run.call_args.args[0]
        self.assertEqual(program, "xdg-open")
        parsed = urlsplit(link)
        self.assertEqual(parsed.netloc, "two.example.test:3773")
        self.assertEqual(parsed.path, "/pair")
        self.assertEqual(parse_qs(parsed.query), {"host": ["http://one.example.test:18003"],
                                                "label": ["one / Other Project"]})
        self.assertEqual(parse_qs(parsed.fragment), {"token": ["test+code"]})

    def test_add_rejects_mismatched_or_missing_pairing_details(self):
        for url in ["http://other.example.test:18003/pair#token=test",
                    "http://one.example.test:3773/pair#token=test",
                    "http://one.example.test:18003/pair"]:
            with self.subTest(url=url), self.assertRaises(ValueError):
                shell.add_environment(self.config["t3Web"], url, "one", "Sample")

    def test_add_picks_remote_checkout_and_opens_here(self):
        link = "http://two.example.test:18001/pair#token=test"
        rows = "MACHINE\tSTATE\tFOLDER\tSANDBOX\ntwo\tReady\tOther Project\tother-project"
        with patch.object(shell, "pick", side_effect=["two", rows.splitlines()[1]]), \
                patch.object(shell, "output", side_effect=[rows, "Saved in secrets\n" + link]) as output, \
                patch.object(shell, "add_environment") as add:
            shell.main(self.config, ["add", "--pick"])
        self.assertEqual(shlex.split(output.call_args.args[-1]),
                         ["matrix-project-shell", "pair", "--host", "two", "--", "Other Project"])
        add.assert_called_once_with(self.config["t3Web"], link, "two", "Other Project")

    def test_stop_clears_retrying_forward_before_retiring_old_name(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = s.key
        with patch.object(shell, "output", return_value="loaded"), patch.object(shell, "run") as run:
            s.stop("Error")
        self.assertEqual(run.call_args_list[0].args, ("systemctl", "--user", "stop", s.unit))
        self.assertEqual(run.call_args_list[1].args, (*s.sandbox, "stop", s.name))

    def test_pick_remote_codex_leaves_device_setup_to_selected_machine(self):
        row = "two\tReady\tSample\tsample"
        with patch.object(shell, "pick", side_effect=["two", row]), \
                patch.object(shell, "output", return_value="head\n" + row), \
                patch.object(shell, "sp") as processes, \
                patch.object(shell.os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
            shell.main(self.config, ["codex", "--pick"])
        processes.run.assert_not_called()
        args = execute.call_args.args[1]
        self.assertEqual(args[-2], "two")
        self.assertEqual(shlex.split(args[-1]), ["matrix-project-shell", "codex", "--host", "two", "--", "Sample"])

    def test_codex_uses_packaged_binary_even_with_an_existing_daemon(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell.os, "execvp") as execute:
            s.enter("codex")
        command = execute.call_args.args[1]
        self.assertEqual(command[-3:], ["--", "codex", "--no-daemon"])
        self.assertFalse(any(arg.startswith("ADB_SERVER_SOCKET=") for arg in command))

    def test_codex_resume_keeps_the_checkout_and_clipboard_action(self):
        folder = self.root / "Sample/branches/main"
        with patch.object(Path, "cwd", return_value=folder), patch.object(shell.Session, "ensure") as ensure, \
                patch.object(shell.Session, "name", "sample", create=True), \
                patch.object(shell.shell_clipboard, "launch") as launch:
            shell.main(self.config, ["codex", "resume", "--last"])
        ensure.assert_called_once_with("codex")
        command, host, _, action, _ = launch.call_args.args
        self.assertEqual((host, action), ("one", "codex"))
        self.assertEqual(command[command.index("--workdir") + 1], "/sandbox/Projects/Sample/branches/main")
        self.assertEqual(command[-5:], ["--", "codex", "--no-daemon", "resume", "--last"])

    def test_remote_codex_resume_round_trip(self):
        with patch.object(shell, "pick", side_effect=["two", "two\tReady\tOther Project\tother"]), \
                patch.object(shell, "output", return_value="head\ntwo\tReady\tOther Project\tother"), \
                patch.object(shell.os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
            shell.main(self.config, ["codex", "resume", "--last", "--pick"])
        remote = shlex.split(execute.call_args.args[1][-1])
        with patch.object(shell.Session, "ensure"), patch.object(shell.Session, "name", "other", create=True), \
                patch.object(shell.shell_clipboard, "launch") as launch:
            shell.main(dict(self.config, gateway="two"), remote[1:])
        command = launch.call_args.args[0]
        self.assertEqual(command[command.index("--workdir") + 1], "/sandbox/Projects/Other Project")
        self.assertEqual(command[-4:], ["codex", "--no-daemon", "resume", "--last"])

    def test_plain_codex_setting_is_applied_only_in_the_sandbox_when_needed(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        features = [*s.execute, "--no-tty", "--", "codex", "features"]
        with patch.object(shell, "output") as output, patch.object(shell, "run") as run:
            output.return_value = "daemon_auto_start    stable   true\ndaemon_updates  stable  true"
            s.prepare_codex()
            output.assert_called_once_with(*features, "list", stdin=shell.sp.DEVNULL)
            run.assert_called_once_with(*features, "disable", "daemon_auto_start")
            output.return_value = "daemon_auto_start    stable   false\ndaemon_updates  stable  true"
            s.prepare_codex()
            self.assertEqual(run.call_count, 1)

    def test_project_effort_without_desktop_settings(self):
        self.config["codexMerge"] = "/store/merge.pyz"
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(s, "sync_file"), patch.object(shell, "output", return_value=""), \
                patch.object(shell.sp, "run") as merge:
            s.prepare_codex()
        self.assertEqual(json.loads(merge.call_args.kwargs["input"]), {"model_reasoning_effort": "max"})
        self.assertIn("CLAUDE_CODE_EFFORT_LEVEL=max", s.env_args(create=True))
        self.assertIn("CLAUDE_CODE_EFFORT_LEVEL=max", s.execute)
        s.access.settings["env"]["CLAUDE_CODE_EFFORT_LEVEL"] = "high"
        self.assertIn("CLAUDE_CODE_EFFORT_LEVEL=high", s.execute)

    def test_codex_sync_uses_project_effort_and_only_portable_settings(self):
        (self.home / ".codex").mkdir()
        (self.home / ".codex/config.toml").write_text("""
model = "test-model"
model_reasoning_effort = "xhigh"
project_doc_fallback_filenames = ["CLAUDE.md"]
model_provider = "local"
sandbox_mode = "workspace-write"
notify = ["desktop-only"]
[model_providers.local.auth]
command = "host-only"
[projects."/host/project"]
trust_level = "trusted"
[tui]
alternate_screen = "always"
vim_mode_default = true
notifications = true
other = "local-only"
[tui.keymap.global]
copy = ["ctrl-shift-c"]
[tui.keymap.chat]
increase_reasoning_effort = ["shift-k"]
decrease_reasoning_effort = ["shift-j"]
[tui.keymap.vim_normal]
redo = ["ctrl-r"]
""")
        helper = self.home / "merge.pyz"
        helper.write_bytes(b"test helper")
        self.config["codexMerge"] = str(helper)
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell, "run") as upload, patch.object(shell, "output", return_value=""), \
                patch.object(shell.sp, "run") as merge:
            s.prepare_codex()
        upload.assert_called_once()
        self.assertEqual(upload.call_args.args[-2], str(helper))
        self.assertIn("/sandbox/data/codex/config.toml", merge.call_args.args[0])
        self.assertEqual(json.loads(merge.call_args.kwargs["input"]), {
            "model": "test-model", "model_reasoning_effort": "max",
            "project_doc_fallback_filenames": ["CLAUDE.md"],
            "tui": {"vim_mode_default": True, "alternate_screen": "always", "notifications": True,
                    "keymap": {"global": {"copy": ["ctrl-shift-c"]},
                               "chat": {"increase_reasoning_effort": ["shift-k"],
                                        "decrease_reasoning_effort": ["shift-j"]},
                               "vim_normal": {"redo": ["ctrl-r"]}}},
        })

    def test_missing_or_invalid_host_preferences_keep_local_settings(self):
        self.assertEqual(shell.codex_preferences(self.home), {})
        (self.home / ".codex").mkdir()
        (self.home / ".codex/config.toml").write_text("[invalid")
        with patch("sys.stderr"):
            self.assertEqual(shell.codex_preferences(self.home), {})

    def test_project_editors_are_limited_to_installed_commands(self):
        (self.home / ".claude").mkdir()
        (self.home / ".claude/settings.json").write_text(json.dumps({
            "env": {"EDITOR": "vim", "VISUAL": "vim", "OTHER": "not-for-sandbox"}}))
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        self.assertIn("EDITOR=vim", s.execute)
        self.assertIn("VISUAL=nvim", s.execute)
        s.selection = ["-neovim"]
        self.assertIn("VISUAL=vim", s.execute)
        s.selection = []
        s.access.settings["env"]["VISUAL"] = "nano"
        self.assertIn("VISUAL=nano", s.execute)
        with patch.object(s, "probe", return_value=None), patch.object(shell, "output", return_value=""):
            s.prepare_codex()
        self.assertIn("EDITOR=nvim", s.execute)

    def test_tmux_reload_only_when_the_config_changes_and_server_is_running(self):
        source = self.home / "matrix.conf"
        source.write_text("set -g history-limit 50000\n")
        self.config["tmuxConfig"] = str(source)
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        digest = shell.hashlib.sha256(source.read_bytes()).hexdigest()
        with patch.object(s, "probe", side_effect=[None, "", f"{digest}  {shell.TMUX_CONFIG}", None, None]), \
                patch.object(shell, "run") as run:
            s.prepare_tmux()
            self.assertEqual(run.call_args_list[0].args[-2:], (str(source), shell.TMUX_CONFIG))
            self.assertEqual(run.call_args.args[-3:], ("tmux", "source-file", shell.TMUX_CONFIG))
            s.prepare_tmux()
            self.assertEqual(run.call_count, 2)
            s.prepare_tmux()
            self.assertEqual(run.call_count, 3)
            self.assertIn("upload", run.call_args.args)

    def test_codex_uses_its_own_instructions_if_present(self):
        for path in (".claude/CLAUDE.md", ".codex/AGENTS.md"):
            (self.home / path).parent.mkdir()
            (self.home / path).write_text(path)
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell, "run") as upload:
            s.instructions()
        self.assertEqual(upload.call_args.args[-2:], (str(self.home / ".codex/AGENTS.md"),
                                                     "/sandbox/data/codex/AGENTS.md"))

    def test_release_template_is_available_without_copying_real_releases(self):
        (self.home / ".claude").mkdir()
        (self.home / ".claude/CLAUDE.md").write_text("Instructions")
        folder = self.root / "Common/templates"
        folder.mkdir(parents=True)
        example = folder / "release-X.Y.Z.json"
        example.write_text('{"version":"2.3.0"}')
        (folder / "release-2.3.1.json").write_text("private")
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell, "run") as upload:
            s.instructions()
        common = [c.args[-2:] for c in upload.call_args_list if "/Common/" in c.args[-1]]
        self.assertEqual(common, [(str(example), "/sandbox/Projects/Common/templates/release-X.Y.Z.json")])

    def test_network_relay_preserves_base_policy_and_only_updates_once(self):
        relay = {"binaries": [{"path": "/**"}], "endpoints": [
            {"host": "host.openshell.internal", "port": 3129, "protocol": "tcp", "tls": "skip"}]}
        self.config["networkRule"] = relay
        policy = {"version": 1, "filesystem_policy": {"read_only": ["/bin"]},
                  "network_policies": {"matrix_adb": {"name": "matrix_adb"}, "custom": {}}}
        result = {"policy": policy, "policy_source": "sandbox"}
        applied = []

        def update(*args):
            self.assertEqual(args[:-2], (*self.gateway.cli, "policy", "set", "sample", "--policy"))
            self.assertEqual(args[-1], "--wait")
            applied.append(json.loads(Path(args[-2]).read_text()))

        with patch.object(shell, "output", return_value=json.dumps(result)) as get, \
                patch.object(shell, "run", side_effect=update) as run:
            self.gateway.prepare_network("sample")
            get.assert_called_once_with(*self.gateway.cli, "policy", "get", "sample", "--base", "-o", "json")
            policy["network_policies"]["matrix_network"] = relay
            self.assertEqual(applied, [policy])
            policy["network_policies"]["matrix_network"]["name"] = "matrix_network"
            get.return_value = json.dumps(result)
            self.gateway.prepare_network("sample")
            run.assert_called_once()
            self.assertFalse(Path(run.call_args.args[-2]).exists())

    def test_relay_does_not_replace_a_global_or_conflicting_policy(self):
        self.config["networkRule"] = {"endpoints": [{"port": 3129}]}
        for source in ("global", "sandbox"):
            result = {"policy_source": source, "policy": {"network_policies": {
                "matrix_network": {"endpoints": [{"port": 9876}]}}}}
            with patch.object(shell, "output", return_value=json.dumps(result)), patch.object(shell, "run") as run:
                with self.assertRaises(ValueError):
                    self.gateway.prepare_network("sample")
                run.assert_not_called()

    def test_old_project_gets_proxy_and_sign_in_launchers_on_reconnect(self):
        self.config.update(projectProviders=["claude", "codex"], networkRule={"endpoints": []},
                           providerBin="/sandbox/.config/matrix-network/bin",
                           agentEnv=["HTTPS_PROXY=http://host.openshell.internal:3129",
                                     "PATH=/bin:/usr/bin:/project-tools/bin",
                                     "NO_PROXY=localhost,127.0.0.1,host.openshell.internal"])
        s = shell.Session(self.gateway, "Sample")
        info = {"phase": "Ready", "labels": {"matrix-project": s.key}}
        with patch.object(self.gateway, "inventory", return_value={"sample": info}), \
                patch.object(s, "wait_ready"), patch.object(s, "prepare_adb"), patch.object(s, "prepare_codex"), \
                patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(self.gateway, "prepare_network") as network, \
                patch.object(self.gateway, "prepare_provider_launchers") as tools:
            s.ensure("connect")
            self.assertIn("HTTPS_PROXY=http://host.openshell.internal:3129", s.execute)
            self.assertIn("NO_PROXY=localhost,127.0.0.1,host.openshell.internal", s.execute)
            self.assertIn("PATH=/sandbox/.config/matrix-network/bin:/bin:/usr/bin:/project-tools/bin", s.execute)
            info["labels"]["matrix-revision"] = s.revision()
            s.ensure("open")
            self.assertIn("PATH=/bin:/usr/bin:/project-tools/bin", s.execute)
            network.assert_called_once_with("sample")
            tools.assert_called_once_with("sample")

    @patch.object(shell, "run")
    @patch.object(shell, "output")
    @patch.object(shell.sp, "run")
    def test_adb_rule_is_limited_to_host_clients_and_added_once(self, start, output, run):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        rules = {"unrelated": {}}
        output.return_value = json.dumps({"policy": {"network_policies": rules}})
        s.prepare_adb()
        self.assertEqual(start.call_args.args[0], ["adb", "-L", "tcp:localhost:5037", "start-server"])
        output.assert_called_once_with(*self.gateway.cli, "policy", "get", "sample", "--base", "-o", "json")
        run.assert_called_once_with(*self.gateway.cli, "policy", "update", "sample",
                                    "--rule-name", "matrix_adb",
                                    "--binary", "/nix/store/*-android-tools-*/bin/adb",
                                    "--binary", "/sandbox/Opt/Android/Sdk/platform-tools/adb",
                                    "--add-endpoint", "host.openshell.internal:5037::tcp", "--wait")
        rules["matrix_adb"] = {}
        output.return_value = json.dumps({"policy": {"network_policies": rules}})
        s.prepare_adb()
        self.assertEqual(start.call_count, 2)
        self.assertEqual(run.call_count, 1)

    def test_unavailable_host_adb_does_not_block_project_login(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell.sp, "run", side_effect=FileNotFoundError("adb")), \
                patch.object(shell, "output") as output, patch("sys.stderr") as errors:
            s.prepare_adb()
        output.assert_not_called()
        self.assertIn("ADB unavailable on one", errors.write.call_args_list[0].args[0])

    def test_ports_persist_per_session(self):
        def port(name):
            return shell.allocate_port(self.home, name, "127.0.0.1")
        self.assertNotEqual(port("one"), port("two"))
        self.assertEqual(port("one"), (self.home / "one.port").read_text())

    @patch.object(shell, "run")
    @patch.object(shell, "volume", side_effect=lambda name, target, source=None, **kw: dict(source=name, target=target, **kw))
    def test_branch_mounts_project_and_shares_state_and_t3_with_siblings(self, volume, run):
        sdk = self.home / "Opt/Android/Sdk"
        sdk.mkdir(parents=True)
        s = shell.Session(self.gateway, "Sample/branches/main")
        s.name = "sample"
        for path in ("Sample", "Sample/branches-web/main", "Sample/assets", "Sample/branches/.claude"):
            sibling = shell.Session(self.gateway, path)
            self.assertEqual((s.key, s.title, s.unit, s.online, s.workdir),
                             (sibling.key, sibling.title, sibling.unit, sibling.online, sibling.workdir))
        s.port = "18000"
        s.create()
        self.assertEqual(volume.call_args_list[1].args[2], self.root / "Sample")
        self.assertEqual(volume.call_count, 2)
        command = run.call_args.args
        mounts = json.loads(command[command.index("--driver-config-json") + 1])["docker"]["mounts"]
        self.assertEqual(mounts[0]["source"], s.key + "-state")
        self.assertEqual(mounts[1]["target"], "/sandbox/Projects/Sample")
        self.assertEqual(len(mounts), 2)
        self.assertIn("matrix-project=" + s.key, command)
        self.assertIn("PROJECT_WORKDIR=/sandbox/Projects/Sample", command)
        self.assertIn("PROJECT_LABEL=one / Sample", command)
        self.assertFalse(any(arg.startswith("ADB_SERVER_SOCKET=") for arg in command))
        self.assertIn("CODEX_HOME=/sandbox/data/codex", s.execute)

    def test_existing_session_reused_and_stopped_session_restarted(self):
        s = shell.Session(self.gateway, "Sample")
        info = {"labels": {"matrix-project": s.key, "matrix-revision": s.revision()}, "phase": "Ready"}
        with patch.object(self.gateway, "inventory", return_value={"sample": info}), \
                patch.object(s, "prepare_adb") as adb, patch.object(s, "prepare_codex"), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(shell, "run") as run:
            s.ensure("open")
            adb.assert_not_called()
            run.assert_not_called()
            info["phase"] = "Stopped"
            s.ensure("open")
            adb.assert_not_called()
            run.assert_called_once_with(*s.sandbox, "start", s.name)

    def test_project_stop_also_stops_only_owned_legacy_branches_without_deleting(self):
        s = shell.Session(self.gateway, "Sample/assets")
        branch = shell.storage_id("one", "Sample/branches-web/main")
        online = s.state / (branch + ".online")
        online.write_text("legacy")
        inventory = {
            "legacy": dict(phase="Ready", labels={"matrix-project": branch}),
            "sample": dict(phase="Ready", labels={"matrix-project": s.key}),
            "sample-main": dict(phase="Ready", labels={"matrix-project": "other"}),
        }
        with patch.object(self.gateway, "inventory", return_value=inventory), \
                patch.object(s, "stop_unit") as forward, patch.object(shell, "run") as run:
            s.ensure("stop")
        self.assertEqual([call.args for call in run.call_args_list],
                         [(*s.sandbox, "stop", name) for name in ("sample", "legacy")])
        self.assertEqual([call.args[0] for call in forward.call_args_list], [s.unit, branch + "-t3.service"])
        self.assertFalse(online.exists())

    def test_foreign_name_is_reserved(self):
        info = {"sample": {"labels": {}, "phase": "Ready"}}
        self.assertEqual(dict(self.gateway.names(info, ["Sample"]))["Sample"], "sample-2")

    @patch.object(shell, "volume", return_value={})
    @patch.object(shell, "run")
    @patch.object(shell.sp, "run")
    def test_missing_tool_credential_does_not_block_shell_or_prevent_later_upgrade(self, probe, run, volume):
        self.config["projectProviders"] = ["claude", "codex", "matrix-github"]
        s = shell.Session(self.gateway, "Sample")
        s.name, s.port = "sample", "18001"
        probe.return_value.returncode = 1
        s.create()
        self.assertNotIn("matrix-github", run.call_args.args)
        self.assertNotIn("matrix-revision=" + s.revision(), run.call_args.args)
        probe.return_value.returncode = 0
        s.create()
        self.assertIn("matrix-github", run.call_args.args)
        self.assertIn("matrix-revision=" + s.revision(), run.call_args.args)

    def test_legacy_running_session_is_preserved_until_stopped(self):
        s = shell.Session(self.gateway, "Sample")
        info = {"labels": {"matrix-project": s.key}, "phase": "Ready"}
        with patch.object(self.gateway, "inventory", return_value={s.key: info}), \
                patch.object(s, "prepare_adb"), patch.object(s, "prepare_codex"), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(s, "create") as create:
            s.ensure("open")
            create.assert_not_called()
            self.assertEqual(s.name, s.key)
            port = s.port
            info["phase"] = "Stopped"
            s.ensure("open")
            create.assert_called_once()
            self.assertEqual(s.name, "sample")
            self.assertEqual(s.port, port)

    def test_catalog_only_automatically_pairs_a_registered_running_shell(self):
        s = shell.Session(self.gateway, "Sample/branches/main")
        info = {"labels": {"matrix-project": s.key}, "phase": "Ready"}
        with patch.object(self.gateway, "inventory", return_value={"sample-main": info}):
            self.assertFalse(any(row["online"] for row in self.gateway.catalog()))
            s.online.write_text("sample-main")
            self.assertEqual([row["path"] for row in self.gateway.catalog() if row["online"]], [s.path])
            info["phase"] = "Stopped"
            self.assertFalse(any(row["online"] for row in self.gateway.catalog()))

    def test_live_only_lists_terminals_for_ready_sandboxes(self):
        rows = [{"name": "one", "phase": "Ready"}, {"name": "two", "phase": "Stopped"}]
        with patch.object(self.gateway, "catalog", return_value=rows), \
                patch.object(shell, "output", return_value="open-123\ncodex-456") as query:
            live = self.gateway.live()
        self.assertEqual(live[0]["terminals"], ["open-123", "codex-456"])
        self.assertNotIn("terminals", live[1])
        query.assert_called_once()
        self.assertEqual(query.call_args.args[-4:], ("tmux", "list-sessions", "-F", "#{session_name}"))

    def test_direct_project_terminals_keep_host_tmux_in_control(self):
        self.config["persistentTerminals"] = False
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        for action, program in (("open", "bash"), ("codex", "codex"), ("claude", "claude"), ("resume", "bash")):
            with self.subTest(action=action), patch.dict(shell.os.environ, TMUX="host-session"), \
                    patch.object(shell.os, "execvp") as execute:
                s.enter(action)
                command = execute.call_args.args[1]
                self.assertEqual(command[:len(s.execute) + 3], [*s.execute, "--tty", "--", program])
                self.assertNotIn("tmux", command)

    def test_explicit_persistent_terminal_still_starts_tmux(self):
        self.config["persistentTerminals"] = True
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell.os, "execvp") as execute:
            s.enter("open")
        command = execute.call_args.args[1]
        self.assertEqual(command[-7:-4], ["tmux", "new-session", "-s"])
        self.assertEqual(command[-3:], ["--", "bash", "-i"])

    def test_remote_packages_select_same_project_without_forwarding_local_path(self):
        with patch.object(Path, "cwd", return_value=self.root / "Sample/branches/main"), \
                patch.object(shell.os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
            shell.main(self.config, ["package", "add", "nixfmt", "--host", "two"])
        self.assertEqual(shlex.split(execute.call_args.args[1][-1]),
                         ["matrix-project-shell", "package", "--host", "two",
                          "--project", "Sample", "--", "add", "nixfmt"])

    def test_default_project_image_must_be_ready_before_start(self):
        self.config["prepareImage"] = "/store/prepare-project-image"
        packages = shell.Packages(self.gateway, "Sample")
        with patch.object(shell, "run") as run:
            self.assertEqual(packages.ensure_image([]), self.config["image"])
            run.assert_called_once_with("pmc", "limited", self.config["prepareImage"])
            run.side_effect = shell.sp.CalledProcessError(23, "load")
            with self.assertRaises(shell.sp.CalledProcessError):
                packages.ensure_image([])

    def test_project_packages_are_per_machine_shared_by_folders_and_atomic(self):
        self.config["packageBuilder"] = "builder"
        with patch.object(shell.Packages, "ensure_image") as build:
            with patch.object(Path, "cwd", return_value=self.root / "Sample/branches/main"):
                shell.main(self.config, ["package", "add", "nixfmt", "go", "go"])
            build.assert_called_once_with(["go", "nixfmt"])
            sample = shell.Session(self.gateway, "Sample/branches-web/main")
            self.assertEqual(sample.packages.names(), ["go", "nixfmt"])
            self.assertEqual(shell.Session(self.gateway, "Other Project").packages.names(), [])
            other = shell.Gateway(dict(self.config, gateway="two"))
            self.assertEqual(shell.Packages(other, "Sample").names(), [])
            build.side_effect = ValueError("package not found")
            with self.assertRaises(ValueError):
                shell.main(self.config, ["package", "add", "unknown", "--project", "Sample"])
            self.assertEqual(sample.packages.names(), ["go", "nixfmt"])
            build.side_effect = None
            shell.main(self.config, ["package", "remove", "--project", "Sample", "go"])
            self.assertEqual(sample.packages.names(), ["nixfmt"])
            for name in ("a/b", "..", "file:thing", "a b", "foo;bar"):
                with self.assertRaises(ValueError):
                    sample.packages.change("add", [name])

    def test_stop_before_upgrading_and_keep_private_volume(self):
        self.config.update(projectProviders=["claude", "codex", "matrix-github"])
        s = shell.Session(self.gateway, "Sample")
        info = {"labels": {"matrix-project": s.key}, "phase": "Ready"}
        with patch.object(self.gateway, "inventory", return_value={"sample": info}), \
                patch.object(s, "prepare_adb"), patch.object(s, "prepare_codex"), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(s, "attach_project_providers") as attach, patch.object(s, "create") as create:
            s.ensure("open")
            create.assert_not_called()
            attach.assert_called_once()
            old = s.key, s.port
            info["phase"] = "Stopped"
            s.ensure("open")
            create.assert_called_once()
            attach.assert_called_once()
            self.assertEqual(s.name, "sample-2")
            self.assertEqual((s.key, s.port), old)

    def test_running_shell_attaches_only_missing_tool_providers_before_entry(self):
        self.config["projectProviders"] = ["claude", "codex", "matrix-github", "matrix-gitlab"]
        s = shell.Session(self.gateway, "Sample")
        info = {"phase": "Ready", "labels": {"matrix-project": s.key, "matrix-revision": s.revision()}}
        pages = [
            {"providers": [{"name": "other"}], "next_page_token": "second"},
            {"providers": [{"name": "matrix-gitlab"}]},
            {"providers": [{"name": "matrix-gitlab"}, {"name": "matrix-github"}]},
        ]
        with patch.object(self.gateway, "inventory", return_value={"sample": info}), \
                patch.object(s, "wait_ready"), patch.object(s, "prepare_adb"), patch.object(s, "prepare_codex"), \
                patch.object(s, "instructions"), patch.object(s, "t3"), patch.object(shell, "run") as lifecycle, \
                patch.object(shell, "output", side_effect=map(json.dumps, pages)) as listed, \
                patch.object(shell.sp, "run") as attach:
            s.ensure("codex")
            self.assertEqual(listed.call_args.args, (*s.sandbox, "provider", "list", "sample",
                                                     "-o", "json", "--page-token", "second"))
            self.assertEqual(attach.call_args.args[0], [*s.sandbox, "provider", "attach", "sample",
                                                       "matrix-github", "--wait", "--timeout", "20"])
            self.assertTrue(attach.call_args.kwargs["check"])
            s.ensure("connect")
            attach.assert_called_once()
            lifecycle.assert_not_called()

    def test_provider_failure_does_not_block_other_tools_or_leak_output(self):
        self.config["projectProviders"] = ["claude", "codex", "matrix-github", "matrix-gitlab"]
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        with patch.object(shell, "output", side_effect=["invalid", '{"providers":[]}']), \
                patch.object(shell.sp, "run", side_effect=[shell.sp.TimeoutExpired("private", 30), None]) as attach, \
                patch("builtins.print") as log:
            s.attach_project_providers()
            attach.assert_not_called()
            s.attach_project_providers()
            self.assertEqual([c.args[0][-4] for c in attach.call_args_list], ["matrix-github", "matrix-gitlab"])
            self.assertTrue(all(c.kwargs["stderr"] == shell.sp.DEVNULL for c in attach.call_args_list))
            self.assertTrue(all(c.kwargs["file"] == sys.stderr for c in log.call_args_list))
            self.assertNotIn("private", str(log.call_args_list))

    def test_automatic_pairing_uses_t3_without_writing_a_link(self):
        self.config["dnsName"] = "one.example.test"
        s = shell.Session(self.gateway, "Sample")
        s.name, s.port = "sample", "18001"
        s.environment_id = "sample-id"
        link = "http://one.example.test:18001/pair#token=synthetic"
        with patch.object(shell.sp, "run") as run, patch.object(shell, "output", return_value=json.dumps(
                {"pairUrl": link})), patch("builtins.print") as log:
            run.return_value.returncode = 0
            run.return_value.stdout = b'{"environmentId":"sample-id"}'
            s.t3("connect")
            self.assertEqual(json.loads(log.call_args.args[0]), {
                "host": "http://one.example.test:18001", "pairingCode": "synthetic",
                "expectedEnvironmentId": "sample-id"})
            self.assertEqual(s.online.read_text(), s.name)
            self.assertEqual(list((s.project / "secrets").iterdir()), [])
            self.assertIn(s.workdir, run.call_args_list[0].args[0])

    def test_start_waits_for_the_right_environment_before_registering_online(self):
        self.config["dnsName"] = "one.example.test"
        s = shell.Session(self.gateway, "Sample")
        s.name, s.port = "sample", "18001"
        with patch.object(s, "probe", side_effect=["not JSON", "[]", '{"environmentId":"sample-id"}']), \
                patch.object(shell.time, "sleep"), patch.object(s, "ensure_forward"), \
                patch.object(shell.sp, "run") as run, patch.object(s, "issue_pairing") as issue:
            s.wait_ready()
            self.assertEqual(s.environment_id, "sample-id")
            run.return_value.returncode = 0
            run.return_value.stdout = b'{"environmentId":"wrong-id"}'
            with self.assertRaisesRegex(ValueError, "forward failed"):
                s.t3("connect")
            self.assertFalse(s.online.exists())
            issue.assert_not_called()

    def test_browser_auto_pair_only_uses_running_owned_sandbox(self):
        s = shell.Session(self.gateway, "Sample")
        (s.state / (s.key + ".port")).write_text("18001")
        info = {"phase": "Ready", "labels": {"matrix-project": s.key}}
        with patch.object(self.gateway, "inventory", return_value={"sample": info}), \
                patch.object(s, "read_identity", return_value="sample-id"), \
                patch.object(s, "ensure_forward") as forward, patch.object(s, "issue_pairing") as issue, \
                patch.object(s, "attach_project_providers") as attach, \
                patch.object(s, "create") as create, patch.object(shell, "run") as run:
            with self.assertRaises(FileNotFoundError):
                s.ensure("pair-running")
            s.online.write_text("sample")
            info["phase"] = "Stopped"
            with self.assertRaises(ValueError):
                s.ensure("pair-running")
            info["phase"] = "Ready"
            info["labels"]["matrix-project"] = "another-project"
            with self.assertRaises(ValueError):
                s.ensure("pair-running")
            forward.assert_not_called()
            issue.assert_not_called()
            info["labels"]["matrix-project"] = s.key
            s.ensure("pair-running")
            forward.assert_called_once()
            issue.assert_called_once_with("connect")
            self.assertEqual((s.name, s.port, s.environment_id), ("sample", "18001", "sample-id"))
            create.assert_not_called()
            attach.assert_not_called()
            run.assert_not_called()

    def test_browser_requires_both_permissions_and_same_origin(self):
        session = dict(authenticated=True, sessionMethod="browser-session-cookie",
                       permissions=["access:write", "terminal:operate"])
        self.assertTrue(portal.authorized(session))
        self.assertFalse(portal.authorized(dict(session, authenticated=False)))
        self.assertFalse(portal.authorized(dict(session, permissions=["terminal:operate"])))
        self.assertFalse(portal.authorized(dict(session, sessionMethod="bearer-access-token")))
        self.assertFalse(portal.check_browser({"origins": ["http://one"]},
                                             {"Host": "one", "Origin": "http://two"}))

    def test_browser_only_connects_to_listed_folders_and_known_hosts(self):
        config = dict(self.config, domain="example.test")
        rows = [{"host": "two", "path": "Other Project"}]
        body = {"action": "connect", **rows[0]}
        result = {"host": "http://two.example.test:18001", "pairingCode": "synthetic",
                  "expectedEnvironmentId": "sample-id"}
        with patch.object(portal, "invoke", side_effect=[rows, result]) as invoke, \
                patch.object(portal, "reaches", return_value=True) as reaches:
            self.assertEqual(portal.request(config, body), result)
            invoke.assert_called_with("two", "connect", "Other Project")
            reaches.assert_called_once_with(config, "two", 18001, "sample-id")
        with patch.object(portal, "invoke", side_effect=[rows, result]), \
                patch.object(portal, "reaches", return_value=False), self.assertRaises(ValueError):
            portal.request(config, body)
        for change in (dict(host="third"), dict(path="Other Project/assets"), dict(action="stop")):
            with patch.object(portal, "invoke", return_value=rows), self.assertRaises(ValueError):
                portal.request(config, dict(body, **change))
        with patch.object(portal, "invoke", side_effect=[rows, dict(result, host="http://one.example.test:18001")]), \
                self.assertRaises(ValueError):
            portal.request(config, body)

    def test_portal_does_not_start_a_shell_for_a_stale_browser_poll(self):
        config = dict(self.config, domain="example.test")
        row = dict(host="two", path="Sample", online=False)
        body = dict(action="pair-running", host="two", path="Sample")
        result = dict(host="http://two.example.test:18001", pairingCode="synthetic",
                      expectedEnvironmentId="sample-id")
        with patch.object(portal, "invoke", return_value=[row]) as invoke, self.assertRaises(ValueError):
            portal.request(config, body)
        invoke.assert_called_once_with("two", "catalog")
        row["online"] = True
        with patch.object(portal, "invoke", side_effect=[[row], result]) as invoke, \
                patch.object(portal, "reaches", return_value=True):
            self.assertEqual(portal.request(config, body), result)
            invoke.assert_called_with("two", "pair-running", "Sample")

    def test_health_checks_are_private_and_skip_inactive_shells(self):
        shell.main(self.config, ["config", "adb", "on", "--project", "Sample"])
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        (s.state / (s.key + ".port")).write_text("18001")
        s.online.write_text(s.name)
        inventory = {s.name: {"phase": "Ready", "labels": {"matrix-project": s.key,
                                                          "matrix-settings": s.settings_id()}}}
        replies = [json.dumps({"environmentId": "test-id"}), "private github response",
                   shell.sp.TimeoutExpired("glab", 10), "List of devices attached\nserial\tdevice"]
        with patch.object(self.gateway, "inventory", return_value=inventory), \
                patch.object(shell.Session, "ensure_forward") as forward, \
                patch.object(shell, "output", side_effect=replies) as probe:
            result = self.gateway.health()
            self.assertEqual(result, [dict(path="Sample", name="sample", port=18001,
                                          environmentId="test-id", github=True, gitlab=False, android="ready")])
            forward.assert_called_once()
            self.assertEqual(probe.call_count, 4)
            for call in probe.call_args_list:
                self.assertIn("exec", call.args)
                self.assertIn("/bin", call.args)
                self.assertEqual(call.kwargs["stderr"], shell.sp.DEVNULL)
            inventory[s.name]["phase"] = "Stopped"
            self.assertEqual(self.gateway.health(), [])
            self.assertEqual(probe.call_count, 4)

    def test_health_restores_only_a_missing_forward_and_keeps_the_saved_port(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        (s.state / (s.key + ".port")).write_text("18001")
        s.online.write_text(s.name)
        with patch.object(s, "probe", side_effect=['{"environmentId":"sample-id"}', "", ""]), \
                patch.object(shell.sp, "run") as active, patch.object(shell, "run") as start, \
                patch.object(shell, "output", return_value="not-found"):
            active.return_value.returncode = 3
            result = s.health()
            self.assertEqual(result["android"], "off")
            self.assertTrue(result["github"] and result["gitlab"])
            self.assertEqual(start.call_args.args[-4:], ("forward", "start", "127.0.0.1:18001", "sample"))
            active.return_value.returncode = 0
            s.ensure_forward()
            start.assert_called_once()

    def test_health_cannot_undo_explicit_stop(self):
        s = shell.Session(self.gateway, "Sample")
        s.name = "sample"
        (s.state / (s.key + ".port")).write_text("18001")
        s.online.write_text(s.name)

        def stop_while_checking(*args, **kwargs):
            s.online.unlink()
            return json.dumps({"environmentId": "test-id"})

        with patch.object(shell, "output", side_effect=stop_while_checking), \
                patch.object(s, "ensure_forward") as forward, self.assertRaises(FileNotFoundError):
            s.health()
        forward.assert_not_called()

    def test_descriptor_requires_matching_private_machine_port_and_identity(self):
        config = dict(self.config, domain="example.test")
        with patch.object(portal, "HTTPConnection") as connection:
            for host, port in [("unknown", 18001), ("one", 3773), ("one", 20000)]:
                self.assertFalse(portal.reaches(config, host, port, "test-id"))
            connection.assert_not_called()
            conn = connection.return_value
            response = conn.getresponse.return_value
            response.status = 200
            response.read.return_value = b'{"environmentId":"test-id"}'
            self.assertTrue(portal.reaches(config, "one", 18001, "test-id"))
            connection.assert_called_once_with("one.example.test", 18001, timeout=4)
            conn.request.assert_called_once_with("GET", "/.well-known/t3/environment")
            self.assertFalse(portal.reaches(config, "one", 18001, "another"))
            response.status = 302
            self.assertFalse(portal.reaches(config, "one", 18001, "test-id"))
            conn.request.side_effect = TimeoutError()
            self.assertFalse(portal.reaches(config, "one", 18001, "test-id"))

    def test_monitor_shares_results_and_requests_checks_for_new_shells(self):
        config = dict(self.config, domain="example.test")
        monitor = portal.Monitor(config, "one")
        row = dict(path="Sample", name="sample", online=True)
        monitor.report(row)
        self.assertTrue(monitor.wake.is_set())
        self.assertIsNone(row["checks"])
        monitor.wake.clear()
        result = dict(row, port=18000, environmentId="sample-id", github=True,
                      gitlab=False, android="no device")
        with patch.object(portal, "invoke", return_value=[result]) as invoke, \
                patch.object(portal, "reaches", return_value=True):
            monitor.refresh()
            monitor.report(row)
            monitor.report(row)
            invoke.assert_called_once_with("one", "health")
        self.assertFalse(monitor.wake.is_set())
        self.assertEqual(row["checks"], {"t3": True, "environmentId": "sample-id",
                                         "github": True, "gitlab": False, "android": "no device"})
        monitor.report(dict(row, name="new-sandbox"))
        self.assertTrue(monitor.wake.is_set())


if __name__ == "__main__":
    unittest.main()
