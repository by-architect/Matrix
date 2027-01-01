"""Host-only settings, shell creation, and interactive clipboard boundaries."""

import contextlib
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/t3code"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/openshell"))
import project_shell as shell
import docker_images
import shell_clipboard as clip


class AccessTest(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.home = Path(tmp)
        self.root = self.home / "Projects"
        self.folder = self.root / "Sample/branches/main"
        self.folder.mkdir(parents=True)
        (self.root / "Other").mkdir()
        self.sdk = self.home / "build tools"
        self.sdk.mkdir()
        self.enterContext(patch.object(Path, "home", return_value=self.home))
        self.enterContext(patch.object(Path, "cwd", return_value=self.folder))
        self.out = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.cfg = dict(gateway="one", projectHosts=["one", "two"], projectRoot=str(self.root),
                        image="example", cpu="2", dataPath="/sandbox/data", sharedMemoryPolicy="private.yaml",
                        agentEnv=["JAVA_HOME=/default", "PATH=/bin:/usr/bin"])
        self.gateway = shell.Gateway(self.cfg)

    def session(self, path="Sample"):
        s = shell.Session(self.gateway, path)
        s.name = "sample"
        s.port = "18001"
        return s

    def command(self, *args):
        shell.main(self.cfg, list(args))

    def android_settings(self):
        pool = Path(__file__).resolve().parents[1] / "matrix/skills"
        profile = json.loads(subprocess.check_output(
            ["nix-instantiate", "--eval", "--strict", "--json", pool / "android/shell.nix"]))
        self.cfg.update(skillPool=str(pool), skillState=str(self.home / "packaged"),
                        skillSettings={"android": profile}, packageBuilder="builder", address="127.0.0.1",
                        defaultPackages=["flutter", "gradle", "kotlin", "openjdk", "git"])

    def select(self, *names):
        def pick(command, **kwargs):
            self.assertEqual(command[0], "fzf")
            rows = {row.split("\t")[0]: row for row in kwargs["input"].splitlines()}
            return subprocess.CompletedProcess(command, 0, "".join(rows[name] + "\n" for name in names))
        with patch.object(shell.sp, "run", side_effect=pick):
            self.command("skill")

    def test_android_selection_drives_image_mounts_device_access_and_both_environments(self):
        self.android_settings()
        opt = self.home / "Opt"
        (opt / "Android/Sdk").mkdir(parents=True)
        original = self.session()
        self.assertFalse(original.adb or original.builds)
        self.assertNotIn(str(opt), original.access.paths)
        self.assertTrue(original.restart_required({}))  # old shells had SDK and ADB access
        tools = ["aapt", "android-tools", "apksigner", "bundletool", "fdroidserver"]
        with patch.object(shell.Packages, "ensure_image") as build:
            self.select("android", "matrix")
            build.assert_called_once_with(tools)
        self.command("config")
        for line in ("adb: on (skill)", "builds: on (skill)", "From skills: " + ", ".join(tools),
                     f"[skill] a+rx  {opt} -> /sandbox/Opt", "[skill] ANDROID_HOME=/sandbox/Opt/Android/Sdk"):
            self.assertIn(line, self.out.getvalue())
        s = self.session("Sample/branches/main")
        self.assertEqual(s.selection, tools)
        self.assertNotEqual(s.image, original.image)
        self.assertFalse(s.packages.record.exists() or s.access.record.exists())
        self.assertFalse(self.session("Other").adb)
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run") as run:
            s.create()
        mounts = [call for call in volume.call_args_list if call.args[1].startswith("/sandbox/Opt")]
        self.assertEqual(len(mounts), 1)
        self.assertEqual(mounts[0].args[1:], ("/sandbox/Opt", opt))
        self.assertTrue(mounts[0].kwargs["read_only"])
        volume.assert_called_with(s.key + "-builds", shell.BUILD_DIR, s.build_dir, read_only=True)
        for command in run.call_args.args, s.execute:
            self.assertIn("ANDROID_HOME=/sandbox/Opt/Android/Sdk", command)
            self.assertIn("ANDROID_SDK_ROOT=/sandbox/Opt/Android/Sdk", command)
            self.assertIn("ADB_SERVER_SOCKET=tcp:host.openshell.internal:5037", command)
            self.assertIn("PROJECT_BUILDS=1", command)
        labels = {"matrix-project": s.key, "matrix-settings": s.settings_id(), "matrix-revision": s.revision()}
        (s.state / (s.key + ".port")).write_text(s.port)
        with patch.object(self.gateway, "inventory", return_value={s.name: dict(phase="Ready", labels=labels)}), \
                patch.object(s.packages, "ensure_image", return_value=s.image), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(s, "prepare_codex"), patch.object(s, "prepare_adb") as adb, \
                patch.object(s, "ensure_builds") as builds:
            s.ensure("open")
            adb.assert_called_once()
            builds.assert_called_once()
        self.command("skill", "reset")
        plain = self.session()
        self.assertTrue(plain.restart_required(labels))
        self.assertEqual(plain.revision(), original.revision())
        self.assertNotIn("ANDROID_HOME", plain.environment())
        self.assertFalse(plain.adb or plain.builds)
        self.assertNotIn(str(opt), plain.access.paths)

    def test_skill_defaults_yield_to_owner_overrides_and_reset_restores_inheritance(self):
        self.android_settings()
        (self.home / "Opt").mkdir()
        self.command("config", "adb", "off")
        self.command("env", "set", "ANDROID_HOME=/sandbox/custom")
        with patch.object(shell.Packages, "ensure_image"):
            self.command("package", "remove", "flutter")
            self.select("android")
            self.command("package", "remove", "aapt")
            self.command("package", "add", "apksigner", "nixfmt")
            self.command("config", "builds", "off")
            self.command("env", "remove", "ANDROID_SDK_ROOT")
            self.command("path", "remove", "~/Opt")
            s = self.session()
            self.assertFalse(s.builds or s.adb)
            self.assertNotIn("ADB_SERVER_SOCKET", s.environment())
            self.assertEqual(s.environment()["ANDROID_HOME"], "/sandbox/custom")
            self.assertNotIn("ANDROID_SDK_ROOT", s.environment())
            self.assertNotIn(str(self.home / "Opt"), s.access.paths)
            self.assertIn("-flutter", s.selection)
            self.assertNotIn("aapt", s.selection)
            self.assertEqual(s.selection.count("apksigner"), 1)
            self.command("config", "builds", "reset")
            self.command("config", "adb", "reset")
            self.command("config", "network", "off")
            self.assertTrue(self.session().builds)
            self.assertFalse(self.session().adb)
            self.assertNotIn("ADB_SERVER_SOCKET", self.session().environment())
            self.command("config", "network", "on")
            self.command("path", "reset", "~/Opt")
            self.command("package", "reset", "aapt")
            self.command("env", "reset", "ANDROID_SDK_ROOT")
            restored = self.session()
            self.assertTrue(restored.adb)
            self.assertIn("aapt", restored.selection)
            self.assertIn("ANDROID_SDK_ROOT", restored.environment())
            self.assertIn(str(self.home / "Opt"), restored.access.paths)
            self.command("skill", "reset")
        self.assertEqual(self.session().selection, ["-flutter", "apksigner", "nixfmt"])
        self.assertEqual(self.session().environment()["ANDROID_HOME"], "/sandbox/custom")

    def test_skill_settings_are_host_only_combined_and_checked_before_save(self):
        common = self.root / "Common/skills"
        for name in ("one", "two", "plain"):
            (common / name).mkdir(parents=True)
            (common / name / "SKILL.md").write_text(name)
            (common / name / "shell.json").write_text('{"adb":true,"packages":["untrusted"]}')
        share = dict(source=str(self.sdk), target="/sandbox/tools", mode="rx")
        profile = dict(packages=["git", "nixfmt"], paths=[share],
                       environment={"TOOL_HOME": str(self.sdk), "PATH": "/sandbox/tools:$PATH"})
        self.cfg.update(skillSettings={"one": profile, "two": dict(profile, packages=["nixfmt", "nixd"])},
                        defaultPackages=["git"], packageBuilder="builder")
        self.select("plain")
        self.assertFalse(self.session().adb)
        with patch.object(shell.Packages, "ensure_image") as build:
            build.side_effect = ValueError("build failed")
            with self.assertRaisesRegex(ValueError, "build failed"):
                self.select("one")
            self.assertEqual(self.session().skills.names(), {"plain"})
            build.side_effect = None
            self.select("one", "two")
            build.assert_called_with(["nixd", "nixfmt"])
            s = self.session()
            self.assertEqual(s.environment()["TOOL_HOME"], "/sandbox/tools")
            self.assertEqual(s.environment()["PATH"], "/sandbox/tools:/bin:/usr/bin")
            self.assertEqual(len(s.access.paths), 2)
            self.select("two")
            self.assertIn("nixfmt", self.session().selection)
            self.select("one")
        labels = {"matrix-settings": self.session().settings_id()}
        profile["environment"]["EXTRA"] = "changed"
        self.assertTrue(self.session().restart_required(labels))
        for invalid in (dict(environment={"HOME": "/x"}), dict(environment={"GH_TOKEN": "x"}),
                        dict(environment={"TOOL_HOME": "/other"}), dict(paths=[dict(share, mode="rwx")]),
                        dict(paths=[dict(share, source="/run/socket")]),
                        dict(paths=[dict(share, source="~/Projects", target="/sandbox/tools/sub")]),
                        dict(paths=[dict(share, target="/sandbox/skills")])):
            self.cfg["skillSettings"]["two"] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.select("one", "two")
            self.assertEqual(self.session().skills.names(), {"one"})
        (common / "one/SKILL.md").unlink()
        self.assertEqual(self.session().selection, [])
        self.assertNotIn("TOOL_HOME", self.session().environment())

    def test_opt_cannot_expose_a_revoked_sdk_or_follow_a_host_link(self):
        self.android_settings()
        opt = self.home / "Opt"
        opt.symlink_to(self.sdk)
        with self.assertRaisesRegex(ValueError, "symbolic links"):
            self.select("android")
        opt.unlink()
        sdk = opt / "Android/Sdk"
        sdk.mkdir(parents=True)
        self.session().access.record.write_text(json.dumps({"paths": {str(sdk): None}}))
        with self.assertRaisesRegex(ValueError, "removed path"):
            self.select("android")
        self.assertFalse(self.session().skills.names())
        self.command("path", "reset", str(sdk))
        with patch.object(shell.Packages, "ensure_image"):
            self.select("android")
        with self.assertRaisesRegex(ValueError, "parent share"):
            self.command("path", "remove", str(sdk))

    def test_missing_skill_share_requires_restart_when_it_becomes_available(self):
        self.android_settings()
        with patch.object(shell.Packages, "ensure_image"):
            self.select("android")
        s = self.session()
        before = {"matrix-settings": s.settings_id()}
        opt = self.home / "Opt"
        self.command("path", "list")
        self.assertIn(f"[unavailable] {opt} -> /sandbox/Opt", self.out.getvalue())
        opt.mkdir()
        self.assertNotIn(str(opt), s.access.paths)
        self.assertTrue(self.session().restart_required(before))

    def test_project_skills_apply_only_to_the_named_project_and_keep_manual_choices(self):
        self.android_settings()
        self.select("matrix")
        previous = self.session()
        self.cfg["projectSkills"] = {"Sample": ["android"]}
        current = self.session("Sample/branches/main")
        self.assertTrue(current.restart_required({"matrix-settings": previous.settings_id()}))
        self.assertEqual(set(current.attached_skills), {"matrix", "android"})
        self.assertEqual(current.skills.record.read_text(), "matrix\n")
        self.assertTrue(current.adb and current.builds)
        self.assertIn("android-tools", current.selection)
        self.assertEqual(current.environment()["ADB_SERVER_SOCKET"], "tcp:host.openshell.internal:5037")
        self.assertFalse(self.session("Other").adb)
        self.command("skill", "list")
        self.assertIn("From Nix: android", self.out.getvalue())
        self.command("skill", "reset")
        self.assertEqual(set(self.session().attached_skills), {"android"})
        self.command("config", "adb", "off")
        self.assertFalse(self.session().adb)

    def test_nix_skills_without_a_picker_record_are_linked_and_retired(self):
        data, agents, reopen = self.local_skill_session()
        folder = self.root / "Common/skills/demo"
        folder.mkdir(parents=True)
        (folder / "SKILL.md").write_text("demo")
        self.cfg["projectSkills"] = {"Sample": ["demo"]}
        reopen()
        self.assertFalse(self.session().skills.record.exists())
        for agent, _ in agents:
            self.assertTrue((data / agent / "skills/demo").is_symlink())
        self.cfg["projectSkills"] = {}
        reopen()
        for agent, _ in agents:
            self.assertFalse((data / agent / "skills/demo").is_symlink())

    def test_cleanup_keeps_the_effective_image_with_and_without_a_package_record(self):
        self.android_settings()
        config = self.home / "project.json"
        config.write_text(json.dumps(self.cfg))

        def kept():
            return docker_images.configured_images(dict(sandbox="base", projectConfig=str(config)))

        with patch.object(shell.Packages, "ensure_image"):
            self.cfg["projectSkills"] = {"Sample": ["android"]}
            config.write_text(json.dumps(self.cfg))
            self.assertIn(self.session().image, kept())
            self.command("package", "remove", "aapt")
            self.assertIn(self.session().image, kept())
            self.command("package", "reset", "aapt")
            self.cfg["projectSkills"] = {}
            config.write_text(json.dumps(self.cfg))
            self.select("android")
            first = self.session().image
            self.assertIn(first, kept())
            self.command("package", "remove", "aapt")
            self.assertNotIn(first, kept())
            self.assertIn(self.session().image, kept())

    def test_skill_picker_saves_per_machine_and_project_and_changes_mounts(self):
        self.cfg["skillPool"] = str(Path(__file__).resolve().parents[1] / "matrix/skills")
        self.cfg["skillState"] = str(self.home / "packaged")
        common = self.root / "Common/skills"
        for name in ["example", "matrix", "third"]:
            (common / name).mkdir(parents=True)
            (common / name / "SKILL.md").write_text(name)
        (common / "linked").symlink_to(common / "example")
        (self.folder / "skills/checkout").mkdir(parents=True)
        (self.folder / "skills/checkout/SKILL.md").write_text("checkout")
        first = self.session()
        old = {"matrix-settings": first.settings_id(), "matrix-revision": first.revision()}
        with patch.object(shell.sp, "run") as pick:
            pick.return_value = subprocess.CompletedProcess([], 0, "matrix\nexample\n")
            self.command("skill")
            self.assertIn("--multi", pick.call_args.args[0])
            self.assertEqual(pick.call_args.kwargs["input"].splitlines(), ["android", "example", "matrix", "third"])
            pick.return_value = subprocess.CompletedProcess([], 130, "")
            self.command("config", "skill", "--project", "Sample")
            self.assertIn("load:pos(2)+select+pos(3)+select+first", pick.call_args.args[0])
            self.command("skill", "list")
            self.assertEqual(pick.call_count, 2)
        self.assertIn("Selected: example, matrix", self.out.getvalue())
        (self.root / "Sample/branches/second").mkdir()
        sibling = self.session("Sample/branches/second")
        self.assertEqual(sibling.skills.names(), {"matrix", "example"})
        self.assertEqual(sibling.skills.record.stat().st_mode & 0o777, 0o600)
        self.assertNotEqual(sibling.revision(), old["matrix-revision"])
        self.assertTrue(sibling.restart_required(old))
        self.assertTrue(sibling.restart_required({}))
        self.assertEqual(sibling.attached_skills["matrix"][1], self.home / "packaged/matrix")
        self.assertEqual(sibling.skills.available()["matrix"], Path(self.cfg["skillPool"]) / "matrix")
        self.assertFalse(self.session("Other").skills.names())
        remote = shell.Gateway(dict(self.cfg, gateway="two"))
        self.assertFalse(shell.Session(remote, "Sample").skills.names())

    def test_remote_skill_picker_runs_on_the_selected_machine(self):
        with patch.object(os, "execvp", side_effect=SystemExit) as execute, \
                patch.object(sys.stdin, "isatty", return_value=True), self.assertRaises(SystemExit):
            self.command("skill", "--host", "two")
        args = execute.call_args.args[1]
        self.assertIn("-t", args)
        self.assertEqual(shlex.split(args[-1]), ["matrix-project-shell", "skill", "--host", "two",
                                                  "--project", "Sample", "--", "pick"])

    def test_only_real_skills_can_be_selected(self):
        pool = self.root / "Common/skills"
        (pool / "broken").mkdir(parents=True)
        (pool / "broken/SKILL.md").symlink_to(self.folder / "SKILL.md")
        (self.folder / "SKILL.md").write_text("outside")
        with patch.object(shell.sp, "run") as picker, self.assertRaisesRegex(ValueError, "No skills"):
            self.command("skill")
        picker.assert_not_called()
        (pool / "safe").mkdir()
        (pool / "safe/SKILL.md").write_text("safe")
        with patch.object(shell.sp, "run", return_value=subprocess.CompletedProcess([], 0, "../outside\n")), \
                self.assertRaisesRegex(ValueError, "Invalid skill selection"):
            self.command("skill")
        self.assertFalse(self.session().skills.record.exists())

    def local_skill_session(self):
        # Use the real Nix-generated installer with local files in place of OpenShell.
        data = self.home / "project data"
        self.cfg.update(address="127.0.0.1", dataPath=str(data), syncSkills=subprocess.check_output(
            ["nix-instantiate", "--eval", "--raw", "--expr", "import ./modules/server/t3code/sync-skills.nix"],
            cwd=Path(__file__).resolve().parents[1], text=True))
        agents = [("codex", "AGENTS.md"), ("claude", "CLAUDE.md")]
        for agent, rules in agents:
            source = self.home / ("." + agent) / rules
            source.parent.mkdir()
            source.write_text(agent + " rules\n")
            (data / agent / "skills/.system").mkdir(parents=True)
        real_run = subprocess.run

        def local(command, **kwargs):
            if "upload" in command:
                shutil.copyfile(*command[-2:])
            else:
                self.assertIn("--no-tty", command)
                return real_run(command[command.index("--") + 1:], **kwargs)

        def reopen():
            session = self.session()
            # Use the shared directories directly in place of Docker mounts.
            with patch.object(shell, "SKILL_DIR", str(session.skills.common_state)), \
                    patch.object(shell.sp, "run", side_effect=local), \
                    patch.object(self.gateway, "inventory", return_value={}), \
                    patch.object(session, "create"), patch.object(session, "wait_ready"), \
                    patch.object(session, "prepare_adb"), patch.object(session, "prepare_codex"), \
                    patch.object(session, "t3"):
                session.ensure("open")

        return data, agents, reopen

    def test_linked_skill_folder_is_left_to_its_owner(self):
        data, _, reopen = self.local_skill_session()
        skill = self.root / "Common/skills/demo"
        skill.mkdir(parents=True)
        (skill / "SKILL.md").write_text("demo")
        external = self.home / "personal"
        directory = data / "claude/skills"
        directory.rename(external)
        directory.symlink_to(external)
        self.session().skills.record.write_text("demo\n")
        reopen()
        self.assertEqual([p.name for p in external.iterdir()], [".system"])
        self.assertEqual((data / "claude/CLAUDE.md").read_text(), "claude rules\n")
        self.assertEqual((data / "codex/skills/demo/SKILL.md").read_text(), "demo")

    def test_skill_refresh_updates_both_agents_and_preserves_their_own_files(self):
        data, agents, reopen = self.local_skill_session()
        own = data / "codex/skills/other"
        own.mkdir()
        (own / "SKILL.md").write_text("manually installed")
        common = self.root / "Common/skills"
        for name in ("demo", "other", "unused"):
            (common / name).mkdir(parents=True)
            (common / name / "SKILL.md").write_text(name)
        skill = common / "demo"
        (skill / "scripts").mkdir()
        script = skill / "scripts/tool with spaces"
        script.write_bytes(b"demo\x00data\n")
        script.chmod(0o755)
        (skill / "scripts/.env").write_text("hidden")
        (skill / "scripts/secrets").mkdir()
        (skill / "scripts/secrets/value").write_text("excluded")
        (skill / "scripts/link").symlink_to(self.folder)
        (skill / "scripts/file-link").symlink_to(self.home / ".codex/AGENTS.md")
        (skill / "private.txt").write_text("outside the resource folders")
        self.session().skills.record.write_text("demo\nother\n")
        reopen()
        for agent, rules in agents:
            directory = data / agent / "skills"
            installed = directory / "demo"
            self.assertEqual((installed / "SKILL.md").read_text(), "demo")
            self.assertEqual([p.name for p in (installed / "scripts").iterdir()], [script.name])
            self.assertEqual((installed / "scripts" / script.name).read_bytes(), script.read_bytes())
            self.assertTrue(os.access(installed / "scripts" / script.name, os.X_OK))
            self.assertFalse((installed / "private.txt").exists())
            self.assertFalse((directory / "unused").exists())
            self.assertIn(str(installed / "SKILL.md"), (data / agent / rules).read_text())
        self.assertEqual((own / "SKILL.md").read_text(), "manually installed")

        (skill / "SKILL.md").write_text("updated")
        script.unlink()
        (common / "other/SKILL.md").unlink()
        reopen()
        self.assertFalse((data / "claude/skills/other").is_symlink())
        for agent, rules in agents:
            installed = data / agent / "skills/demo"
            self.assertEqual((installed / "SKILL.md").read_text(), "updated")
            self.assertFalse((installed / "scripts" / script.name).exists())
            self.assertEqual((data / agent / rules).read_text().count("demo/SKILL.md"), 1)
        self.command("skill", "reset")
        reopen()
        for agent, rules in agents:
            self.assertFalse((data / agent / "skills/demo").is_symlink())
            self.assertTrue((data / agent / "skills/.system").is_dir())
            self.assertEqual((data / agent / rules).read_text(), agent + " rules\n")
        self.assertEqual((own / "SKILL.md").read_text(), "manually installed")

    def test_skill_edits_reach_other_attached_shells_and_survive_source_updates_and_reset(self):
        data, agents, reopen = self.local_skill_session()
        folder = self.root / "Common/skills/review"
        (folder / "references").mkdir(parents=True)
        original = folder / "SKILL.md"
        original.write_text("original")
        reference = folder / "references/example.md"
        reference.write_text("first version")
        session = self.session()
        session.skills.record.write_text("review\n")
        previous = data / ".pm-skills/review"
        previous.mkdir(parents=True)
        (previous / "SKILL.md").write_text("private")
        (data / "codex/skills/review").symlink_to(previous)
        reopen()
        codex, claude = [data / agent / "skills/review/SKILL.md" for agent, _ in agents]
        codex.write_text("verified fix")
        self.assertEqual(claude.read_text(), "verified fix")
        self.assertEqual((previous / "SKILL.md").read_text(), "private")
        self.assertEqual(original.read_text(), "original")
        self.assertFalse(self.session("Other").attached_skills)
        self.session("Other").skills.record.write_text("review\n")
        other = self.session("Other")
        source, shared = other.attached_skills["review"]
        self.assertTrue((shared / "SKILL.md").samefile(codex))
        before = other.settings_id()
        original.write_text("changed upstream")
        reference.write_text("second version")
        # The independent shell installer reads the same writable copy.
        shell.shell_skills.prepare(source, shared)
        self.assertEqual((shared / "SKILL.md").read_text(), "verified fix")
        self.assertEqual((shared / "references/example.md").read_text(), "second version")
        self.assertEqual(self.session("Other").settings_id(), before)
        claude.write_text("improved again")
        reopen()
        self.assertEqual(codex.read_text(), "improved again")
        self.command("skill", "reset")
        reopen()
        self.assertFalse(codex.exists())
        self.assertEqual((shared / "SKILL.md").read_text(), "improved again")
        self.assertEqual(original.read_text(), "changed upstream")

    def test_mounts_only_selected_skills_and_stale_sessions_cannot_reconnect(self):
        for name in ("a", "b"):
            skill = self.root / "Common/skills" / name
            skill.mkdir(parents=True)
            (skill / "SKILL.md").write_text(name)
        self.session().skills.record.write_text("a\n")
        session = self.session()
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run"):
            session.create()
        self.assertEqual(volume.call_count, 3)
        self.assertEqual(volume.call_args.args[1:], ("/sandbox/skills/a", session.skills.common_state / "a"))
        self.assertFalse(volume.call_args.kwargs.get("read_only", False))
        session.skills.record.write_text("b\n")
        with self.assertRaisesRegex(ValueError, "pm shell stop"):
            self.session().check_settings({"matrix-settings": session.settings_id()})
        session.skills.record.write_text("")
        self.assertTrue(self.session().restart_required({"matrix-settings": session.settings_id()}))

    def test_old_host_share_cannot_be_given_the_new_skill_permissions(self):
        session = self.session()
        session.access.record.write_text(json.dumps({
            "paths": {str(self.sdk): {"target": "/sandbox/skills/old", "mode": "rw"}}
        }))
        with self.assertRaisesRegex(ValueError, "Move the host share"):
            session.ensure("open")
        self.command("path", "remove", str(self.sdk))
        self.assertNotIn(str(self.sdk), self.session().access.paths)

    def test_shared_skill_refresh_does_not_follow_links_created_in_a_shell(self):
        skill = self.root / "Common/skills/demo"
        (skill / "scripts").mkdir(parents=True)
        (skill / "SKILL.md").write_text("original")
        shared = self.home / "shared/demo"
        shell.shell_skills.prepare(skill, shared)
        outside = self.home / "outside"
        outside.mkdir()
        (shared / "scripts").symlink_to(outside)
        (skill / "scripts/tool").write_text("new")
        with self.assertRaises(OSError):
            shell.shell_skills.prepare(skill, shared)
        self.assertFalse((outside / "tool").exists())
        (shared / "scripts").unlink()
        (shared / "SKILL.md").unlink()
        (shared / "SKILL.md").symlink_to(outside / "unrelated")
        (skill / "SKILL.md").write_text("update")
        with self.assertRaises(ValueError):
            shell.shell_skills.prepare(skill, shared)
        self.assertFalse((outside / "unrelated").exists())

    def test_read_only_sources_seed_editable_files_and_preserve_deletions(self):
        source = self.home / "source/demo"
        target = self.home / "shared/demo"
        (source / "references").mkdir(parents=True)
        entry = source / "SKILL.md"
        entry.write_text("public")
        entry.chmod(0o444)
        note = source / "references/note.md"
        note.write_text("example")
        shell.shell_skills.prepare(source, target)
        self.assertTrue(os.access(target / "SKILL.md", os.W_OK))
        (target / "SKILL.md").unlink()
        (target / "references/note.md").unlink()
        note.write_text("updated")
        shell.shell_skills.prepare(source, target)
        self.assertEqual((target / "SKILL.md").read_text(), "public")
        self.assertFalse((target / "references/note.md").exists())
        self.assertEqual(entry.stat().st_mode & 0o777, 0o444)

    def test_modes_are_incremental_and_removal_restores_old_revision(self):
        initial = self.session().revision()
        self.command("path", "add", "a+r", str(self.sdk))
        self.command("path", "a+x", str(self.sdk))
        self.command("path", "a+w", str(self.sdk))
        self.command("path", "a-w", str(self.sdk))
        s = self.session("Sample/branches/main")
        self.assertEqual(s.access.settings["paths"][str(self.sdk)],
                         dict(target="/sandbox/build tools", mode="rx"))
        self.assertNotEqual(s.revision(), initial)
        self.assertEqual(self.session("Other").revision(), initial)
        self.assertEqual(s.access.record.stat().st_mode & 0o777, 0o600)
        self.sdk.rmdir()
        self.command("path", "remove", str(self.sdk))
        self.assertEqual(self.session().revision(), initial)

    def test_unsafe_paths_and_targets_do_not_replace_grants(self):
        self.command("path", "add", "a+rw", str(self.sdk), "/sandbox/tools")
        link = self.home / "link"
        link.symlink_to(self.sdk)
        for mode, source, dest in [
            ("a+r", link, "/sandbox/test"), ("a+r", self.home, "/sandbox/everything"),
            ("a+r", self.root, "/sandbox/Projects"), ("a+r", self.root, "/sandbox/data/secret"),
            ("a+rw", self.root, "/sandbox/skills/demo"),
            ("a+r", self.root, "/sandbox/../etc"), ("a+r", self.root, "/sandbox/tools/overlap"),
            ("a+r", self.sdk, "/bin"), ("a+z", self.sdk, "/sandbox/tools"),
            ("a+rw", "/run", "/sandbox/bus"), ("a+r", "/dev/shm", "/sandbox/shm"),
        ]:
            with self.subTest(source=source, dest=dest), self.assertRaises(ValueError):
                self.command("path", "add", mode, str(source), dest)
        self.assertEqual(self.session().access.settings["paths"],
                         {str(self.sdk): dict(target="/sandbox/tools", mode="rw")})

    def test_file_only_shares_one_inode_and_release_drops_link(self):
        file = self.sdk / "tool"
        file.write_text("ok")
        (self.sdk / "private").write_text("other file")
        self.command("path", "add", "a+rx", str(file), "/sandbox/tool")
        session = self.session()
        with patch.object(shell, "volume", return_value={}) as volume:
            mounts = session.access.mounts(session.key, volume)
        self.assertEqual(mounts, [{"subpath": "item"}])
        directory = volume.call_args.args[2]
        self.assertEqual(list(directory.iterdir()), [directory / "item"])
        self.assertTrue(file.samefile(directory / "item"))
        self.assertTrue(volume.call_args.kwargs["read_only"])
        session.access.release(session.key)
        self.assertFalse((directory / "item").exists())
        self.assertEqual(file.read_text(), "ok")

    def test_environment_reaches_create_and_exec_and_shm_is_private(self):
        self.command("path", "add", "a+rx", str(self.sdk), "/sandbox/sdk")
        self.command("path", "add", "a+rw", "/dev/shm")
        self.command("env", "set", f"JAVA_HOME={self.sdk}/jdk", "PATH=$HOME/bin:$PATH", "TEXT=one = two")
        s = self.session()
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run") as run:
            s.create()
        self.assertEqual(volume.call_count, 3)
        create = run.call_args.args
        self.assertEqual(create[create.index("--policy")+1], "private.yaml")
        self.assertEqual(volume.call_args.args[2], self.sdk)
        for command in (create, s.execute):
            self.assertIn("JAVA_HOME=/sandbox/sdk/jdk", command)
            self.assertNotIn("JAVA_HOME=/default", command)
            self.assertIn("PATH=/sandbox/bin:/bin:/usr/bin", command)
            self.assertIn("TEXT=one = two", command)
        self.command("env", "reset", "JAVA_HOME", "PATH", "TEXT")
        self.assertIn("JAVA_HOME=/default", self.session().execute)

    def test_list_defaults_remove_and_restore_for_one_project(self):
        sdk = self.home / "Opt/Android/Sdk"
        sdk.mkdir(parents=True)
        self.cfg.update(defaultPackages=["go", "git", "tmux"], requiredPackages=["curl", "t3"],
                        packageBuilder="builder")
        initial = self.session().revision()
        self.command("config")
        for text in ("one / Sample", "network: on", "adb: off (default)", "Required: curl, t3",
                     "Default: git, go, tmux", "[default] JAVA_HOME=/default",
                     f"[default] a+rwx  {self.root}/Sample"):
            self.assertIn(text, self.out.getvalue())
        self.assertNotIn(str(sdk), self.out.getvalue())
        with patch.object(shell.Packages, "ensure_image") as build:
            self.command("config", "package", "remove", "go")
            build.assert_called_once_with(["-go"])
            with self.assertRaisesRegex(ValueError, "required"):
                self.command("package", "remove", "curl")
            self.command("package", "list")
            self.assertIn("Removed: go", self.out.getvalue())
        self.command("config", "env", "remove", "JAVA_HOME", "EDITOR")
        self.command("path", "a-w", str(self.root / "Sample"))
        self.command("config", "path", "remove", str(sdk))
        s = self.session("Sample/branches/main")
        self.assertNotEqual(s.image, self.cfg["image"])
        self.assertEqual(s.access.paths, {str(self.root / "Sample"): dict(target=s.workdir, mode="rx")})
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run") as run:
            s.create()
        self.assertEqual(volume.call_count, 2)
        self.assertTrue(volume.call_args.kwargs["read_only"])
        self.assertEqual(volume.call_args.args[2], self.root / "Sample")
        for command in (run.call_args.args, s.execute):
            self.assertFalse(any(arg.startswith(("JAVA_HOME=", "EDITOR=")) for arg in command))
        other = self.session("Other")
        self.assertIn("JAVA_HOME=/default", other.execute)
        self.assertNotIn(str(sdk), other.access.paths)
        self.assertEqual(other.revision(), initial)
        self.command("package", "add", "go")
        self.command("path", "reset", str(self.root / "Sample"), str(sdk))
        self.command("env", "reset", "JAVA_HOME", "EDITOR")
        self.assertEqual(self.session().revision(), initial)

    def test_branch_shell_mounts_the_whole_selected_project_by_default(self):
        s = self.session("Sample/branches/main")
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run"):
            s.create()
        self.assertEqual(volume.call_count, 2)
        volume.assert_called_with(s.key + "-files", "/sandbox/Projects/Sample", self.root / "Sample",
                                  read_only=False)

    def test_removing_project_share_uses_private_directory(self):
        self.command("path", "remove", str(self.root / "Sample"))
        s = self.session("Sample/branches/main")
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run"):
            s.create()
        volume.assert_called_once_with(s.key + "-state", "/sandbox/data")
        with patch.object(os, "execvp") as execute:
            s.enter("open")
        args = execute.call_args.args[1]
        self.assertEqual(args[args.index("--workdir") + 1], s.workdir)

    def test_builds_are_opt_in_per_project_and_host(self):
        initial = self.session()
        self.command("config", "builds")
        self.assertIn("builds: off (default)", self.out.getvalue())
        self.assertNotIn("PROJECT_BUILDS", initial.environment())
        for args in (["maybe"], ["on", "off"]):
            with self.assertRaises(ValueError):
                self.command("config", "builds", *args)
        with self.assertRaises(ValueError):
            self.command("env", "set", "PROJECT_BUILDS=1")
        with self.assertRaises(ValueError):
            self.command("path", "add", "a+rx", str(self.sdk), shell.BUILD_DIR)
        self.command("config", "builds", "on")
        self.assertIn("builds: on", self.out.getvalue())
        s = self.session("Sample/branches/main")
        self.assertTrue(s.builds)
        self.assertFalse(self.session("Other").builds)
        remote = shell.Gateway(dict(self.cfg, gateway="two"))
        self.assertFalse(shell.Session(remote, "Sample").builds)
        self.assertTrue(s.restart_required({"matrix-settings": initial.settings_id()}))
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run") as run:
            s.create()
        volume.assert_called_with(s.key + "-builds", shell.BUILD_DIR, s.build_dir, read_only=True)
        self.assertEqual(s.build_dir.stat().st_mode & 0o777, 0o700)
        for command in run.call_args.args, s.execute:
            self.assertIn("PROJECT_BUILDS=1", command)
        self.command("config", "network", "off")
        self.assertTrue(self.session().builds)
        self.assertFalse(self.session().adb)
        self.command("config", "builds", "off")
        self.assertFalse(self.session().builds)
        self.assertFalse(self.session().network)
        self.command("config", "network", "on")
        self.assertEqual(self.session().revision(), initial.revision())
        with patch.object(shell, "volume", return_value={}) as volume, patch.object(shell, "run"):
            self.session().create()
        self.assertEqual(volume.call_count, 2)

    def test_host_checks_the_build_group_before_entry_and_stops_it_after_revocation(self):
        self.cfg.update(buildService="/store/build-service", address="127.0.0.1")
        self.command("config", "builds", "on")
        s = self.session()
        unit = s.key + "-builds.service"
        cid = "a" * 64
        limits = json.dumps({"NanoCpus": 2500000000, "PidsLimit": 512})
        with patch.object(self.gateway, "inventory", return_value={}), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(s, "prepare_adb"), patch.object(s, "prepare_codex"), \
                patch.object(shell, "volume", return_value={}), patch.object(shell, "run") as run, \
                patch.object(shell, "output", side_effect=[cid, "not-found", limits]), \
                patch.object(s, "probe", return_value="0::/../../pmc.slice/" + unit) as probe:
            s.ensure("open")
            command = run.call_args.args
            self.assertEqual(command[:2], ("systemd-run", "--user"))
            self.assertIn("--slice=pmc.slice", command)
            self.assertIn("--property=CPUQuota=250%", command)
            self.assertIn("--property=TasksMax=512", command)
            self.assertEqual(command[-3:], (self.cfg["buildService"], unit, cid))
            probe.assert_called_once_with("pmc", "limited", "cat", "/proc/self/cgroup")
        with patch.object(shell, "output", return_value=cid + "\n" + "b" * 64), \
                self.assertRaisesRegex(ValueError, "one running"):
            s.ensure_builds()
        with patch.object(shell, "output", side_effect=[cid, "not-found", limits]), \
                patch.object(shell, "run"), patch.object(s, "probe", return_value="0::/"), \
                self.assertRaisesRegex(ValueError, "verify pmc.slice"):
            s.ensure_builds()
        self.command("config", "builds", "off")
        with patch.object(shell.Session, "stop_unit") as stop, patch.object(shell, "run"):
            self.session().stop("Ready")
        stop.assert_called_with(unit)

    def test_reopening_reuses_only_the_same_containers_build_service(self):
        self.cfg["buildService"] = "/store/build-service"
        self.command("config", "builds", "on")
        s = self.session()
        unit = s.build_dir.name + ".service"
        cid = "a" * 64
        with patch.object(Path, "is_socket", return_value=True), \
                patch.object(shell.sp, "run", return_value=subprocess.CompletedProcess([], 0)), \
                patch.object(s, "probe", return_value="0::/../../pmc.slice/" + unit) as probe, \
                patch.object(shell, "output") as output, patch.object(shell, "run") as run:
            output.side_effect = [cid, "OpenShell builds for container " + cid]
            s.ensure_builds()
            run.assert_not_called()
            probe.assert_called_once()
            replacement = "b" * 64
            output.side_effect = [replacement, "OpenShell builds for container " + cid, "loaded", "{}"]
            s.ensure_builds()
            self.assertEqual(run.call_args_list[0].args, ("systemctl", "--user", "stop", unit))
            self.assertEqual(run.call_args_list[1].args[-1], replacement)
        with patch.object(s, "ensure_builds", side_effect=ValueError("no user session")), \
                contextlib.redirect_stderr(io.StringIO()) as err:
            s.prepare_builds()
        self.assertIn("builds unavailable", err.getvalue())

    def test_network_off_retains_agent_providers_but_no_relay_tool_signins_or_adb(self):
        self.cfg.update(projectProviders=["claude", "codex", "matrix-github", "matrix-gitlab"],
                        offlinePolicy="offline.yaml", offlineSharedMemoryPolicy="offline-shm.yaml",
                        networkRule={}, networkKeys=["HTTPS_PROXY", "JAVA_TOOL_OPTIONS"])
        self.cfg["agentEnv"] += ["HTTPS_PROXY=http://proxy", "JAVA_TOOL_OPTIONS=-Dhttps.proxyPort=3129"]
        original = self.session()
        self.command("config", "network", "off")
        self.assertIn("network: off", self.out.getvalue())
        self.assertTrue(self.session("Other").network)
        for policy in ("offline.yaml", "offline-shm.yaml"):
            if "shm" in policy:
                self.command("path", "add", "a+rw", "/dev/shm")
            s = self.session("Sample/branches/main")
            with patch.object(shell, "volume", return_value={}), patch.object(shell, "run") as run, \
                    patch.object(shell.sp, "run") as inspect:
                s.create()
            inspect.assert_not_called()
            create = run.call_args.args
            self.assertIn("--no-auto-providers", create)
            self.assertEqual(create[create.index("--policy") + 1], policy)
            self.assertEqual([create[i+1] for i, arg in enumerate(create) if arg == "--provider"],
                             ["claude", "codex"])
            for command in (create, s.execute):
                self.assertFalse(any(arg.startswith(("PROJECT_PROXY_", "HTTPS_PROXY=", "JAVA_TOOL_OPTIONS=",
                                                      "ADB_SERVER_SOCKET=")) for arg in command))
            self.assertNotEqual(s.revision(), original.revision())
        self.command("config", "network", "on")
        self.command("config", "adb", "off")
        s = self.session()
        self.assertTrue(s.network)
        self.assertFalse(s.adb)
        self.assertIn("PROJECT_PROXY_HTTPS_PROXY=http://proxy", s.env_args(create=True))
        self.command("env", "remove", "HTTPS_PROXY")
        self.assertNotIn("PROJECT_PROXY_HTTPS_PROXY=http://proxy", self.session().env_args(create=True))
        with self.assertRaises(ValueError):
            self.command("config", "network", "maybe")

    def test_settings_change_refuses_stale_live_sandbox_until_stopped(self):
        self.cfg.update(address="127.0.0.1", networkRule={})
        old = self.session()
        info = dict(phase="Ready", labels={"matrix-project": old.key, "matrix-settings": old.settings_id(),
                                          "matrix-revision": old.revision()})
        old.online.write_text(old.name)
        self.command("config", "network", "off")
        s = self.session()
        with patch.object(self.gateway, "inventory", return_value={s.name: info}), \
                patch.object(s, "wait_ready"), patch.object(s, "instructions"), patch.object(s, "t3"), \
                patch.object(s, "verify_network") as verify, \
                patch.object(s, "prepare_codex"), patch.object(s, "prepare_adb") as adb, \
                patch.object(shell, "run") as run, patch.object(s, "create") as create, \
                patch.object(self.gateway, "prepare_network") as relay:
            row = next(row for row in self.gateway.catalog() if row["path"] == "Sample")
            self.assertTrue(row["restart"])
            self.assertFalse(row["online"])
            for action in ("open", "connect", "pair-running"):
                with self.assertRaisesRegex(ValueError, "pm shell stop"):
                    s.ensure(action)
            info["phase"] = "Stopped"
            s.ensure("open")
            self.assertFalse(s.network)
            create.assert_called_once()
            info.update(phase="Ready", labels={"matrix-project": s.key, "matrix-settings": s.settings_id()})
            s.ensure("connect")
            self.assertEqual(verify.call_count, 2)
            adb.assert_not_called()
            relay.assert_not_called()
            run.assert_not_called()

    def test_offline_entry_rejects_new_network_rules_and_tool_providers(self):
        self.command("config", "network", "off")
        s = self.session()
        with patch.object(shell, "output") as output, patch.object(s, "attached_providers") as providers:
            providers.return_value = {"claude", "codex"}
            output.return_value = json.dumps(dict(policy_source="sandbox", policy={"network_policies": {}}))
            s.verify_network()
            providers.return_value.add("matrix-gitlab")
            with self.assertRaisesRegex(ValueError, "extra network access"):
                s.verify_network()
            providers.return_value.clear()
            for source, rules in [("global", {}), ("sandbox", {"matrix_network": {}}), ("sandbox", {"matrix_adb": {}})]:
                output.return_value = json.dumps(dict(policy_source=source, policy={"network_policies": rules}))
                with self.assertRaisesRegex(ValueError, "extra network access"):
                    s.verify_network()

    def test_offline_health_only_checks_local_t3(self):
        self.command("config", "network", "off")
        s = self.session()
        with patch.object(s, "probe") as probe, patch.object(s, "active_port", return_value=s.port), \
                patch.object(s, "ensure_forward"), patch.object(s, "read_identity", return_value="project-id"):
            result = s.health()
        self.assertEqual(result["environmentId"], "project-id")
        self.assertIsNone(result["github"])
        self.assertIsNone(result["gitlab"])
        self.assertEqual(result["android"], "off")
        probe.assert_not_called()

    def test_env_is_an_explicit_snapshot_with_atomic_validation(self):
        with patch.dict(os.environ, TEST_VISIBLE="a", TEST_PRIVATE="b"):
            self.command("env", "add", "TEST_VISIBLE")
        for item in ("bad-key=value", "HOME=/etc", "TEST=x\ny", "GH_TOKEN=test", "TEST=" + "a"*8192):
            with self.assertRaises(ValueError):
                self.command("env", "set", "PARTIAL=1", item)
        self.assertEqual(self.session().access.settings["env"], {"TEST_VISIBLE": "a"})
        self.command("env", "list")
        self.assertIn("TEST_VISIBLE=a", self.out.getvalue())

    def test_remote_host_receives_literal_settings_for_selected_project(self):
        for args in [("env", "set", "XX=$(echo hello)"), ("path", "add", "a+r", "~/build tools"),
                     ("config", "network", "off"), ("config", "builds", "on")]:
            with patch.object(os, "execvp", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
                self.command(*args, "--host", "two")
            remote = shlex.split(execute.call_args.args[1][-1])
            self.assertEqual(remote, ["matrix-project-shell", args[0], "--host", "two",
                                      "--project", "Sample", "--", *args[1:]])

    def test_headless_tmux_codex_uses_the_project_clipboard_only_interactively(self):
        clients = {"laptop": "192.0.2.1"}
        self.cfg["sshClipboardClients"] = clients
        session = self.session()
        with patch.dict(os.environ, {"TMUX": "socket", "TMUX_PANE": "%2"}, clear=True), \
                patch.object(sys.stdin, "isatty", return_value=True), \
                patch.object(sys.stdout, "isatty", return_value=True), \
                patch.object(clip, "terminal", side_effect=SystemExit) as terminal:
            self.assertFalse(clip.enabled("codex"))
            self.assertFalse(clip.enabled("claude", clients))
            self.assertTrue(clip.enabled("open", clients))
            with self.assertRaises(SystemExit):
                session.enter("codex")
            argv, host, sandbox, action, sources = terminal.call_args.args
            self.assertEqual(argv[-2:], ["codex", "--no-daemon"])
            self.assertEqual((host, sandbox(), action, sources), ("one", "sample", "codex", clients))
            sys.stdin.isatty.return_value = False
            self.assertFalse(clip.enabled("codex", clients))


class ClipboardTest(unittest.TestCase):
    def test_ssh_fetches_only_image_bytes_and_cleans_up_the_upload(self):
        clients = {"laptop": "192.0.2.1"}
        for suffix, data in [(".png", b"\x89PNG\r\n\x1a\n"), (".jpeg", b"\xff\xd8\xff"),
                             (".webp", b"RIFF....WEBP")]:
            def fetch(argv, **kwargs):
                self.assertEqual(argv[0], "ssh")
                self.assertEqual(argv[-2], "laptop")
                self.assertIn("BatchMode=yes", argv)
                self.assertIn("StrictHostKeyChecking=yes", argv)
                self.assertIn("--type image", argv[-1])
                kwargs["stdout"].write(data)

            def collect(host, name, path):
                self.assertEqual((host, name), ("server", "selected"))
                self.assertEqual(path.read_bytes(), data)
                self.assertEqual(path.suffix, suffix)
                return "/tmp/test" + suffix

            with self.subTest(suffix=suffix), \
                    patch.dict(os.environ, {"SSH_CONNECTION": "192.0.2.1 1234 192.0.2.2 22"}, clear=True), \
                    patch.object(clip.sp, "run", side_effect=fetch), \
                    patch.object(clip, "upload", side_effect=collect) as upload:
                result = clip.ssh_image("server", lambda: "selected", clients)
                self.assertEqual(result, clip.bracketed("/tmp/test" + suffix))
                self.assertFalse(upload.call_args.args[2].exists())

    def test_ssh_rejects_unknown_clients_failed_reads_and_file_uris(self):
        with patch.dict(os.environ, {"SSH_CONNECTION": "192.0.2.1 1234 192.0.2.2 22"}, clear=True), \
                patch.object(clip.sp, "run") as fetch, patch.object(clip, "upload") as upload:
            with self.assertRaises(clip.PasteError):
                clip.ssh_image("server", None, {"other": "192.0.2.3"})
            fetch.assert_not_called()
            for result in [subprocess.TimeoutExpired("ssh", 20),
                           lambda *a, **kw: kw["stdout"].write(b"file:///etc/hosts")]:
                fetch.side_effect = result
                with self.assertRaises(clip.PasteError):
                    clip.ssh_image("server", None, {"laptop": "192.0.2.1"})
            upload.assert_not_called()

    def test_image_uploaded_only_to_requested_shell(self):
        def collect(host, sandbox, image):
            self.assertEqual((host, sandbox), ("host", "selected"))
            self.assertEqual(image.read_bytes(), b"test png")
            return "/tmp/test.png"
        with patch.object(clip, "clipboard", side_effect=[b"image/png\ntext/plain", b"test png"]), \
                patch.object(clip, "upload", side_effect=collect) as upload:
            self.assertEqual(clip.paste("host", lambda: "selected", None),
                             b"\x1b[200~/tmp/test.png\x1b[201~")
            self.assertFalse(upload.call_args.args[2].exists())

    def test_file_uri_needs_confirmation_and_never_sends_siblings(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "hello there"
            file.write_text("hello")
            for allow in (True, False):
                with patch.object(clip, "clipboard", side_effect=[b"text/uri-list", file.as_uri().encode()]), \
                        patch.object(clip, "upload", return_value="/tmp/test") as upload:
                    result = clip.paste("owner", lambda: "sample", lambda files, name: allow and files == [file])
                    self.assertEqual(bool(result), allow)
                    self.assertEqual(upload.call_count, int(allow))
            with self.assertRaises(ValueError):
                clip.file_list(b"file://other-host/tmp/item")

    def test_plain_text_cannot_end_the_paste_or_upload_paths(self):
        with patch.object(clip, "clipboard", side_effect=[b"text/plain", b"/etc/hosts\x1b[201~\nhello"]), \
                patch.object(clip, "upload") as upload:
            data = clip.paste("host", None, None)
        upload.assert_not_called()
        self.assertEqual(data, b"\x1b[200~/etc/hosts[201~\nhello\x1b[201~")

    def test_terminal_paste_handles_split_markers_and_keeps_other_text_literal(self):
        path = "/home/owner/.cache/dms-clipboard-runner/clipboard-42.png"
        pasted = clip.bracketed(path)
        expected = clip.bracketed("/tmp/selected.png")
        for offset in range(len(pasted) + 1):
            reader = clip.TerminalPaste()
            calls = []

            def replace(file):
                calls.append(file)
                return b"/tmp/selected.png"

            result = reader.feed(b"before" + pasted[:offset], replace)
            result += reader.feed(pasted[offset:] + clip.bracketed("text") + b"after", replace)
            self.assertEqual(result, b"before" + expected + clip.bracketed("text") + b"after")
            self.assertEqual(calls, [Path(path)])
            self.assertFalse(reader.in_paste)

        for text in ("/tmp/clipboard-42.png", path + "\nhello", "cat " + path, "file://" + path,
                     path.replace("42", "../other"), path.replace(".cache", "../.cache"), path + ".txt"):
            self.assertEqual(reader.feed(clip.bracketed(text), self.fail), clip.bracketed(text))
        self.assertEqual(reader.feed(path.encode(), self.fail), path.encode())
        large = clip.PASTE_START + b"x" * 8192
        self.assertEqual(reader.feed(large, self.fail), large)
        self.assertTrue(reader.in_paste)
        self.assertEqual(reader.feed(b"\x16" + clip.PASTE_END, self.fail), b"\x16" + clip.PASTE_END)
        self.assertFalse(reader.in_paste)

    def test_cached_image_requires_confirmation_and_a_regular_image_in_the_desktop_cache(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"XDG_CACHE_HOME": tmp}), \
                patch.object(clip, "upload", return_value="/tmp/selected.jpeg") as upload:
            folder = Path(tmp) / "dms-clipboard-runner"
            folder.mkdir()
            image = folder / "clipboard-7.jpg"

            def paste(path, allow=True):
                with patch.object(clip, "clipboard", side_effect=[b"text/plain", bytes(path)]):
                    return clip.paste("host", lambda: "selected",
                                      lambda files, name: allow and files == [path] and name == "selected")

            with patch.object(clip.sp, "run") as read:
                self.assertEqual(paste(image, allow=False), b"")
                read.assert_not_called()
            outside = Path(tmp) / "other/dms-clipboard-runner/clipboard-7.jpg"
            outside.parent.mkdir(parents=True)
            outside.write_bytes(b"\xff\xd8\xffimage")
            with self.assertRaises(clip.PasteError):
                paste(outside)
            with self.assertRaises(clip.PasteError):
                paste(image)
            image.symlink_to(outside)
            with self.assertRaises(clip.PasteError):
                paste(image)
            image.unlink()
            image.write_bytes(b"not an image")
            with self.assertRaises(clip.PasteError):
                paste(image)
            upload.assert_not_called()
            image.write_bytes(outside.read_bytes())
            self.assertEqual(paste(image), clip.bracketed("/tmp/selected.jpeg"))
            self.assertFalse(upload.call_args.args[2].exists())

    def test_tmux_copy_is_forwarded_even_when_split_at_any_byte(self):
        for end in (b"\a", b"\x1b\\"):
            seq = b"\x1b]52;c;SGVsbG8=" + end
            expected = b"\x1bPtmux;" + seq.replace(b"\x1b", b"\x1b\x1b") + b"\x1b\\"
            for i in range(len(seq)+1):
                copy = clip.TerminalCopy()
                got = copy.feed(b"before" + seq[:i]) + copy.feed(seq[i:] + b"after")
                self.assertEqual(got, b"before" + expected + b"after")
        query = b"\x1b]52;c;?\a"
        self.assertEqual(clip.TerminalCopy().feed(query), query)

    def test_remote_lookup_uses_project_root_even_with_old_branches(self):
        rows = "head\nhost\tReady\tSample\tsample\nhost\tReady\tSample/branches/main\tsample-main"
        with patch.object(shell, "output", return_value=rows):
            self.assertEqual(shell.remote_sandbox(["ssh", "host"], "Sample/branches/main/sub"), "sample")
            with self.assertRaises(ValueError):
                shell.remote_sandbox(["ssh", "host"], "Other/branches/missing")
