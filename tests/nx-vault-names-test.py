"""Offline tests for Matrix vault names. Run with pmc limited python3 -I tests/nx-vault-names-test.py."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import runpy
import select
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SERVER = "https://vault.example.invalid"
TOOL = "./matrix/system/nx-vault/vault-script.nix"


def evaluate(expr, cache=None):
    return subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--raw", "-E", expr],
        cwd=ROOT, env={**os.environ, "MATRIX_VAULT_FILE": str(cache or "/nonexistent")}, text=True)


v = types.ModuleType("vault")
exec(compile(evaluate(f"import {TOOL} {{ }}"), TOOL, "exec"), v.__dict__)


DESKTOP = ROOT / "modules/home-manager/desktop/dank-material-shell"
seed_desktop = runpy.run_path(str(DESKTOP / "seed.py"))["seed"]


class VaultNames(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.cache = Path(work.name) / "vault.json"
        v.COPY_FILE = str(self.cache)
        v.ACCESS_FILE = str(self.cache.with_name("access.json"))
        v.SERVERS_FILE = str(self.cache.with_name("servers.json"))
        self.key = v.SymKey(b"a" * 64)
        self.entry = dict(url=SERVER, userId="sample", userKey=v.b64(self.key.raw),
                          clientId="sample", clientSecret="sample")
        v.write_private(v.ACCESS_FILE, {"device": {"id": "fixture"}, "servers": [self.entry]})
        v.write_private(v.SERVERS_FILE, [SERVER])
        self.ciphers = {}
        self.writes = []
        self.reject = self.stale = self.ignore = None
        self.folders = [{"id": "project", "name": v.encrypt("Matrix", self.key)}]
        self.http = patch.object(v, "request", side_effect=self.request).start()
        self.addCleanup(patch.stopall)

    def add(self, name, folder="project", **values):
        item_id = f"fixture-{len(self.ciphers)}"
        key = v.SymKey(b"b" * 64)
        cipher = dict(id=item_id, folderId=folder, key=v.encrypt(key.raw, self.key),
                      name=v.encrypt(name, key), type=2, revisionDate="2026-01-01T00:00:00Z",
                      secureNote={"type": 0}, favorite=True, notes=v.encrypt("hidden sample", key),
                      fields=v.field_entries("networks", '{"test":{}}', True, key))
        cipher.update(values)
        self.ciphers[item_id] = cipher
        return item_id

    def fields(self, **values):
        return [f for name, value in values.items() for f in v.field_entries(name, value, name == "key", v.SymKey(b"b" * 64))]

    def add_login(self, name, user, password, folder="project", **fields):
        key = v.SymKey(b"b" * 64)
        return self.add(name, folder, type=1, secureNote=None, fields=self.fields(**fields),
                        login={"username": v.encrypt(user, key), "password": v.encrypt(password, key)})

    def request(self, method, url, json_body=None, **kwargs):
        self.assertTrue(url.startswith(SERVER + "/"), "unexpected backup connection")
        if url.endswith("/connect/token"):
            return 200, {"access_token": "test"}
        if url.endswith("/sync?excludeDomains=true"):
            return 200, {"folders": self.folders, "ciphers": copy.deepcopy(list(self.ciphers.values()))}
        if url.endswith("/folders") and method == "GET":
            return 200, {"data": self.folders}
        if url.endswith("/ciphers") and method == "POST":
            item_id = f"fixture-{len(self.ciphers)}"
            if item_id == self.reject:
                return 409, {}
            self.assertEqual(json_body["type"], 2)
            self.assertNotIn("hidden sample", json.dumps(json_body))
            self.assertEqual(json_body["folderId"], "project")
            self.writes.append(item_id)
            if item_id != self.ignore:
                self.ciphers[item_id] = dict(json_body, id=item_id, revisionDate="2026-01-01T00:00:00Z")
            return 200, {"id": item_id}
        if url.endswith("/delete") and method == "PUT":
            item_id = url.split("/")[-2]
            if item_id == self.reject:
                return 409, {}
            self.writes.append(item_id)
            self.ciphers[item_id]["deletedDate"] = "today"
            return 200, {}
        item_id = url.split("/")[-1]
        self.assertIn(item_id, self.ciphers, "unexpected item creation")
        cipher = self.ciphers[item_id]
        if method == "GET":
            if item_id == self.stale:
                cipher["revisionDate"] = "changed"
            return 200, copy.deepcopy(cipher)
        self.assertEqual(method, "PUT")
        self.assertEqual(json_body["lastKnownRevisionDate"], cipher["revisionDate"])
        if item_id == self.reject:
            return 409, {}
        self.writes.append(item_id)
        if item_id != self.ignore:
            cipher.update(json_body)
            cipher["revisionDate"] = "2026-01-02T00:00:00Z"
        return 200, copy.deepcopy(cipher)

    def cli(self, *args, stdin="", fail=False):
        out, err = io.StringIO(), io.StringIO()
        with patch.object(sys, "argv", ["nx-vault", *args]), patch.object(sys, "stdin", io.StringIO(stdin)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            result = v.main()
        self.assertEqual(result, int(fail), err.getvalue())
        self.assertNotIn("hidden sample", out.getvalue() + err.getvalue())
        self.message = err.getvalue()
        return out.getvalue().strip()

    def preview(self):
        return self.cli("organize", "--plan-id")

    def settings(self):
        return json.dumps({
            "config-accounts": {
                "mailboxes": {"work": "mail.example"}, "relay": "work",
                "cloudItems": ["cloud.example/test"], "gitItem": "git.example/test",
                "gitMailItem": "mail.example", "playItem": "store.example",
                "primary": "owner", "secondary": "guest", "primaryItem": "matrix-server-owner",
                "secondaryItem": "matrix-server-guest", "legacyNames": {"server-owner": "matrix-server-owner"},
                "musicBot": "music", "smsObserver": "@bot"},
            "config-services": {
                "card": "ABCD-1234", "secondaryRoot": "/mnt/sample",
                "extraGitUrl": "https://example.org/other", "githubOwners": ["example"], "repos": [],
                "follow": [], "feedGroups": {}, "lists": [], "calendars": ["work"], "assistantRooms": [],
                "roomIds": ["!sample"], "phoneUser": "test", "notifyUrl": "https://example.org/notify"},
            "config-desktop": {
                "settings.json": {"label": "hidden sample" * 350},
                "plugin_settings.json": {"sshManager": {"hosts": [{"host": "192.0.2.1"}]}}},
        })

    def test_private_import_preview_create_verify_and_repeat(self):
        self.add("server-owner")
        original = copy.deepcopy(self.ciphers)
        self.cli("import-settings", stdin=self.settings())
        self.http.assert_not_called()
        self.assertFalse(self.cache.exists())
        self.cli("import-settings", "--apply", stdin=self.settings())
        self.assertEqual(len(self.writes), 3)
        saved = json.loads(self.cache.read_text())["items"]
        for name, fields in json.loads(self.settings()).items():
            self.assertEqual(json.loads(saved[name]["settings"]), fields)
            cipher = self.ciphers[saved[name]["_id"]]
            self.assertTrue(all(field["type"] == 1 for field in cipher["fields"][:-1]))
        self.assertEqual(self.ciphers["fixture-0"], original["fixture-0"])
        self.cli("import-settings", "--apply", stdin=self.settings())
        self.assertEqual(len(self.writes), 3)
        self.assertTrue(self.preview())
        self.assertIn("server-owner -> login-server-owner", self.message)
        self.assertEqual(evaluate('let v = import ./matrix/helpers/vault.nix {}; in v."matrix-server-owner".name',
                                  self.cache), "server-owner")

    def test_private_import_refuses_invalid_data_backup_and_conflicts(self):
        self.cli("import-settings", "--apply", stdin="{}", fail=True)
        self.http.assert_not_called()
        self.add("config-desktop")
        self.cli("import-settings", "--apply", stdin=self.settings(), fail=True)
        self.assertIn("Conflict", self.message)
        self.assertFalse(self.writes)
        self.ciphers.clear()
        v.write_private(v.ACCESS_FILE, {"servers": [{**self.entry, "url": v.BITWARDEN_US}]})
        self.cli("import-settings", "--apply", stdin=self.settings(), fail=True)
        self.assertIn("primary Vaultwarden", self.message)
        self.assertFalse(self.writes)

    def test_partial_private_import_can_resume_and_checks_server_contents(self):
        self.reject = "fixture-1"
        self.cli("import-settings", "--apply", stdin=self.settings(), fail=True)
        self.assertEqual(self.writes, ["fixture-0"])
        self.reject = None
        self.ignore = "fixture-2"
        self.cli("import-settings", "--apply", stdin=self.settings(), fail=True)
        self.assertFalse(self.cache.exists())
        self.ignore = None
        self.cli("import-settings", "--apply", stdin=self.settings())
        self.assertEqual(self.writes, ["fixture-0", "fixture-1", "fixture-2", "fixture-2"])

    def test_matrix_checkout_uses_the_public_repo_with_or_without_a_legacy_url(self):
        for legacy in ({}, {"gitUrl": "https://example.org/old"}):
            services = {"extraGitUrl": "https://example.org/flutter", **legacy}
            v.write_private(v.COPY_FILE, {"version": 3, "items": {
                "host-mjolnir": {"user": "server"},
                "host-nebuchadnezzar": {"user": "laptop"},
                "config-services": {"settings": json.dumps(services)},
            }})
            expr = """
              let
                repos = name: user:
                  let f = import (./hosts + "/${name}/default.nix");
                      host = f (builtins.mapAttrs (_: _: {}) (builtins.functionArgs f));
                      cfg = host.home-manager.users.${user};
                      byName = builtins.listToAttrs (map (r: { inherit (r) name; value = r; }) cfg.services.git-sync.repos);
                      repo = byName.Matrix;
                  in assert repo.url == "https://github.com/by-architect/Matrix";
                     assert repo.branch == "main" && repo.fastForwardOnly;
                     assert cfg.home.homeDirectory == "/home/${user}";
                     assert repo.path == "${cfg.home.homeDirectory}/Matrix";
                     byName;
              in assert (repos "mjolnir" "server").Matrix.interval == "30min";
                 assert (repos "nebuchadnezzar" "laptop").Flutter.url == "https://example.org/flutter";
                 "ok"
            """
            self.assertEqual(evaluate(expr, self.cache), "ok")

    def test_host_selectors_and_private_desktop_files(self):
        self.cli("import-settings", "--apply", stdin=self.settings())
        copy = json.loads(self.cache.read_text())
        copy["items"].update({
            "mail.example": {"mail": "reader@example.org", "key": "test"},
            "store.example": {"user": "sample", "playToken": "test"},
            "service-backup-logos": {"key": "sample-password"},
            "git.example/test": {"user": "reader"},
            "matrix-server-owner": {"user": "owner", "password": "test"},
            "matrix-server-guest": {"user": "guest", "password": "test2"},
        })
        v.write_private(v.COPY_FILE, copy)
        expr = """
          let
            host = name: let f = import (./hosts + "/${name}/default.nix");
                         in f (builtins.mapAttrs (_: _: {}) (builtins.functionArgs f));
            server = (host "mjolnir").services;
            # Nixup's backup module reads passwordFile before it can form android.secrets.
            android.backup = phone.android.backup;
            android.secrets = builtins.seq android.backup.passwordFile {
              backup-password.path = "/data/adb/nixup/secrets/backup-password";
            };
            phone = import ./hosts/logos {
              config = { inherit android; };
              lib = {}; pkgs = {}; inputs = {}; hostName = "logos";
            };
            private = import ./matrix/helpers/private-settings.nix {};
          in assert private.gitUser == {name="reader"; email="reader@example.org";};
             assert server.nextcloud.users.owner.password == "test";
             assert server.nextcloud.users.guest.storageRoot == "/mnt/sample";
             assert server.synapse.bridges.postmoogle.fetch.accounts.work.address == "reader@example.org";
             assert server.assistant.reminders.calendars == ["work"];
             assert phone.android.playstore.tokenFile == "test";
             assert phone.android.secrets.backup-password.text == "sample-password";
             assert phone.android.backup.passwordFile == android.secrets.backup-password.path;
             assert builtins.all (check: check.assertion) phone.assertions;
             assert phone.android.backup.repository == "/storage/ABCD-1234/Backup/Seraph";
             assert phone.services.mpd.musicDirectory == "/storage/ABCD-1234/Music";
             "ok"
        """
        self.assertEqual(evaluate(expr, self.cache), "ok")
        local = self.cache.parent / "dms"
        seed_desktop(DESKTOP / "defaults", local, self.cache)
        plugins = local / "plugin_settings.json"
        self.assertEqual(plugins.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(plugins.read_text())["sshManager"]["hosts"][0]["host"], "192.0.2.1")
        plugins.write_text("{}")
        seed_desktop(DESKTOP / "defaults", local, self.cache)
        self.assertEqual(plugins.read_text(), "{}")
        plugins.unlink()
        plugins.symlink_to(DESKTOP / "defaults" / "plugin_settings.json")
        with self.assertRaises(SystemExit):
            seed_desktop(DESKTOP / "defaults", local, self.cache)

    def test_desktop_activation_uses_the_migrated_directory(self):
        command = evaluate("""
          let module = import ./modules/home-manager/desktop/dank-material-shell {
            config = { lib.dag.entryAfter = _: text: text; xdg.configHome = "/test/config"; };
            inputs = {};
            pkgs.python3 = "/test";
            lib.escapeShellArg = arg: arg;
          };
          in module.home.activation.dankMaterialSettings
        """)
        root = self.cache.parent
        current = root / "dms"
        legacy = root / "DankMaterialShell"
        current.mkdir()
        legacy.symlink_to("dms")
        settings = current / "settings.json"
        settings.write_text('{"custom": true}')
        self.cli("import-settings", "--apply", stdin=self.settings())

        destination = root / Path(command.split()[-1]).relative_to("/test/config")
        seed_desktop(DESKTOP / "defaults", destination, self.cache)
        self.assertEqual(destination, current)
        self.assertTrue(legacy.is_symlink())
        self.assertEqual(settings.read_text(), '{"custom": true}')
        plugins = current / "plugin_settings.json"
        self.assertEqual(plugins.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(plugins.read_text())["sshManager"]["hosts"][0]["host"], "192.0.2.1")
        seed_desktop(DESKTOP / "defaults", destination, root / "no-vault")

    def test_desktop_before_migration_and_with_reverse_compatibility_link(self):
        current = self.cache.parent / "dms"
        legacy = self.cache.parent / "DankMaterialShell"
        legacy.mkdir()
        (legacy / "settings.json").write_text('{"custom": true}')
        (legacy / "plugin_settings.json").write_text("{}")
        seed_desktop(DESKTOP / "defaults", current, self.cache)
        self.assertFalse(current.exists())
        self.assertTrue((legacy / "monitors.json").is_file())
        current.symlink_to("DankMaterialShell")
        seed_desktop(DESKTOP / "defaults", current, self.cache)
        self.assertTrue(current.is_symlink())
        self.assertEqual((legacy / "settings.json").read_text(), '{"custom": true}')

    def test_desktop_rejects_unexpected_directory_links(self):
        current = self.cache.parent / "dms"
        outside = self.cache.parent / "other"
        outside.mkdir()
        self.cli("import-settings", "--apply", stdin=self.settings())
        current.symlink_to(outside)
        with self.assertRaises(SystemExit):
            seed_desktop(DESKTOP / "defaults", current, self.cache)
        current.unlink()
        current.symlink_to("DankMaterialShell")
        (self.cache.parent / "DankMaterialShell").symlink_to(outside)
        with self.assertRaises(SystemExit):
            seed_desktop(DESKTOP / "defaults", current, self.cache)
        self.assertEqual(list(outside.iterdir()), [])

    def test_preview_apply_and_repeat(self):
        wifi = self.add("wifi")
        ssh = self.add("matrix-ssh-main", type=5, fields=None, secureNote=None,
                       sshKey={"publicKey": v.encrypt("sample", v.SymKey(b"b" * 64))})
        self.add("host-logos")
        self.add("key-tailscale", fields=self.fields(key="sample", expiry="never"))
        self.add("personal.example", type=1)
        self.add("simplelogin", folder=None)
        self.add("ssh-agent", organizationId="team")
        self.add("sudo-rules", deletedDate="yesterday")
        self.add("known-hosts", archivedDate="yesterday")
        before = copy.deepcopy(self.ciphers)
        code = self.preview()
        self.assertRegex(code, "^[0-9a-f]{16}$")
        self.assertIn("wifi -> config-wifi", self.message)
        self.assertNotIn("personal.example", self.message)
        self.assertFalse(self.cache.exists())
        self.assertFalse(self.writes)
        self.cli("organize", "--apply", code)
        self.assertCountEqual(self.writes, [wifi, ssh])
        for item_id, cipher in before.items():
            for field, value in cipher.items():
                if field not in ("name", "revisionDate"):
                    self.assertEqual(self.ciphers[item_id][field], value)
        data = json.loads(self.cache.read_text())
        self.assertEqual(data["items"]["config-wifi"]["_id"], wifi)
        self.assertEqual(data["items"]["ssh-main"]["_id"], ssh)
        self.assertEqual(self.cache.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.preview(), "")
        self.assertEqual(len(self.writes), 2)

    def mixed_vault(self):
        self.bot = self.add_login("matrix-aimodels", "bot", "bot-secret", generate="hex:64", expiry="never")
        self.host = self.add("matrix-host-mjolnir", fields=self.fields(user="neo", ip="192.0.2.1"))
        self.old_login = self.add_login("matrix-login-mjolnir", "neo", "machine-secret")
        self.site = self.add_login("gitlab.com", "me", "site-secret", folder=None,
                                   key="api-secret", host="gitlab.com", expiry="2027-09-26", generate="https://gitlab.com")
        self.loose = self.add("rsshub access key", folder=None, notes=v.encrypt("loose-secret", v.SymKey(b"b" * 64)), fields=[])

    def check_mixed_vault(self):
        items = json.loads(self.cache.read_text())["items"]
        bot = items["server-synapse-bridge-aimodels"]
        self.assertEqual((bot["key"], bot["expire"], bot["generate"], bot["_id"]),
                         ("bot-secret", "never", "hex:64", self.bot))
        self.assertNotIn("password", bot)
        self.assertEqual((items["host-mjolnir"]["password"], items["host-mjolnir"]["ip"], items["host-mjolnir"]["_id"]),
                         ("machine-secret", "192.0.2.1", self.host))
        self.assertNotIn("matrix-login-mjolnir", items)
        self.assertTrue(self.ciphers[self.old_login]["deletedDate"])
        key = items["key-gitlab"]
        self.assertEqual((key["key"], key["host"], key["expire"], key["generate"], key["folder"]),
                         ("api-secret", "gitlab.com", "2027-09-26", "https://gitlab.com", "Matrix"))
        site = items["gitlab.com"]
        self.assertEqual((site["password"], site["expire"], site["_id"]), ("site-secret", "never", self.site))
        self.assertFalse({"key", "generate", "folder"} & site.keys())
        loose = items["key-server-rsshub"]
        self.assertEqual((loose["key"], loose["expire"], loose["folder"]), ("loose-secret", "unknown", "Matrix"))
        self.assertNotIn("notes", loose)
        self.assertEqual(self.preview(), "")

    def test_secrets_become_keys_and_machine_logins_join_their_host(self):
        self.mixed_vault()
        lookups = """let v = import ./matrix/helpers/vault.nix {}; in builtins.toJSON [
            v."server-synapse-bridge-aimodels".key v."matrix-aimodels".password v."host-mjolnir".password
            v."matrix-host-mjolnir".ip v."key-gitlab".key v."key-gitlab".host v."key-gitlab".expire ]"""
        self.cli("pull")
        before = evaluate(lookups, self.cache)
        self.assertEqual(json.loads(before)[:3], ["bot-secret", "bot-secret", "machine-secret"])
        self.cli("organize", "--apply", self.preview())
        self.assertNotIn("secret", self.message)
        self.check_mixed_vault()
        self.assertEqual(evaluate(lookups, self.cache), before)

    def test_nothing_is_taken_away_before_its_copy_is_verified(self):
        self.mixed_vault()
        self.ignore = self.host
        self.cli("organize", "--apply", self.preview(), fail=True)
        self.assertNotIn(self.site, self.writes)
        self.assertNotIn(self.old_login, self.writes)
        self.ignore, self.reject = None, self.old_login
        self.cli("organize", "--apply", self.preview(), fail=True)
        self.assertNotIn("deletedDate", self.ciphers[self.old_login])
        self.reject = None
        self.cli("organize", "--apply", self.preview())
        self.check_mixed_vault()

    def test_different_copies_of_a_secret_stop_it(self):
        self.mixed_vault()
        self.add("key-gitlab", fields=self.fields(key="other", expiry="never"))
        self.cli("organize", fail=True)
        self.assertIn("key-gitlab", self.message)
        self.ciphers.clear()
        self.add("host-mjolnir", fields=self.fields(user="neo", password="other"))
        self.add_login("login-mjolnir", "neo", "machine-secret")
        self.cli("organize", fail=True)
        self.assertIn("host-mjolnir (password)", self.message)
        self.assertFalse(self.writes)

    def test_conflicts_block_every_write(self):
        for first, second in [("wifi", "wifi"), ("ssh-main", "matrix-ssh-main"), ("claude_api", "claude-api")]:
            with self.subTest(second=second):
                self.ciphers.clear()
                self.add("login-mjolnir")
                self.add(first)
                self.add(second)
                self.cli("organize", "--apply", "bad", fail=True)
                self.assertIn("duplicate", self.message)
                self.assertFalse(self.writes)

    def test_preview_and_edit_require_unchanged_revisions(self):
        item = self.add("wifi")
        code = self.preview()
        self.ciphers[item]["revisionDate"] = "newer"
        self.cli("organize", "--apply", code, fail=True)
        self.assertIn("preview has changed", self.message)
        self.stale = item
        self.cli("organize", "--apply", self.preview(), fail=True)
        self.assertIn("changed since the preview", self.message)
        self.assertFalse(self.writes)

    def test_partial_failure_then_retry(self):
        first = self.add("wifi")
        second = self.add("claude-oauth", fields=self.fields(key="sample"))
        self.reject = second
        self.cli("organize", "--apply", self.preview(), fail=True)
        self.assertEqual(self.writes, [first])
        self.assertIn("config-wifi", json.loads(self.cache.read_text())["items"])
        self.reject = None
        self.cli("organize", "--apply", self.preview())
        self.assertEqual(self.writes, [first, second])

    def test_a_success_response_is_not_verification(self):
        self.ignore = self.add("wifi")
        self.cli("organize", "--apply", self.preview(), fail=True)
        self.assertIn("changed during the rename", self.message)

    def test_no_backup_or_partial_inventory(self):
        v.write_private(v.ACCESS_FILE, {"servers": [{**self.entry, "url": v.BITWARDEN_US}]})
        self.cli("organize", fail=True)
        self.http.assert_not_called()
        v.write_private(v.ACCESS_FILE, {"servers": [self.entry]})
        self.add("wifi")
        self.add("ssh-agent", notes="invalid")
        self.cli("organize", fail=True)
        self.assertIn("could not be read", self.message)
        self.assertFalse(self.writes)

    def test_set_and_put_find_the_existing_id(self):
        item = self.add("wifi")
        self.cli("set", "config-wifi", "networks", stdin="{}")
        self.cli("organize", "--apply", self.preview())
        self.cli("put", stdin=json.dumps({"items": [{"name": "wifi", "fields": {"networks": "[]"}}]}))
        self.assertEqual(self.writes, [item] * 3)
        self.assertEqual(json.loads(self.cache.read_text())["items"]["config-wifi"]["networks"], "[]")
        self.add("wifi")
        self.cli("set", "config-wifi", "networks", stdin="{}", fail=True)
        self.assertEqual(len(self.writes), 3)

    def test_no_implicit_write_to_a_personal_item(self):
        self.add("t3code", folder=None, type=1)
        self.cli("put", stdin=json.dumps({"items": [{"name": "key-server-t3code-pairing"}]}), fail=True)
        self.assertFalse(self.writes)

    def test_mapping_and_account_lists(self):
        self.add("vaultwardenUsers", type=1)
        self.add("vaultwardenUsers", type=1)
        self.add("claude_api")
        self.add("claude-oauth")
        self.assertTrue(self.preview())
        self.assertIn("claude_api -> key-claude-api", self.message)
        self.assertIn("claude-oauth -> key-claude-oauth", self.message)
        self.assertIn("Kept vaultwardenUsers", self.message)
        self.assertTrue(all(v.PREFIXES.fullmatch(name) for name in v.MATRIX_NAMES.values()))
        self.assertFalse(any(name.startswith("matrix-") for name in v.MATRIX_NAMES.values()))
        self.assertFalse(set(v.MATRIX_NAMES.values()) & v.MATRIX_NAMES.keys())
        for old, new in v.MATRIX_NAMES.items():
            self.assertEqual(v.named_items([], old), (new, []))

    def test_nix_reads_both_generations_without_duplicating_the_cache(self):
        for old, new in (("wifi", "config-wifi"), ("config-wifi", "wifi")):
            v.write_private(v.COPY_FILE, {"version": 3, "items": {
                old: {"networks": '{"test":42}'}, "ssh-main": {"pub": "sample"}}})
            expr = f'let v = import ./matrix/helpers/vault.nix {{}}; in builtins.toJSON ' \
                   f'[ (v.json "{new}" "networks").test v."matrix-ssh-main".pub ]'
            self.assertEqual(json.loads(evaluate(expr, self.cache)), [42, "sample"])

    def test_machine_settings_before_and_after_the_rename(self):
        items = {"tailscale": {"key": "member"}, "tailscale-samsung": {"key": "guest"},
                 "ssh-main": {"key": "main"}, "ssh-host-samsung": {"key": "phone"},
                 "wifi": {"networks": '{"home":{}}'}, "sudo-rules": {"sets": '{"test":[]}'},
                 "vaultwarden-admin": {"domain": "example.invalid"}}
        expr = """
          let
            host = name: let f = import (./hosts + "/${name}/default.nix");
                         in f (builtins.mapAttrs (_: _: {}) (builtins.functionArgs f));
            laptop = host "nebuchadnezzar";
          in assert (host "logos").services.ssh.privateKey == "main";
             assert (host "mjolnir").services.vaultwarden.publicDomain == "example.invalid";
             assert laptop.programs.wifi.networks ? home && laptop.services.sudo.sets ? test;
             assert (host "osiris").programs.tailscale.authKey == "member";
             assert (host "samsung").programs.tailscale.authKey == "guest";
             assert (host "samsung").services.ssh.ownHostKey == "phone";
             "ok"
        """
        for sample in [items, {v.MATRIX_NAMES.get(k, k): value for k, value in items.items()}]:
            v.write_private(v.COPY_FILE, {"version": 3, "items": sample})
            self.assertEqual(evaluate(expr, self.cache), "ok")

    def test_importers_merge_the_old_lists_into_the_new_names(self):
        work = self.cache.parent
        (work / "known").write_text("new-host key\n")
        (work / "wifi.nmconnection").write_text("[connection]\ntype=wifi\n[wifi]\nssid=new-network\n")
        v.write_private(v.COPY_FILE, {"items": {
            "wifi": {"networks": '{"old-network":{}}'}, "known-hosts": {"hosts": '["old-host key"]'}}})
        for script, args, item, expected in [
            ("./matrix/home/ssh/known-hosts-import.nix", [work / "known", work / "managed"],
             "ssh-known_hosts", {"old-host key", "new-host key"}),
            ("./modules/system/apps/network/wifi/wifi-script.nix", ["import", work, "sample", "user"],
             "config-wifi", {"old-network", "new-network"}),
        ]:
            with self.subTest(item=item):
                body = evaluate(f"import {script} {{ pkgs.writeText = _: text: text; }}")
                argv = [script, *map(str, args), item, "networks" if "wifi" in item else "hosts"]
                env = {"MATRIX_VAULT_FILE": v.COPY_FILE, "MATRIX_VAULT_ACCESS": v.ACCESS_FILE}
                with patch.dict(os.environ, env), patch.object(sys, "argv", argv), \
                        patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as command, \
                        contextlib.redirect_stdout(io.StringIO()):
                    exec(compile(body, script, "exec"), {})
                self.assertEqual(command.call_count, 2)
                self.assertIn(item, command.call_args.args[0])
                self.assertEqual(set(json.loads(command.call_args.kwargs["input"])), expected)

    def test_shell_readers_and_generators_accept_both_names(self):
        env = {**os.environ, "MATRIX_VAULT_FILE": v.COPY_FILE}
        for stored, requested in [("ssh-main", "matrix-ssh-main"), ("matrix-ssh-main", "ssh-main")]:
            self.ciphers.clear()
            item = self.add(stored, fields=self.fields(pub="sample", generate="ed25519"))
            self.cli("pull")
            pub = subprocess.check_output(
                ["bash", "-ec", "source scripts/lib-host-data.sh; vault_ssh_field main pub"],
                cwd=ROOT, env=env, text=True)
            self.assertEqual(pub.strip(), "sample")
            self.cli("create-key", requested)
            saved = json.loads(self.cache.read_text())["items"][stored]
            self.assertEqual(saved["_id"], item)
            self.assertTrue(saved["pub"].startswith("ssh-ed25519 "))

    def saved(self, name):
        return json.loads(self.cache.read_text())["items"][name]

    def test_config_lifecycle_and_long_single_property(self):
        self.cli("config", "add", "sample", stdin='{"other":true}')
        self.cli("config", "add", "config-sample", "nested", stdin='["one"]')
        payload = ["sensitive" * 1400]
        self.cli("config", "edit", "sample", "nested", stdin=json.dumps(payload))
        result = self.saved("config-sample")
        self.assertEqual(json.loads(result["settings"]), {"other": True, "nested": payload})
        self.assertEqual(result["folder"], "Matrix")
        listed = self.cli("config", "list", "sample")
        self.assertIn("nested", listed)
        self.assertNotIn("sensitive", listed)
        self.cli("config", "remove", "sample", "nested", "--yes")
        self.assertEqual(json.loads(self.saved("config-sample")["settings"]), {"other": True})
        with patch.object(v, "ask", return_value="n"):
            self.cli("config", "remove", "sample", fail=True)
        self.assertNotIn("deletedDate", self.ciphers[result["_id"]])
        self.cli("config", "remove", "sample", "--yes")
        self.assertIn("deletedDate", self.ciphers[result["_id"]])
        self.assertNotIn("config-sample", json.loads(self.cache.read_text())["items"])

    def test_existing_services_and_wifi_notes_keep_their_names_and_fields(self):
        old = self.add("matrix-system-services", fields=self.fields(
            settings='{"roomIds":["!sample"],"calendar":"private"}', notesField="preserved"))
        wifi = self.add("wifi", fields=self.fields(networks='{"a":{}}'))
        self.cli("config", "edit", "services", "roomIds", stdin='["!sample","!other"]')
        self.cli("config", "edit", "config-wifi", "--field", "networks", stdin='{"a":{},"b":{}}')
        self.assertEqual(self.writes, [old, wifi])
        self.assertIn("stored as matrix-system-services", self.cli("config", "list"))
        self.assertEqual(self.saved("matrix-system-services")["notesField"], "preserved")
        shared = evaluate('builtins.toJSON (import ./matrix/helpers/private-settings.nix {}).services', self.cache)
        self.assertEqual(json.loads(shared), {"roomIds": ["!sample", "!other"], "calendar": "private"})
        self.assertIn("b", json.loads(self.saved("wifi")["networks"]))
        for invalid in ('{}', '["!sample:example.invalid"]', '["Photos"]'):
            self.cli("config", "edit", "services", "roomIds", stdin=invalid, fail=True)
        self.cli("config", "edit", "services", "roomIds", stdin='["!sample", "!other"]')
        self.cli("config", "remove", "wifi", "--field", "networks", "--yes", fail=True)
        self.assertEqual(self.writes, [old, wifi])

    def test_invalid_settings_conflicts_and_stale_edits_stop(self):
        item = self.add("config-sample", fields=self.fields(settings='{"enabled":true}'))
        for invalid in ["{secret", "null", '{"enabled":1,"enabled":2}', '{"bad": NaN}']:
            self.cli("config", "edit", "sample", stdin=invalid, fail=True)
            self.assertNotIn("secret", self.message)
        self.cli("config", "add", "sample", stdin="{}", fail=True)
        self.cli("config", "edit", "missing", stdin="{}", fail=True)
        self.cli("config", "remove", "sample", "missing", "--yes", fail=True)
        self.stale = item
        self.cli("config", "edit", "sample", stdin="{}", fail=True)
        self.ciphers[item]["revisionDate"] = "another revision"
        self.cli("config", "remove", "sample", "--yes", fail=True)
        self.assertFalse(self.writes)

    def test_config_opens_only_the_selected_json_in_vim_and_cleans_up(self):
        self.add("config-services", fields=self.fields(settings='{"feedGroups":{},"token":"hidden sample"}'))
        self.add("config-wifi", fields=self.fields(networks='{"one":{}}'))
        feeds = {"news": {"sample": "https://example.invalid/feed"}}

        def vim(argv, check):
            self.assertTrue(check)
            self.assertEqual(argv[:-1], ["vim", "-n", "-i", "NONE", "-c", "set nobackup nowritebackup noundofile"])
            self.edited = Path(argv[-1])
            self.assertEqual(self.edited.stat().st_mode & 0o777, 0o600)
            self.assertEqual(self.edited.read_text(), json.dumps(before, indent=2) + "\n")
            self.edited.write_text(json.dumps(after))

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        with patch.dict(os.environ, XDG_RUNTIME_DIR=str(self.cache.parent), VISUAL="nvim", EDITOR="nano"), \
                patch("subprocess.run", side_effect=vim), patch.object(io, "StringIO", Terminal):
            for args, before, after in [
                (("add", "sample"), {}, {"flag": False}),
                (("edit", "sample", "flag"), False, True),
                (("add", "sample", "count"), None, 1),
                (("edit", "sample"), {"flag": True, "count": 1}, {"flag": True}),
                (("edit", "services", "feedGroups"), {}, feeds),
                (("edit", "wifi", "--field", "networks"), {"one": {}}, {"two": {}}),
            ]:
                with self.subTest(args=args):
                    self.cli("config", *args)
                    self.assertFalse(self.edited.exists())
        self.assertEqual(json.loads(self.saved("config-sample")["settings"]), {"flag": True})
        self.assertEqual(json.loads(self.saved("config-services")["settings"]),
                         {"feedGroups": feeds, "token": "hidden sample"})
        self.assertEqual(json.loads(self.saved("config-wifi")["networks"]), {"two": {}})

    def test_dynamic_keys_without_expiry_and_with_legacy_names(self):
        self.add("matrix-key-tailscale", fields=self.fields(key="secret", generate="https://example.invalid/token"))
        self.add("key-without-metadata", fields=self.fields(key="secret"))
        self.add("key-test", fields=self.fields(generate="hex:28"))
        self.add("private.example", fields=self.fields(password="secret"))
        self.add("key-archived", archivedDate="yesterday")
        self.cli("pull")
        result = self.cli("create-key", "list")
        self.assertEqual(self.cli("create-key"), result)
        for name in ("key-tailscale", "website", "key-without-metadata", "manual", "hex:28"):
            self.assertIn(name, result)
        for private in ("private.example", "secret", "archived", "example.invalid"):
            self.assertNotIn(private, result)
        self.cli("create-key", "tailscale", stdin="new-value\n")
        self.assertIn("https://example.invalid/token", self.message)
        self.assertNotIn("new-value", self.message)
        self.assertEqual(self.saved("matrix-key-tailscale")["key"], "new-value")
        self.cli("create-key", "key-without-metadata", stdin="replacement")
        self.assertEqual(self.saved("key-without-metadata")["key"], "replacement")

    def test_key_lifecycle_and_metadata_only_edit(self):
        self.cli("key", "add", "sample", "--generate", "hex:46", "--expiry", "2035-08-02")
        sample = self.saved("key-sample")
        self.assertRegex(sample["key"], "^[0-9a-f]{46}$")
        self.assertNotIn(sample["key"], self.message)
        self.cli("key", "edit", "sample", "--generate", "base64url:51")
        self.assertEqual(self.saved("key-sample")["key"], sample["key"])
        self.cli("create-key", "sample")
        refreshed = self.saved("key-sample")
        self.assertRegex(refreshed["key"], "^[a-zA-Z0-9_-]{51}$")
        self.assertEqual(refreshed["expire"], "2035-08-02")
        self.assertEqual(refreshed["_id"], sample["_id"])
        self.cli("key", "edit", "key-sample", stdin="new-value")
        self.assertEqual(self.saved("key-sample")["key"], "new-value")
        self.cli("key", "remove", "sample", "--yes")
        self.assertIn("deletedDate", self.ciphers[sample["_id"]])

    def test_deezer_login_and_dedicated_key(self):
        for legacy in (True, False):
            self.ciphers.clear()
            name = "deezer.android.app" if legacy else "key-deezer"
            if legacy:
                self.add_login(name, "test", "unchanged", folder=None, key="previous")
            else:
                self.add(name, fields=self.fields(key="previous"))
            self.cli("pull")
            self.assertIn("key-deezer", self.cli("create-key", "list"))
            self.cli("create-key", "deezer", stdin="updated")
            self.assertIn("arl cookie", self.message)
            self.assertIn("https://www.deezer.com/", self.message)
            self.assertNotIn("updated", self.message)
            self.assertEqual(self.saved(name)["key"], "updated")
            if legacy:
                self.assertEqual(self.saved(name)["password"], "unchanged")
                self.cli("key", "remove", "deezer", "--yes", fail=True)
            self.assertEqual(evaluate('(import ./matrix/helpers/vault.nix {})."key-deezer".key', self.cache), "updated")

    def test_bad_generators_empty_and_duplicate_names_leave_data_alone(self):
        self.add("key-unknown", fields=self.fields(key="sample", generate="shell:example"))
        self.add("key-loop", fields=self.fields(generate="matrix vault create-key loop"))
        self.add("key-example", fields=self.fields(generate="https://example.invalid/"))
        self.add("key-tailscale")
        self.add("tailscale")
        for name in ("unknown", "loop", "example", "missing", "tailscale"):
            self.cli("create-key", name, fail=True)
        for bad in ("hex:no", "rsa:123", "alnum:999999", "https://user:password@example.invalid"):
            self.cli("key", "add", "demo", "--generate", bad, fail=True)
        self.cli("key", "add", "demo", "--expiry", "bad", stdin="secret", fail=True)
        self.assertFalse(self.writes)

    def test_note_fields_and_ignored_writes(self):
        self.cli("item", "add", "service-demo", "key", stdin="original")
        self.cli("item", "edit", "service-demo", "host", stdin="example.invalid")
        note = self.saved("service-demo")
        self.assertEqual(note["key"], "original")
        self.assertEqual(note["host"], "example.invalid")
        self.ignore = note["_id"]
        self.cli("item", "edit", "service-demo", "key", stdin="other", fail=True)
        self.assertIn("verify", self.message)
        self.ignore = None
        self.cli("item", "remove", "service-demo", "--yes")
        self.assertIn("deletedDate", self.ciphers[note["_id"]])

    def test_renew_accepts_manual_keys_and_keeps_unrelated_login_fields(self):
        self.add_login("key-sample", "owner", "keep", key="a" * 9500, generate="manual")
        with patch.dict(os.environ, NX_VAULT_YES="1", NX_VAULT_NEW_VALUE="fresh", NX_VAULT_NEW_EXPIRE="never"):
            self.cli("renew", "key-sample")
            self.cli("key", "remove", "sample", fail=True)
        note = self.saved("key-sample")
        self.assertEqual((note["key"], note["password"], len(self.writes)), ("fresh", "keep", 1))

    def test_stale_values_and_failed_maker_writes_are_detected(self):
        item = self.add("key-demo", fields=self.fields(key="before", generate="hex:42"))
        self.stale = item
        self.cli("create-key", "demo", fail=True)
        self.assertFalse(self.writes)
        self.stale, self.ignore = None, item
        maker = self.cache.with_name("maker.json")
        maker.write_text(json.dumps({"demo": {"program": "/fake/demo", "description": "Test"}}))
        with patch.dict(os.environ, MATRIX_VAULT_KEY_MAKERS=str(maker)), patch("subprocess.run") as run:
            run.return_value.stdout = b'{"items":[{"name":"key-demo","fields":{"key":"ignored"}}]}'
            self.cli("create-key", "demo", fail=True)
            self.assertIn("Could not verify", self.message)
            self.assertNotIn("ignored", self.message)

    def test_full_key_names_custom_methods_and_legacy_explicit_renewal(self):
        self.add("key-server-sample", fields=self.fields(generate="hex:32"))
        self.add("key-custom", folder=None, fields=self.fields(generate="uuid"))
        self.add_login("personal.example", "sample", "old", folder=None, generate="password:26")
        self.cli("create-key", "server-sample")
        self.assertRegex(self.saved("key-server-sample")["key"], "^[0-9a-f]{32}$")
        self.cli("create-key", "key-custom")
        self.assertEqual(len(self.saved("key-custom")["key"]), 36)
        self.cli("create-key", "personal.example")
        self.assertEqual(len(self.saved("personal.example")["password"]), 26)
        self.assertNotIn("personal.example", self.cli("create-key", "list"))

    def test_installed_maker_and_stored_reference(self):
        makers = self.cache.with_name("makers.json")
        makers.write_text(json.dumps({"example": {"program": "/fake/example", "description": "Example maker"}}))
        self.add("key-example", fields=self.fields(key="old", generate="matrix vault create-key example"))
        self.cli("pull")
        with patch.dict(os.environ, MATRIX_VAULT_KEY_MAKERS=str(makers)), patch("subprocess.run") as run:
            self.assertIn("Example maker", self.cli("create-key", "list"))
            run.return_value.stdout = b'{"items":[{"name":"key-example","fields":{"key":"fresh"}}]}'
            self.cli("create-key", "key-example", "--option")
            self.assertEqual(run.call_args.args[0], ["/fake/example", "--option"])
            self.assertEqual(self.saved("key-example")["key"], "fresh")
            run.return_value.stdout = b'{"items":[]}'
            self.cli("create-key", "example")
            run.return_value.stdout = b"not JSON"
            self.cli("create-key", "example", fail=True)
            self.assertEqual(len(self.writes), 1)

    def test_wrapper_lists_makers_and_waits_for_hidden_input(self):
        makers = self.cache.with_name("makers.json")
        makers.write_text('{"demo":{"program":"/fake/example","description":"Demo maker"}}')
        dispatcher = evaluate("import ./matrix/helpers/printer-helper-lib.nix {}") + evaluate(
            "import ./matrix/system/nx-vault/matrix-vault-script.nix {}")
        client = self.cache.with_name("nx-vault")
        client.write_text(f"#!{sys.executable} -I\n" + """
