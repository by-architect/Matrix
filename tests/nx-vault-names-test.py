"""Offline tests for Matrix vault names. Run with pmc limited python3 -I tests/nx-vault-names-test.py."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import runpy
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
            phone = host "logos";
            private = import ./matrix/helpers/private-settings.nix {};
          in assert private.gitUser == {name="reader"; email="reader@example.org";};
             assert server.nextcloud.users.owner.password == "test";
             assert server.nextcloud.users.guest.storageRoot == "/mnt/sample";
             assert server.synapse.bridges.postmoogle.fetch.accounts.work.address == "reader@example.org";
             assert server.assistant.reminders.calendars == ["work"];
             assert phone.android.playstore.tokenFile == "test";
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
        makers = self.cache.with_name("makers.json")
        makers.write_text("{}")
        dispatcher = evaluate("import ./matrix/system/nx-vault/matrix-vault-script.nix {}")
        shim = """
            help_wanted() { return 1; }
            sample_vault() { printf '%s %s' "$1" "$2"; }
            NX_VAULT=sample_vault
        """
        env = {**os.environ, "MATRIX_VAULT_FILE": v.COPY_FILE, "VAULT_COPY": v.COPY_FILE,
               "KEY_MAKERS_JSON": str(makers)}
        for stored, requested in [("ssh-main", "matrix-ssh-main"), ("matrix-ssh-main", "ssh-main")]:
            v.write_private(v.COPY_FILE, {"items": {stored: {"pub": "sample"}},
                                          "expiries": [{"name": stored, "generate": "ed25519"}]})
            pub = subprocess.check_output(
                ["bash", "-ec", "source scripts/lib-host-data.sh; vault_ssh_field main pub"],
                cwd=ROOT, env=env, text=True)
            self.assertEqual(pub.strip(), "sample")
            command = subprocess.check_output(
                ["bash", "-ec", shim + dispatcher, "matrix-vault", "create-key", requested],
                cwd=ROOT, env=env, text=True)
            self.assertEqual(command, f"renew {requested}")


if __name__ == "__main__":
    unittest.main()
