"""Offline tests for Matrix vault names. Run with pmc limited python3 -I tests/nx-vault-names-test.py."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import runpy
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


CHECKOUT = Path(__file__).resolve().parents[1]


def legacy_checkout(root):
    # Exercise the old importer in an isolated tree. Never put test machines
    # in the flake's inventory or depend on Git history for the source files.
    shutil.copyfile(CHECKOUT / "flake.lock", root / "flake.lock")
    for folder in ("matrix", "modules", "profiles", "scripts"):
        shutil.copytree(CHECKOUT / folder, root / folder, symlinks=True)
    for name, sample in {"logos": "phone", "samsung": "guest", "nebuchadnezzar": "laptop",
                         "mjolnir": "server", "osiris": "public"}.items():
        directory = root / "hosts" / name
        directory.mkdir(parents=True)
        shutil.copyfile(CHECKOUT / f"tests/legacy/{sample}.nix", directory / "default.nix")
    return root


_work = tempfile.TemporaryDirectory()
ROOT = legacy_checkout(Path(_work.name))
SERVER = "https://vault.example.invalid"
TOOL = "./matrix/system/nx-vault/vault-script.nix"


def evaluate(expr, cache=None):
    return subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--raw", "-E", expr],
        cwd=ROOT, env={**os.environ, "MATRIX_VAULT_FILE": str(cache or "/nonexistent"),
                       "MATRIX_VAULT_ACCESS": "/nonexistent"}, text=True)


v = types.ModuleType("vault")
exec(compile(evaluate(f"import {TOOL} {{ hostConfig = true; }}"), TOOL, "exec"), v.__dict__)


migration = runpy.run_path(str(ROOT / "scripts/migrate-hosts.py"))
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
        self.cli("renew", "key-deezer", fail=True)
        self.http.assert_not_called()
        v.write_private(v.ACCESS_FILE, {"servers": [self.entry]})
        self.add("wifi")
        self.add("ssh-agent", notes="invalid")
        self.cli("organize", fail=True)
        self.assertIn("could not be read", self.message)
        self.cli("renew", "key-deezer", fail=True)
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

    def config(self, *args, stdin="", fail=False, repo=ROOT):
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, MATRIX_CONFIG_REPO=str(repo), XDG_RUNTIME_DIR=str(self.cache.parent),
                        MATRIX_VAULT_ACCESS=v.ACCESS_FILE, MATRIX_VAULT_FILE=v.COPY_FILE), \
                patch.object(sys, "argv", ["matrix config", *args]), patch.object(sys, "stdin", io.StringIO(stdin)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = v.config_main()
        self.message = out.getvalue() + err.getvalue()
        self.assertEqual(code, int(fail), self.message)
        self.assertNotIn("hidden sample", self.message)

    def test_launcher_location_defaults_in_new_and_saved_modules(self):
        doc = {"version": 2, "hostNix": "{ ... }: { }", "host": {}, "user": {"name": "example"},
               "machine": {"system": "android", "architecture": "aarch64"}, "modules": {}}
        item = self.add("host-logos", fields=self.fields(user="example", settings=json.dumps(doc)))
        city = dict(name="Istanbul", latitude=41.01, longitude=28.98, timeZone="Europe/Istanbul")

        def preview():
            with patch.object(v, "edit_config", return_value=None) as edit:
                self.config("logos", "omalauncher/logos")
            return v.ConfigText(edit.call_args.args[0])

        self.assertEqual(preview().data["options"]["programs"]["omalauncher"]["homeLocation"], city)
        self.config("logos", "omalauncher/logos", stdin=json.dumps({
            "enabled": True, "options": {"programs": {"omalauncher": {"homeLocation": {"latitude": None}}}}}))
        saved = preview()
        self.assertEqual(saved.data["options"]["programs"]["omalauncher"]["homeLocation"], dict(city, latitude=None))
        self.assertIn("/* Default 41.01 */", saved.text)
        with patch.object(v, "edit_config", side_effect=lambda text: text.replace('"Istanbul"', '"İstanbul"')):
            self.config("logos", "omalauncher/logos")
        settings = v.open_item(self.ciphers[item], self.key, {})["settings"]
        self.assertNotIn("/* Default", settings)
        spec = v.ConfigText(settings).data["modules"]["modules/android/apps/omalauncher/logos.nix"]
        self.assertEqual(spec["options"]["programs"]["omalauncher"]["homeLocation"],
                         dict(city, name="İstanbul", latitude=None))

    def test_launcher_and_helper_on_already_migrated_hosts(self):
        for name, system in (("nebuchadnezzar", "nixos"), ("logos", "android")):
            modules = {} if system == "nixos" else {
                "modules/android/apps/kvaesitso": {"enabled": True, "options": {}}
            }
            doc = {"version": 2, "hostNix": "{ ... }: { }", "host": {}, "user": {"name": "example"},
                   "machine": {"system": system, "architecture": "aarch64" if modules else "x86_64"},
                   "modules": modules}
            if system == "android":
                doc["machine"]["access"] = ["nebuchadnezzar"]
            self.add("host-" + name, fields=self.fields(
                user="example", ip="192.0.2.5" if system == "android" else "192.0.2.6",
                hostKeyPub="ssh-ed25519 EXAMPLE", settings=json.dumps(doc)))
        self.cli("pull")
        helper = {"enabled": True, "options": {"matrix": {"systemHelper": {"androidUi": ["logos"]}}}}
        self.config("nebuchadnezzar", "system-helper", stdin=json.dumps(helper))
        cards = ['Text { text: "My clock" }', 'Text { text: "Notes" }']
        location = dict(name="Ankara", latitude=39.93, longitude=32.86, timeZone="Europe/Istanbul")
        self.config("logos", "omalauncher/logos", stdin=json.dumps({
            "enabled": True, "options": {"programs": {"omalauncher": {"homeCards": cards, "homeLocation": location}}}}))
        writes = list(self.writes)
        for name in ("nebuchadnezzar", "logos"):
            with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST=name, MATRIX_CONFIG_REPO=str(ROOT)):
                self.cli("pull")
                self.cli("pull")
        self.assertEqual(self.writes, writes)
        expr = """let
          lib = import <nixpkgs/lib>;
          module = hostName: system: import ./matrix/helpers/configured-host.nix {
            inherit lib hostName system;
          };
          laptop = module "nebuchadnezzar" "nixos" {};
          old = "de.mm20.launcher2.release";
          phone = (lib.evalModules {
            specialArgs.pkgs = {
              fdroid.de.mm20.launcher2.release = old;
              fdroid.app.rufin.rufin = "app.rufin.rufin";
              byarchitect.com.byarchitect.linkstow = "com.byarchitect.linkstow";
              openssh = "/ssh";
              tzdata = "/tzdata";
              python3 = { outPath = "/python"; pkgs = {
                aiohttp = "aiohttp"; cryptography = "cryptography";
                makePythonPath = modules: lib.concatStringsSep ":" modules;
              }; };
              writeText = name: text: assert text != ""; "/test/" + name;
            };
            modules = [ (module "logos" "android") {
              options.matrix.machine = lib.mkOption { type = lib.types.attrs; };
              options.networking.hostName = lib.mkOption { default = "logos"; };
              options.users.users.example.home = lib.mkOption { default = "/home/example"; };
              options.environment = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
              options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
              options.services.caldav = lib.mkOption { default = {
                enable = true;
                accounts.nextcloud = {
                  url = "https://example.invalid/remote.php/dav";
                  userName = "example";
                  passwordFile = "/private/sample";
                };
              }; };
              options.android = {
                packages = lib.mkOption { type = lib.types.attrsOf (lib.types.listOf lib.types.anything); };
                apps = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
                repos = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
                settings = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
              };
            } ];
          }).config;
        in assert laptop.matrix.systemHelper.androidUi == [ "logos" ];
           assert lib.sort builtins.lessThan phone.android.packages.fdroid == [ "app.rufin.rufin" old ];
           assert phone.android.packages.byarchitect == [ "com.byarchitect.linkstow" ];
           assert phone.android.apps.${old}.defaultFor == [];
           assert phone.android.apps."dev.omalauncher".defaultFor == [ "home" ];
           assert phone.environment.etc."omalauncher/widgets/logos.owl".text != "";
           assert let apps = phone.environment.etc."omalauncher/widgets/logos-apps.owl".text; in
             lib.hasInfix ''Text { text: "My clock" }'' apps && lib.hasInfix ''Text { text: "Notes" }'' apps
             && !(lib.hasInfix "@HOME_CARDS@" apps);
           assert !(lib.hasInfix "My clock" phone.environment.etc."omalauncher/widgets/logos-matrix.owl".text);
           assert phone.environment.etc."omalauncher/style/style.toml".text != "";
           assert phone.environment.etc."omalauncher/home/layout.toml".text != "";
           assert phone.android.apps."dev.omalauncher".permissions == {
             contacts = true; phone = true; microphone = false; callLogs = false;
           };
           assert phone.systemd.services.logos-tasks.serviceConfig.DynamicUser;
           assert phone.systemd.services.logos-calls.serviceConfig.DynamicUser;
           assert !(phone.systemd.services.logos-calls.serviceConfig ? LoadCredential);
           assert phone.systemd.services.logos-dial.serviceConfig.ExecStart == "/python/bin/python3 -I -B /etc/logos-tasks/dial.py";
           assert lib.hasPrefix "app " phone.environment.etc."omalauncher/widgets/logos-search.owl".text;
           assert lib.hasPrefix "face " phone.environment.etc."omalauncher/widgets/logos-entry.owl".text;
           assert phone.systemd.services.logos-control.serviceConfig.StateDirectory == "logos-control";
           assert phone.systemd.services.logos-control.serviceConfig.StateDirectoryMode == "0700";
           assert phone.environment.etc."omalauncher/widgets/logos-matrix.owl".text != "";
           assert phone.systemd.services.logos-hub.serviceConfig.DynamicUser;
           assert let daily = builtins.fromJSON phone.environment.etc."logos-tasks/today.json".text; in
             daily.location.name == "Ankara" && daily.location.latitude == 39.93 && daily.location.longitude == 32.86
             && daily.location.timeZone == "Europe/Istanbul" && daily.zones == "/tzdata/share/zoneinfo";
           assert phone.environment.etc."logos-tasks/today.py".text != "";
           assert phone.systemd.services.logos-fleet.serviceConfig.User == "example";
           assert lib.hasInfix "launch.py" phone.environment.interactiveShellInit;
           assert lib.hasInfix "SSH_CONNECTION" phone.environment.interactiveShellInit;
           assert let settings = builtins.fromJSON phone.environment.etc."logos-tasks/peers.json".text; in
             builtins.attrNames settings.peers == [ "nebuchadnezzar" ]
             && settings.peers.nebuchadnezzar.trusted
             && settings.key == "/home/example/.ssh/id_rsa"
             && !(settings.peers.nebuchadnezzar ? keyPair);
           assert lib.hasInfix "nebuchadnezzar ssh-ed25519 EXAMPLE" phone.environment.etc."logos-tasks/known_hosts".text;
           assert !(phone.systemd.services.logos-hub.serviceConfig ? LoadCredential);
           assert phone.environment.etc."logos-tasks/agenda.py".text != "";
           assert lib.hasInfix "dev.nixup.manager/.terminal.TerminalActivity" phone.environment.etc."logos-tasks/launch.py".text;
           assert lib.all (file: phone.environment.etc."logos-tasks/${file}.py".text != "") [ "dial" "calls" "pairing" ];
           assert phone.systemd.services.logos-home.serviceConfig.ExecStart == "/python/bin/python3 -I -B /etc/logos-tasks/home.py";
           assert !(lib.hasInfix "/private/sample" (builtins.toJSON phone.environment.etc));
           assert lib.hasInfix "aiohttp:cryptography" phone.environment.etc."logos-tasks/bridge.py".text;
           "ok" """
        self.assertEqual(evaluate(expr, self.cache), "ok")

    def test_config_browses_pulled_jsonc_offline_and_rejects_stale_saves(self):
        source = '''{
          // Keep the original source
          "host": {}, "user": {"name": "example"}, "machine": {}, "modules": {},
        }'''
        item = self.add("matrix-host-samsung", fields=self.fields(settings=source))
        self.add_login("login-samsung", "example", "hidden sample")
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="samsung", MATRIX_CONFIG_REPO=str(ROOT)):
            self.cli("pull")
        self.assertNotIn("// Keep", self.saved("matrix-host-samsung")["settings"])
        self.http.reset_mock()
        with patch.object(v, "edit_config", return_value=None) as edit:
            self.config("samsung")
            preview = edit.call_args.args[0]
            self.assertIn("// Keep the original source", preview)
            self.assertIn('"host-samsung"', preview)
            self.assertNotIn("hidden sample", preview)
            self.config("samsung", "daily-reboot")
            with patch.object(v, "pick_config", return_value=None):
                self.config("samsung", "--pick")
        self.http.assert_not_called()
        self.ciphers[item]["revisionDate"] = "changed"
        self.config("samsung", "main/host", stdin="{ ... }: {}", fail=True)
        self.assertIn("matrix vault pull", self.message)
        self.assertFalse(self.writes)

    def test_config_refreshes_missing_old_or_backup_copies_once(self):
        source = '// Original\n{"host": {}, "user": {"name": "example"}, "machine": {}, "modules": {}}'
        self.add("host-samsung", fields=self.fields(settings=source))
        with patch.object(v, "edit_config", return_value=None) as edit:
            for mode in ("missing", "old", "backup", "incomplete"):
                with self.subTest(mode=mode):
                    if mode != "missing":
                        data = json.loads(self.cache.read_text())
                        if mode == "old":
                            del data["hostJSONC"]
                        elif mode == "backup":
                            data["server"] = "https://backup.example.invalid"
                        else:
                            data["left"]["unreadable"] = 1
                        v.write_private(v.COPY_FILE, data)
                    self.http.reset_mock()
                    self.config("samsung")
                    self.assertIn("// Original", edit.call_args.args[0])
                    self.assertEqual(self.http.call_count, 2)  # login and sync
                    self.http.reset_mock()
                    self.config("samsung")
                    self.http.assert_not_called()
        self.assertFalse(self.writes)

    def test_config_pick_selects_only_compatible_paths_and_can_cancel(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="example", password="hidden sample"))
        run = subprocess.run
        choices = iter([None, "main/matrix", "main/host", "modules/home-manager/apps/glab", "../bad"])

        def picker(argv, **kwargs):
            if argv[0] != "fzf":
                return run(argv, **kwargs)
            menu = kwargs["input"].splitlines()
            self.assertEqual(menu[:2], ["main/host", "main/matrix"])
            self.assertIn("modules/home-manager/apps/glab", menu)
            self.assertIn("modules/server/ntfy", menu)
            self.assertNotIn("modules/android/apps/amaze", menu)
            self.assertNotIn("hidden sample", kwargs["input"])
            path = next(choices)
            return subprocess.CompletedProcess(argv, 0 if path else 130, path or "")

        with patch("subprocess.run", side_effect=picker), patch.object(v, "edit_config", return_value=None) as edit:
            self.config("nebuchadnezzar", "--pick")
            edit.assert_not_called()
            self.config("nebuchadnezzar", "--pick")
            self.assertEqual(set(json.loads(edit.call_args.args[0])), {"enabled", "host", "user", "machine"})
            self.config("nebuchadnezzar", "--pick")
            self.assertEqual(edit.call_args.args[1], "nix")
            self.config("nebuchadnezzar", "--pick")
            self.assertIn("glab", v.ConfigText(edit.call_args.args[0]).data["options"]["programs"])
            self.config("nebuchadnezzar", "--pick", fail=True)
            self.assertEqual(edit.call_count, 3)
        self.assertFalse(self.writes)

    def test_config_previews_saved_options_without_pinning_inherited_values(self):
        security = "matrix/system/security-manager"
        zsh = "matrix/home/zsh"
        earlyoom = "modules/system/apps/earlyoom"
        source = '''{
          "version": 2, "host": {}, "user": {"name": "example"},
          "machine": {"system": "nixos", "architecture": "x86_64"},
          "hostNix": "{ ... }: { services.security-manager.bootBackfill = 33; home-manager.users.example.programs.zsh.machines.peer.hostName = \\"peer\\"; }",
          "modules": {
            "matrix/system/security-manager": {"enabled": true, "options": {
              "services": {"security-manager": {
                "bootBackfill": /* inherit */ null, "watchers": [],
                "protonAutoConnect": false, "proton-key-vault": null,
                "networkScanInterval": "17min", "obsolete": 1,
              }}
            }},
            "matrix/home/zsh": {"enabled": true, "options": {"programs":{"zsh":{"machines":null}}}},
            "modules/system/apps/earlyoom": {"enabled":false,"options":{}}
          }
        }'''
        item = self.add("host-example", fields=self.fields(settings=source))
        self.add("key-wireguard-proton-main_free", fields=self.fields(key="hidden sample"))
        with patch.object(v, "edit_config", return_value=None) as edit:
            self.config("example", "system/security-manager")
            preview = edit.call_args.args[0]
            self.assertIn("/* inherit */ null /* Default 10 */", preview)
            self.assertIn("key-wireguard-proton-main_free", preview)
            self.assertIn("Removed option", preview)
            self.assertNotIn("hidden sample", preview)
            self.assertNotIn("peer", preview)
            opts = v.ConfigText(preview).data["options"]["services"]["security-manager"]
            self.assertIsNone(opts["bootBackfill"])
            self.assertEqual(opts["watchers"], [])
            self.assertIs(opts["protonAutoConnect"], False)
            self.assertEqual(opts["retryDelay"], "10s")
            self.assertEqual(opts["networkScanInterval"], "17min")
            self.config("example", "zsh")
            self.assertIn("Default {}. Machines used for ssh-", edit.call_args.args[0])
            self.config("example", "ghostty")
            self.assertIn("no editable options", edit.call_args.args[0])
            with patch.object(v, "pick_config", return_value=earlyoom):
                self.config("example", "--pick")
            spec = v.ConfigText(edit.call_args.args[0]).data
            self.assertFalse(spec["enabled"])
            self.assertEqual(spec["options"]["programs"]["earlyoom"]["freeMemThreshold"], 15)
        with patch.object(v, "edit_config", side_effect=lambda text: text):
            self.config("example", security)
        self.assertFalse(self.writes)
        with patch.object(v, "edit_config", side_effect=lambda text: text.replace("17min", "19min")):
            self.config("example", security)
            self.config("example", security)
        self.assertEqual(self.writes, [item])
        saved = v.open_item(self.ciphers[item], self.key, {})["settings"]
        self.assertIn("/* inherit */ null", saved)
        self.assertNotIn("/* Default", saved)
        self.assertNotIn("// matrix/system", saved)
        for path in (earlyoom, zsh):
            self.assertEqual(v.ConfigText(saved).module(path), v.ConfigText(source).module(path))
        result = evaluate("""let
          lib = import <nixpkgs/lib>;
          host = import ./matrix/helpers/configured-host.nix { inherit lib; hostName = "example"; system = "nixos"; };
          body = host {};
          cfg = body.services.security-manager;
        in builtins.toJSON [cfg.bootBackfill cfg.networkScanInterval cfg.watchers cfg.protonAutoConnect
          body.home-manager.users.example.programs.zsh.machines.peer.hostName]""", self.cache)
        self.assertEqual(json.loads(result), [33, "19min", [], False, "peer"])

    def test_config_nvim_edits_many_buffers_in_one_verified_write(self):
        source = """{
          "version": 2, "hostNix": "{ ... }: { }", "enabled": true,
          "host": {"adbKey-vault": null}, "user": {"name": "example"},
          "machine": {"system": "nixos", "architecture": "x86_64"},
          "modules": {
            "modules/home-manager/apps/glab": {
              // Keep the comment
              "enabled": true, "options": {"programs": {"glab": {"token-vault": "key-example"}}}
            },
            "modules/system/apps/earlyoom": {"enabled":false,"options":{}}
          }
        }"""
        item = self.add("matrix-host-nebuchadnezzar", fields=self.fields(settings=source))
        self.add("key-example", fields=self.fields(key="hidden sample"))
        self.cli("pull")
        self.http.reset_mock()
        run = subprocess.run
        sessions = []

        def nvim(argv, **kwargs):
            if argv[0] != "nvim":
                return run(argv, **kwargs)
            self.http.assert_not_called()
            root = Path(kwargs["cwd"])
            sessions.append(root)
            self.assertEqual(root.stat().st_mode & 0o777, 0o700)
            index = (root / "Matrix").read_text()
            self.assertIn("[on]   modules/home-manager/apps/glab.jsonc", index)
            self.assertIn("[off]  modules/system/apps/earlyoom.jsonc", index)
            self.assertIn("[new]  modules/server/ntfy.jsonc", index)
            self.assertNotIn("modules/android/apps/amaze", index)
            for file in root.rglob("*"):
                if file.is_file():
                    self.assertEqual(file.stat().st_mode & 0o777, 0o600)
                    self.assertNotIn("hidden sample", file.read_text())
            self.assertNotIn("modules", json.loads((root / "main/matrix.jsonc").read_text()))
            self.assertIn('"freeMemThreshold": 15', (root / "modules/system/apps/earlyoom.jsonc").read_text())
            self.assertEqual(v.ConfigText((root / "modules/server/ntfy.jsonc").read_text()).data
                             ["options"]["services"]["ntfy"]["port"], 8018)
            # Run the packaged mappings and save real buffers, including
            # unsaved edits kept while navigating back to the index.
            (root / "test.lua").write_text(r'''
              local api = vim.api
              local index = api.nvim_get_current_buf()
              local function press(keys)
                api.nvim_feedkeys(vim.keycode(keys), "mx", false)
              end
              local function open(path, ft)
                assert(not vim.bo.modifiable)
                assert(vim.fn.search(path .. "$") > 0, path .. vim.api.nvim_buf_get_name(0))
                press("<CR>")
                assert(vim.bo.filetype == ft, vim.bo.filetype)
                assert(vim.wo.statusline:find("Backspace"))
                assert(not vim.bo.swapfile and not vim.bo.undofile and not vim.bo.modeline)
              end
              open("main/matrix.jsonc", "jsonc")
              local matrix = api.nvim_get_current_buf()
              vim.cmd([[%s/"example"/"alex"/]])
              press("<BS>")
              assert(api.nvim_get_current_buf() == index)
              assert(not vim.wo.statusline:find("Backspace"))
              press("<CR>")
              assert(api.nvim_get_current_buf() == matrix and vim.bo.modified)
              press("-")
              open("main/host.nix", "nix")
              api.nvim_buf_set_lines(0, 0, -1, false, {'{ ... }: { programs.zsh.enable = true; }'})
              press("<BS>")
              open("apps/glab.jsonc", "jsonc")
              vim.cmd([[%s/"enabled": true/"enabled": false/]])
              press("-")
              open("server/ntfy.jsonc", "jsonc")
              vim.cmd([[%s/8018/8123/]])
              press("-")
              open("apps/docker.jsonc", "jsonc")
              vim.cmd("write")
              press("-")
              open("apps/earlyoom.jsonc", "jsonc")
              vim.cmd("wqa")
            ''')
            result = run([argv[0], "--headless", *argv[1:-1], "-c", "luafile test.lua", "-c", "cq", argv[-1]],
                         capture_output=True, stdin=subprocess.DEVNULL, timeout=12, **kwargs)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            return result

        with patch("subprocess.run", side_effect=nvim):
            self.config("nebuchadnezzar", "--nvim")
        self.assertEqual(len(sessions), 1)
        self.assertFalse(sessions[0].exists())
        self.assertEqual(self.writes, [item])
        saved = v.open_item(self.ciphers[item], self.key, {})["settings"]
        self.assertIn("// Keep the comment", saved)
        self.assertIn('{"enabled":false,"options":{}}', saved)
        doc = v.ConfigText(saved).data
        self.assertEqual(doc["user"]["name"], "alex")
        self.assertIn("programs.zsh.enable", doc["hostNix"])
        modules = doc["modules"]
        self.assertEqual(len(modules), 4)
        self.assertFalse(modules["modules/home-manager/apps/glab"]["enabled"])
        self.assertEqual(modules["modules/server/ntfy"]["options"]["services"]["ntfy"]["port"], 8123)
        self.assertTrue(modules["modules/system/apps/docker"]["enabled"])

    def test_config_nvim_no_partial_saves_or_implicit_imports(self):
        item = self.add("host-samsung", fields=self.fields(user="example"))
        run = subprocess.run
        work = []

        def nvim(argv, **kwargs):
            if argv[0] != "nvim":
                return run(argv, **kwargs)
            root = Path(kwargs["cwd"])
            work.append(root)
            self.assertTrue((root / "modules/android/apps/amaze.jsonc").exists())
            self.assertFalse((root / "modules/server/ntfy.jsonc").exists())
            if mode != "quit":
                (root / "main/host.nix").write_text("{" if mode == "nix" else "{ ... }: {}")
                path = root / "modules/android/services/daily-reboot.jsonc"
                if mode == "json":
                    path.write_text("{")
                elif mode == "type":
                    path.write_text(path.read_text().replace('"03:00"', "45"))
                else:
                    path.write_text(path.read_text().replace("03:00", "04:12"))
            return subprocess.CompletedProcess(argv, int(mode == "cancel"))

        with patch("subprocess.run", side_effect=nvim):
            for mode in ("quit", "cancel", "nix", "json", "type", "stale"):
                if mode == "stale":
                    self.stale = item
                self.config("samsung", "--nvim", fail=mode != "quit")
                if mode == "json":
                    self.assertIn("daily-reboot", self.message)
                if mode == "stale":
                    self.assertIn("changed since", self.message)
                self.assertFalse(work[-1].exists())
                self.assertFalse(self.writes)
        for flag in ("--pick", "main/matrix"):
            self.config("samsung", "--nvim", flag, fail=True)
            self.assertIn("Choose a module", self.message)

    def test_config_nvim_reopens_invalid_edits_before_writing(self):
        item = self.add("host-samsung", fields=self.fields(user="example"))
        run = subprocess.run
        sessions = []

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        def nvim(argv, **kwargs):
            if argv[0] != "nvim":
                return run(argv, **kwargs)
            root = Path(kwargs["cwd"])
            sessions.append(root)
            self.assertFalse(self.writes)
            host = root / "main/host.nix"
            module = root / "modules/android/apps/amaze.jsonc"
            if len(sessions) == 1:
                module.write_text("{")
                host.write_text("{ ... }: { }")
            else:
                self.assertEqual(len(sessions), 2)
                self.assertEqual(host.read_text(), "{ ... }: { }")
                self.assertEqual(module.read_text(), "{")
                module.write_text('{"enabled":true,"options":{}}')
            return subprocess.CompletedProcess(argv, 0)

        with patch.object(io, "StringIO", Terminal), patch("subprocess.run", side_effect=nvim), \
                patch.object(v, "ask_yes", return_value=True) as prompt:
            self.config("samsung", "--nvim")
        prompt.assert_called_once()
        self.assertEqual(sessions[0], sessions[1])
        self.assertFalse(sessions[0].exists())
        self.assertEqual(self.writes, [item])
        saved = json.loads(self.saved("host-samsung")["settings"])
        self.assertEqual(saved["hostNix"], "{ ... }: { }")
        self.assertEqual(list(saved["modules"]), ["modules/android/apps/amaze"])

    def migrate(self, *args, fail=False):
        out = io.StringIO()
        with patch.dict(os.environ, XDG_RUNTIME_DIR=str(self.cache.parent),
                        MATRIX_VAULT_ACCESS=v.ACCESS_FILE, MATRIX_VAULT_FILE=v.COPY_FILE), \
                patch.object(v, "api_login", wraps=v.api_login) as login, \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = migration["main"](args, vault=v)
        self.message = out.getvalue()
        self.assertEqual(code, int(fail), self.message)
        self.assertNotIn("hidden sample", self.message)
        self.assertEqual(login.call_count, 1)

    def hardware_note(self, host, name=None, edit=None):
        imports = '    (import (matrixRoot + "/matrix/helpers/hardware-configuration.nix") /etc/nixos/hardware-configuration.nix)\n'
        if name:
            content = (ROOT / "scripts/hardware" / name).read_text()
            if edit:
                content = edit(content)
            if name == "disk.nix":
                imports = "    inputs.disko.nixosModules.disko\n"
            imports += "    (\n" + content + "\n    )\n"
        source = "{ matrixRoot, inputs, ... }: {\n  imports = [\n" + imports + "  ];\n}"
        settings = """{
          "version": 2, "enabled": false, "hostNix": /* keep */ %s,
          "host": {"adbKey": "test-public"}, "user": {"name": "example"},
          "machine": {"system": "nixos", "architecture": "x86_64"},
          "modules": {"modules/system/hardware/common/zram.nix": {"enabled": true, "options": {}}}
        }""" % json.dumps(source)
        item = self.add("matrix-host-" + host, fields=self.fields(settings=settings))
        return item, settings.replace(json.dumps(source), json.dumps(source.replace(imports, "")))

    def migrate_hardware(self, host):
        directory = self.cache.parent / "nixos"
        run = subprocess.run

        def unprivileged(argv, **kwargs):
            if argv[0] == "sudo":
                self.assertEqual(Path(argv[argv.index("matrix-hardware") + 1]).parent, directory)
                argv = argv[1:]
            return run(argv, **kwargs)

        with patch.object(subprocess, "run", unprivileged), contextlib.redirect_stderr(io.StringIO()):
            migration["migrate"](v, ROOT, [host], [], hardware_dir=directory)

    def test_local_hardware_loader(self):
        directory = self.cache.parent / "nixos"
        directory.mkdir()
        expr = """let
          lib = import <nixpkgs/lib>;
          directory = /. + builtins.dirOf (builtins.getEnv "MATRIX_VAULT_FILE") + "/nixos";
          loader = ./matrix/helpers/local-hardware.nix;
          system = lib.evalModules {
            specialArgs = {
              matrixHardwareDirectory = directory;
              inputs.disko.nixosModules.disko.markers = [ "disko" ];
            };
            modules = [ loader {
              options.markers = lib.mkOption { type = lib.types.listOf lib.types.str; default = []; };
            } ];
          };
          foreign = system.extendModules { specialArgs.matrixHardwareDirectory = null; };
        in assert foreign.config.markers == [];
           if (builtins.tryEval system.config.markers).success
           then builtins.toJSON (lib.sort builtins.lessThan system.config.markers)
           else "missing" """
        self.assertEqual(evaluate(expr, self.cache), "missing")
        generated = directory / "hardware-configuration.nix"
        generated.write_text('{ config.markers = [ "generated" ]; }')
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["generated"])
        resume = directory / "hibernation.nix"
        resume.write_text('{ markers = [ "resume" ]; }')
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["generated"])
        generated.write_text(migration["inline_hibernation"](generated.read_text(), resume.read_text() + "\n"))
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["generated", "resume"])
        resume.unlink()
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["generated", "resume"])
        generated.write_text('{ config.markers = [ "generated" ]; }')
        (directory / "disk.nix").write_text('{ markers = [ "disk" ]; }')
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["disk", "disko", "generated"])
        generated.unlink()
        self.assertEqual(json.loads(evaluate(expr, self.cache)), ["disk", "disko"])

    def test_local_hardware_moves_only_this_machines_imports_and_resumes(self):
        directory = self.cache.parent / "nixos"
        directory.mkdir()
        generated = directory / "hardware-configuration.nix"
        original = """# Generated hardware
{ config, lib, modulesPath, ... }:
{
  imports =
    [ (modulesPath + "/installer/scan/not-detected.nix")
    ];
  swapDevices = [ { device = "/var/lib/swapfile"; size = 49152; } ];
}
"""
        generated.write_text(original)
        generated.chmod(0o640)
        laptop, expected = self.hardware_note("nebuchadnezzar", "hibernation.nix")
        other, other_expected = self.hardware_note("mjolnir")
        self.reject = laptop
        with self.assertRaises(migration["MigrationError"]):
            self.migrate_hardware("nebuchadnezzar")
        self.assertEqual(self.writes, [])
        self.assertFalse((directory / "hibernation.nix").exists())
        merged = generated.read_text()
        self.assertEqual(merged.count("config.boot.resumeDevice"), 1)
        self.assertIn('modulesPath + "/installer/scan/not-detected.nix"', merged)
        self.assertIn('swapDevices = [ { device = "/var/lib/swapfile"; size = 49152; } ];', merged)
        self.assertEqual(generated.stat().st_mode & 0o777, 0o640)
        self.reject = None
        self.migrate_hardware("nebuchadnezzar")
        self.migrate_hardware("nebuchadnezzar")
        self.assertEqual(self.writes, [laptop])
        self.assertEqual(v.open_item(self.ciphers[laptop], self.key, {})["settings"], expected)
        self.assertEqual(generated.read_text(), merged)
        self.assertEqual([p.read_text() for p in directory.glob("*.before-hibernation.*")], [original])
        self.assertFalse((directory / "disk.nix").exists())
        self.migrate_hardware("mjolnir")
        self.assertEqual(self.writes, [laptop, other])
        self.assertEqual(v.open_item(self.ciphers[other], self.key, {})["settings"], other_expected)

    def test_local_hardware_upgrades_a_previous_standalone_install(self):
        directory = self.cache.parent / "nixos"
        directory.mkdir()
        generated = directory / "hardware-configuration.nix"
        generated.write_text("{ imports = [ ]; }")
        previous = directory / "hibernation.nix"
        previous.write_text("# local edits")
        self.add("matrix-host-nebuchadnezzar", fields=self.fields(user="example"))
        with self.assertRaisesRegex(migration["MigrationError"], "Custom"):
            self.migrate_hardware("nebuchadnezzar")
        self.assertEqual(generated.read_text(), "{ imports = [ ]; }")
        self.assertEqual(previous.read_text(), "# local edits")
        shutil.copyfile(ROOT / "scripts/hardware/hibernation.nix", previous)
        self.migrate_hardware("nebuchadnezzar")
        self.assertEqual(generated.read_text().count("config.boot.resumeDevice"), 1)
        generated.write_text(generated.read_text().replace("10;", "15;"))
        with self.assertRaisesRegex(migration["MigrationError"], "Custom"):
            self.migrate_hardware("nebuchadnezzar")
        self.assertIn("15;", generated.read_text())
        self.assertEqual(self.writes, [])

    def test_local_hardware_supports_disk_only_and_refuses_overwrite(self):
        directory = self.cache.parent / "nixos"
        directory.mkdir()
        disk = directory / "disk.nix"
        item, expected = self.hardware_note("osiris", "disk.nix")
        disk.write_text("# local edits")
        with self.assertRaisesRegex(migration["MigrationError"], "differs"):
            self.migrate_hardware("osiris")
        self.assertEqual(self.writes, [])
        self.assertEqual(disk.read_text(), "# local edits")
        disk.unlink()
        self.migrate_hardware("osiris")
        self.assertEqual(v.open_item(self.ciphers[item], self.key, {})["settings"], expected)
        self.assertEqual(disk.read_bytes(), (ROOT / "scripts/hardware/disk.nix").read_bytes())
        self.assertEqual(list(directory.iterdir()), [disk])

    def test_local_hardware_refuses_missing_or_custom_settings(self):
        directory = self.cache.parent / "nixos"
        directory.mkdir()
        self.hardware_note("nebuchadnezzar", "hibernation.nix", lambda s: s.replace("10;", "15;"))
        with self.assertRaisesRegex(migration["MigrationError"], "Missing"):
            self.migrate_hardware("nebuchadnezzar")
        (directory / "hardware-configuration.nix").write_text("{ }")
        with self.assertRaisesRegex(migration["MigrationError"], "Custom"):
            self.migrate_hardware("nebuchadnezzar")
        self.assertFalse((directory / "hibernation.nix").exists())
        self.assertEqual(self.writes, [])
        for args in (["osiris"], ["--all"], ["--disable", "logos"]):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                migration["main"](["--local-hardware", *args], vault=v)

    def test_migrate_github_with_nixos_flake_search_path(self):
        # The normal store resolves the registry alias. The dummy store used
        # for private validation cannot import a flake into its store.
        lib = subprocess.check_output(["nix-instantiate", "--find-file", "nixpkgs/lib"], text=True).strip()
        pkgs = self.cache.parent / "pkgs"
        (pkgs / "lib").mkdir(parents=True)
        (pkgs / "lib/default.nix").write_text(f"import {lib}")
        registry = self.cache.parent / "registry.json"
        registry.write_text(json.dumps({"version": 2, "flakes": [{
            "from": {"type": "indirect", "id": "nixpkgs"}, "to": {"type": "path", "path": str(pkgs)}
        }]}))
        config = os.getenv("NIX_CONFIG", "") + f"\nextra-experimental-features = flakes\nflake-registry = {registry}"
        path = "modules/server/synapse/github.nix"
        source = """{ matrixRoot, ... }:
        let private = import (matrixRoot + "/matrix/helpers/private-settings.nix") {};
        in {
          services.synapse.bridges.github = {
            inherit (private.services) repos follow;
          };
        }"""
        github = {"follow": None, "repos": None}
        options = {"services": {"synapse": {"bridges": {"github": github}}}}
        doc = {"version": 2, "hostNix": source, "user": {"name": "example"}, "host": {},
               "machine": {"system": "nixos", "architecture": "x86_64"},
               "modules": {path: {"enabled": True, "options": options}}}
        item = self.add("matrix-host-mjolnir", fields=self.fields(settings=json.dumps(doc)))
        lists = {"repos": ["example/app", {"repo": "example/lib", "issues": True}],
                 "follow": ["https://github.com/example/app/issues/1"]}
        self.add("config-services", fields=self.fields(settings=json.dumps(lists)))

        def offline_client(repo):
            client = migration["load_vault"](repo)
            client.request = self.request
            return client

        # Exercise standalone setup, which the injected-vault tests skip.
        out = io.StringIO()
        with patch.dict(os.environ, NIX_PATH="nixpkgs=flake:nixpkgs", NIX_CONFIG=config,
                        MATRIX_VAULT_ACCESS=v.ACCESS_FILE, MATRIX_VAULT_FILE=v.COPY_FILE,
                        MATRIX_VAULT_SERVERS=v.SERVERS_FILE), \
                patch.dict(migration["main"].__globals__, load_vault=offline_client), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = migration["main"](["mjolnir", "--module", "synapse/github"])
        self.assertEqual(code, 0, out.getvalue())
        self.assertEqual(self.writes, [item])
        github.update(lists)
        self.assertEqual(json.loads(self.saved("matrix-host-mjolnir")["settings"]), doc)
        self.assertNotIn("example/app", out.getvalue())

    def test_music_ssd_ext4(self):
        script = runpy.run_path(str(ROOT / "scripts/music-ssd.py"))
        uuid = "10203040-abcd-4321-8000-123456789abc"
        old = "ABCD1234ABCD1234"
        part = "12345678-0000-4000-8000-123456789abc"
        mount = "/mnt/test"
        entry = {"source": "/dev/disk/by-uuid/" + old, "target": mount, "fstype": "ntfs3"}

        def output(cmd, *args):
            if cmd == "findmnt":
                self.assertNotIn("--evaluate", args)
                return json.dumps({"filesystems": [entry]})
            self.assertEqual((cmd, args), ("lsblk", ("-dnro", "PARTUUID", "/dev/example")))
            return part

        previous = script["previous_mount"]
        with patch.dict(previous.__globals__, output=output):
            self.assertEqual(previous("/dev/example", uuid, mount, (old, part)), mount)
            with self.assertRaises(ValueError):
                previous("/dev/example", uuid, mount, (old, "another-partition"))
            with self.assertRaises(ValueError):
                previous("/dev/example", uuid, mount, ("1111111111111111", part))
            with patch.dict(entry, fstype="ext4"), self.assertRaises(ValueError):
                previous("/dev/example", uuid, mount, (old, part))

        module = {"enabled": True, "options": {"services": {"storage-manager": {"music": {}}}}}
        doc = {"version": 2, "hostNix": "{ ... }: {}", "modules": {script["STORAGE"]: module}}
        updated = script["configure"](v, v.ConfigText(json.dumps(doc)), uuid, 1000, 100, mount)
        (ROOT / "ext4-music.nix").write_text(updated.data["hostNix"])
        fstab = evaluate('''(import <nixpkgs/nixos/lib/eval-config.nix> {
          system = "x86_64-linux";
          modules = [ ./ext4-music.nix {
            fileSystems."/mnt/test" = { device = "/dev/disk/by-uuid/ABCD1234ABCD1234"; fsType = "ntfs3"; };
            system.stateVersion = "26.11";
          } ];
        }).config.environment.etc.fstab.text''')
        self.assertNotIn(old, fstab)
        self.assertIn(uuid + " /mnt/local-storage-ssd ext4 ", fstab)
        self.assertIn("x-systemd.automount", fstab)
        self.assertNotRegex(fstab, r"(?:uid|gid|umask)=")

        with tempfile.TemporaryDirectory() as work, contextlib.chdir(work), \
                patch.object(subprocess, "run") as call, contextlib.redirect_stdout(io.StringIO()):
            Path("lost+found").mkdir()
            script["copy_music"](False, ext4=True)
            commands = [args.args[0] for args in call.call_args_list]
            self.assertEqual(commands[0][:3], ["sudo", "install", "-d"])
            self.assertEqual(commands[0][-1], "./Musics")
            self.assertEqual([cmd[0] for cmd in commands[1:]], ["rsync", "sync", "diff"])

    def test_music_gateway(self):
        script = runpy.run_path(str(ROOT / "scripts/music-gateway.py"))
        run = script["migrate"]
        gateway, mpd, storage = (script[key] for key in ("GATEWAY", "MPD", "STORAGE"))
        rmpc, mpris = script["CLIENTS"]
        library = script["LIBRARY"]

        def module(options):
            return {"enabled": True, "options": options}

        def add(host, modules, system="nixos"):
            doc = {"version": 2, "host": {"ip": "192.0.2.1" if host == "logos" else "192.0.2.2"},
                   "hostNix": "{ ... }: { }", "user": {"name": "example"}, "modules": modules,
                   "machine": {"system": system, "architecture": "aarch64" if system == "android" else "x86_64"}}
            text = json.dumps(doc).replace('"modules":', '"modules": /* retain comments */')
            self.add("matrix-host-" + host, fields=self.fields(settings=text))

        music = {"artistsPath": library + "/Artists", "playlistsPath": library + "/playlists",
                 "mpd": {"host": "192.0.2.1", "enable": True},
                 "mirror": {"enable": True, "target": "user@logos:/music", "mpd": {"host": "logos"}}}
        add("mjolnir", {storage: module({"services": {"storage-manager": {"music": music}}})})
        add("logos", {mpd: module({"services": {"mpd": {"musicDirectory": "/storage/music"}}})}, "android")
        add("nebuchadnezzar", {
            rmpc: module({"programs": {"rmpc": {"host": "logos", "address": None}}}),
            mpris: module({"services": {"mpd-mpris": {"host": None, "address": "192.0.2.1"}}})})
        add("other", {rmpc: module({"programs": {"rmpc": {"host": "other", "address": "127.0.0.1"}}})})

        def settings(host):
            return json.loads(self.saved("matrix-host-" + host)["settings"])["modules"]

        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(ValueError):
                run(v, "retire-mpd", True)
            run(v, "server", False)
            self.assertFalse(self.writes)
            run(v, "server", True)
            self.assertEqual(settings("mjolnir")[gateway]["options"]["services"]["music-gateway"]["requestUsers"],
                             ["example"])
            self.assertTrue(settings("logos")[mpd]["enabled"])
            self.assertTrue(settings("nebuchadnezzar")[rmpc]["enabled"])
            saved = len(self.writes)
            run(v, "server", True)
            run(v, "retire-mpd", False)
            self.assertEqual(len(self.writes), saved)
            run(v, "retire-mpd", True)
            self.assertFalse(settings("logos")[mpd]["enabled"])
            self.assertTrue(settings("other")[rmpc]["enabled"])
            self.assertFalse(settings("nebuchadnezzar")[rmpc]["enabled"])
            self.assertFalse(settings("nebuchadnezzar")[mpris]["enabled"])
            after = settings("mjolnir")[storage]["options"]["services"]["storage-manager"]["music"]
            self.assertFalse(after["mpd"]["enable"])
            self.assertEqual(after["mirror"]["mpd"]["host"], "")
            self.assertTrue(after["mirror"]["enable"])
            self.assertEqual(after["artistsPath"], music["artistsPath"])
            saved = len(self.writes)
            run(v, "retire-mpd", True)
            self.assertEqual(len(self.writes), saved)
            _, _, _, opened, _, _ = v.primary("config")
            self.assertTrue(all("retain comments" in it["settings"] for _, it in opened))

        self.assertEqual(evaluate('''
          let lib = import <nixpkgs/lib>;
              voice = import ./matrix/helpers/voice-helper.nix { };
              load = hostName: system: (import ./matrix/helpers/configured-host.nix {
                inherit lib hostName system;
              }) { };
              server = load "mjolnir" "nixos";
              desktop = (load "nebuchadnezzar" "nixos").home-manager.users.example;
              phone = load "logos" "android";
          in assert server.services.music-gateway.library == "/mnt/local-storage-ssd/Musics";
             assert !server.home-manager.users.example.services.storage-manager.music.mpd.enable;
             assert desktop.imports == [ ] && phone.imports == [ ];
             assert !voice.hasMpd "logos" && voice.hasMpd "other";
             assert !voice.allowsMpd "logos" && !voice.allowsMpd "192.0.2.1";
             assert voice.allowsMpd "other" && voice.allowsMpd "192.0.2.2"; "ok"
        ''', self.cache), "ok")

    def test_music_ssd(self):
        script = runpy.run_path(str(ROOT / "scripts/music-ssd.py"))
        old, new = str(script["SOURCE"]), script["LIBRARY"]
        storage, auto = script["STORAGE"], script["AUTO"]
        music = {"artistsPath": None, "playlistsPath": old + "/playlists",
                 "libraryPaths": [old + "/Artists", old + "Archive", "peer:/Music"],
                 "mirror": {"playlistsPath": "peer:/Music/playlists"}}
        drives = {"drives": ["/mnt/local-storage", "/mnt/test"]}
        modules = {
            storage: {"enabled": True, "options": {"services": {"storage-manager": {"music": music}}}},
            auto: {"enabled": True, "options": {"services": {"drive-automount": drives}}},
        }
        for name in ("drive-owner", "drive-recover"):
            modules["matrix/system/" + name] = {
                "enabled": True, "options": {"services": {name: {"drives": ["/mnt/test"]}}}}
        doc = {"version": 2, "hostNix": "{ ... }: { networking.hostName = \"mjolnir\"; }",
               "host": {}, "user": {"name": "example"}, "modules": modules,
               "machine": {"system": "nixos", "architecture": "x86_64"}}
        source = json.dumps(doc).replace('"artistsPath":', '"artistsPath": /* inherited */')
        item = self.add("matrix-host-mjolnir", fields=self.fields(settings=source))
        uuid = "ABCD1234ABCD1234"
        paths = {"paths": [{"name": "install to", "path": old + "/Artists"}]}
        entry = {"source": "/dev/example", "target": "/mnt/test"}
        table = {"filesystems": [entry]}

        def output(cmd, *args):
            if cmd == "findmnt":
                return json.dumps(table)
            return "example" if cmd == "id" else json.dumps(paths)

        def run(*flags, disconnected=False):
            def disks(mount, repair_copy):
                self.assertEqual(repair_copy, "--repair-copy" in flags)
                if disconnected and mount == ".":
                    raise OSError("Device offline")
                return uuid, "/dev/example"

            with patch.dict(script["main"].__globals__, check_disks=disks,
                            output=output), patch.object(Path, "cwd", return_value=Path("/mnt/test")), \
                    patch.object(socket, "gethostname", return_value="mjolnir"), \
                    patch.object(os, "geteuid", return_value=1000), \
                    patch.object(runpy, "run_path", return_value=dict(migration, load_vault=lambda _: v)), \
                    patch.object(sys, "argv", ["music-ssd", "/mnt/test", *flags]), \
                    patch.dict(os.environ), contextlib.redirect_stdout(io.StringIO()):
                script["main"]()

        real_run = subprocess.run
        operations = []
        transfers = []

        def fake_run(cmd, **kwargs):
            if cmd[0] == "sudo":
                cmd = cmd[1:]
            if cmd[0] in ("rsync", "sync", "diff"):
                operations.append(cmd[0])
                if cmd[0] == "rsync":
                    transfers.append(cmd)
                if cmd[0] == "diff" and len(operations) == 3:
                    raise subprocess.CalledProcessError(1, cmd)
                return subprocess.CompletedProcess(cmd, 0)
            return real_run(cmd, **kwargs)

        with patch.object(subprocess, "run", side_effect=fake_run):
            for extra in (entry, {"source": "/dev/other", "target": script["SSD"]},
                          {"source": "/dev/other", "target": "/mnt/test"}):
                with patch.dict(table, filesystems=[entry, extra]), self.assertRaises(ValueError):
                    run("--apply")
            with patch.dict(table, filesystems=[]):
                run()
                with self.assertRaisesRegex(ValueError, "original fstab"):
                    run("--repair-copy", "--apply")
            with patch.dict(entry, target="/mnt/other"), self.assertRaises(ValueError):
                run("--apply")
            run()
            self.assertEqual(operations, [])
            with self.assertRaises(subprocess.CalledProcessError):
                run("--apply")
            run("--repair-copy")
            with self.assertRaisesRegex(OSError, "Device offline"):
                run("--repair-copy", "--apply", disconnected=True)
            self.assertEqual(self.writes, [])
            run("--repair-copy", "--apply")
            run("--apply")
        self.assertEqual(self.writes, [item])
        self.assertEqual(operations, ["rsync", "sync", "diff"] * 3)
        self.assertIn("--ignore-existing", transfers[0])
        for command in transfers[1:]:
            self.assertIn("--checksum", command)
            self.assertNotIn("--ignore-existing", command)
            self.assertNotIn("--delete", command)
            self.assertEqual(command[-2:], [old + "/", "./Musics/"])
        saved = v.ConfigText(v.open_item(self.ciphers[item], self.key, {})["settings"])
        self.assertIn("/* inherited */", saved.text)
        self.assertIn("/dev/disk/by-uuid/" + uuid, saved.data["hostNix"])
        self.assertIn('fsType = "ntfs3"', saved.data["hostNix"])
        self.assertIn('fileSystems."/mnt/test".enable = false;', saved.data["hostNix"])
        changed = saved.data["modules"]
        actual = changed[storage]["options"]["services"]["storage-manager"]["music"]
        self.assertEqual(actual["artistsPath"], new + "/Artists")
        self.assertEqual(actual["playlistsPath"], new + "/playlists")
        self.assertEqual(actual["libraryPaths"], [new + "/Artists", old + "Archive", "peer:/Music"])
        self.assertEqual(actual["mirror"], music["mirror"])
        self.assertEqual(changed[auto]["options"]["services"]["drive-automount"]["drives"],
                         ["/mnt/local-storage", script["SSD"]])
        for name in ("drive-owner", "drive-recover"):
            self.assertEqual(changed["matrix/system/" + name]["options"]["services"][name]["drives"],
                             [script["SSD"]])

        # Exercise the generated host module alongside an unchanged hardware file.
        (ROOT / "sample-music.nix").write_text(saved.data["hostNix"])
        (ROOT / "sample-disk.nix").write_text('''{ ... }: {
          fileSystems."/mnt/test" = { device = "/dev/disk/by-uuid/ABCD1234ABCD1234"; fsType = "ntfs3"; };
          fileSystems."/mnt/local-storage" = { device = "/dev/other"; fsType = "exfat"; };
        }''')
        (ROOT / "sample-auto.json").write_text(json.dumps(changed[auto]["options"]))
        fstab = evaluate('''(import <nixpkgs/nixos/lib/eval-config.nix> {
          system = "x86_64-linux";
          modules = [
            (import ./matrix/helpers/hardware-configuration.nix ./sample-disk.nix)
            ./sample-music.nix ./matrix/system/drive-automount
            (builtins.fromJSON (builtins.readFile ./sample-auto.json))
            { system.stateVersion = "26.11"; }
          ];
        }).config.environment.etc.fstab.text''')
        self.assertNotIn("/mnt/test", fstab)
        self.assertIn("/dev/other /mnt/local-storage exfat", fstab)
        self.assertEqual(fstab.count(uuid), 1)
        self.assertRegex(fstab, r"ABCD1234ABCD1234 /mnt/local-storage-ssd ntfs3 .*x-systemd.automount")
        drives["drives"] = None
        music["libraryPaths"] = []
        fallback = script["configure"](v, v.ConfigText(json.dumps(doc)), uuid, 1000, 100)
        self.assertIn("x-systemd.automount", fallback.data["hostNix"])
        self.assertEqual(fallback.data["modules"][auto], modules[auto])
        self.assertEqual(fallback.data["modules"][storage]["options"]["services"]
                         ["storage-manager"]["music"]["libraryPaths"], [])

    def test_migrate_existing_service_lists_and_edit_github_watches(self):
        path = "modules/server/synapse/github.nix"
        host_nix = """{ matrixRoot, ... }:
          let
            private = import (matrixRoot + "/matrix/helpers/private-settings.nix") {};
          in {
            services.synapse.bridges.github = {
              inherit (private.services) repos follow;
              issueCommentOwners = if private.services.githubOwners == [ ]
                then [ private.github.user ] else private.services.githubOwners;
            };
          }"""
        source = """{
          "version": 2, "hostNix": %s, "host": {}, "user": {"name": "example"},
          "machine": {"system": "nixos", "architecture": "x86_64"},
          "modules": {
            "%s": {"enabled": true, "options": {"services": {"synapse": {"bridges": {"github": {
              "repos": /* watch */ null, "follow": [], "issueCommentOwners": null,
              "defaults": {"releases": false}, "token-vault": "key-github"
            }}}}}},
          }
        }""" % (json.dumps(host_nix), path)
        host = self.add("matrix-host-mjolnir", fields=self.fields(settings=source))
        self.add("key-github", fields=self.fields(key="hidden sample"))
        repos = ["example/app", {"repo": "example/library", "commits": "next", "issues": True}]
        shared = json.dumps({"repos": repos, "follow": ["https://github.com/example/app/issues/12"],
                             "githubOwners": [], "unrelated": "hidden sample"})
        self.add("matrix-system-services", fields=self.fields(settings=shared))
        self.migrate("mjolnir")
        self.assertIn("services.synapse.bridges.github.repos", self.message)
        self.assertNotIn("example/library", self.message)
        self.migrate("mjolnir")
        self.assertEqual(self.writes, [host])
        saved = v.open_item(self.ciphers[host], self.key, {})["settings"]
        self.assertIn("/* watch */", saved)
        self.assertNotIn("hidden sample", saved)
        self.assertEqual(v.ConfigText(saved).data["hostNix"], host_nix)

        def check(text):
            github = v.ConfigText(text).data["options"]["services"]["synapse"]["bridges"]["github"]
            self.assertEqual(github["repos"], repos)
            self.assertEqual(github["follow"], [])
            self.assertIsNone(github["issueCommentOwners"])
            self.assertIs(github["defaults"]["releases"], False)
            self.assertIs(github["defaults"]["commits"], False)
            self.assertEqual(github["token-vault"], "key-github")

        with patch.object(v, "edit_configs", return_value=None) as editor:
            self.config("mjolnir", "--nvim")
            check(editor.call_args.args[1][path])
        self.assertEqual(self.writes, [host])

        def edit(text):
            check(text)
            return text.replace('"next"', '"stable"')

        with patch.object(v, "edit_config", side_effect=edit):
            self.config("mjolnir", "synapse/github")
        self.migrate("mjolnir")
        self.assertEqual(self.writes, [host, host])
        self.assertEqual(self.saved("matrix-system-services")["settings"], shared)
        expr = """let
          lib = import <nixpkgs/lib>;
          module = import ./matrix/helpers/configured-host.nix { inherit lib; hostName = "mjolnir"; system = "nixos"; };
          github = (module {}).services.synapse.bridges.github;
        in builtins.toJSON { inherit (github) repos follow; }"""
        self.assertEqual(json.loads(evaluate(expr, self.cache)), {
            "repos": ["example/app", {**repos[1], "commits": "stable"}], "follow": []})

    def test_service_list_migration_rejects_invalid_sources_and_preserves_custom_bindings(self):
        # A vault-only host has no checkout folder. Its followed issues are
        # computed differently, so the shared follow list must not replace them.
        nix = """{ matrixRoot, ... }:
        let private = import (matrixRoot + "/matrix/helpers/private-settings.nix") {};
        in {
          other = {
            inherit (private.services) follow;
          };
          services.synapse.bridges.github = {
            inherit (private.services) repos;
            follow = [ "https://github.com/example/app/issues/11" ];
          };
        }"""
        path = "modules/server/synapse/github.nix"
        doc = {"version": 2, "hostNix": nix, "user": {"name": "example"}, "host": {},
               "machine": {"system": "nixos", "architecture": "x86_64"},
               "modules": {path: {"enabled": False, "options": {"services": {"synapse": {"bridges": {
                   "github": {"repos": None, "follow": None}}}}}}}}
        item = self.add("host-vaultonly", fields=self.fields(settings=json.dumps(doc)))
        self.migrate("vaultonly", fail=True)
        self.assertIn("Missing config-services", self.message)
        shared = self.add("config-services", fields=self.fields(settings='{"repos":"hidden sample"}'))
        self.migrate("vaultonly", fail=True)
        self.assertIn("config-services.settings.repos", self.message)
        self.assertFalse(self.writes)
        self.ciphers[shared]["fields"] = self.fields(settings='{"repos":[{"repo":"example/app","token":"hidden sample"}]}')
        self.migrate("vaultonly", "--module", "synapse/github", fail=True)
        self.assertIn("config-services.settings.repos", self.message)
        self.assertIn("services.synapse.bridges.github.repos", self.message)
        self.assertIn("-vault reference", self.message)
        self.assertNotIn("example/app", self.message)
        self.assertFalse(self.writes)
        self.ciphers[shared]["fields"] = self.fields(settings='{"repos":["example/test"],"follow":[]}')
        self.migrate("vaultonly")
        self.assertEqual(self.writes, [item])
        saved = json.loads(self.saved("host-vaultonly")["settings"])["modules"][path]
        self.assertFalse(saved["enabled"])
        self.assertEqual(saved["options"]["services"]["synapse"]["bridges"]["github"],
                         {"repos": ["example/test"], "follow": None})

    def test_service_lists_check_only_changed_options_and_support_a_single_module(self):
        source = """{ matrixRoot, ... }:
          let private = import (matrixRoot + "/matrix/helpers/private-settings.nix") {};
          in {
            services.synapse.bridges.github = {
              inherit (private.services) repos follow;
            };
            services.karakeep.rss = {
              feedGroups = private.services.feedGroups;
            };
          }"""
        github = "modules/server/synapse/github.nix"
        rss = "modules/server/karakeep/rss.nix"
        modules = {
            github: {"enabled": True, "options": {"services": {"synapse": {"bridges": {
                "github": {"repos": None, "follow": None}}}}}},
            rss: {"enabled": True, "options": {"services": {"karakeep": {"rss": {"feedGroups": None}}}}},
            "modules/server/ntfy": {"enabled": False, "options": {"services": {"ntfy": {"retired": None}}}},
        }
        doc = {"version": 2, "hostNix": source, "host": {}, "user": {"name": "example"},
               "machine": {"system": "nixos", "architecture": "x86_64"}, "modules": modules}
        item = self.add("host-mjolnir", fields=self.fields(settings=json.dumps(doc)))
        settings = {"repos": ["example/app"], "follow": ["https://github.com/example/app/issues/44"],
                    "feedGroups": "hidden sample"}
        shared = self.add("config-services", fields=self.fields(settings=json.dumps(settings)))
        self.migrate("mjolnir", fail=True)
        self.assertIn("config-services.settings.feedGroups", self.message)
        self.assertFalse(self.writes)
        self.migrate("mjolnir", "--module", "synapse/github")
        self.assertIn("services.synapse.bridges.github.repos", self.message)
        self.migrate("mjolnir", "--module", github)
        self.assertEqual(self.writes, [item])
        watches = modules[github]["options"]["services"]["synapse"]["bridges"]["github"]
        watches.update(repos=settings["repos"], follow=settings["follow"])
        self.assertEqual(json.loads(self.saved("host-mjolnir")["settings"]), doc)

        # These are feed labels, not keys. Check the build reader as well.
        feeds = {"Turkey": {"Example Key": "https://example.invalid/rss"}}
        settings["feedGroups"] = feeds
        self.ciphers[shared]["fields"] = self.fields(settings=json.dumps(settings))
        self.migrate("mjolnir")
        self.assertEqual(self.writes, [item, item])
        modules[rss]["options"]["services"]["karakeep"]["rss"]["feedGroups"] = feeds
        self.assertEqual(json.loads(self.saved("host-mjolnir")["settings"]), doc)
        expr = """let
          lib = import <nixpkgs/lib>;
          registry = import ./matrix/helpers/config-modules.nix { inherit lib; hostName = "mjolnir"; };
          spec = (import ./matrix/helpers/vault.nix {}).hostSettings "mjolnir";
          path = "modules/server/karakeep/rss.nix";
          result = registry.configure (_: _: throw "unexpected credential") path spec.modules."modules/server/karakeep/rss.nix" {};
        in builtins.toJSON result.services.karakeep.rss.feedGroups"""
        self.assertEqual(json.loads(evaluate(expr, self.cache)), feeds)

    def test_config_validation_uses_private_stdin_without_runtime_directory(self):
        machine = {"system": "nixos"}
        path = "modules/server/synapse/github.nix"
        repos = ["example/app", {"repo": "example/lib", "name": "hidden sample"}]
        check = {path: {"enabled": True, "options": {"services": {"synapse": {"bridges": {
            "github": {"repos": repos}
        }}}}}}
        with patch.dict(os.environ, XDG_RUNTIME_DIR=str(self.cache / "missing")), \
                patch.object(subprocess, "run", wraps=subprocess.run) as run:
            self.assertTrue(v.config_options(ROOT, "mjolnir", machine=machine, check=check))
            self.assertNotIn("hidden sample", repr(run.call_args.args))
            self.assertEqual(json.loads(run.call_args.kwargs["input"])["modules"], check)
            self.assertIn(path, v.config_options(ROOT, "mjolnir", machine=machine, schemas=[path]))

    def test_migrate_all_hosts_then_evaluate_without_a_hosts_directory(self):
        hosts = sorted(p.parent.name for p in (ROOT / "hosts").glob("*/default.nix"))
        for host in hosts:
            fields = {"user": "example", "ip": "192.0.2.7"}
            if host == "nebuchadnezzar":
                fields["password"] = "hidden sample"
            elif host == "osiris":
                fields["hashedPassword"] = "example-hash"
            self.add("host-" + host, fields=self.fields(**fields))
        self.add_login("matrix-login-mjolnir", "example", "hidden sample")
        for name in ("key-tailscale", "key-tailscale-samsung", "key-gitlab"):
            self.add(name, fields=self.fields(key="hidden sample"))
        services = json.loads(self.settings())["config-services"]
        services.update(repos=["example/app", {"repo": "org/lib", "issues": True, "commits": "next"}],
                        follow=["https://github.com/example/app/issues/42"], lists=["news"],
                        feedGroups={"news": {"Example": "https://example.invalid/feed"}})
        self.add("config-services", fields=self.fields(settings=json.dumps(services)))
        self.cli("pull")
        before = json.loads(evaluate("builtins.toJSON (import ./matrix/helpers/machines.nix {})", self.cache))
        self.migrate("--all")
        writes = list(self.writes)
        self.assertEqual(len(writes), len(hosts) + 3)
        self.migrate("--all")
        self.assertEqual(self.writes, writes)
        self.cli("pull")
        for name in hosts:
            text = self.saved("host-" + name)["settings"]
            self.assertNotIn("hidden sample", text)
            self.assertNotIn("example-hash", text)
            doc = json.loads(text)
            self.assertEqual(doc["version"], 2)
            self.assertNotIn("../../", doc["hostNix"])
            self.assertNotIn("  matrix.machine = {", doc["hostNix"])
            for marker in ("hardware-configuration.nix", "config.boot.resumeDevice", "disko.devices", "inputs.disko"):
                self.assertNotIn(marker, doc["hostNix"])
            if name == "nebuchadnezzar":
                self.assertTrue(doc["modules"]["modules/system/hardware/common/zram.nix"]["enabled"])
            if name == "mjolnir":
                options = doc["modules"]["modules/server/synapse/github.nix"]["options"]
                github = options["services"]["synapse"]["bridges"]["github"]
                self.assertEqual(github["repos"], services["repos"])
                self.assertEqual(github["follow"], services["follow"])
                self.assertEqual(github["issueCommentOwners"], services["githubOwners"])
                rss = doc["modules"]["modules/server/karakeep/rss.nix"]["options"]["services"]["karakeep"]["rss"]
                self.assertEqual(rss["feedGroups"], services["feedGroups"])
                self.assertEqual(rss["lists"], services["lists"])
                assistant = doc["modules"]["modules/server/assistant"]["options"]["services"]["assistant"]
                self.assertEqual(assistant["rooms"], services["assistantRooms"])
            self.assertIn("matrix/system/tailscale.nix", doc["modules"])
            if name in ("nebuchadnezzar", "mjolnir"):
                self.assertEqual(doc["user"]["password-vault"], f"key-{name}-password")
            if name == "osiris":
                self.assertEqual(doc["user"]["hashedPassword-vault"], "key-osiris-hashed-password")
        self.assertEqual(self.saved("key-nebuchadnezzar-password")["key"], "hidden sample")
        self.assertEqual(self.saved("key-osiris-hashed-password")["key"], "example-hash")
        root = self.cache.parent / "checkout"
        shutil.copytree(ROOT / "matrix/helpers", root / "matrix/helpers")
        for path in ("modules", "profiles", "matrix/home", "matrix/system"):
            (root / path).symlink_to(ROOT / path)
        self.assertFalse((root / "hosts").exists())
        expr = """let
          root = /. + builtins.dirOf (builtins.getEnv "MATRIX_VAULT_FILE") + "/checkout";
          lib = import <nixpkgs/lib>;
          machines = import (root + "/matrix/helpers/machines.nix") {};
          get = hostName:
            let
              module = import (root + "/matrix/helpers/configured-host.nix") {
                inherit lib hostName root; system = machines.${hostName}.system;
              };
              args = { inherit lib hostName; modulesPath = "/profiles"; inputs.disko.nixosModules.disko = {}; };
              body = module (builtins.mapAttrs (n: _: args.${n} or {}) (lib.functionArgs module));
              user = body.home-manager.users.example or {};
              home = if lib.isFunction user then user { config = {}; } else user;
            in assert body.networking.hostName == hostName;
               assert body.matrix.machine == machines.${hostName};
               assert body.programs.tailscale.authKey == "hidden sample";
               { inherit body home; };
          laptop = get "nebuchadnezzar";
        in assert lib.all (name: builtins.length (get name).body.imports > 0) (builtins.attrNames machines);
           assert laptop.body.users.users.example.password == "hidden sample";
           assert (get "osiris").body.users.users.example.hashedPassword == "example-hash";
           assert laptop.body.services.matrix.cleanAbovePercent == 94;
           assert laptop.home.programs.glab.token == "hidden sample";
           assert builtins.length (get "logos").home.imports == 2;
           builtins.toJSON machines"""
        self.assertEqual(json.loads(evaluate(expr, self.cache)), before)
        with patch.object(v, "edit_config", side_effect=lambda text: text):
            self.config("nebuchadnezzar", "main/matrix", repo=root)
            self.config("nebuchadnezzar", "glab", repo=root)
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="nebuchadnezzar", MATRIX_CONFIG_REPO=str(root),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            self.cli("pull")
            self.cli("pull")
        self.assertEqual(self.writes, writes)
        self.cli("key", "edit", "nebuchadnezzar-password", stdin="rotated-example")
        self.assertEqual(json.loads(evaluate(expr.replace("password == \"hidden sample\"",
                                                          "password == \"rotated-example\""), self.cache)), before)
        self.config("nebuchadnezzar", "glab", repo=root, stdin='{"enabled": false, "options": {}}')
        expr = expr.replace('password == "hidden sample"', 'password == "rotated-example"')
        expr = expr.replace('laptop.home.programs.glab.token == "hidden sample"',
                            '!(laptop.home.programs ? glab) && '
                            '!(builtins.elem (root + "/modules/home-manager/apps/glab") laptop.home.imports)')
        self.assertEqual(json.loads(evaluate(expr, self.cache)), before)
        env = dict(os.environ, MATRIX_VAULT_FILE=str(self.cache), MATRIX_VAULT_ACCESS=v.ACCESS_FILE)
        names = subprocess.check_output(
            ["bash", "-ec", 'source scripts/lib-host-data.sh; matrix_host_names "$1" android', "test", str(root)],
            cwd=ROOT, env=env, text=True)
        self.assertEqual(names.splitlines(), sorted(name for name in before if before[name]["system"] == "android"))

    def test_builds_never_run_the_one_time_migration(self):
        self.add("host-samsung", fields=self.fields(user="example", password="hidden sample"))
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="samsung", MATRIX_CONFIG_REPO=str(ROOT),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            for action in ("build", "update", "security-update"):
                # Older installed workers may still export the action.
                os.environ["MATRIX_CONFIG_ACTION"] = action
                self.cli("pull")
                self.assertNotIn("settings", self.saved("host-samsung"))
                self.assertFalse(self.writes)
        for host_config in ("true", "false"):
            program = evaluate(f"import {TOOL} {{ hostConfig = {host_config}; }}")
            self.assertNotIn("migrate_host", program)
            self.assertNotIn("--migrate", program)
            self.assertNotIn("MATRIX_CONFIG_ACTION", program)

    def test_migration_resumes_after_login_limit_and_skips_completed_hosts(self):
        completed = ("logos", "mjolnir", "nebuchadnezzar")
        for host in completed:
            doc = {"version": 2, "host": {}, "hostNix": "{ ... }: {}",
                   "machine": {"system": "nixos", "architecture": "x86_64"},
                   "user": {"name": "example"}, "modules": {}}
            self.add("matrix-host-" + host, fields=self.fields(settings=json.dumps(doc)))
        osiris = self.add("matrix-host-osiris", fields=self.fields(user="example", hashedPassword="hidden sample"))
        phone = self.add("matrix-host-samsung", fields=self.fields(user="example"))
        self.http.side_effect = lambda *args, **kw: (429, {"message": "Too many login requests"})
        self.migrate("--all", fail=True)
        self.assertIn("Too many login requests", self.message)
        self.assertNotIn("refused the API key", self.message)
        self.assertEqual(self.http.call_count, 1)
        self.assertFalse(self.writes)
        self.http.side_effect = self.request
        self.migrate("--all")
        self.assertEqual(self.writes, [self.saved("key-osiris-hashed-password")["_id"], osiris, phone])
        for host in completed:
            self.assertIn(f"Skipping {host}", self.message)

    def test_migrate_preserves_comments_overrides_and_extra_nix(self):
        source = """{
          "host": {}, "user": {"name":"example", "password-vault": /* login */ "host-samsung"},
          "machine": {"access":"all"},
          "hostNix": "{ ... }: { example.mark = true; }",
          "modules": {
            // keep disabled
            "matrix/system/tailscale.nix": {"enabled":false,"options":{"programs":{"tailscale":{"tailnetOnly":false}}}}
          }
        }"""
        host = self.add("matrix-host-samsung", fields=self.fields(settings=source, password="hidden sample"))
        self.migrate("samsung")
        text = v.open_item(self.ciphers[host], self.key, {})["settings"]
        self.assertIn('/* login */ "key-samsung-password"', text)
        self.assertIn("// keep disabled", text)
        doc = v.ConfigText(text).data
        self.assertIn("example.mark = true", doc["hostNix"])
        self.assertEqual(doc["machine"]["access"], "all")
        spec = doc["modules"]["matrix/system/tailscale.nix"]
        self.assertFalse(spec["enabled"])
        self.assertFalse(spec["options"]["programs"]["tailscale"]["tailnetOnly"])
        self.config("samsung", "main/host", stdin="", fail=True)
        self.migrate("samsung")
        self.assertEqual(len(self.writes), 2)

    def test_login_migration_refuses_collision_and_recovers_after_interruption(self):
        host = self.add("host-samsung", fields=self.fields(user="example", password="hidden sample"))
        other = self.add("key-samsung-password", fields=self.fields(key="other"))
        self.migrate("samsung", fail=True)
        self.assertIn("key-samsung-password", self.message)
        self.assertFalse(self.writes)
        self.ciphers.pop(other)
        self.reject = host
        self.migrate("samsung", fail=True)
        self.assertEqual(self.writes, [other])
        self.assertNotIn("settings", v.open_item(self.ciphers[host], self.key, {}))
        self.reject = None
        self.migrate("samsung")
        self.assertEqual(self.writes, [other, host])

    def test_config_vim_only_opens_selected_json_and_keeps_the_other_settings(self):
        host = self.add("matrix-host-samsung", fields=self.fields(
            user="old", fullName="Example", ip="192.0.2.1", password="hidden sample", other="unchanged"))
        self.add("key-demo", fields=self.fields(key="hidden sample"))
        self.add("config-services", fields=self.fields(settings='{"roomIds":["!sample"]}'))
        editor = []
        run = subprocess.run

        def vim(argv, **kwargs):
            if argv[0] != "vim":
                return run(argv, **kwargs)
            self.assertTrue(kwargs["check"])
            self.assertIn("-n", argv)
            self.assertIn("set nomodeline nobackup nowritebackup noundofile", argv)
            path = Path(argv[-1])
            editor.append(path)
            self.assertEqual(path.suffix, ".jsonc")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
            self.assertNotIn("hidden sample", path.read_text())
            doc = v.ConfigText(path.read_text()).data
            if len(editor) == 1:
                self.assertEqual(doc["user"]["name"], "old")
                self.assertEqual(doc["user"]["password-vault"], "host-samsung")
                self.assertIsNone(doc["user"]["hashedPassword-vault"])
                self.assertEqual(doc["host"], {"ip": "192.0.2.1", "adbKey-vault": None})
                self.assertIs(doc["enabled"], True)
                self.assertEqual(doc["machine"]["access"], "none")
                doc["user"].update(name="riley", **{"password-vault": "key-demo"})
                doc["machine"]["consumableNetwork"] = True
                doc["host"]["sshPort"] = 2222
            else:
                self.assertEqual(list(doc), ["enabled", "options"])
                if len(editor) in (2, 3):
                    self.assertTrue(doc["enabled"])
                    self.assertEqual(doc["options"]["services"]["daily-reboot"]["time"], "03:00")
                    if len(editor) == 2:
                        return  # quit without writing a new module
                    doc["options"]["services"]["daily-reboot"]["time"] = "04:15"
                else:
                    self.assertEqual(doc["options"]["services"]["daily-reboot"]["time"], "04:15")
                    doc["enabled"] = False
            path.write_text(json.dumps(doc))

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        with patch.dict(os.environ, VISUAL="nano", EDITOR="nano"), patch.object(io, "StringIO", Terminal), \
                patch("subprocess.run", side_effect=vim):
            self.config("samsung")
            self.config("samsung", "daily-reboot")
            self.assertEqual(self.writes, [host])
            self.config("samsung", "daily-reboot")
            self.config("samsung", "modules/android/services/daily-reboot")

        self.assertEqual(self.writes, [host] * 3)
        self.assertTrue(all(not p.parent.exists() for p in editor))
        saved = self.saved("matrix-host-samsung")
        self.assertEqual(saved["other"], "unchanged")
        self.assertEqual(saved["user"], "riley")
        self.assertEqual(saved["sshPort"], 2222)
        self.assertEqual(saved["password"], "hidden sample")
        self.assertEqual(json.loads(self.saved("config-services")["settings"]), {"roomIds": ["!sample"]})
        self.assertNotIn("hidden sample", saved["settings"])
        settings = json.loads(saved["settings"])
        self.assertEqual(settings["user"]["name"], "riley")
        self.assertFalse(settings["modules"]["modules/android/services/daily-reboot"]["enabled"])
        result = evaluate("""let
          v = import ./matrix/helpers/vault.nix {};
          data = (import ./matrix/helpers/host-data.nix {}).samsung;
          machine = (import ./matrix/helpers/machines.nix {}).samsung;
        in builtins.toJSON [data.user.name data.ssh.port machine.consumableNetwork
          (v.host-samsung.password == v.key-demo.key) (v.matrix-host-samsung.user == "riley")]""", self.cache)
        self.assertEqual(json.loads(result), ["riley", 2222, True, True, True])

    def test_host_login_reference_survives_organize_and_new_backup_ids(self):
        self.mixed_vault()
        with patch.object(v, "edit_config", side_effect=lambda text: text):
            self.config("mjolnir", "main/matrix")
        settings = self.saved("matrix-host-mjolnir")["settings"]
        self.assertNotIn("machine-secret", settings)
        self.assertEqual(json.loads(settings)["user"]["password-vault"], "host-mjolnir")
        expr = """let v = import ./matrix/helpers/vault.nix {};
          in assert v.host-mjolnir.password == "machine-secret";
             assert v.matrix-host-mjolnir.password == v.host-mjolnir.password; "ok" """
        self.assertEqual(evaluate(expr, self.cache), "ok")
        self.cli("organize", "--apply", self.preview())
        self.check_mixed_vault()
        data = json.loads(self.cache.read_text())
        data["items"]["host-mjolnir"]["_id"] = "backup-id"
        v.write_private(v.COPY_FILE, data)
        self.assertEqual(evaluate(expr, self.cache), "ok")

    def test_host_login_backfills_null_and_missing_references_only_on_save(self):
        source = """{
          "host": {}, "machine": {}, "modules": {},
          "user": {"name": "example", "password-vault": /* keep */ null}
        }"""
        host = self.add("host-nebuchadnezzar", fields=self.fields(
            password="hidden sample", settings=source))
        with patch.object(v, "edit_config", return_value=None) as edit:
            self.config("nebuchadnezzar")
            self.assertIn('/* keep */ "host-nebuchadnezzar"', edit.call_args.args[0])
            self.assertNotIn("hidden sample", edit.call_args.args[0])
        self.assertFalse(self.writes)
        with patch.object(v, "edit_config", side_effect=lambda text: text):
            self.config("nebuchadnezzar", "main/matrix")
            self.config("nebuchadnezzar")
        self.assertEqual(self.writes, [host])
        stored = v.open_item(self.ciphers[host], self.key, {})["settings"]
        self.assertIn('/* keep */ "host-nebuchadnezzar"', stored)
        self.assertNotIn("hidden sample", stored)
        self.assertIsNone(v.ConfigText(stored).data["user"]["hashedPassword-vault"])
        self.assertEqual(evaluate("""let
          f = import ./hosts/nebuchadnezzar/default.nix;
          host = f (builtins.mapAttrs (_: _: {}) (builtins.functionArgs f));
        in assert host.users.users.example.password == "hidden sample"; "ok" """, self.cache), "ok")

    def test_host_hash_and_explicit_key_override_remain_separate(self):
        source = json.dumps({"host": {}, "machine": {}, "modules": {},
                             "user": {"name": "example", "password-vault": "key-demo"}})
        self.add("host-osiris", fields=self.fields(password="old", hashedPassword="hidden sample", settings=source))
        self.add("key-demo", fields=self.fields(key="replacement"))
        with patch.object(v, "edit_config", side_effect=lambda text: text):
            self.config("osiris")
        saved = self.saved("host-osiris")["settings"]
        self.assertNotIn("hidden sample", saved)
        user = json.loads(saved)["user"]
        self.assertEqual(user["password-vault"], "key-demo")
        self.assertEqual(user["hashedPassword-vault"], "host-osiris")
        self.assertEqual(evaluate("""let h = (import ./matrix/helpers/vault.nix {}).host-osiris;
          in assert h.hashedPassword == "hidden sample" && h.password == "replacement"; "ok" """,
                                  self.cache), "ok")

    def test_host_note_is_not_a_general_key(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="example", password="hidden sample"))
        other = self.add("host-mjolnir", fields=self.fields(password="hidden sample"))
        for field, ref in [("password-vault", "host-mjolnir"), ("password-vault", other),
                           ("hashedPassword-vault", "host-nebuchadnezzar")]:
            self.config("nebuchadnezzar", "main/matrix", fail=True, stdin=json.dumps({
                "host": {}, "machine": {}, "user": {"name": "example", field: ref}}))
        self.config("nebuchadnezzar", "glab", fail=True, stdin=json.dumps({
            "enabled": True, "options": {"programs": {"glab": {"token-vault": "host-nebuchadnezzar"}}}}))
        self.assertFalse(self.writes)

    def test_host_without_a_password_can_use_a_key_id_and_keeps_its_public_adb_key(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="example", adbKey="example-public"))
        key = self.add_login("key-demo", "example", "hidden sample")
        retired = self.add_login("login-nebuchadnezzar", "example", "retired")
        self.ciphers[retired]["archivedDate"] = "2026-02-01T00:00:00Z"

        def editor(text):
            doc = json.loads(text)
            self.assertEqual(doc["host"]["adbKey-vault"], "host-nebuchadnezzar")
            self.assertNotIn("example-public", text)
            self.assertIsNone(doc["user"]["password-vault"])
            doc["user"]["password-vault"] = key
            return json.dumps(doc)

        with patch.object(v, "edit_config", side_effect=editor):
            self.config("nebuchadnezzar", "main/matrix")
        self.assertNotIn("hidden sample", self.saved("host-nebuchadnezzar")["settings"])
        self.assertEqual(evaluate("""let
          v = import ./matrix/helpers/vault.nix {};
          data = (import ./matrix/helpers/host-data.nix {}).nebuchadnezzar;
        in assert data.adb.publicKey == "example-public";
           assert v.host-nebuchadnezzar.password == "hidden sample"; "ok" """, self.cache), "ok")

    def test_host_switch_controls_inventory_monitor_and_build_targets(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="example", ip="192.0.2.1"))
        self.add("host-samsung", fields=self.fields(user="example", ip="192.0.2.2"))
        self.add("host-osiris", fields=self.fields(user="example", ip="192.0.2.3", public=True))
        self.add("matrix-host-logos", fields=self.fields(user="example", ip="192.0.2.4"))
        self.migrate("--disable", "osiris")
        self.assertFalse(json.loads(self.saved("host-osiris")["settings"])["enabled"])
        writes = self.writes.copy()
        self.migrate("--disable", "osiris")
        self.assertEqual(self.writes, writes)
        # A legacy host with a checkout file can be disabled too.
        with patch.object(v, "edit_config", side_effect=lambda text: text.replace('"enabled": true', '"enabled": false', 1)):
            self.config("logos", "main/matrix")
        self.assertIn("disabled", self.message)
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="logos"):
            self.cli("pull", fail=True)
        self.assertIn("disabled", self.message)
        self.cli("pull")
        expr = """let
          lib = import <nixpkgs/lib>;
          hostName = "nebuchadnezzar";
          net = (import ./matrix/helpers/network-helper.nix {}).forHost hostName;
          machines = import ./matrix/helpers/machines.nix {};
          m = machines.${hostName};
          mod = import ./matrix/system/matrix {
            lib = lib // { mkMerge = builtins.head; getExe = _: ""; };
            config = {
              networking = { inherit hostName; };
              services.matrix.monitor.enable = false;
              services.matrix.securityUpdates.enable = false;
              programs.nx-vault.cli = "";
            };
            pkgs = {
              python3 = "/test";
              writeText = name: text: if builtins.elem name
                [ "matrix-hosts.json" "matrix-devices.json" "matrix-build-targets.json" ]
                then "registry@" + name + "@" + text + "@" else "";
              writeTextFile = _: "";
              writeShellApplication = app: app.text;
            };
          };
        in assert !(machines ? osiris || machines ? logos);
           assert !(net.hosts ? logos || net.publicHosts ? osiris);
           assert !(net.canReach hostName "osiris" || net.canReach "logos" hostName);
           assert net.hostAt "192.0.2.3" == null;
           assert m.sync.hotspotHost == null;
           mod.config.services.matrix.package"""
        script = evaluate(expr, self.cache)

        def registry(name):
            return json.loads(script.split("registry@matrix-" + name + ".json@")[1].split("@")[0])

        self.assertEqual([h["hostName"] for h in registry("hosts")], ["nebuchadnezzar"])
        self.assertEqual([h["hostName"] for h in registry("devices")], ["nebuchadnezzar", "samsung"])
        self.assertEqual(list(registry("build-targets")), ["samsung"])
        for name in ("osiris", "logos"):
            with patch.object(v, "edit_config", side_effect=lambda text: text.replace('"enabled": false', '"enabled": true', 1)):
                self.config(name, "main/matrix")
        self.assertEqual(evaluate("""let net = import ./matrix/helpers/network-helper.nix {};
          in assert net.canReach "nebuchadnezzar" "osiris" && net.hosts ? logos; "ok" """, self.cache), "ok")

    def test_disabled_links_are_skipped_without_editing_peers(self):
        source = json.dumps({"user": {"name": "example"}, "host": {}, "modules": {}, "machine": {
            "access": ["logos", "samsung"], "sudoReaders": ["logos"],
            "sync": {"pairs": [{"source": {"host": "logos"}, "target": {}},
                               {"source": {}, "target": {"host": "logos"}},
                               {"source": {}, "target": {"host": "samsung"}}]}}})
        self.add("host-nebuchadnezzar", fields=self.fields(settings=source))
        self.add("host-samsung", fields=self.fields(user="example"))
        self.add("host-logos", fields=self.fields(user="example"))
        self.config("logos", "main/matrix", stdin=json.dumps({
            "enabled": False, "user": {"name": "example"}, "machine": {}, "host": {}}))
        result = evaluate("""let
          n = (import ./matrix/helpers/network-helper.nix {}).forHost "nebuchadnezzar";
          m = n.self.machine;
          manager = import ./matrix/home/sync-backup-manager {
            lib = import <nixpkgs/lib>;
            hostName = "nebuchadnezzar";
            pkgs = {};
            config.services.sync-backup-manager = {
              pairs = [{ name = "skip"; source.host = "logos"; target = {}; interval = "1h"; }];
              backups = [];
              notify.enable = false;
            };
          };
        in assert manager.config.systemd.user.services == {};
           builtins.toJSON [n.self.access m.sudoReaders (map (p: p.target.host) m.sync.pairs)]""", self.cache)
        self.assertEqual(json.loads(result), [["samsung"], [], ["samsung"]])
        self.assertEqual(self.saved("host-nebuchadnezzar")["settings"], source)
        for enabled in (0, "false", None):
            self.config("logos", "main/matrix", fail=True, stdin=json.dumps({
                "enabled": enabled, "user": {"name": "example"}, "machine": {}, "host": {}}))
            self.assertIn("enabled", self.message)

    def test_adb_migration_upgrades_existing_hosts_and_uses_only_public_material(self):
        source = """{
          "version": 2, "hostNix": "{ ... }: {}", "modules": {}, "enabled": false,
          "host": {"adbKey": /* trust */ "example-public"}, "user": {"name": "example"},
          "machine": {"system": "nixos", "architecture": "x86_64", "access": "all"}
        }"""
        laptop = self.add("matrix-host-nebuchadnezzar", fields=self.fields(settings=source))
        self.add("host-logos", fields=self.fields(user="example", adbKey="phone-public"))
        self.migrate("nebuchadnezzar", "logos")
        writes = self.writes.copy()
        self.migrate("nebuchadnezzar", "logos")
        self.assertEqual(self.writes, writes)
        saved = v.open_item(self.ciphers[laptop], self.key, {})["settings"]
        self.assertNotIn("example-public", saved)
        self.assertNotIn("adbKey", self.saved("host-logos"))
        self.assertIn('/* trust */ "key-nebuchadnezzar-adb"', saved)
        self.assertFalse(v.ConfigText(saved).data["enabled"])
        self.assertEqual(self.saved("key-nebuchadnezzar-adb")["pub"], "example-public")
        self.assertEqual(self.saved("key-logos-adb")["pub"], "phone-public")
        trusted = """let
          lib = import <nixpkgs/lib>;
          hostName = "logos";
          module = import ./matrix/helpers/configured-host.nix { inherit lib hostName; system = "android"; };
          args = { inherit lib hostName; };
          body = module (builtins.mapAttrs (n: _: args.${n} or {}) (lib.functionArgs module));
        in builtins.toJSON body.android.adb.trustedKeys"""
        self.assertEqual(json.loads(evaluate(trusted, self.cache)), ["phone-public"])
        self.cli("item", "edit", "key-logos-adb", "pub", stdin="rotated")
        other = self.add("key-other", fields=self.fields(key="hidden sample", publicKey="other-public"))
        self.add("key-private", fields=self.fields(key="hidden sample"))

        def editor(text):
            self.assertNotIn("example-public", text)
            return text.replace('"key-nebuchadnezzar-adb"', json.dumps(other)).replace('"enabled": false', '"enabled": true')

        with patch.object(v, "edit_config", side_effect=editor):
            self.config("nebuchadnezzar")
        self.assertEqual(self.writes[-1], laptop)
        self.assertEqual(json.loads(evaluate(trusted, self.cache)), ["other-public", "rotated"])
        self.assertEqual(evaluate("""let net = import ./matrix/helpers/network-helper.nix {};
          in assert net.hosts.nebuchadnezzar.adbKey == "other-public";
             assert net.hosts.logos.adbKey == "rotated"; "ok" """, self.cache), "ok")
        for host in ({"adbKey": "raw"}, {"adbKey-vault": "key-private"}, {"adbKey-vault": "key-missing"}):
            self.config("nebuchadnezzar", "main/matrix", fail=True, stdin=json.dumps({
                "host": host, "machine": v.ConfigText(source).data["machine"], "user": {"name": "example"}}))
        with patch.object(v, "edit_config", side_effect=lambda text: text.replace('"key-logos-adb"', "null")):
            self.config("logos", "main/matrix")
        self.assertEqual(evaluate("""let n = import ./matrix/helpers/network-helper.nix {};
          in assert n.hosts.logos.adbKey == null; "ok" """, self.cache), "ok")

    def test_adb_migration_refuses_collisions_and_resumes(self):
        host = self.add("host-samsung", fields=self.fields(user="example", adbKey="example-public"))
        key = self.add("key-samsung-adb", fields=self.fields(pub="other-public"))
        self.migrate("samsung", fail=True)
        self.assertIn("key-samsung-adb", self.message)
        self.assertFalse(self.writes)
        self.ciphers.pop(key)
        self.reject = host
        self.migrate("samsung", fail=True)
        self.assertEqual(self.writes, [key])
        self.reject = None
        self.migrate("samsung")
        self.assertEqual(self.writes, [key, host])

    def test_main_matrix_combines_legacy_settings_with_sample_lists_and_preserves_modules(self):
        source = """{
          "host": {"ip": "192.0.2.6"},
          "user": {"name": "riley"},
          "machine": {
            // existing choice
            "access": "none", "sync": {"minBatteryPercent": 23}
          },
          "modules": {
            // only the app editor should change this
            "modules/home-manager/apps/glab": {"enabled": true, "options": {}}
          }
        }"""
        host = self.add("host-nebuchadnezzar", fields=self.fields(settings=source))
        self.add("host-mjolnir", fields=self.fields(user="other"))

        def editor(original):
            doc = v.ConfigText(original).data
            self.assertEqual(set(doc), {"enabled", "host", "user", "machine"})
            self.assertEqual(doc["host"]["ip"], "192.0.2.6")
            machine = doc["machine"]
            self.assertEqual(machine["system"], "nixos")
            self.assertEqual(machine["architecture"], "x86_64")
            self.assertEqual(machine["access"], "none")
            self.assertEqual(machine["sync"]["minBatteryPercent"], 23)
            self.assertEqual(machine["sync"]["hotspotHost"], "logos")
            self.assertTrue(machine["logs"]["loggerTargets"])
            self.assertTrue(machine["logs"]["logPaths"])
            self.assertEqual(machine["syncthing"]["documents"]["path"], "${home}/Documents/")
            self.assertEqual(machine["sync"]["pairs"][0]["target"]["path"], "${homeOf:mjolnir}/Storage/Pictures")
            return original.replace('"riley"', '"alex"').replace('"minBatteryPercent": 23', '"minBatteryPercent": 31')

        with patch.object(v, "edit_config", side_effect=editor):
            self.config("nebuchadnezzar", "main/matrix")
        stored = v.open_item(self.ciphers[host], self.key, {})["settings"]
        self.assertIn("// existing choice", stored)
        self.assertIn("// only the app editor should change this", stored)
        self.assertEqual(v.ConfigText(stored).data["modules"], v.ConfigText(source).data["modules"])
        value = evaluate("""let
          lib = import <nixpkgs/lib>;
          hostName = "nebuchadnezzar";
          module = import ./matrix/helpers/configured-host.nix { inherit lib hostName; system = "nixos"; };
          body = module (builtins.mapAttrs (_: _: null) (lib.functionArgs module));
          m = (import ./matrix/helpers/machines.nix {}).${hostName};
        in builtins.toJSON [
          (body.matrix.machine == m) m.sync.minBatteryPercent m.syncthing.documents.path
          (builtins.head m.sync.pairs).target.path (builtins.head m.logs.logPaths).path
        ]""", self.cache)
        self.assertEqual(json.loads(value), [True, 31, "/home/alex/Documents/", "/home/other/Storage/Pictures",
                                             "/home/alex/.local/share/matrix/nebuchadnezzar-sync_backup_logs.json"])
        self.assertEqual(self.writes, [host])

    def test_main_matrix_first_save_preserves_every_hosts_effective_settings(self):
        hosts = [file.parent.name for file in (ROOT / "hosts").glob("*/default.nix")]
        for i, host in enumerate(hosts):
            self.add("host-" + host, fields=self.fields(user=f"example{i}"))
        self.add("config-services", fields=self.fields(settings='{"card":"ABCD-1234"}'))
        self.cli("pull")
        expr = 'builtins.toJSON (import ./matrix/helpers/machines.nix {})'
        before = json.loads(evaluate(expr, self.cache))
        with patch.object(v, "edit_config", side_effect=lambda original: original):
            for host in hosts:
                self.config(host, "main/matrix")
        self.assertEqual(len(self.writes), len(hosts))
        self.assertEqual(json.loads(evaluate(expr, self.cache)), before)

    def test_main_host_vim_is_private_and_nix_joins_the_root_module(self):
        host = self.add("matrix-host-samsung", fields=self.fields(user="example", password="hidden sample"))
        source = """{ lib, hostName, ... }:
{
  # A real Nix expression
  example.result = lib.mkForce (hostName + "-updated");
}
"""
        run = subprocess.run
        paths = []

        def editor(argv, **kwargs):
            if argv[0] != "vim":
                return run(argv, **kwargs)
            path = Path(argv[-1])
            self.assertEqual(path.suffix, ".nix")
            self.assertIn("set filetype=nix", argv)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("hidden sample", path.read_text())
            paths.append(path)
            if len(paths) == 1:
                self.assertIn("pkgs", path.read_text())
                path.write_text(source)
            else:
                self.assertEqual(path.read_text(), source)

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        with patch("subprocess.run", side_effect=editor), patch.object(io, "StringIO", Terminal):
            self.config("samsung", "main/host")
            self.config("samsung", "main/host")
        self.assertEqual(self.writes, [host])
        self.assertTrue(all(not p.exists() for p in paths))
        self.assertEqual(json.loads(self.saved("matrix-host-samsung")["settings"])["machine"], {})
        cached = Path(str(self.cache) + ".samsung.nix")
        self.assertEqual(cached.stat().st_mode & 0o777, 0o600)
        self.assertEqual(cached.read_text(), source)
        cached.unlink()
        self.cli("pull")
        self.assertEqual(cached.read_text(), source)

        root = self.cache.parent / "hosts/samsung"
        root.mkdir(parents=True)
        (root / "default.nix").write_text('{ ... }: { example.result = "original"; }')
        expr = """let
          lib = import <nixpkgs/lib>;
          root = /. + builtins.dirOf (builtins.getEnv "MATRIX_VAULT_FILE");
          hostName = "samsung";
          host = import ./matrix/helpers/configured-host.nix { inherit lib root hostName; system = "android"; };
          evaluated = lib.evalModules {
            modules = [ host ./matrix/system/machine.nix { options.example.result = lib.mkOption { type = lib.types.str; }; } ];
            specialArgs = { inherit hostName; };
          };
        in evaluated.config.example.result"""
        self.assertEqual(evaluate(expr, self.cache), "samsung-updated")
        with patch.object(v, "edit_config", side_effect=lambda text: text.replace("example", "riley")) as edit:
            self.config("samsung")
            self.assertNotIn("hostNix", edit.call_args.args[0])
            self.assertNotIn("mkForce", edit.call_args.args[0])
        self.config("samsung", "modules/home-manager/apps/glab", stdin='{"enabled":true,"options":{}}')
        saved = json.loads(self.saved("matrix-host-samsung")["settings"])
        self.assertEqual(saved.pop("hostNix"), source)
        # Restore the minimal fixture's empty import list before evaluating it.
        self.config("samsung", stdin=json.dumps(dict(saved, modules={})))
        self.config("samsung", "main/host", stdin="\n")
        self.assertNotIn("hostNix", json.loads(self.saved("matrix-host-samsung")["settings"]))
        self.assertFalse(cached.exists())
        self.assertEqual(evaluate(expr, self.cache), "original")

    def test_main_sections_validate_before_saving(self):
        self.add("host-samsung", fields=self.fields(user="example"))
        self.config("samsung", "main/host", stdin='{ foo = "hidden sample"; broken = ; }', fail=True)
        self.assertIn("Invalid Nix", self.message)
        doc = {"user": {"name": "example"}, "host": {}}
        for machine in [{"sync": {"minBatteryPercent": 101}}, {"syncthing": {"example": {"ignore": []}}},
                        {"logs": {"logPaths": False}}, {"system": "other"}, {"architecture": "unknown"},
                        {"batteryExist": {"_type": "override", "priority": 10, "content": True}}]:
            self.config("samsung", "main/matrix", stdin=json.dumps(dict(doc, machine=machine)), fail=True)
        self.config("samsung", stdin=json.dumps(dict(doc, machine={}, modules={}, hostNix="{}")), fail=True)
        self.assertFalse(self.writes)

    def test_main_matrix_partial_sync_overrides_and_empty_folders(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="example"))
        self.config("nebuchadnezzar", "main/matrix", stdin="""{
          "host": {}, "user": {"name":"example"}, "machine": {
            "sync": {"minBatteryPercent": 40}, "syncthing": {},
            "logs": {"logPaths": []}
          }
        }""")
        result = evaluate("""let m = (import ./matrix/helpers/machines.nix {}).nebuchadnezzar;
          in builtins.toJSON [m.sync.hotspotHost m.sync.minBatteryPercent (builtins.length m.sync.pairs > 0)
            (m.syncthing == {}) m.logs.logPaths (builtins.length m.logs.loggerTargets > 0)]""", self.cache)
        self.assertEqual(json.loads(result), ["logos", 40, True, True, [], True])

    def test_config_applies_system_home_and_nested_keys_at_the_host_boundary(self):
        host = self.add("host-nebuchadnezzar", fields=self.fields(user="riley", ip="192.0.2.2"))
        key_id = self.add("key-example", fields=self.fields(key="hidden sample"))
        self.config("nebuchadnezzar", "ntfy", stdin=json.dumps({
            "enabled": True, "options": {"services": {"ntfy": {"port": 8099}}}}))
        self.config("nebuchadnezzar", "glab", stdin=json.dumps({
            "enabled": True, "options": {"programs": {"glab": {"token-vault": key_id}}}}))
        sections = [{"title": "example", "settings": {"type": "sftp", "pass-vault": "key-example"}}]
        self.config("nebuchadnezzar", "rclone", stdin=json.dumps({
            "enabled": True, "options": {"programs": {"rclone": {"sections": sections}}}}))
        self.config("nebuchadnezzar", "virt-manager", stdin='{"enabled":false,"options":{}}')
        settings = self.saved("host-nebuchadnezzar")["settings"]
        self.assertNotIn("hidden sample", settings)
        self.assertEqual(self.writes, [host] * 4)
        result = evaluate("""let
          lib = import <nixpkgs/lib>;
          module = import ./matrix/helpers/configured-host.nix {
            inherit lib; hostName = "nebuchadnezzar"; system = "nixos";
          };
          body = module (builtins.mapAttrs (_: _: null) (lib.functionArgs module));
          home = body.home-manager.users.riley;
          key = (import ./matrix/helpers/vault.nix {}).key-example.key;
        in builtins.toJSON [
          (builtins.elem ./modules/server/ntfy body.imports) body.services.ntfy.port
          (builtins.elem ./modules/system/apps/virt-manager body.imports) (body.programs ? virt-manager)
          (builtins.length (builtins.filter (i: i == ./modules/home-manager/apps/glab) home.imports))
          (home.programs.glab.token == key) ((builtins.head home.programs.rclone.sections).settings.pass == key)
          body.programs.miracast.user
        ]""", self.cache)
        self.assertEqual(json.loads(result), [True, 8099, False, False, 1, True, True, "riley"])

    def test_proton_key_vault_passes_only_the_runtime_item_name(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="riley", ip="192.0.2.2"))
        key_id = self.add("wireguard-proton-main-free", fields=self.fields(key="hidden sample"))
        self.add("key-office", notes=v.encrypt("[Interface]\nPrivateKey = hidden sample", v.SymKey(b"b" * 64)))
        main = "key-wireguard-proton-main_free"
        def edit(ref, fail=False):
            spec = {"enabled": True, "options": {"services": {"security-manager": {"proton-key-vault": ref}}}}
            self.config("nebuchadnezzar", "matrix/system/security-manager", stdin=json.dumps(spec), fail=fail)
        for ref, name in [(main, main), (key_id, main), ("key-office", "key-office")]:
            edit(ref)
            self.assertNotIn("hidden sample", self.saved("host-nebuchadnezzar")["settings"])
            result = evaluate("""let
              lib = import <nixpkgs/lib>;
              module = import ./matrix/helpers/configured-host.nix {
                inherit lib; hostName = "nebuchadnezzar"; system = "nixos";
              };
              body = module (builtins.mapAttrs (_: _: null) (lib.functionArgs module));
            in body.services.security-manager.proton-key-vault""", self.cache)
            self.assertEqual(result, name)
        edit("key-missing", fail=True)
        edit("hidden sample", fail=True)

    def test_proton_complete_download_repairs_a_key_pair_without_an_endpoint(self):
        worker = runpy.run_path(str(ROOT / "matrix/system/security-manager/proton.py"))
        stored = "wireguard-proton-main-free"
        name = "key-wireguard-proton-main_free"
        original = {"key": v.b64(b"a" * 32), "pub": v.b64(b"b" * 32)}
        item = self.add(stored, fields=self.fields(**original))
        self.cli("pull")
        with self.assertRaisesRegex(ValueError, "Missing WireGuard endpoint"):
            worker["profile"](self.saved(stored))
        secret = v.b64(b"c" * 32)
        peer = v.b64(b"d" * 32)
        download = (f"[Interface]\nPrivateKey = {secret}\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n"
                    f"[Peer]\nPublicKey = {peer}\nEndpoint = 192.0.2.7:51820\nAllowedIPs = 0.0.0.0/0")
        output = self.cli("item", "edit", name, "config", stdin=download + "\n")
        self.assertNotIn(secret, output + self.message)
        self.assertEqual(self.writes, [item])
        saved = self.saved(stored)
        self.assertEqual(saved["config"], download)
        self.assertEqual({k: saved[k] for k in original}, original)
        self.assertEqual(self.ciphers[item]["fields"][-1]["type"], 1)
        profile = worker["profile"](saved)
        self.assertIn(f"PrivateKey = {secret}", profile)
        self.assertIn(f"PublicKey = {peer}", profile)
        self.assertIn("Endpoint = 192.0.2.7:51820", profile)

    def test_proton_option_rename_keeps_saved_reference_and_comments_once(self):
        source = '''{
          "host": {}, "user": {"name": "riley"}, "machine": {},
          "modules": {"matrix/system/security-manager": {"enabled": true,
            "options": {"services": {"security-manager": {
              "protonProfile" /* chosen key */: "wireguard-proton-main-free",
              "protonAutoConnect": false
            }}}
          }}
        }'''
        host = self.add("host-nebuchadnezzar", fields=self.fields(settings=source))
        self.add("wireguard-proton-main-free", fields=self.fields(key="hidden sample"))
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="nebuchadnezzar", MATRIX_CONFIG_REPO=str(ROOT),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            self.cli("pull")
            self.cli("pull")
        self.assertEqual(self.writes, [host])
        saved = v.open_item(self.ciphers[host], self.key, {})["settings"]
        self.assertIn('"proton-key-vault" /* chosen key */: "key-wireguard-proton-main_free"', saved)
        self.assertNotIn("protonProfile", saved)
        self.assertIn('"protonAutoConnect": false', saved)

    def test_config_public_keys_never_receive_a_private_key(self):
        self.add("host-nebuchadnezzar", fields=self.fields(user="riley"))
        self.add("key-only", fields=self.fields(key="hidden sample"))
        key_id = self.add("key-pair", fields=self.fields(key="hidden sample", pub="sample public key"))
        settings = {"privateKey-vault": "key-pair", "publicKey-vault": "key-only"}
        spec = {"enabled": True, "options": {"services": {"ssh": settings}}}
        self.config("nebuchadnezzar", "matrix/system/ssh.nix", stdin=json.dumps(spec), fail=True)
        self.assertIn("public key", self.message)
        self.assertFalse(self.writes)
        settings["publicKey-vault"] = key_id
        self.config("nebuchadnezzar", "matrix/system/ssh.nix", stdin=json.dumps(spec))
        result = evaluate("""let
          lib = import <nixpkgs/lib>;
          module = import ./matrix/helpers/configured-host.nix {
            inherit lib; hostName = "nebuchadnezzar"; system = "nixos";
          };
          ssh = (module (builtins.mapAttrs (_: _: null) (lib.functionArgs module))).services.ssh;
        in builtins.toJSON [ (ssh.privateKey == "hidden sample") (ssh.publicKey == "sample public key") ]
        """, self.cache)
        self.assertEqual(json.loads(result), [True, True])

    def test_config_editor_hints_round_trip_across_all_systems(self):
        for system in ("nixos", "nix", "android"):
            machine = {"system": system}
            paths = v.config_options(ROOT, "example", machine=machine)["paths"]
            schemas = v.config_options(ROOT, "example", machine=machine, schemas=paths, editor=True)
            plain = v.config_options(ROOT, "example", machine=machine, schemas=paths)
            for path in paths:
                with self.subTest(system=system, path=path):
                    options = v.ConfigText.defaults(schemas[path])
                    self.assertEqual(options, v.ConfigText.defaults(plain[path]))
                    raw = json.dumps({"enabled": True, "options": options}, indent=2)
                    view, clean = v.ConfigText(raw).module_view(path, schemas[path], False)
                    self.assertEqual(v.ConfigText(view).data, json.loads(raw))
                    self.assertEqual(clean(view), raw)

    def test_config_all_importable_modules_and_defaults_round_trip(self):
        result = evaluate("""let
          lib = import <nixpkgs/lib>;
          c = import ./matrix/helpers/config-modules.nix { inherit lib; hostName = "samsung"; };
          check = path: _: c.configure (_: ref: ref) path { enabled = true; options = c.defaults path; } {};
        in builtins.deepSeq (lib.mapAttrs check c.catalog) (builtins.toJSON {
          inherit (c) catalog;
          glab = c.defaults "modules/home-manager/apps/glab";
          ntfy = c.defaults "modules/server/ntfy";
          openshell = c.defaults "modules/server/openshell";
          ntfyOff = c.configure (_: ref: ref) "modules/server/ntfy" { enabled=false; options={}; }
            { services = { ntfy.port = 7777; other.port = 80; }; };
        })""")
        data = json.loads(result)
        self.assertGreater(len(data["catalog"]), 200)
        self.assertEqual(data["catalog"]["modules/home-manager/firewall.nix"], "home")
        self.assertEqual(data["catalog"]["modules/android/repos/izzyondroid.nix"], "android")
        self.assertNotIn("modules/server/docker-network-pre-start.nix", data["catalog"])
        self.assertEqual(data["glab"]["programs"]["glab"], {"host": "gitlab.com", "package": None, "token-vault": None})
        self.assertEqual(data["ntfy"]["services"]["ntfy"]["port"], 8018)
        self.assertTrue(data["ntfy"]["services"]["ntfy"]["openFirewall"])
        self.assertIn("shells", data["openshell"]["services"]["openshell"])
        self.assertEqual(data["ntfyOff"], {"services": {"other": {"port": 80}}})
        with self.assertRaisesRegex(v.Failure, "Several modules match"):
            v.module_path("openshell", data["catalog"])
        self.assertEqual(v.module_path("server/openshell", data["catalog"]), "modules/server/openshell")

    def test_config_new_declaration_reaches_nix_module_evaluation(self):
        # A host created outside the command, and a separate portable module.
        root = self.cache.parent
        for folder in ("hosts/test", "modules/server/example", "modules/home-manager", "modules/system",
                       "modules/android", "profiles/home", "matrix/system", "matrix/home"):
            (root / folder).mkdir(parents=True)
        (root / "hosts/test/default.nix").write_text("{ hostName, ... }: { imports = []; }")
        (root / "modules/server/example/default.nix").write_text("""
          { config, lib, ... }: {
            options.example = {
              count = lib.mkOption { type = lib.types.int; default = 4; };
              apiToken = lib.mkOption { type = lib.types.str; };
              result = lib.mkOption { type = lib.types.bool; readOnly = true; };
            };
            config.example.result = config.example.count == 7 && config.example.apiToken == "sample";
          }
        """)
        self.cache.write_text(json.dumps({"version": 3, "items": {
            "key-test": {"key": "sample"},
            "host-test": {"settings": json.dumps({"modules": {"modules/server/example": {
                "enabled": True, "options": {"example": {"count": 7, "apiToken-vault": "key-test"}}
            }}})}
        }}))
        value = evaluate("""let
          lib = import <nixpkgs/lib>;
          root = /. + builtins.dirOf (builtins.getEnv "MATRIX_VAULT_FILE");
          hostName = "test";
          module = import ./matrix/helpers/configured-host.nix {
            inherit lib root hostName; system = "nixos";
          };
          evaluated = lib.evalModules { modules = [module]; specialArgs = { inherit hostName; }; };
        in builtins.toJSON evaluated.config.example.result""", self.cache)
        self.assertTrue(json.loads(value))

    def test_config_rejects_unsafe_edits_missing_hosts_and_stale_revisions(self):
        self.config("add", "samsung", fail=True)
        self.config("samsung", "../ntfy", fail=True)
        self.config("samsung", "unknown", fail=True)
        self.config("samsung", fail=True)
        host = self.add("host-samsung", fields=self.fields(user="riley"))
        for invalid in ['{secret', 'null', '{"enabled":true,"enabled":false}', '{"bad":NaN}',
                        '{"enabled":"true","options":{}}', '{"enabled":true,"options":{"imports":["./test"]}}',
                        '{"enabled":true,"options":{"services":{"daily-reboot":{"time":42}}}}']:
            with self.subTest(invalid=invalid):
                self.config("samsung", "daily-reboot", stdin=invalid, fail=True)
                self.assertNotIn("secret", self.message)
        for option in ({"appserviceToken": "hidden sample"}, {"appserviceToken-vault": "hidden sample"},
                       {"appserviceToken-vault": "key-absent"}):
            self.config("samsung", "sms-bridge", stdin=json.dumps({
                "enabled": True, "options": {"services": {"sms-bridge": option}}}), fail=True)
        self.stale = host
        self.config("samsung", "daily-reboot", stdin='{"enabled":true,"options":{}}', fail=True)
        self.assertIn("changed since", self.message)
        self.assertFalse(self.writes)
        # A conflicting name created after the pull must block a valid save.
        self.add("matrix-host-samsung")
        self.config("samsung", "main/host", stdin="{ ... }: {}", fail=True)
        self.assertIn("Multiple", self.message)
        self.assertFalse(self.writes)

    def test_jsonc_build_updates_only_changed_options_once_and_preserves_comments(self):
        source = r'''{
          // Each host stays independent
          "host": {"description": "https://example.invalid/a/*b*/?q=\"//\",}",},
          "user": {"name": "riley", "password-vault": "host-samsung"},
          "machine": {},
          "modules": {
            "modules/android/services/daily-reboot": {
              "enabled": false,
              "options": {"services": {"daily-reboot": {
                // Local choice
                "time": "05:47", /* keep this */
                "obsolete": {"before": ["a", "b"]},
              }}}
            },
            "modules/android/apps/amaze": {"enabled": true, "options": {}}
          }
        }'''
        host = self.add("host-samsung", fields=self.fields(settings=source, password="hidden sample", other="unchanged"))
        other = self.add("host-logos", fields=self.fields(settings=source))

        def stored(item_id):
            return v.open_item(self.ciphers[item_id], self.key, {})["settings"]

        self.cli("pull")
        self.assertEqual(stored(host), source)
        self.assertFalse(self.writes)
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="samsung", MATRIX_CONFIG_REPO=str(ROOT),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            self.cli("pull")
            self.assertIn("Updating changed module options", self.message)
            self.cli("pull")
            self.assertNotIn("Updating changed module options", self.message)
        self.assertEqual(self.writes, [host])
        self.assertEqual(stored(other), source)
        text = stored(host)
        self.assertIn('// "obsolete": {"before": ["a", "b"]}', text)
        self.assertIn('// Local choice', text)
        self.assertIn('/* keep this */', text)
        self.assertIn('"modules/android/apps/amaze": {"enabled": true, "options": {}}', text)
        cached = self.saved("host-samsung")
        self.assertEqual(cached["other"], "unchanged")
        doc = json.loads(cached["settings"])
        self.assertEqual(doc["host"], v.ConfigText(source).data["host"])
        spec = doc["modules"]["modules/android/services/daily-reboot"]
        self.assertFalse(spec["enabled"])
        self.assertEqual(spec["options"]["services"]["daily-reboot"], {"enable": False, "time": "05:47"})

        # Comment-only edits survive the next module edit and a fresh pull.
        self.config("samsung", "amaze", stdin='// New comment\n{"enabled": true, "options": {}}')
        edited = stored(host)
        self.assertIn("// Each host stays independent", edited)
        self.assertIn("/* keep this */", edited)
        self.assertIn("// New comment", v.ConfigText(edited).module("modules/android/apps/amaze"))
        self.cli("pull")
        self.assertEqual(json.loads(self.saved("host-samsung")["settings"]), doc)

    def test_config_reconciliation_keeps_user_entries_and_handles_all_removed_options(self):
        doc = v.ConfigText('''{"modules":{"demo":{"enabled":true,"options":{
          "old":1, "next":2,
          "table":{"custom":"settings"},
          "empty":{"one":1, "two":2},
          "items":[{"a":3,"b":4}],
          "last":true
        }}}}''')
        schema = {"demo": {"table": [{}], "items": [[]], "new": {"credential-vault": [None]}, "empty": {}}}
        updated = doc.reconcile(schema)
        self.assertEqual(updated.data["modules"]["demo"]["options"], {
            "table": {"custom": "settings"}, "items": [{"a": 3, "b": 4}],
            "new": {"credential-vault": None}, "empty": {}})
        self.assertIs(updated.reconcile(schema), updated)
        self.assertEqual(updated.reconcile({"demo": {}}).data["modules"]["demo"]["options"], {})
        for bad in ('{"a": 1, /* unfinished}', '{"x":false,// duplicate\n"x":true}', '{"x":NaN}',
                    '{,}', '{"x":[ /* missing */ ,]}'):
            with self.assertRaises(v.Failure):
                v.ConfigText(bad)

    def test_build_checks_revision_and_never_writes_a_backup(self):
        path = "modules/android/services/daily-reboot"
        source = json.dumps({"host": {}, "user": {"name": "riley"}, "machine": {},
                             "modules": {path: {"enabled": True, "options": {}}}})
        item = self.add("host-samsung", fields=self.fields(settings=source))
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="samsung", MATRIX_CONFIG_REPO=str(ROOT),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            self.stale = item
            self.cli("pull", fail=True)
            self.assertIn("changed since", self.message)
            self.assertFalse(self.cache.exists())
            self.stale = None
            v.write_private(v.SERVERS_FILE, ["https://primary.example.invalid", SERVER])
            self.cli("pull")
            self.assertIn("deferred", self.message)
            self.assertIn("services", json.loads(self.saved("host-samsung")["settings"])["modules"][path]["options"])
            self.assertEqual(v.open_item(self.ciphers[item], self.key, {})["settings"], source)
            self.assertFalse(self.writes)

    def test_offline_build_reconciles_the_cache_then_syncs_original_jsonc_when_online(self):
        path = "modules/android/services/daily-reboot"
        source = "// stored only on primary\n" + json.dumps({
            "host": {"ip": "192.0.2.8"}, "user": {"name": "riley"}, "machine": {},
            "modules": {path: {"enabled": True, "options": {"old": 5}}}})
        host = self.add("matrix-host-samsung", fields=self.fields(settings=source, ip="192.0.2.7"))
        self.cli("pull")
        fetched = json.loads(self.cache.read_text())["fetched"]
        self.assertEqual(self.saved("matrix-host-samsung")["ip"], "192.0.2.8")
        with patch.dict(os.environ, MATRIX_CONFIG_BUILD_HOST="samsung", MATRIX_CONFIG_REPO=str(ROOT),
                        XDG_RUNTIME_DIR=str(self.cache.parent)):
            with patch.object(v, "fetch", side_effect=v.Unreachable("offline")):
                self.cli("pull")
                self.assertIn("locally", self.message)
                self.assertEqual(json.loads(self.cache.read_text())["fetched"], fetched)
                cached = json.loads(self.saved("matrix-host-samsung")["settings"])
                options = cached["modules"][path]["options"]
                self.assertNotIn("old", options)
                self.assertEqual(options["services"]["daily-reboot"]["time"], "03:00")
                with patch.object(v, "edit_config", return_value=None) as edit:
                    self.config("samsung")
                    self.assertIn("// stored only on primary", edit.call_args.args[0])
                    self.assertIn('"old": 5', edit.call_args.args[0])
                self.cli("pull")
                self.assertNotIn("locally", self.message)
                self.assertFalse(self.writes)
            self.cli("pull")
        self.assertEqual(self.writes, [host])
        stored = v.open_item(self.ciphers[host], self.key, {})
        self.assertIn("// stored only on primary", stored["settings"])
        self.assertEqual(v.ConfigText(stored["settings"]).data, cached)
        self.assertEqual(stored["ip"], "192.0.2.7")

    def test_old_vault_config_commands_are_gone(self):
        with contextlib.redirect_stderr(io.StringIO()), patch.object(sys, "argv", ["nx-vault", "config", "list"]):
            with self.assertRaises(SystemExit) as failure:
                v.main()
        self.assertEqual(failure.exception.code, 2)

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

    def test_renew_deezer_uses_the_listed_key_and_preserves_the_login(self):
        site = "deezer.android.app"
        item = self.add_login(site, "test", "keep", folder=None, key="old", generate="old ARL instructions")
        self.cli("pull")
        with patch.dict(os.environ, NX_VAULT_YES="1", NX_VAULT_NEW_EXPIRE="unknown"), \
                patch.object(shutil, "which", return_value=None):
            self.cli("renew", "key-deezer", stdin="sample-arl-value")
        self.assertIn("arl cookie", self.message)
        self.assertNotIn("sample-arl-value", self.message)
        self.assertIn("website", self.cli("key", "list", "deezer"))
        login = self.saved(site)
        self.assertEqual(self.writes, [item])
        self.assertEqual((login["key"], login["password"], login["expire"]), ("sample-arl-value", "keep", "unknown"))
        self.assertEqual(login["generate"], "old ARL instructions")

    def test_renew_due_uses_the_deezer_cookie_prompt(self):
        site = "deezer.android.app"
        self.add_login(site, "test", "keep", folder=None, key="old", expiry="2000-01-01")
        with patch.dict(os.environ, NX_VAULT_YES="1", NX_VAULT_NEW_EXPIRE="unknown"), \
                patch.object(shutil, "which", return_value=None):
            self.cli("renew", stdin="fresh")
        self.assertIn("arl cookie", self.message)
        self.assertEqual(self.saved(site)["key"], "fresh")

    def test_renew_website_keys_checks_conflicts_before_writing(self):
        self.add_login("gitlab.com", "test", "keep", folder=None, key="old")
        self.add_login("deezer.android.app", "test", "keep", folder=None, key="old")
        self.add("key-deezer", fields=self.fields(key="other"))
        with patch.dict(os.environ, NX_VAULT_YES="1", NX_VAULT_NEW_EXPIRE="never", NX_VAULT_NEW_VALUE="fresh"):
            self.cli("renew", "key-gitlab", "key-deezer", fail=True)
            self.assertIn("Multiple", self.message)
            self.assertFalse(self.writes)
            self.cli("renew", "key-gitlab")
        self.assertEqual(self.saved("gitlab.com")["key"], "fresh")
        self.assertEqual(self.saved("gitlab.com")["password"], "keep")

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

    def test_clipboard_cached_logins_and_cards(self):
        first = self.add_login("Example", "demo-a", "hidden sample")
        second = self.add_login("Example", "demo-b", "different")
        key = v.SymKey(b"b" * 64)
        card = self.add("Travel", type=3, card={k: v.encrypt(x, key) for k, x in
                        dict(number="0000", code="012", expMonth="3", expYear="2031").items()})
        self.add("Note", fields=self.fields(password="hidden sample"))
        self.add("Archived", type=1, archivedDate="2026-02-01", login={"username": v.encrypt("demo", key)})
        self.cli("pull")
        self.http.reset_mock()
        fields = ["user", "password"]
        self.assertEqual(json.loads(self.cli("clipboard", "--json")), {"items": [
            dict(id=first, name="Example", kind="login", fields=fields),
            dict(id=second, name="Example", kind="login", fields=fields),
            dict(id=card, name="Travel", kind="card", fields=["number", "code", "date"]),
        ]})
        with patch.object(v.subprocess, "run") as run:
            for ident, field, value in [(first, "user", b"demo-a"), (first, "password", b"hidden sample"),
                                        (card, "number", b"0000"), (card, "code", b"012"), (card, "date", b"03/31")]:
                self.assertEqual(self.cli("clipboard", "--copy", ident, field), "")
                run.assert_called_once_with(["wl-copy", "--sensitive", "--type", "text/plain;charset=utf-8"],
                                            input=value, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                            check=True, timeout=4)
                run.reset_mock()
            for ident, field in [(first, "notes"), (card, "password"), ("missing", "user")]:
                self.cli("clipboard", "--copy", ident, field, fail=True)
            run.assert_not_called()
            run.side_effect = OSError("hidden sample")
            self.cli("clipboard", "--copy", first, "password", fail=True)
        self.http.assert_not_called()

    def test_clipboard_incomplete_cache(self):
        self.cli("clipboard", "--json", fail=True)
        self.cache.write_text("{")
        self.cli("clipboard", "--json", fail=True)
        card = dict(kind="card", name="Travel", _id="sample", expMonth="13", expYear="2031", code="000")
        self.cache.write_text(json.dumps({"items": {}, "blocks": {"Travel": [card]}}))
        self.assertEqual(json.loads(self.cli("clipboard", "--json"))["items"][0]["fields"], ["code"])
        self.cli("clipboard", "--copy", "sample", "date", fail=True)
        self.http.assert_not_called()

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
        listing = subprocess.check_output(command + ["list"], cwd=CHECKOUT, env=env, text=True)
        self.assertIn("Demo maker", listing)
        self.assertIn("key-demo-site", listing)
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        with subprocess.Popen(command + ["demo-site"], cwd=CHECKOUT, env=env, stdin=slave, stdout=slave, stderr=slave,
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