import runpy
suite = runpy.run_path("tests/nx-vault-names-test.py")
fixture = suite["VaultNames"]()
fixture.setUp()
try:
    fixture.add("key-demo-site", fields=fixture.fields(generate="https://example.invalid/replace"))
    fixture.cli("pull")
    status = suite["v"].main()
    if fixture.writes:
        assert fixture.saved("key-demo-site")["key"] == "private-input"
finally:
    fixture.doCleanups()
raise SystemExit(status)
""")
        client.chmod(0o700)
        env = {**os.environ, "NX_VAULT": str(client), "KEY_MAKERS_JSON": str(makers)}
        env.pop("NX_VAULT_NEW_VALUE", None)
        command = ["bash", "-euc", dispatcher, "matrix-vault", "create-key"]
        listing = subprocess.check_output(command + ["list"], cwd=ROOT, env=env, text=True)
        self.assertIn("Demo maker", listing)
        self.assertIn("key-demo-site", listing)
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        with subprocess.Popen(command + ["demo-site"], cwd=ROOT, env=env, stdin=slave, stdout=slave, stderr=slave,
                              start_new_session=True) as proc:
            output = b""
            try:
                while b"(hidden)" not in output:
                    self.assertTrue(select.select([master], [], [], 5)[0], "Missing key prompt")
                    output += os.read(master, 4096)
                self.assertIn(b"https://example.invalid/replace", output)
                self.assertIsNone(proc.poll())
                os.write(master, b"private-input\n")
                self.assertEqual(proc.wait(timeout=5), 0)
                while select.select([master], [], [], 0)[0]:
                    output += os.read(master, 4096)
            finally:
                if proc.poll() is None:
                    proc.kill()
        self.assertNotIn(b"private-input", output)
        self.assertIn(b"Verified key-demo-site", output)


if __name__ == "__main__":
    unittest.main()
