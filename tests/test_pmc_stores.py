"""Run the checkout's Android commands with temporary projects and no network."""

from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).parent))
from test_pmc_build_publish import PmcCase, ROOT, SCRIPT

sys.path.insert(0, str(ROOT / "matrix/home/project-manager"))
import pmc_fdroid as fdroid
import pmc_play as play


CERT = "ab" * 32
APP = "org.example.app"
VERSION = "2.0.0"
COMMIT = "1" * 40
RUNNER = "/home/runner/work/sample/sample"


def split_recipe():
    entries = []
    for n, (abi, target) in enumerate(fdroid.FLUTTER_TARGETS.items(), 1):
        entries.append(f"""  - versionName: 1.0.0
    versionCode: {100 + n}
    commit: old
    subdir: apps/flutter
    sudo:
      - mkdir -p /home/runner/work/sample
      - chown -R vagrant /home/runner
    output: build/app/outputs/flutter-apk/app-{abi}-release.apk
    binary: https://github.com/example/sample/releases/download/v%v/sample-%v-{abi}.apk
    prebuild:
      - export repo=/home/runner/work/sample/sample
      - cd ../../..
      - mv {APP} $repo
      - pushd $repo/apps/flutter
      - export PUB_CACHE=$(pwd)/.pub-cache
      - popd
      - mv $repo {APP}
    build:
      - export repo=/home/runner/work/sample/sample
      - cd ../../..
      - mv {APP} $repo
      - pushd $repo/apps/flutter
      - export PUB_CACHE=$(pwd)/.pub-cache
      - flutter build apk --release --split-per-abi --target-platform={target}
      - popd
      - mv $repo {APP}
""")
    return f"""License: MIT
RepoType: git
Repo: https://github.com/example/sample.git

Builds:
{''.join(entries)}
AllowedAPKSigningKeys: {CERT}
AutoUpdateMode: Version
UpdateCheckMode: Tags
VercodeOperation:
  - 10 * %c + 1
  - 10 * %c + 2
  - 10 * %c + 3
CurrentVersion: 1.0.0
CurrentVersionCode: 103
"""


class RepositoryTest(PmcCase):
    """Manage both stores outside a checkout without building or uploading."""

    def setUp(self):
        super().setUp()
        self.branch = self.home
        self.test_app = APP + ".test"
        self.main = self.home / "releases"
        self.env.update(PMC_FDROID_TEST_REPO_URL="https://example.invalid/test",
                        PMC_FDROID_REPO_URL="https://example.invalid/release")
        for root, app, versions in [
            (self.repo, self.test_app, [(4, "2.0.0-test.4"), (5, "2.0.0-test.5")]),
            (self.main, APP, [(61, "1.3.2"), (62, "1.3.2"), (63, "1.3.2"), (64, "2.0.0")]),
        ]:
            (root / "repo").mkdir(parents=True)
            (root / "repo/index-v1.json").write_text('{"packages":{}}')
            listing = dict(packageName=app, localized={
                "en-US": dict(name="Example", summary="Small app", description="Full description",
                              whatsNew="Fixed login"),
                "tr-TR": dict(name="Örnek", summary="Yeni sürüm")})
            files = [dict(versionCode=n, versionName=v, apkName=f"{app}_{n}.apk") for n, v in versions]
            (root / "public.json").write_text(json.dumps(dict(apps=[listing], packages={app: files})))
        self.tool("curl", r"""
[[ -z $OFFLINE ]] || exit 22
case "$*" in
    *example.invalid/test/index-v1.json*) cp "$PMC_FDROID_TEST_REPO/public.json" "${!#}" ;;
    *example.invalid/release/index-v1.json*) cp "$PMC_FDROID_REPO/public.json" "${!#}" ;;
    *) exit 99 ;;
esac
""")
        folder = self.project.parent / "Store/scripts"
        folder.mkdir(parents=True)
        self.manager = folder / "publish-fdroid-manage.sh"
        self.manager.write_text(SCRIPT + r"""
# PMC_REPO_MANAGE=1
[[ $# == 0 && $PMC_ASK == 0 && $PMC_ANSWER_SURE == y && $PMC_ANSWER_UPLOAD == y ]]
[[ $PMC_ANSWER_CHECK == n && -z $PMC_ANSWER_FILES && -z $PMC_BUILD_PUBLISH ]]
root=$PMC_FDROID_REPO
if [[ $PMC_ANSWER_REPO == test ]]; then root=$PMC_FDROID_TEST_REPO; fi
cmp -s "$root/public.json" "$PMC_REPO_SNAPSHOT"
echo "$PMC_ANSWER_REPO $PMC_ANSWER_ACTION $PMC_ANSWER_PICK" >> "$LOG"
if [[ $PMC_ANSWER_ACTION == edit ]]; then
    echo "$PMC_ANSWER_FIELD $PMC_ANSWER_LOCALE $PMC_ANSWER_TEXT" >> "$LOG"
fi
""")

    def test_global_listing_prefers_public_data_and_has_local_fallback(self):
        self.assertIn("remove <repo>", self.pmc("repo", "-h").stdout)
        result = self.pmc("repo", "manage", PMC_ANSWER_ACTION="remove", PMC_ANSWER_SURE="y")
        for value in ("test (published)", "myrepo (published)", self.test_app, "2.0.0-test.4", "code 63"):
            self.assertIn(value, result.stdout)
        self.assertNotIn("Full description", result.stdout)
        app = self.pmc("repo", "manage", "myrepo", APP).stdout
        self.assertIn("Full description", app)
        self.assertIn("Fixed login", app)
        self.assertNotIn(self.test_app, app)
        self.assertIn("Örnek", self.pmc("repo", "manage", "myrepo", "--lang=tr-TR").stdout)
        offline = self.pmc("repo", "manage", "test", OFFLINE="1")
        self.assertIn("local copy", offline.stdout)
        self.assertIn("No apps", offline.stdout)
        self.assertEqual(self.log.read_text(), "")

    def test_remove_targets_only_explicit_versions_or_all(self):
        self.pmc("repo", "remove", "test", self.test_app, "test-4", "4", PMC_ANSWER_FILES="unrelated.apk")
        self.pmc("repo", "remove", "myrepo", APP, "62", "61")
        self.pmc("repo", "remove", "main", APP, "2.0.0")
        self.pmc("repo", "remove", "test", self.test_app, "all")
        self.assertEqual(self.log.read_text().splitlines(), [
            f"test versions {self.test_app}_4.apk",
            f"main versions {APP}_62.apk {APP}_61.apk",
            f"main versions {APP}_64.apk",
            f"test versions {self.test_app}_5.apk {self.test_app}_4.apk"])

    def test_incomplete_ambiguous_or_unknown_targets_do_nothing(self):
        self.pmc("test", "--manage", success=False)
        for args in [("remove",), ("remove", "test"), ("remove", "test", self.test_app),
                     ("remove", "test", self.test_app, "all", "5"),
                     ("remove", "test", self.test_app, "5", "9"),
                     ("remove", "myrepo", APP, "1.3.2"), ("remove", "myrepo", APP, "../6"),
                     ("remove", "test", APP, "all"), ("remove", "other", APP, "all"),
                     ("edit", "myrepo", APP, "notes", "61"), ("edit", "myrepo", APP, "title", " "),
                     ("edit", "myrepo", APP, "notes", "1.3.2", "Ambiguous"),
                     ("edit", "myrepo", APP, "title", "Text", "--lang=../en")]:
            with self.subTest(args=args):
                result = self.pmc("repo", *args, success=False)
                self.assertNotIn("No terminal", result.stderr)
                if "1.3.2" in args:
                    self.assertIn("Android code", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_invalid_public_file_and_repeated_test_number_stop_before_changes(self):
        public = self.repo / "public.json"
        index = json.loads(public.read_text())
        versions = index["packages"][self.test_app]
        versions[0]["apkName"] = "../other.apk"
        public.write_text(json.dumps(index))
        self.pmc("repo", "remove", "test", self.test_app, "all", success=False)
        versions[0]["apkName"] = self.test_app + "_4.apk"
        versions[1]["versionName"] = "2.1.0-test.4"
        public.write_text(json.dumps(index))
        self.pmc("repo", "remove", "test", self.test_app, "test-4", success=False)
        self.assertEqual(self.log.read_text(), "")

    def test_edit_passes_one_listing_or_one_build_and_its_language(self):
        self.pmc("repo", "edit", "myrepo", APP, "title", "Example Pro")
        self.pmc("repo", "edit", "test", self.test_app, "notes", "test-4", "Yeni sürüm", "--lang", "tr-TR")
        self.pmc("repo", "edit", "myrepo", APP, "notes", "61", "--", "- Fixed login\n- Added tabs")
        self.assertEqual(self.log.read_text().splitlines(), [
            f"main edit {APP}", "title en-US Example Pro",
            f"test edit {self.test_app}_4.apk", "notes tr-TR Yeni sürüm",
            f"main edit {APP}_61.apk", "notes en-US - Fixed login", "- Added tabs"])

    def test_ask_menu_waits_for_confirmation(self):
        command = ["pmc", "repo", "manage", "--ask"]
        settings = dict(cwd=self.home, env=self.env, capture_output=True, text=True,
                        start_new_session=True, timeout=10)
        piped = subprocess.run(command, input="1\n3\n1\ny\n", **settings)
        self.assertNotEqual(piped.returncode, 0)
        self.assertIn("No terminal", piped.stderr)
        for confirmation in (b"\n", b"y\n"):
            master, terminal = os.openpty()
            try:
                # test, remove, only app (automatically selected), newest version
                os.write(master, b"1\n3\n1\n" + confirmation)
                result = subprocess.run(command, stdin=terminal, **settings)
                self.assertEqual(result.returncode, 0, result.stderr)
                if confirmation == b"\n":
                    self.assertEqual(self.log.read_text(), "")
            finally:
                os.close(master)
                os.close(terminal)
        self.assertEqual(self.log.read_text(), f"test versions {self.test_app}_5.apk\n")


class PublishTest(PmcCase):
    def setUp(self):
        super().setUp()
        pmc = self.home / "pmc"
        pmc.write_text(pmc.read_text().replace("/unused/bin/pmc-", str(self.home) + "/pmc-"))
        self.env.update(CERT=CERT, ID=APP, VERSION=VERSION, COMMIT=COMMIT)
        self.spec = self.builds / "release-2.0.0.json"
        self.notes = {"version": VERSION, "versionCode": 11, "applicationId": APP,
                      "fdroid": {"en-US": "Main notes", "tr-TR": "Yenilikler"},
                      "playstore": {"en-US": "Play notes"}}
        self.spec.write_text(json.dumps(self.notes))
        self.remote = self.home / "remote.json"
        self.existing = {"id": 29, "tag_name": "v2.0.0", "assets": [{"id": 40, "name": "sample.apk"}],
                         "body": "Keep these notes"}
        self.remote.write_text(json.dumps(self.existing))
        self.tool("pmc-github", f'exec python3 -I -B "{ROOT}/matrix/home/project-manager/pmc_github.py" "$@"')
        self.tool("git", """
case "$*" in
    'branch --show-current') echo "${BRANCH:-v2.0.0}" ;;
    *'remote get-url origin') echo https://github.com/example/sample.git ;;
    'rev-parse HEAD') echo "$COMMIT" ;;
    'rev-parse --show-toplevel') pwd ;;
    'status --porcelain'*) if [[ -n $FAIL_STATUS ]]; then exit 40; fi; echo "${DIRTY:-}" ;;
    'tag --list') echo v1.0.0 ;;
    log*) echo 'Improve the display'; echo '#12 Add a bookmark' ;;
    *) exit 2 ;;
esac
""")
        self.tool("gh", r"""
case "$*" in
    'api repos/example/sample/commits/refs/tags/'*) echo "${TAG_COMMIT:-${PUSHED:-$COMMIT}}" ;;
    'api repos/example/sample/commits/v'*) echo unrelated-branch ;;
    'api repos/example/sample/commits/'*) echo "${PUSHED:-$COMMIT}" ;;
    'api repos/example/sample/releases/tags/'*)
      [[ -n $REFERENCE ]] || exit 1
      echo "$REFERENCE" ;;
    'api --paginate '*'/compare/'*) echo '{"commits":[{"parents":[{}],"commit":{"message":"First remote title\nbody"}},{"parents":[{},{}],"commit":{"message":"Merged"}},{"parents":[{}],"commit":{"message":"Second remote title"}}]}' ;;
    'api --paginate '*)
      if [[ -n $GH_DATA ]]; then echo "$GH_DATA"
      elif [[ -n $EXISTS ]]; then
        jq -s . "$HOME/remote.json"
      else echo '[]'; fi ;;
    'api '*matching-refs*) echo "${TAG_MATCHES:-[]}" ;;
    'api '*'/git/ref/tags/'*)
      if [[ -s $HOME/current-tag ]]; then cat "$HOME/current-tag"; else echo oldcommit; fi ;;
    'api repos/example/sample/releases/29') cat "$HOME/remote.json" ;;
    'api --method PATCH '*'/releases/assets/'*)
      echo "gh $*" >> "$LOG"
      if [[ -n $FAIL_RENAME && $6 == name=sample.apk && ${4##*/} != 40 ]]; then exit 7; fi
      jq --argjson id "${4##*/}" --arg name "${6#name=}" \
        '(.assets[] | select(.id == $id)).name = $name' "$HOME/remote.json" > "$HOME/updated"
      mv "$HOME/updated" "$HOME/remote.json"
      if [[ -n $LOST_REPLY && $6 == name=*.previous ]]; then exit 7; fi ;;
    'api --method DELETE '*'/releases/assets/'*)
      echo "gh $*" >> "$LOG"
      jq --argjson id "${4##*/}" 'del(.assets[] | select(.id == $id))' "$HOME/remote.json" > "$HOME/updated"
      mv "$HOME/updated" "$HOME/remote.json" ;;
    'api --method PATCH '*'/git/refs/tags/'*)
      echo "gh $*" >> "$LOG"
      if [[ -n $FAIL_TAG ]]; then exit 7; fi
      if [[ -z $UNCHANGED_TAG ]]; then echo "${6#sha=}" > "$HOME/current-tag"; fi ;;
    'release upload '*)
      echo "gh $*" >> "$LOG"
      shift 3
      id="$(jq '[.assets[].id, 99] | max + 1' "$HOME/remote.json")"
      while [[ $1 != -R ]]; do
        digest="sha256:$(sha256sum "$1" | cut -d' ' -f1)"
        jq --arg name "${1##*/}" --argjson id "$id" --arg digest "${BAD_DIGEST:-$digest}" \
          '.assets += [{name:$name,id:$id,digest:$digest,state:"uploaded"}]' \
          "$HOME/remote.json" > "$HOME/updated"
        mv "$HOME/updated" "$HOME/remote.json"
        if [[ -n $FAIL_UPLOAD ]]; then exit 1; fi
        shift
        ((++id))
      done ;;
    'release download '*)
      if [[ -n $NO_DOWNLOAD ]]; then exit 23; fi
      while [[ $1 != -D ]]; do shift; done
      echo "2.0.0 11" > "$2/sample.apk" ;;
    'release create '*)
      echo "gh $*" >> "$LOG"
      while [[ $1 != --notes-file ]]; do shift; done
      cat "$2" >> "$LOG" ;;
    'release view '*)
      if [[ -n $GH_STATUS ]]; then echo "$GH_STATUS"
      else echo '{"tagName":"v2.0.0","assets":[{"name":"sample.apk"}]}'; fi ;;
    *) echo "gh $*" >> "$LOG" ;;
esac
""")
        self.tool("apksigner", 'echo "certificate SHA-256 digest: $CERT"')
        self.tool("jarsigner", 'echo "jar verified."')
        self.tool("keytool", 'echo "SHA256: $CERT"')
        self.tool("aapt2", r"""
read -r name code < "$3"
echo "package: name='${ACTUAL_ID:-$ID}' versionCode='$code' versionName='$name'"
echo "application-label:'Sample'"
echo "native-code: '${ABI:-arm64-v8a}'"
if [[ -n $DEBUGGABLE ]]; then echo application-debuggable; fi
""")
        self.tool("bundletool", r"""
case "$*" in
  *@package) echo "$ID" ;;
  *@android:versionName) echo "$VERSION" ;;
  *@android:versionCode) echo "${BUNDLE_CODE:-11}" ;;
  *) exit 9 ;;
esac
""")
        self.tool("pmc-play", r"""
case $1 in
  check) echo '{"name":"1.0.0","code":10}' ;;
  status) echo "Play status $3 $4" ;;
  publish) echo "Play $3 $4 ${5##*/} $6 $7 $(jq -r '.playstore["en-US"]' "$8")" >> "$LOG" ;;
  *) exit 2 ;;
esac
""")
        self.tool("pmc-fdroid", r"""
case $1 in
 prepare)
   if [[ -n $RECIPE ]]; then echo "$RECIPE"
   else echo '{"previousVersion":"1.0.0","previousCode":10}'; fi > "$2/fdroid.json" ;;
 check)
   if [[ $4 == --apk ]]; then
     [[ -f $5 ]] || exit 1
     echo "verify ${5##*/}" >> "$LOG"
   fi
   exit 0 ;;
 submit) echo "F-Droid $3 $(cat "$2/notes/en-US.txt")" >> "$LOG"
   echo '{"iid":44,"sha":"new"}' ;;
 *) exit 2 ;;
esac
""")
        self.tool("curl", 'exit 22')
        self.tool("glab", r"""
case "$*" in
  *' user') echo '{"username":"dev"}' ;;
  *'merge_requests?'*) echo '[{"source_branch":"org.example.app-2.0.0","iid":31,"state":"opened"}]' ;;
  *'merge_requests/31') echo '{"iid":31,"title":"Update","state":"opened","web_url":"https://example.invalid/31","head_pipeline":{"id":31,"project_id":111,"status":"failed"}}' ;;
  *'pipelines/31/jobs?'*) echo '[{"status":"failed","name":"lint","web_url":"https://example.invalid/job"}]' ;;
  *) exit 55 ;;
esac
""")
        self.script = self.scripts / "build-apk-release.sh"
        self.script.write_text(SCRIPT + r"""
echo "build $PMC_ANSWER_VERSION $PMC_ANSWER_CODE $PMC_BUILD_AAB $PMC_APK_ABI" >> "$LOG"
echo "$PMC_ANSWER_VERSION ${BUILT_CODE:-$PMC_ANSWER_CODE}" > "$PMC_OUTPUT/sample.apk"
if [[ $PMC_BUILD_AAB == 1 && -z ${NO_BUNDLE:-} ]]; then touch "$PMC_OUTPUT/sample.aab"; fi
""")
        self.main = self.home / "releases"
        (self.main / "apps").mkdir(parents=True)
        (self.main / "apps/sample.conf").write_text(f"APP_ID={APP}\nRELEASE_CERT={CERT}\n")
        (self.main / "repo").mkdir()
        self.index = self.main / "repo/index-v1.json"
        self.index.write_text(json.dumps({"packages": {APP: [
            {"versionName": "1.0.0", "versionCode": 10, "signer": CERT}]}}))
        (self.scripts / "publish-apk-release.sh").write_text(SCRIPT + r"""
# PMC_FDROID_REPO
[[ $PMC_ANSWER_REMOVE_OLD == y && $PMC_ANSWER_RESTORE == n ]]
echo "repo $PMC_ANSWER_APP $PMC_ANSWER_VERSION $PMC_ANSWER_CODE ${PMC_ANSWER_FILES##*/} $(cat "$PMC_ANSWER_NOTES/tr-TR.txt") $PMC_REPUBLISH" >> "$LOG"
""")
        (self.project / "secrets").mkdir()
        self.key = self.project / "secrets/playstore.json"
        self.key.write_text("{}")
        # A fixture must never read or refresh a developer's real vault.
        self.vault = self.home / "vault.json"
        self.env.update(MATRIX_VAULT_FILE=str(self.vault), MATRIX_VAULT_ACCESS=str(self.home / "access.json"))
        self.tool("nx-vault", 'echo "unexpected pull" >> "$LOG"; exit 1')

    def test_requires_destination_and_valid_release_before_work(self):
        for args in [(), ("ftp",), ("github", "--version", "v2.0.0"), ("all,",), ("myrepo", "--", "x.apk")]:
            self.pmc("publish", *args, success=False)
        self.pmc("publish", "github", BRANCH="main", success=False)
        for data in ["{}", "[]", '{"version":"3.0.0"}', '{"version":"2.0.0","fdroid":{}}',
                     json.dumps(dict(self.notes, fdroid={"../": "unsafe"})),
                     json.dumps(dict(self.notes, playstore={"en": "x" * 501})), json.dumps(self.notes) * 2]:
            self.spec.write_text(data)
            self.pmc("publish", "all", success=False)
        self.spec.unlink()
        for command in ["publish", "republish"]:
            result = self.pmc(command, "github", success=False)
            self.assertIn(str(self.spec), result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_debug_only_and_no_implicit_prompt(self):
        (self.scripts / "run-apk-debug.sh").write_text(SCRIPT + 'echo "run $PMC_ASK" >> "$LOG"')
        for variant in ["release", "test"]:
            self.pmc("run", variant, success=False)
        self.pmc("run")
        self.pmc("--ask", "run", "debug")
        self.assertEqual(self.log.read_text().splitlines(), ["run 0", "run 1"])
        (self.scripts / "show-text-value.sh").write_text(SCRIPT + 'answer EXAMPLE "A value"')
        result = self.pmc("scripts", "show-text-value", success=False)
        self.assertIn("PMC_ANSWER_EXAMPLE", result.stderr)
        self.assertIn("--ask", result.stderr)

    def test_ask_can_use_a_terminal_without_dev_tty_and_never_answers_from_a_pipe(self):
        # A project shell can pass the open terminal to pmc but deny access
        # to /dev/tty. A new session reproduces that even on an ordinary host.
        (self.scripts / "show-text-value.sh").write_text(SCRIPT + r"""
value="$(answer DEMO "Enter a value")"
choice="$(choose "Choose one" first second)"
answer_yes ACCEPT "Use the value?" n || exit 2
printf '%s %s\n' "$value" "$choice" >> "$LOG"
""")
        command = ["pmc", "scripts", "show-text-value"]
        answers = "terminal value\n2\ny\n"
        settings = dict(cwd=self.branch, env=self.env, capture_output=True, text=True,
                        timeout=6, start_new_session=True)
        piped = subprocess.run([*command, "--ask"], input=answers, **settings)
        self.assertNotEqual(piped.returncode, 0)
        self.assertIn("No terminal", piped.stderr)
        self.assertEqual(self.log.read_text(), "")
        master, terminal = os.openpty()
        try:
            os.write(master, answers.encode())
            default = subprocess.run(command, stdin=terminal, **settings)
            self.assertNotEqual(default.returncode, 0)
            self.assertIn("PMC_ANSWER_DEMO", default.stderr)
            self.assertEqual(self.log.read_text(), "")
            enabled = subprocess.run([*command, "--ask"], stdin=terminal, **settings)
            self.assertEqual(enabled.returncode, 0, enabled.stderr)
            self.assertEqual(self.log.read_text(), "terminal value second\n")
        finally:
            os.close(terminal)
            os.close(master)

    def test_no_variant_or_failed_question_never_starts_a_build(self):
        (self.branch / "settings.gradle").touch()
        (self.branch / "build.gradle").write_text("plugins { id 'com.android.application' }")
        (self.branch / "gradlew").write_text('echo gradle >> "$LOG"')
        for args in [("build",), ("apk", "build"), ("build", "--ask"), ("publish", "--ask")]:
            with self.subTest(args=args):
                # The test process may have a terminal. Detach even when
                # checking --ask so a missing terminal is deterministic.
                result = subprocess.run(["pmc", *args], cwd=self.branch, env=self.env,
                                        capture_output=True, stdin=subprocess.DEVNULL,
                                        text=True, timeout=5, start_new_session=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("no terminal" if "--ask" in args else "Missing input", result.stderr)
                self.assertEqual(self.log.read_text(), "")

    def test_fdroid_wizard_is_visible_with_a_project_repository_manager(self):
        (self.scripts / "publish-fdroid-manage.sh").write_text('echo unexpected >> "$LOG"')
        result = self.pmc("fdroid", success=False)
        self.assertIn("pmc fdroid --ask", result.stderr)
        result = self.pmc("fdroid", "status", "--ask", success=False)
        self.assertIn("wizard is not built into this pmc", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_github_gets_commit_titles_and_no_bundle(self):
        self.pmc("publish", "github")
        calls = self.log.read_text()
        self.assertIn("build 2.0.0 11 0 arm64-v8a", calls)
        self.assertIn("gh release create v2.0.0", calls)
        self.assertIn("- Add a bookmark\n- Improve the display", calls)
        self.assertNotIn("Main notes", calls)
        self.assertNotIn(".aab", calls)
        self.assertFalse((self.builds / "sample.aab").exists())

    def test_direct_repo_is_independent_of_github(self):
        self.tool("gh", 'echo "UNEXPECTED" >> "$LOG"; exit 2')
        self.pmc("publish", "myrepo", "--version=2.0.0", BRANCH="main")
        self.assertEqual(self.log.read_text().splitlines(),
                         ["build 2.0.0 11 0 arm64-v8a", "repo sample 2.0.0 11 sample.apk Yenilikler 0"])

    def test_unchanged_release_reuses_checked_files_across_stores(self):
        self.pmc("publish", "github")
        self.notes["fdroid"]["tr-TR"] = "Updated"
        self.spec.write_text(json.dumps(self.notes))
        result = self.pmc("publish", "myrepo")
        self.assertIn("Skipping the build", result.stderr)
        self.assertIn("sample.apk Updated", self.log.read_text())
        self.assertEqual(self.log.read_text().count("build "), 1)
        self.pmc("publish", "playstore")
        self.assertEqual(self.log.read_text().count("build "), 2)
        self.assertIn("Skipping the build", self.pmc("publish", "playstore").stderr)
        self.pmc("publish", "github")
        self.assertNotIn("aab", self.log.read_text().split("gh release create")[-1])
        self.assertEqual(self.log.read_text().count("build "), 2)
        (self.builds / "sample.aab").unlink()
        self.pmc("publish", "playstore")
        self.assertEqual(self.log.read_text().count("build "), 3)

    def test_modified_missing_or_incompatible_apk_is_rebuilt(self):
        apk = self.builds / "sample.apk"
        self.pmc("publish", "myrepo")
        apk.write_text("changed")
        self.pmc("publish", "myrepo")
        apk.unlink()
        self.pmc("publish", "myrepo")
        self.env["COMMIT"] = "2" * 40
        self.pmc("publish", "myrepo")
        self.notes["versionCode"] = 15
        self.spec.write_text(json.dumps(self.notes))
        self.pmc("publish", "myrepo")
        self.pmc("publish", "myrepo", "--flavor", "other")
        self.assertEqual(self.log.read_text().count("build "), 6)
        self.pmc("publish", "myrepo", "--flavor", "other", DEBUGGABLE="1", success=False)
        self.assertEqual(self.log.read_text().count("repo sample"), 6)

    def test_reuse_test_apk_on_retry_and_when_the_same_file_is_live(self):
        self.setup_test_signer()
        script = self.scripts / "publish-apk-test.sh"
        script.write_text(script.read_text() + '\nif [[ -n ${FAIL_SEND:-} ]]; then exit 1; fi\n')
        self.pmc("test", FAIL_SEND="1", success=False)
        self.assertIn("Skipping the build", self.pmc("test").stderr)
        apk = self.builds / "sample-test.apk"
        entry = dict(versionName="2.0.0-test.1", versionCode=1002000001, signer=CERT,
                     hashType="sha256", hash=hashlib.sha256(apk.read_bytes()).hexdigest())
        (self.repo / "repo").mkdir()
        index = self.repo / "repo/index-v1.json"
        index.write_text(json.dumps({"packages": {APP + ".test": [entry]}}))
        self.assertIn("Skipping the build", self.pmc("test").stderr)
        self.assertEqual(self.log.read_text().count("build "), 1)
        entry["hash"] = "3" * 64
        index.write_text(json.dumps({"packages": {APP + ".test": [entry]}}))
        self.pmc("test")
        self.assertIn("build 2.0.0-test.2", self.log.read_text())
        self.pmc("test", DIRTY=" M source")
        self.assertIn("build 2.0.0-test.3", self.log.read_text())
        self.pmc("test", BRANCH="v2.1.0")
        self.assertIn("build 2.1.0-test.1", self.log.read_text())

    def test_standalone_test_build_can_be_published_without_recompiling(self):
        self.setup_test_signer()
        builder = self.scripts / "build-apk-test.sh"
        builder.write_text(builder.read_text().replace(
            'echo "$SET_NAME $SET_CODE" > "$PMC_OUTPUT/sample-test.apk"',
            'echo "$SET_NAME $SET_CODE" > "$WORK/output"\nsave_file "$WORK/output" sample-test.apk\nbuild_done test'))
        self.pmc("apk", "build", "test")
        self.assertIn("Skipping the build", self.pmc("test").stderr)
        self.assertEqual(self.log.read_text().count("build "), 1)
        withdrawn = self.repo / "cache/withdrawn"
        withdrawn.mkdir(parents=True)
        (withdrawn / f"{APP}.test_1002000001.apk").touch()
        self.pmc("test")
        self.assertIn("build 2.0.0-test.2", self.log.read_text())

    def test_standalone_release_from_a_temporary_copy_records_the_checkout(self):
        git = self.home / "git"
        self.tool("git", '[[ $PWD != "$HOME/staging" ]] || exit 1\n' + git.read_text())
        self.script.write_text(SCRIPT + r"""
enter_branch top
echo build >> "$LOG"
echo "2.0.0 11" > "$WORK/output"
save_file "$WORK/output" sample.apk
mkdir -p "$HOME/staging"
cd "$HOME/staging"
build_done release
""")
        self.pmc("apk", "build", "release")
        self.assertIn("Skipping the build", self.pmc("publish", "myrepo").stderr)
        self.assertEqual(self.log.read_text().count("build"), 1)

    def test_github_only_accounts_for_higher_codes_on_older_split_apks(self):
        self.spec.write_text(json.dumps({"version": VERSION, "applicationId": APP}))
        self.tool("curl", r"""
[[ $* == *"https://example.invalid/repo/index-v1.json"* ]] || exit 22
echo '{"packages":{"org.example.app":[{"versionName":"1.3.2","versionCode":63},
  {"versionName":"1.3.2","versionCode":62}],"another.app":[{"versionCode":1234}]}}' > "${!#}"
""")
        cached = self.builds / "sample-v1.9.0.apk"
        cached.write_text("1.9.0 7\n")
        release = {"tag_name": "v1.9.0", "assets": [
            {"name": cached.name, "digest": "sha256:" + hashlib.sha256(cached.read_bytes()).hexdigest()}]}
        self.pmc("publish", "github", GH_DATA=json.dumps([release]), PMC_FDROID_REPO_URL="https://example.invalid/repo")
        calls = self.log.read_text()
        self.assertIn("build 2.0.0 64 0 arm64-v8a", calls)
        self.assertIn("gh release create v2.0.0", calls)
        self.assertNotIn("repo sample", calls)

    def test_shared_code_can_be_reused_for_a_new_store_but_increases_for_a_correction(self):
        self.spec.write_text(json.dumps({"version": VERSION, "applicationId": APP}))
        self.index.write_text(json.dumps({"packages": {APP: [
            {"versionName": VERSION, "versionCode": 36, "signer": CERT}]}}))
        (self.builds / "version-codes.tsv").write_text("11\t2.0.0\tolder\n")
        self.pmc("publish", "github")
        self.assertIn("build 2.0.0 36 0 arm64-v8a", self.log.read_text())
        self.log.write_text("")
        self.pmc("republish", "github", EXISTS="1")
        self.assertIn("build 2.0.0 37 0 arm64-v8a", self.log.read_text())

    def test_invalid_application_ids_stop_before_store_access(self):
        for app in ["bad/name", "org.example-foo", "org..app", "org.1app", "app", APP + "\n"]:
            with self.subTest(app=app):
                for args in [("myrepo",), ("--status",)]:
                    self.pmc("publish", *args, PMC_ANSWER_APP_ID=app, success=False)
                self.spec.write_text(json.dumps(dict(self.notes, applicationId=app)))
                self.pmc("publish", "github", success=False)
                self.spec.write_text(json.dumps(self.notes))
        self.assertEqual(self.log.read_text(), "")

    def flutter_project(self):
        self.script.unlink()
        (self.branch / "android/app").mkdir(parents=True)
        (self.branch / "android/app/build.gradle").write_text(f'applicationId "{APP}"\n')
        (self.branch / "pubspec.yaml").write_text("name: flutter_sample\nversion: 1.0.0+10\n")
        (self.key.parent / "sample.jks").touch()
        self.env["ANDROID_KEYSTORE_PASSWORD"] = "example"
        with ZipFile(self.home / "sample.aab", "w") as bundle:
            bundle.writestr("base/manifest/AndroidManifest.xml", "example")
        self.tool("flutter", r"""
echo "flutter $*" >> "$LOG"
case "$2" in
  apk) mkdir -p build/app/outputs/flutter-apk
       echo "2.0.0 11" > build/app/outputs/flutter-apk/app-release.apk ;;
  appbundle) mkdir -p build/app/outputs/bundle/release
       cp "$HOME/sample.aab" build/app/outputs/bundle/release/app-release.aab ;;
  *) exit 3 ;;
esac
""")
        self.tool("keytool", r"""
case "$*" in
  *"-alias release "*) echo "SHA256: $CERT" ;;
  *"-alias "*) echo "SHA256: 0011" ;;
  *"-printcert"*) echo "SHA256: $CERT" ;;
  *) echo "other, PrivateKeyEntry"; echo "release, PrivateKeyEntry" ;;
esac
""")
        self.tool("apksigner", r"""
if [[ $1 == sign ]]; then
    [[ $* == *"--ks-key-alias release "* ]] || exit 1
    cp "${@: -1}" "${@: -2:1}"
else echo "certificate SHA-256 digest: $CERT"; fi
""")
        self.tool("zipalign", 'cp "$4" "$5"')

    def test_flutter_uses_previous_signer_and_only_builds_a_bundle_for_play(self):
        self.flutter_project()
        self.spec.write_text(json.dumps({"version": VERSION, "fdroid": self.notes["fdroid"],
                                         "playstore": self.notes["playstore"]}))
        apk = ("flutter build apk --release --target-platform=android-arm64 --split-per-abi "
               "--android-project-arg=force-version-code-ignoring-abi=true --build-name=2.0.0 --build-number=11")
        for destinations in [("myrepo",), ("myrepo", "playstore")]:
            with self.subTest(destinations=destinations):
                self.log.write_text("")
                result = self.pmc("publish", *destinations)
                self.assertIn("Alias:    release", result.stderr)
                calls = self.log.read_text().splitlines()
                self.assertEqual(calls.count(apk), 1)
                if "playstore" in destinations:
                    self.assertIn("flutter build appbundle --release --build-name=2.0.0 --build-number=11", calls)
                    self.assertIn(f"Play {APP} production sample-v2.0.0.aab 2.0.0 11 Play notes", calls)
                else:
                    self.assertFalse(any("appbundle" in c for c in calls))
                    self.assertFalse(list(self.builds.glob("*.aab")))
        self.assertIn("1.0.0+10", (self.branch / "pubspec.yaml").read_text())

    def test_flutter_prefers_project_sdk_and_checks_version_before_release(self):
        self.flutter_project()
        pin = self.branch / ".fvmrc"
        sdk = self.project / "tools/flutter/bin"
        sdk.mkdir(parents=True)
        (self.home / "flutter").rename(sdk / "builder")
        self.tool("flutter", r"""
if [[ $* == '--version --machine' ]]; then
  echo '{"frameworkVersion":"3.40.0"}'
else
  exec "$(dirname "$0")/builder" "$@"
fi
""")
        (self.home / "flutter").rename(sdk / "flutter")
        self.tool("flutter", 'echo "wrong SDK" >> "$LOG"; exit 9')
        for value in ['{"flutter":"3.39.0"}', "invalid"]:
            with self.subTest(pin=value):
                pin.write_text(value)
                result = self.pmc("publish", "myrepo", success=False)
                self.assertIn(".fvmrc", result.stderr)
                self.assertEqual(self.log.read_text(), "")
        pin.write_text('{"flutter":"3.40.0"}')
        result = self.pmc("publish", "myrepo")
        self.assertIn("Flutter 3.40.0 matches .fvmrc", result.stderr)
        self.assertIn("flutter build apk", self.log.read_text())
        self.assertNotIn("wrong SDK", self.log.read_text())

    def test_ambiguous_or_wrong_signing_alias_does_not_start_flutter(self):
        self.flutter_project()
        result = self.pmc("publish", "playstore", success=False)
        self.assertIn("ANDROID_KEY_ALIAS", result.stderr)
        self.pmc("publish", "myrepo", ANDROID_KEY_ALIAS="other", success=False)
        self.tool("keytool", 'echo "first, PrivateKeyEntry"; echo "second, PrivateKeyEntry"; echo "SHA256: 0011"')
        result = self.pmc("publish", "myrepo", success=False)
        self.assertIn("None of the keys", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_signing_passwords_only_reach_the_signing_tools(self):
        self.flutter_project()
        del self.env["ANDROID_KEYSTORE_PASSWORD"]
        (self.key.parent / "key.properties").write_text(
            "storeFile=sample.jks\nkeyAlias=release\nstorePassword=sample-store\nkeyPassword=sample-key\n")
        for name in ("keytool", "apksigner", "jarsigner", "flutter", "pmc-play", "zipalign"):
            body = (self.home / name).read_text()
            self.tool(name, r"""
case "${0##*/}:$1" in
  keytool:-list) [[ $PMC_KS_PASS == sample-store && ! -v PMC_KEY_PASS ]] || exit 20 ;;
  apksigner:sign|jarsigner:-keystore)
    [[ $PMC_KS_PASS == sample-store && $PMC_KEY_PASS == sample-key ]] || exit 21 ;;
  *) [[ ! -v PMC_KS_PASS && ! -v PMC_KEY_PASS ]] || exit 22 ;;
esac
[[ $* != *sample-store* && $* != *sample-key* ]] || exit 23
""" + body)
        result = self.pmc("publish", "playstore")
        self.assertIn(f"Play {APP} production", self.log.read_text())
        for password in ("sample-store", "sample-key"):
            self.assertNotIn(password, result.stdout + result.stderr + self.log.read_text())

    def test_flutter_test_configures_android_before_gradle(self):
        self.flutter_project()
        (self.scripts / "publish-apk-test.sh").write_text(SCRIPT + r"""
# PMC_FDROID_TEST_REPO
APP_ID=org.example.app.test
echo "uploaded $PMC_ANSWER_VERSION" >> "$LOG"
""")
        self.tool("flutter", r"""
[[ $* == "build apk --config-only --release --target-platform=android-arm64" ]] || exit 10
echo prepared >> "$LOG"
touch android/local.properties
""")
        (self.branch / "android/gradlew").write_text(r"""
test -f local.properties || exit 11
grep -q 'abiFilters.add("arm64-v8a")' "$4" || exit 12
echo "gradle $*" >> "$LOG"
mkdir -p ../build/app/outputs/apk/release
echo "2.0.0-test.1 1002000001" > ../build/app/outputs/apk/release/sample.apk
""")
        self.pmc("test", ACTUAL_ID=APP + ".test", ANDROID_KEY_ALIAS="release")
        commands = self.log.read_text().splitlines()
        self.assertEqual(commands[0], "prepared")
        self.assertIn("assembleRelease -Ptarget-platform=android-arm64", commands[1])
        self.assertEqual(commands[2:], ["uploaded 2.0.0-test.1"])

    def test_published_tag_and_compare_when_previous_commit_is_missing_locally(self):
        data = [{"tag_name": name, "assets": []} for name in ["v3.0.0", "v1.7.0", "v1.6.0"]]
        self.pmc("publish", "github", BRANCH="release/v2.0", GH_DATA=json.dumps(data))
        calls = self.log.read_text()
        self.assertIn("- First remote title\n- Second remote title", calls)
        self.assertNotIn("Merged", calls)
        self.assertNotIn("body", calls)

    def test_shared_branch_and_tag_name_uses_annotated_tag_commit(self):
        matches = json.dumps([{"ref": "refs/tags/v2.0.0", "object": {"sha": "a" * 40}}])
        result = self.pmc("publish", "github", TAG_MATCHES=matches, TAG_COMMIT="b" * 40, success=False)
        self.assertIn("different commit", result.stderr)
        self.assertEqual(self.log.read_text(), "")
        self.pmc("publish", "github", TAG_MATCHES=matches, TAG_COMMIT=COMMIT)
        self.assertIn("gh release create v2.0.0", self.log.read_text())

    def test_failed_checks_do_not_replace_existing_files(self):
        previous = self.builds / "sample.apk"
        previous.write_bytes(b"known good")
        self.pmc("publish", "github", FAIL_STATUS="1", success=False)
        self.assertEqual(self.log.read_text(), "")
        self.pmc("publish", "github", ABI="x86", success=False)
        self.assertEqual(previous.read_bytes(), b"known good")

    def test_script_checks_configuration_before_build(self):
        (self.scripts / "publish-apk-release.sh").write_text(SCRIPT + """
# PMC_FDROID_REPO
# PMC_CHECK_REPO=1
if [[ $PMC_ANSWER_CHECK == y ]]; then die "Missing store settings"; fi
echo "sent" >> "$LOG"
""")
        result = self.pmc("publish", "myrepo", success=False)
        self.assertIn("Missing store settings", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_monorepo_custom_build_uses_pubspec_when_no_prior_build_exists(self):
        flutter = self.branch / "apps/flutter"
        (flutter / "android").mkdir(parents=True)
        pubspec = flutter / "pubspec.yaml"
        pubspec.write_text("name: flutter_test\nversion: 1.9.9+41\n")
        self.spec.write_text(json.dumps({"version": VERSION, "applicationId": APP}))
        self.pmc("publish", "github")
        self.assertIn("build 2.0.0 42 0 arm64-v8a", self.log.read_text())
        self.assertIn("1.9.9+41", pubspec.read_text())

    def test_all_routes_one_build(self):
        self.pmc("publish", "all", "github")
        calls = self.log.read_text().splitlines()
        self.assertEqual(calls.count("build 2.0.0 11 1 arm64-v8a"), 1)
        self.assertIn("repo sample 2.0.0 11 sample.apk Yenilikler 0", calls)
        self.assertIn(f"Play {APP} production sample.aab 2.0.0 11 Play notes", calls)
        self.assertIn("F-Droid 11 Main notes", calls)
        self.assertNotIn(".aab", next(c for c in calls if c.startswith("gh ")))

    def use_play_vault(self):
        account = dict(type="service_account", token_uri="https://oauth2.googleapis.com/token",
                       client_email="publisher@example.invalid", private_key="sample-private\nsecond line")
        self.vault.write_text(json.dumps({"version": 3, "items": {
            "key-playstore": {"key": json.dumps(account, indent=2)},
            "key-other": {"key": "unrelated-secret"}}}))
        # Use the real credential reader, with only the Google connection mocked.
        client = self.home / "pmc-play"
        self.tool("pmc-play", r"""
set -eu
[[ $2 == - && $* != *sample-private* ]]
if env | grep -Fq sample-private; then exit 88; fi
python3 -I -B -c '
from pathlib import Path
import runpy,sys
play = runpy.run_path(sys.argv[1])
try:
    info = play["service_account"](Path("-"))
except play["PlayError"] as exc:
    sys.exit(str(exc))
assert info["private_key"] == "sample-private\nsecond line"
' "${PLAY_CLIENT}"
echo "vault $1" >> "$LOG"
""" + client.read_text())
        self.env.update(PLAY_CLIENT=str(ROOT / "matrix/home/project-manager/pmc_play.py"))

    def test_all_and_status_read_shared_play_key_without_a_project_copy(self):
        self.use_play_vault()
        self.key.unlink()
        status = self.pmc("publish", "playstore", "--status", "--version", VERSION)
        self.assertIn("Play status", status.stdout)
        sent = self.pmc("publish", "all", "--version", VERSION)
        calls = self.log.read_text()
        self.assertEqual([line for line in calls.splitlines() if line.startswith("vault ")],
                         ["vault status", "vault check", "vault publish"])
        self.assertLess(calls.index("vault check"), calls.index("build "))
        self.assertIn(f"Play {APP} production sample.aab", calls)
        for private in ("sample-private", "unrelated-secret"):
            self.assertNotIn(private, status.stdout + status.stderr + sent.stdout + sent.stderr + calls)
            for file in self.project.rglob("*"):
                if file.is_file():
                    self.assertNotIn(private.encode(), file.read_bytes())
        self.assertFalse(self.key.exists())

    def test_play_prefers_vault_and_never_uses_a_broken_or_duplicate_entry(self):
        self.use_play_vault()
        self.pmc("publish", "playstore", "--status")
        self.assertEqual(self.log.read_text(), "vault status\n")
        self.log.write_text("")
        for item in [{"_duplicates": 2}, {}, {"key": "sample-private"},
                     {"key": json.dumps({"type": "service_account", "token_uri": "https://example.invalid"})}]:
            self.vault.write_text(json.dumps({"items": {"key-playstore": item}}))
            result = self.pmc("publish", "all", success=False)
            self.assertIn("key-playstore", result.stderr)
            self.assertNotIn("sample-private", result.stdout + result.stderr)
        self.vault.write_text("invalid sample-private")
        result = self.pmc("publish", "playstore", success=False)
        self.assertIn("matrix vault pull", result.stderr)
        self.assertNotIn("sample-private", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_missing_vault_copy_is_refreshed_noninteractively_only_for_play(self):
        self.use_play_vault()
        self.key.unlink()
        self.vault.rename(self.home / "server.json")
        (self.home / "access.json").touch()
        self.tool("nx-vault", r"""
[[ $1 == pull && ! -t 0 && ! -v NX_VAULT_PASSWORD ]] || exit 1
echo pull >> "$LOG"
cp "$HOME/server.json" "$MATRIX_VAULT_FILE"
""")
        self.pmc("publish", "myrepo", "--status")
        self.assertFalse(self.vault.exists())
        self.pmc("publish", "playstore", "--status", NX_VAULT_PASSWORD="unused")
        self.assertEqual(self.log.read_text(), "pull\nvault status\n")

    def test_empty_vault_keeps_legacy_play_key_and_explains_missing_setup(self):
        self.vault.write_text('{"items":{}}')
        result = self.pmc("publish", "playstore", "--status")
        self.assertIn("Play status", result.stdout)
        self.key.unlink()
        result = self.pmc("publish", "all", success=False)
        self.assertIn("matrix vault key add playstore", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_reproducible_fdroid_release_reads_existing_github_asset_without_writing(self):
        recipe = {"githubBinary": "example/sample", "allowedSigners": [CERT], "previousCode": 10}
        self.spec.write_text(json.dumps({"version": VERSION, "fdroid": self.notes["fdroid"], "applicationId": APP}))
        for settings in [{}, {"REFERENCE": json.dumps(self.existing), "PUSHED": "other"}]:
            self.pmc("publish", "fdroid", RECIPE=json.dumps(recipe), **settings, success=False)
        self.assertEqual(self.log.read_text(), "")
        self.pmc("publish", "fdroid", RECIPE=json.dumps(recipe), REFERENCE=json.dumps(self.existing))
        self.assertEqual(self.log.read_text().splitlines(), [
            "build 2.0.0 11 0 arm64-v8a", "verify sample.apk", "F-Droid 11 Main notes"])

    def test_fdroid_verifies_apk_name_and_signer_before_publishing_to_any_store(self):
        recipe = {"githubBinary": "example/sample", "allowedSigners": ["fe" * 32], "previousCode": 10}
        self.pmc("publish", "github", "fdroid", RECIPE=json.dumps(recipe), success=False)
        self.assertEqual(self.log.read_text().splitlines(), ["build 2.0.0 11 0 arm64-v8a"])
        recipe["allowedSigners"] = [CERT]
        self.pmc("publish", "github", "fdroid", RECIPE=json.dumps(recipe))
        calls = self.log.read_text()
        self.assertLess(calls.index("verify sample.apk"), calls.index("gh release create"))
        self.assertLess(calls.index("gh release create"), calls.index("F-Droid 11 Main notes"))

    def project_split_script(self):
        self.script.write_text(SCRIPT + r"""
set -eu
SET_NAME="$PMC_ANSWER_VERSION"
SET_CODE="$PMC_ANSWER_CODE"
echo "build $SET_NAME $SET_CODE $PMC_BUILD_AAB" >> "$LOG"
for pair in armeabi-v7a:1 arm64-v8a:2 x86_64:3; do
    abi=${pair%:*}
    [[ $abi != "${SKIP_ABI:-}" ]] || continue
    echo "$SET_NAME $SET_CODE${pair#*:} $abi" > "$WORK/app.apk"
    save_file "$WORK/app.apk" "sample-v$SET_NAME-$abi.apk"
done
if [[ $PMC_BUILD_AAB == 1 ]]; then
    touch "$WORK/sample.aab"
    save_file "$WORK/sample.aab"
fi
build_done release
""")
        self.tool("aapt2", r"""
read -r name code abi < "$3"
if [[ $abi == x86_64 ]]; then
    code=${WRONG_CODE:-$code}
    name=${WRONG_NAME:-$name}
    abi=${WRONG_ABI:-$abi}
    ID=${WRONG_ID:-$ID}
    if [[ -n $DEBUG_SPLIT ]]; then echo application-debuggable; fi
fi
echo "package: name='$ID' versionCode='$code' versionName='$name'"
echo "application-label:'Sample'"
echo "native-code: '${abi:-arm64-v8a}'"
""")
        self.tool("apksigner", r"""
if [[ $* == *-x86_64.apk ]]; then CERT=${WRONG_KEY:-$CERT}; fi
echo "certificate SHA-256 digest: $CERT"
""")

    def test_project_split_github_only_corrects_single_apk_then_all_three(self):
        self.project_split_script()
        version = "2.2.0"
        self.spec.with_name(f"release-{version}.json").write_text(json.dumps(dict(version=version, applicationId=APP)))
        old = self.builds / f"sample-v{version}.apk"
        old.write_text(f"{version} 67\n")
        asset = dict(id=40, name=old.name, digest="sha256:" + hashlib.sha256(old.read_bytes()).hexdigest())
        self.remote.write_text(json.dumps(dict(self.existing, tag_name=f"v{version}", assets=[asset])))
        self.tool("glab", 'echo unexpected-gitlab >> "$LOG"; exit 1')
        for code in (68, 69):
            result = self.pmc("republish", "github", "--version", version, BRANCH="main", EXISTS="1")
            self.assertIn(f"Version:  {version}  (code {code})", result.stderr)
            remote = json.loads(self.remote.read_text())
            names = {a["name"] for a in remote["assets"]}
            self.assertEqual(names, {f"sample-v{version}-{abi}.apk" for abi in fdroid.FLUTTER_TARGETS})
            for n, abi in enumerate(fdroid.FLUTTER_TARGETS, 1):
                path = self.builds / f"sample-v{version}-{abi}.apk"
                self.assertEqual(path.read_text().strip(), f"{version} {code}{n} {abi}")
            self.assertEqual(remote["body"], self.existing["body"])
        self.assertEqual((self.home / "current-tag").read_text().strip(), COMMIT)
        self.assertNotIn("unexpected-gitlab", self.log.read_text())
        self.assertFalse(list(self.builds.glob("*.aab")))

    def test_project_split_reuse_and_store_routing(self):
        self.project_split_script()
        self.pmc("apk", "build", "release", PMC_ANSWER_VERSION=VERSION, PMC_ANSWER_CODE="11")
        self.assertIn("Skipping the build", self.pmc("publish", "github").stderr)
        self.pmc("publish", "github", "myrepo", "playstore")
        calls = self.log.read_text()
        self.assertIn("repo sample 2.0.0 112 sample-v2.0.0-arm64-v8a.apk Yenilikler 0", calls)
        self.assertIn(f"Play {APP} production sample.aab 2.0.0 11 Play notes", calls)
        for line in calls.splitlines():
            if line.startswith("gh release create"):
                self.assertEqual(line.count(".apk"), 3)
                self.assertNotIn(".aab", line)
        (self.builds / "sample-v2.0.0-x86_64.apk").unlink()
        self.pmc("publish", "github")
        self.assertEqual(self.log.read_text().count("build 2.0.0 11 "), 3)
        self.index.write_text(json.dumps({"packages": {APP: [
            dict(versionName=VERSION, versionCode=112, signer=CERT)]}}))
        self.pmc("republish", "myrepo")
        self.assertIn("repo sample 2.0.0 122 sample-v2.0.0-arm64-v8a.apk", self.log.read_text())

    def test_project_split_invalid_set_blocks_all_uploads(self):
        self.project_split_script()
        for options in (dict(SKIP_ABI="x86_64"), dict(WRONG_CODE="112"), dict(WRONG_NAME="1.0.0"),
                        dict(WRONG_ABI="arm64-v8a"), dict(WRONG_ID="example.other"),
                        dict(WRONG_KEY="cd" * 32), dict(DEBUG_SPLIT="1")):
            with self.subTest(options=options):
                self.pmc("publish", "github", "myrepo", success=False, **options)
                self.assertFalse(list(self.builds.glob("*.apk")))
        self.assertTrue(all(line.startswith("build ") for line in self.log.read_text().splitlines()))

    def split_project(self, code=11, *, explicit=False):
        # Keep an ordinary project script for myrepo and Play.
        normal = self.script.read_text()
        self.flutter_project()
        self.script.write_text(normal)
        project = self.branch / "apps/flutter"
        project.mkdir(parents=True)
        (self.branch / "android").rename(project / "android")
        (project / "pubspec.yaml").write_text(f"name: sample_flutter\nversion: {VERSION}+{code}\n")
        plan = dict(app=APP, version=VERSION, commit=COMMIT, request=None, exists=True,
                    custom=False, previousCode=103, previousVersion="1.0.0")
        base = split_recipe()
        if explicit:
            base = base.replace(RUNNER, f"/tmp/{APP}")
            base = "\n".join(s + " --no-pub --build-name=$$VERSION$$ --build-number=$(($$VERCODE$$ / 10))"
                             if "flutter build apk" in s else s for s in base.split("\n"))
        recipe = fdroid.read_recipe(base)
        with patch.object(fdroid, "flutter_version", return_value=code):
            fdroid.plan_flutter(plan, recipe, recipe)
        if explicit:
            # Use a private parent in place of the shared /tmp for this test.
            self.assertEqual(plan["flutterRoot"], f"/tmp/{APP}")
            pmc = self.home / "pmc"
            pmc.write_text(pmc.read_text().replace('"/tmp/$RELEASE_APP"', '"$HOME/$RELEASE_APP"'))
            plan["flutterRoot"] = str(self.home / APP)
            self.env["EXPLICIT"] = "1"
        self.env.update(RECIPE=json.dumps(plan), BASE_CODE=str(code))
        (self.home / "recipe.yml").write_text(base)
        self.tool("pmc-fdroid", f"""
case $1 in
  prepare)
    echo "$RECIPE" > "$2/fdroid.json"
    cp "$HOME/recipe.yml" "$2/fdroid-base.yml" ;;
  check) exec python3 -I -B "{ROOT}/matrix/home/project-manager/pmc_fdroid.py" "$@" ;;
  submit)
    jq -e '.apks | length == 3' "$2/fdroid.json" >/dev/null || exit 1
    echo "F-Droid $3" >> "$LOG"
    echo '{{"iid":44,"sha":"new"}}' ;;
esac
""")
        self.tool("git", """
if [[ $3 == archive ]]; then
    [[ $4 == "$COMMIT" ]] || exit 1
    exec tar -c -C "$2" apps
fi
""" + (self.home / "git").read_text())
        # Simulate the runner mount without needing user namespaces in the test shell.
        self.tool("bwrap", r"""
set -eu
runner=/home/runner/work/sample/sample
[[ $* == *"--tmpfs /home"* && $* == *"--bind ${PWD%/apps/flutter} $runner "* ]]
[[ $* == *"--chdir $runner/apps/flutter "* && $* == *"-Dorg.gradle.daemon=false"* ]]
[[ $* == *"--setenv PUB_CACHE $runner/apps/flutter/.pub-cache "* ]]
echo "${PWD%/apps/flutter}" > "$HOME/checkout"
while [[ $1 != -- ]]; do shift; done
shift
export MOUNTED="$runner/apps/flutter"
exec "$@"
""")
        self.tool("flutter", r"""
set -eu
[[ $PUB_CACHE == "$PWD/.pub-cache" ]]
[[ -z ${ANDROID_KEYSTORE_PASSWORD:-} ]]
echo "flutter $*" >> "$LOG"
if [[ -n ${EXPLICIT:-} ]]; then
    [[ $PWD == "$HOME/$ID/apps/flutter" ]]
    export MOUNTED="$PWD"
    if [[ $1 == build ]]; then
        [[ ${*:6} == "--no-pub --build-name=$VERSION --build-number=$BASE_CODE" ]]
        set -- "${@:1:5}"
    fi
else
    [[ $MOUNTED == /home/runner/work/sample/sample/apps/flutter ]]
fi
case "$*" in
  "pub get --enforce-lockfile") exit 0 ;;
  "build apk --release --split-per-abi --target-platform=android-arm") abi=armeabi-v7a; n=1 ;;
  "build apk --release --split-per-abi --target-platform=android-arm64") abi=arm64-v8a; n=2 ;;
  "build apk --release --split-per-abi --target-platform=android-x64") abi=x86_64; n=3 ;;
  *) exit 8 ;;
esac
mkdir -p build/app/outputs/flutter-apk
python3 - "$abi" "$((BASE_CODE * 10 + n))" <<'PY'
import os, sys, zipfile
abi, code = sys.argv[1:]
with zipfile.ZipFile(f"build/app/outputs/flutter-apk/app-{abi}-release.apk", "w") as apk:
    apk.writestr("info", f"{os.environ['VERSION']} {code} {abi}\n")
    root = os.environ.get("BAD_ROOT", os.environ["MOUNTED"])
    apk.writestr(f"lib/{abi}/libapp.so", f"file://{root}/.dart_tool/flutter_build/dart_plugin_registrant.dart")
PY
""")
        self.tool("aapt2", r"""
if unzip -t "$3" >/dev/null 2>&1; then
    read -r name code abi < <(unzip -p "$3" info)
    if [[ $abi == x86_64 ]]; then code="${WRONG_SPLIT:-$code}"; fi
    echo "package: name='$ID' versionCode='$code' versionName='$name'"
    echo "application-label:'Sample'"
    echo "native-code: '${ABI:-$abi}'"
    exit 0
fi
""" + (self.home / "aapt2").read_text())
        return [self.builds / "fdroid" / f"sample-v{VERSION}-{abi}.apk" for abi in fdroid.FLUTTER_TARGETS]

    def test_split_fixed_app_directory_and_explicit_flutter_versions(self):
        paths = self.split_project(12, explicit=True)
        self.pmc("republish", "github", "fdroid", EXISTS="1")
        self.assertEqual(self.log.read_text().count("--no-pub --build-name=2.0.0 --build-number=12"), 3)
        self.assertFalse((self.home / APP).exists())
        self.assertEqual({a["name"] for a in json.loads(self.remote.read_text())["assets"]}, {p.name for p in paths})

    def test_split_release_builds_all_references_and_keeps_other_stores_separate(self):
        paths = self.split_project()
        normal = self.builds / paths[1].name
        self.script.write_text(self.script.read_text().replace("sample.apk", normal.name))
        (self.branch / "fastlane/metadata/android").mkdir(parents=True)
        result = self.pmc("publish", "all")
        self.assertIn("fastlane/metadata/android/en-US/changelogs/111.txt", result.stderr)
        self.assertIn("fastlane/metadata/android/tr-TR/changelogs/113.txt", result.stderr)
        calls = self.log.read_text()
        self.assertEqual(calls.count("flutter build apk --release --split-per-abi"), 3)
        github = next(line for line in calls.splitlines() if line.startswith("gh release create"))
        for path in paths:
            self.assertIn(str(path), github)
            self.assertTrue(path.is_file())
        self.assertNotIn(str(normal), github)
        self.assertEqual(normal.read_text(), "2.0.0 11\n")
        self.assertNotIn(".aab", github)
        self.assertIn(f"repo sample 2.0.0 11 {normal.name} Yenilikler 0", calls)
        self.assertIn(f"Play {APP} production sample.aab 2.0.0 11 Play notes", calls)
        self.assertIn("F-Droid 11", calls)
        self.assertFalse(Path((self.home / "checkout").read_text().strip()).exists())
        self.log.write_text("")
        self.pmc("publish", "github", "fdroid")
        self.assertNotIn("flutter build", self.log.read_text())
        paths[0].unlink()
        self.pmc("publish", "github", "fdroid")
        self.assertEqual(self.log.read_text().count("flutter build apk"), 3)

    def test_split_uses_all_verified_public_apks_for_fdroid_only(self):
        paths = self.split_project()
        self.pmc("publish", "github", "fdroid")
        self.log.write_text("")
        assets = [dict(name=p.name, digest="sha256:" + hashlib.sha256(p.read_bytes()).hexdigest()) for p in paths]
        for bad in [assets[:2], assets + assets[:1]]:
            self.pmc("publish", "fdroid", REFERENCE=json.dumps(dict(self.existing, assets=bad)), success=False)
        reference = json.dumps(dict(self.existing, assets=assets))
        self.pmc("publish", "fdroid", REFERENCE=reference, WRONG_SPLIT="11", success=False)
        self.assertEqual(self.log.read_text(), "")
        self.pmc("publish", "fdroid", REFERENCE=reference)
        self.assertEqual(self.log.read_text().splitlines(), ["F-Droid 11"])
        self.log.write_text("")
        with ZipFile(paths[1], "w") as apk:
            apk.writestr("info", f"{VERSION} 112 arm64-v8a\n")
            apk.writestr("lib/arm64-v8a/libapp.so", "file:///tmp/random/sample/apps/flutter/"
                         ".dart_tool/flutter_build/dart_plugin_registrant.dart")
        assets[1]["digest"] = "sha256:" + hashlib.sha256(paths[1].read_bytes()).hexdigest()
        result = self.pmc("publish", "fdroid", REFERENCE=json.dumps(dict(self.existing, assets=assets)), success=False)
        self.assertIn("different directory", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_split_runner_failure_never_retries_in_the_temporary_folder(self):
        paths = self.split_project()
        self.tool("bwrap", 'echo "Cannot create mount" >&2; exit 1')
        result = self.pmc("publish", "github", "fdroid", success=False)
        self.assertIn("Cannot create mount", result.stderr)
        self.assertEqual(self.log.read_text(), "")
        self.assertFalse(any(p.exists() for p in paths))

    def test_single_flutter_script_maps_its_temporary_source_for_fdroid_only(self):
        # Reuse the mount stand-in and real project script loader.
        check = (self.home / "pmc-fdroid").read_text()
        self.split_project()
        (self.home / "pmc-fdroid").write_text(check)
        self.script.write_text(SCRIPT + r"""
set -eu
mkdir -p "$WORK/sample/apps/flutter"
cd "$WORK/sample/apps/flutter"
export PUB_CACHE="$PWD/.pub-cache"
run_flutter build apk --release
""")
        self.tool("flutter", r"""
echo "flutter ${MOUNTED:-ordinary}" >> "$LOG"
echo "2.0.0 11" > "$PMC_OUTPUT/sample.apk"
""")
        recipe = dict(githubBinary="example/sample", flutterRoot=RUNNER, subdir="apps/flutter",
                      previousCode=10, sourceCode=11, allowedSigners=[CERT])
        self.pmc("publish", "github")
        self.pmc("publish", "github", "fdroid", RECIPE=json.dumps(recipe))
        calls = [s for s in self.log.read_text().splitlines() if s.startswith("flutter ")]
        self.assertEqual(calls, ["flutter ordinary", f"flutter {RUNNER}/apps/flutter"])

    def test_split_republish_keeps_notes_and_replaces_the_complete_github_set(self):
        paths = self.split_project(12)
        self.pmc("republish", "github", "fdroid", EXISTS="1")
        data = json.loads(self.remote.read_text())
        self.assertEqual({a["name"] for a in data["assets"]}, {p.name for p in paths})
        self.assertEqual(data["body"], "Keep these notes")
        self.assertEqual((self.home / "current-tag").read_text().strip(), COMMIT)
        self.assertNotIn("build 2.0.0", self.log.read_text())
        self.assertIn("F-Droid 12", self.log.read_text())
        # Another correction has to exceed the previous split base too.
        result = self.pmc("republish", "github", "fdroid", EXISTS="1", success=False)
        self.assertIn("version: 2.0.0+13", result.stderr)
        plan = json.loads(self.env["RECIPE"])
        plan.update(sourceCode=13, previousBase=12, previousCode=123)
        for n, spec in enumerate(plan["splits"].values(), 1):
            spec["code"] = 130 + n
        self.pmc("republish", "github", "fdroid", EXISTS="1", RECIPE=json.dumps(plan), BASE_CODE="13")
        replaced = json.loads(self.remote.read_text())
        self.assertEqual({a["name"] for a in replaced["assets"]}, {p.name for p in paths})
        self.assertTrue(all(a["id"] > 102 for a in replaced["assets"]))
        self.assertIn("F-Droid 13", self.log.read_text())

    def test_bad_split_blocks_all_uploads_and_leaves_no_build_directory(self):
        paths = self.split_project()
        for bad in [dict(WRONG_SPLIT="111"), dict(ABI="arm64-v8a"), dict(BAD_ROOT="/tmp/random/apps/flutter")]:
            self.pmc("publish", "all", success=False, **bad)
            self.assertFalse(Path((self.home / "checkout").read_text().strip()).exists())
            self.assertFalse(any(p.exists() for p in paths))
        self.assertTrue(all(line.startswith("flutter ") for line in self.log.read_text().splitlines()))

    def test_no_upload_on_missing_key_or_mismatched_build(self):
        self.key.unlink()
        self.pmc("publish", "all", success=False)
        self.pmc("publish", "github", DIRTY=" M tracked", success=False)
        self.pmc("publish", "github", PUSHED="different", success=False)
        self.pmc("publish", "github", EXISTS="1", success=False)
        self.assertEqual(self.log.read_text(), "")
        self.key.write_text("{}")
        for settings in [{"BUILT_CODE": "12"}, {"NO_BUNDLE": "1"}, {"BUNDLE_CODE": "12"},
                         {"ACTUAL_ID": "org.other"}, {"ABI": "x86_64"}, {"ABI": "arm64-v8a' 'x86"}]:
            with self.subTest(settings=settings):
                self.pmc("publish", "all", success=False, **settings)
        self.assertTrue(all(line.startswith("build ") for line in self.log.read_text().splitlines()))

    def test_republish_moves_tag_keeps_notes_raises_code_and_skips_play(self):
        self.key.unlink()
        self.index.write_text(json.dumps({"packages": {APP: [
            {"versionName": VERSION, "versionCode": 14, "signer": CERT}]}}))
        self.pmc("republish", "all", EXISTS="1")
        calls = self.log.read_text()
        self.assertIn("build 2.0.0 15 0 arm64-v8a", calls)
        self.assertIn("PATCH repos/example/sample/git/refs/tags/v2.0.0", calls)
        self.assertIn(f"sha={COMMIT}", calls)
        self.assertEqual((self.home / "current-tag").read_text().strip(), COMMIT)
        self.assertIn("release upload v2.0.0", calls)
        self.assertNotIn("--clobber", calls)
        self.assertLess(calls.index("release upload"), calls.index("PATCH repos/example/sample/git/refs"))
        self.assertLess(calls.index("PATCH repos/example/sample/git/refs"), calls.index("DELETE"))
        remote = json.loads(self.remote.read_text())
        self.assertEqual(remote["body"], self.existing["body"])
        self.assertEqual([a["name"] for a in remote["assets"]], ["sample.apk"])
        self.assertEqual(remote["assets"][0]["id"], 100)
        self.assertIn("repo sample 2.0.0 15 sample.apk Yenilikler 1", calls)
        self.assertIn("F-Droid 15 Main notes", calls)
        for unexpected in ["release edit", "release create", "Play ", "--notes", ".aab"]:
            self.assertNotIn(unexpected, calls)
        before = self.log.read_text()
        self.pmc("republish", "playstore")
        self.assertEqual(self.log.read_text(), before)

    def test_failed_github_corrections_retain_original_files_and_notes(self):
        for failure in ["FAIL_UPLOAD", "BAD_DIGEST", "FAIL_RENAME", "LOST_REPLY", "FAIL_TAG", "UNCHANGED_TAG"]:
            with self.subTest(failure=failure):
                self.log.write_text("")
                self.pmc("republish", "github", EXISTS="1", success=False, **{failure: "1"})
                self.assertEqual(json.loads(self.remote.read_text()), self.existing)
                calls = self.log.read_text()
                self.assertIn("release upload", calls)
                self.assertNotIn("DELETE repos/example/sample/releases/assets/40", calls)
                if failure not in ("FAIL_TAG", "UNCHANGED_TAG"):
                    self.assertNotIn("PATCH repos/example/sample/git/refs", calls)

    def test_republish_unknown_version_stops_before_build(self):
        for dest in ["github", "myrepo"]:
            self.pmc("republish", dest, success=False)
        self.assertEqual(self.log.read_text(), "")

    def test_republish_removes_only_obsolete_apks_after_replacement(self):
        cached = self.builds / "sample-arm64-v8a.apk"
        cached.write_text("2.0.0 11\n")
        data = [{"id": 29, "tag_name": "v2.0.0", "assets": [
            {"id": 41, "name": cached.name, "digest": "sha256:" + hashlib.sha256(cached.read_bytes()).hexdigest()},
            {"id": 42, "name": "sample-x86.apk"}, {"id": 43, "name": "sample-universal.apk"},
            {"id": 44, "name": "other.apk"}, {"id": 45, "name": "manual.pdf"}]}]
        self.remote.write_text(json.dumps(data[0]))
        self.script.write_text(self.script.read_text().replace("sample.apk", cached.name)
                               + '\necho sums > "$PMC_OUTPUT/SHA256SUMS.txt"\n')
        self.pmc("republish", "github", GH_DATA=json.dumps(data))
        calls = self.log.read_text()
        self.assertIn("build 2.0.0 12 0 arm64-v8a", calls)
        self.assertEqual(calls.count("DELETE"), 3)
        self.assertIn("/assets/41", calls)
        self.assertIn("/assets/42", calls)
        self.assertIn("/assets/43", calls)
        self.assertLess(calls.index("release upload"), calls.index("DELETE"))
        remaining = {a["name"] for a in json.loads(self.remote.read_text())["assets"]}
        self.assertEqual(remaining, {cached.name, "other.apk", "manual.pdf", "SHA256SUMS.txt"})
        self.assertEqual(cached.read_text().strip(), "2.0.0 12")

    def test_status_is_read_only_without_notes_or_build_access(self):
        self.spec.unlink()
        result = self.pmc("publish", "--status", PROJECT_BUILDS="", PMC_ANSWER_APP_ID=APP)
        output = result.stdout + result.stderr
        for phrase in ["v2.0.0  published", "GitHub v2.0.0: 2.0.0 (11)", f"{APP}  signing certificate: {CERT}",
                       "Test repository", "My repository", "1.0.0 (10)",
                       "!31 opened", "Pipeline: failed", "Failed: lint", "Play status"]:
            self.assertIn(phrase, output)
        self.assertEqual(self.log.read_text(), "")

    def test_status_infers_app_from_verified_github_copy_and_continues_on_bad_download(self):
        self.spec.unlink()
        apk = self.builds / "sample.apk"
        apk.write_text("2.0.0 11\n")
        record = {"tagName": "v2.0.0", "assets": [
            {"name": apk.name, "digest": "sha256:" + hashlib.sha256(apk.read_bytes()).hexdigest()}]}
        result = self.pmc("publish", "--status", GH_STATUS=json.dumps(record), NO_DOWNLOAD="1")
        self.assertIn("GitHub v2.0.0: 2.0.0 (11)", result.stderr)
        self.assertIn("Play status", result.stdout)
        apk.write_text("2.0.0 99\n")
        result = self.pmc("publish", "--status", GH_STATUS=json.dumps(record), NO_DOWNLOAD="1", PMC_ANSWER_APP_ID=APP)
        self.assertNotIn("2.0.0 (99)", result.stderr)
        self.assertIn("GitHub APK details unavailable", result.stderr)
        self.assertIn("Play status", result.stdout)
        self.assertEqual(self.log.read_text(), "")

    def test_status_can_use_the_release_file_without_requiring_notes(self):
        self.spec.write_text(json.dumps({"applicationId": APP, "version": VERSION}))
        result = self.pmc("publish", "playstore", "--status", "--version", VERSION, BRANCH="main")
        self.assertIn(f"Play status {APP}", result.stdout)
        self.spec.unlink()
        missing = self.pmc("publish", "myrepo", "--status", success=False)
        self.assertIn("PMC_ANSWER_APP_ID", missing.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_version_specific_status_omits_other_builds(self):
        result = self.pmc("publish", "myrepo", "--version", VERSION, "--status", PMC_ANSWER_APP_ID=APP)
        self.assertIn("No published build", result.stderr)
        self.assertNotIn("1.0.0 (10)", result.stderr)

    def test_fdroid_status_includes_bot_requests_and_respects_the_requested_version(self):
        self.tool("glab", r"""
case "$*" in
  *' user') echo '{"username":"dev"}' ;;
  *'merge_requests?'*author_username=dev*)
    echo '[{"source_branch":"org.example.app-2.0.0","iid":31,"state":"merged","title":"Update to 2.0.0"}]' ;;
  *'merge_requests?'*source_branch=org.example.app*)
    echo '[{"source_branch":"org.example.app","iid":32,"state":"opened","title":"bot: Update to 73"}]' ;;
  *'merge_requests/31') echo '{"iid":31,"state":"merged","title":"Update to 2.0.0","head_pipeline":{"status":"success"}}' ;;
  *'merge_requests/32') echo '{"iid":32,"state":"opened","title":"bot: Update to 73","sha":"new","head_pipeline":{"sha":"old","status":"success"}}' ;;
  *'merge_requests/32/diffs?'*) echo '[{"new_path":"metadata/org.example.app.yml","diff":"-CurrentVersion: 2.0.0\n+CurrentVersion: 2.0.10\n+CurrentVersionCode: 73"}]' ;;
  *'merge_requests/32/pipelines?'*) echo '[{"sha":"new","status":"running"},{"sha":"old","status":"success"}]' ;;
  *) echo "Unexpected call $*" >> "$LOG"; exit 2 ;;
esac
""")
        self.env["PMC_ANSWER_APP_ID"] = APP
        current = self.pmc("publish", "fdroid", "--status")
        self.assertIn("!32 opened", current.stderr)
        self.assertIn("Pipeline: running", current.stderr)
        self.assertNotIn("Pipeline: success", current.stderr)
        previous = self.pmc("publish", "fdroid", "--version", VERSION, "--status")
        self.assertIn("!31 merged", previous.stderr)
        self.assertNotIn("!32", previous.stderr)
        bot = self.pmc("publish", "fdroid", "--version", "2.0.10", "--status")
        self.assertIn("!32 opened", bot.stderr)
        missing = self.pmc("publish", "fdroid", "--version", "1.9.9", "--status")
        self.assertIn("No matching merge request", missing.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_fdroid_uses_the_submitted_request_and_commit_for_pipeline_status(self):
        self.tool("glab", r"""
case "$*" in
  *'merge_requests/44')
    jq -n --arg sha "$HEAD_SHA" '{iid:44, state:"opened", title:"My release", sha:$sha,
        head_pipeline:{sha:"old",status:"failed"}}' ;;
  *'merge_requests/44/pipelines?'*) echo '[{"sha":"new","status":"running"}]' ;;
  *) echo "Unexpected GitLab request" >> "$LOG"; exit 2 ;;
esac
""")
        waiting = self.pmc("publish", "fdroid", HEAD_SHA="old")
        self.assertIn("new commit on !44", waiting.stderr)
        self.assertNotIn("Pipeline: failed", waiting.stderr)
        current = self.pmc("publish", "fdroid", HEAD_SHA="new")
        self.assertIn("!44 opened My release", current.stderr)
        self.assertIn("Pipeline: running", current.stderr)
        self.assertNotIn("Unexpected GitLab request", self.log.read_text())

    def test_next_test_comes_from_remote_and_goes_only_to_test_repo(self):
        (self.scripts / "build-apk-test.sh").write_text(SCRIPT + r"""
# PMC_APP_ID=org.example.app
PROJECT_TYPE=android
IS_TEST=1
test_version_step
echo "test $SET_NAME $SET_CODE" >> "$LOG"
echo "$SET_NAME $SET_CODE" > "$PMC_OUTPUT/sample-test.apk"
""")
        (self.scripts / "publish-apk-test.sh").write_text(SCRIPT + r"""
# PMC_FDROID_TEST_REPO
APP_ID=org.example.app.test
echo "tests $PMC_ANSWER_VERSION ${PMC_ANSWER_FILES##*/}" >> "$LOG"
""")
        (self.scripts / "publish-apk-test-extra.sh").write_text('echo "extra" >> "$LOG"')
        self.tool("curl", r"""
echo '{"packages":{"org.example.app.test":[{"versionCode":1002000003,"versionName":"2.0.0-test.3"}],"org.else.test":[{"versionCode":1999999999}]}}' > "${!#}"
""")
        self.pmc("test", BRANCH="main", ACTUAL_ID=APP + ".test", PMC_FDROID_TEST_REPO_URL="https://example.invalid/repo")
        self.assertEqual(self.log.read_text().splitlines(), [
            "test 2.0.0-test.4 1002000004", "tests 2.0.0-test.4 sample-test.apk"])

    def test_test_version_follows_checkout_when_project_builds_in_a_copy(self):
        self.setup_test_signer()
        # The main folder has a version branch checked out. Its build script
        # runs the version helper in a source copy without Git metadata.
        self.tool("git", '[[ $PWD != "$HOME/copy" ]] || exit 1\n' + (self.home / "git").read_text())
        builder = self.scripts / "build-apk-test.sh"
        builder.write_text(builder.read_text().replace("test_version_step", r"""
enter_branch top
mkdir -p "$HOME/copy"
cd "$HOME/copy"
test_version_step
echo "answers ${PMC_ANSWER_COMING:-} ${PMC_ANSWER_VERSION:-} ${PMC_ANSWER_CODE:-}" >> "$LOG"
"""))
        old, new = APP + ".test.v5_1_0", APP + ".test.v5_2_0"
        (self.repo / "repo").mkdir()
        index = self.repo / "repo/index-v1.json"
        packages = {old: [dict(versionName="5.1.0-test.11", versionCode=1005010011)]}
        index.write_text(json.dumps(dict(packages=packages)))
        self.pmc("test", BRANCH="v5.2.0", ACTUAL_ID=new)
        self.assertEqual(self.log.read_text().splitlines(), [
            "answers 5.2.0 5.2.0-test.1 1005020001", "build 5.2.0-test.1", f"sent {new} 5.2.0-test.1"])
        self.assertIn("Skipping the build", self.pmc("test", BRANCH="v5.2.0", ACTUAL_ID=new).stderr)
        packages[new] = [dict(versionName="5.2.0-test.4", versionCode=1005020004)]
        index.write_text(json.dumps(dict(packages=packages)))
        self.pmc("test", BRANCH="v5.2", ACTUAL_ID=new)
        self.assertIn(f"sent {new} 5.2.0-test.5", self.log.read_text())

    def test_versioned_tests_follow_git_even_with_an_old_branch_hint_and_cached_apk(self):
        self.setup_test_signer()
        builder = self.scripts / "build-apk-test.sh"
        builder.write_text("# PMC_TEST_PER_VERSION=1\n" + builder.read_text())
        old, new = APP + ".test.v5_1_0", APP + ".test.v5_2_0"
        self.pmc("test", BRANCH="v5.1.0", ACTUAL_ID=old)
        for key, answer in [("PMC_ANSWER_COMING", "5.1.0"), ("PMC_ANSWER_VERSION", "5.1.0-test.1")]:
            result = self.pmc("test", BRANCH="v5.2.0", ACTUAL_ID=old, success=False, **{key: answer})
            self.assertIn(key, result.stderr)
        self.assertEqual(self.log.read_text().count("sent "), 1)
        self.pmc("test", BRANCH="v5.2.0", PMC_BRANCH_NAME="v5.1.0", ACTUAL_ID=new)
        self.assertIn(f"sent {new} 5.2.0-test.1", self.log.read_text())
        # The next series has never been uploaded. A higher code from
        # another version of the app must not exhaust its test numbers.
        self.pmc("test", BRANCH="v5.0", ACTUAL_ID=APP + ".test.v5_0_0")
        self.assertIn("build 5.0.0-test.1", self.log.read_text())

    def test_versioned_test_never_uploads_the_shared_test_id(self):
        self.setup_test_signer()
        builder = self.scripts / "build-apk-test.sh"
        builder.write_text("# PMC_TEST_PER_VERSION=1\n" + builder.read_text())
        result = self.pmc("test", BRANCH="v5.2.0", ACTUAL_ID=APP + ".test", success=False)
        self.assertIn("Unexpected test ID", result.stderr)
        self.assertNotIn("sent ", self.log.read_text())

    def test_test_upload_rejects_wrong_version_or_versioned_app_id(self):
        self.setup_test_signer()
        builder = self.scripts / "build-apk-test.sh"
        for name, code in [("5.1.0-test.11", 1005010011), ("5.2.0-test.1", 1005020001)]:
            builder.write_text(SCRIPT + f"""
# PMC_APP_ID={APP}
# PMC_TEST_CERT_SHA256={CERT}
echo "{name} {code}" > "$PMC_OUTPUT/sample-test.apk"
""")
            result = self.pmc("test", BRANCH="v5.2.0", ACTUAL_ID=APP + ".test.v5_1_0", success=False)
            self.assertIn("5.2.0", result.stderr)
            self.assertFalse((self.builds / "sample-test.apk").exists())
            self.assertEqual(self.log.read_text(), "")

    def test_shared_publisher_uses_app_origin_and_checked_index(self):
        self.setup_test_signer()
        shared = self.project.parent / "Store/scripts"
        shared.mkdir(parents=True)
        (self.scripts / "publish-apk-test.sh").unlink()
        (shared / "publish-apk-test.sh").write_text(SCRIPT + r"""
# PMC_FDROID_TEST_REPO
# PMC_TEST_APPS=all
# PMC_TEST_ROADMAP=1
# PMC_CHECK_REPO=1
echo "$PMC_ANSWER_CHECK $PMC_ANSWER_ROADMAP_REPO $PMC_ANSWER_TEST_ID" >> "$LOG"
if [[ $PMC_ANSWER_CHECK == y ]]; then
    echo '{"packages":{"org.example.app.test":[{"versionCode":1002000007,"versionName":"2.0.0-test.7"}]}}' > "$PMC_TEST_SNAPSHOT"
else
    [[ $PMC_ANSWER_REMOVE_OLD == y && $PMC_ANSWER_REMOVE_OTHERS == n ]]
fi
""")
        self.pmc("test", PMC_ANSWER_ROADMAP_REPO="wrong/project")
        self.assertEqual(self.log.read_text().splitlines(), [
            "y example/sample org.example.app.test", "build 2.0.0-test.8", "n example/sample org.example.app.test"])
        self.log.write_text("")
        self.tool("git", "exit 1")
        self.assertIn("GitHub origin", self.pmc("test", success=False).stderr)
        self.assertEqual(self.log.read_text(), "")

    def setup_test_signer(self, pin=CERT):
        """A test app whose original signing certificate is named Android Debug."""
        self.env.update(ACTUAL_ID=APP + ".test", ANDROID_KEYSTORE_PASSWORD="example")
        (self.key.parent / "test.key").touch(exist_ok=True)
        self.tool("keytool", 'echo "example, PrivateKeyEntry"; echo "SHA256: ${KEY_CERT:-$CERT}"')
        self.tool("apksigner", r"""
echo "${SIGNER:-Signer #1} certificate DN: CN=${SUBJECT:-Android Debug}, O=Android, C=US"
echo "${SIGNER:-Signer #1} certificate SHA-256 digest: $CERT"
if [[ -n $SECOND_CERT ]]; then echo "Signer #2 certificate SHA-256 digest: $SECOND_CERT"; fi
if [[ -n $INVALID_SIGNATURE ]]; then exit 1; fi
""")
        header = f"# PMC_TEST_CERT_SHA256={pin}\n" if pin is not None else ""
        (self.scripts / "build-apk-test.sh").write_text(SCRIPT + f"# PMC_APP_ID={APP}\n" + header + r"""
IS_TEST=1
PROJECT_TYPE=android
test_version_step
select_key "$SCRIPT_HOME/secrets/test.key"
echo "build $SET_NAME" >> "$LOG"
echo "$SET_NAME $SET_CODE" > "$PMC_OUTPUT/sample-test.apk"
""")
        (self.scripts / "publish-apk-test.sh").write_text(SCRIPT + """
# PMC_FDROID_TEST_REPO
APP_ID=org.example.app.test
echo "sent $PMC_ANSWER_TEST_ID $PMC_ANSWER_VERSION" >> "$LOG"
""")

    def test_withdrawn_test_number_is_never_reused(self):
        self.setup_test_signer()
        withdrawn = self.repo / "cache/withdrawn"
        withdrawn.mkdir(parents=True)
        (withdrawn / f"{APP}.test_1002000007.apk").touch()
        self.pmc("test")
        self.assertIn("build 2.0.0-test.8", self.log.read_text())

    def test_original_test_signer_can_have_a_debug_name(self):
        self.setup_test_signer(CERT.upper())
        self.pmc("test")
        self.assertEqual(self.log.read_text().splitlines(), [
            "build 2.0.0-test.1", f"sent {APP}.test 2.0.0-test.1"])
        self.tool("curl", r"""
jq -n --arg id "$ACTUAL_ID" --arg signer "$CERT" \
    '{packages:{($id):[{versionCode:1002000003, versionName:"2.0.0-test.3", signer:$signer}]}}' > "${!#}"
""")
        self.pmc("test", SIGNER="V3.0 Signer:", SECOND_CERT=CERT,
                 PMC_FDROID_TEST_REPO_URL="https://example.invalid/repo")
        self.assertEqual(self.log.read_text().splitlines()[-2:], [
            "build 2.0.0-test.4", f"sent {APP}.test 2.0.0-test.4"])

    def test_test_signer_must_match_the_project_and_repository_before_building(self):
        for pin in ["", "not-a-digest", CERT + "\n# PMC_TEST_CERT_SHA256=" + CERT]:
            with self.subTest(pin=pin):
                self.setup_test_signer(pin)
                result = self.pmc("test", success=False)
                self.assertIn("PMC_TEST_CERT_SHA256", result.stderr)
        self.setup_test_signer()
        result = self.pmc("test", PMC_ANSWER_APP_ID="org.another", success=False)
        self.assertIn("PMC_APP_ID", result.stderr)
        result = self.pmc("test", KEY_CERT="fe" * 32, success=False)
        self.assertIn("signing key", result.stderr)
        (self.repo / "repo").mkdir()
        (self.repo / "repo/index-v1.json").write_text(json.dumps({"packages": {APP + ".test": [
            {"versionName": "1.0.0-test.1", "versionCode": 1001000001, "signer": "ff" * 32}]}}))
        result = self.pmc("test", success=False)
        self.assertIn("test repository", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_test_signer_never_allows_untrusted_or_debuggable_apks(self):
        self.setup_test_signer()
        for settings in [
            {"INVALID_SIGNATURE": "1"}, {"SECOND_CERT": "fe" * 32}, {"DEBUGGABLE": "1"},
            {"ACTUAL_ID": APP}, {"ACTUAL_ID": "org.another.test"},
            {"KEY_CERT": CERT, "CERT": "fe" * 32}, {"KEY_CERT": CERT, "CERT": "fe" * 32, "SUBJECT": "Release"},
        ]:
            with self.subTest(settings=settings):
                self.pmc("test", success=False, **settings)
        self.setup_test_signer(None)
        result = self.pmc("test", PMC_TEST_CERT_SHA256=CERT, TEST_CERT_SHA256=CERT, success=False)
        self.assertIn("Android Debug", result.stderr)
        self.assertFalse((self.builds / "sample-test.apk").exists())
        self.assertNotIn("sent", self.log.read_text())

    def test_local_build_also_checks_the_original_test_key_before_compiling(self):
        self.setup_test_signer()
        result = self.pmc("build", "test", KEY_CERT="fe" * 32, success=False)
        self.assertIn("the project's test certificate", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_test_signer_never_authorizes_a_production_release(self):
        self.setup_test_signer()
        self.pmc("publish", "github", ACTUAL_ID=APP, success=False)
        self.pmc("publish", "github", ACTUAL_ID=APP, SUBJECT="Release", DEBUGGABLE="1", success=False)
        self.assertEqual(self.log.read_text().splitlines(), ["build 2.0.0 11 0 arm64-v8a"] * 2)

    def test_a_recent_test_apk_cannot_become_the_last_production_release(self):
        (self.builds / "sample-v1.9.9.apk").write_text("1.9.9 10\n")
        (self.builds / "sample-v2.0.0-test.7.apk").write_text("2.0.0-test.7 1002000007\n")
        (self.scripts / "show-apk-version.sh").write_text(SCRIPT + """
version_elsewhere
echo "$CUR_NAME $CUR_CODE" >> "$LOG"
""")
        self.pmc("scripts", "show-apk-version")
        self.assertEqual(self.log.read_text().strip(), "1.9.9 10")

    def test_misnumbered_test_from_project_script_is_never_uploaded(self):
        (self.scripts / "build-apk-test.sh").write_text(SCRIPT + """
# PMC_APP_ID=org.example.app
echo "2.0.0-test.4 1002000003" > "$PMC_OUTPUT/sample-test.apk"
""")
        (self.scripts / "publish-apk-test.sh").write_text(SCRIPT + """
# PMC_FDROID_TEST_REPO
APP_ID=org.example.app.test
echo 'sent' >> "$LOG"
""")
        result = self.pmc("test", ACTUAL_ID=APP + ".test", success=False)
        self.assertIn("does not match Android code", result.stderr)
        self.assertFalse((self.builds / "sample-test.apk").exists())
        self.assertEqual(self.log.read_text(), "")

    def test_gradle_release_has_arm64_filters_no_bundle_and_no_tracked_version_edit(self):
        self.script.unlink()
        (self.branch / "settings.gradle").touch()
        config = self.branch / "build.gradle"
        initial = 'applicationId "org.example.app"\nversionName "1.0.0"\nversionCode 10\n'
        config.write_text(initial)
        (self.branch / "gradlew").write_text(r"""
echo "gradle $*" >> "$LOG"
for file in "$@"; do
  if [ -f "$file" ]; then cat "$file" >> "$LOG"; fi
done
dir=build/outputs/apk/release
mkdir -p "$dir"
echo '2.0.0 11' > "$dir/sample-arm64-v8a.apk"
echo '2.0.0 11' > "$dir/sample-x86.apk"
""")
        self.tool("keytool", 'echo "example, PrivateKeyEntry"; echo "SHA256: $CERT"')
        self.tool("apksigner", r"""
if [[ $1 == sign ]]; then cp "${@: -1}" "${@: -2:1}"
else echo "certificate SHA-256 digest: $CERT"; fi
""")
        self.tool("zipalign", 'cp "$4" "$5"')
        (self.key.parent / "example.key").touch()
        self.spec.write_text(json.dumps({"version": VERSION}))
        self.pmc("publish", "github", ANDROID_KEYSTORE_PASSWORD="example")
        log = self.log.read_text()
        self.assertIn('abi.include("arm64-v8a")', log)
        self.assertIn('output.versionCode.set(11)', log)
        self.assertNotIn("bundleRelease", log)
        self.assertEqual(config.read_text(), initial)
        self.assertEqual([f.name for f in self.builds.glob("*.apk")], ["sample-v2.0.0-arm64-v8a.apk"])

    def test_wrong_repo_certificate_and_exhausted_test_numbers(self):
        self.index.write_text(json.dumps({"packages": {APP: [
            {"versionName": "1.0.0", "versionCode": 10, "signer": "ff" * 32}]}}))
        self.pmc("publish", "myrepo", success=False)
        (self.scripts / "build-apk-test.sh").write_text(SCRIPT + """
# PMC_APP_ID=org.example.app
PROJECT_TYPE=android
test_version_step
echo "build" >> "$LOG"
""")
        (self.scripts / "publish-apk-test.sh").write_text("# PMC_FDROID_TEST_REPO\nAPP_ID=org.example.app.test")
        (self.repo / "repo").mkdir()
        (self.repo / "repo/index-v1.json").write_text(json.dumps({"packages": {APP + ".test": [
            {"versionCode": 1002000099, "versionName": "2.0.0-test.99"}]}}))
        result = self.pmc("test", success=False)
        self.assertIn("No free test number", result.stderr)
        self.assertEqual(self.log.read_text(), "")


class PlayApiTest(unittest.TestCase):
    def setUp(self):
        self.session = Mock()
        self.play = play.Play(self.session, APP, "production")
        self.bundle = Path(self.enterContext(tempfile.TemporaryDirectory())) / "test.aab"
        self.bundle.write_bytes(b"signed test")
        self.notes = {"en-US": "New display", "tr-TR": "Yeni ekran"}
        self.digest = hashlib.sha256(self.bundle.read_bytes()).hexdigest()

    def reply(self, data, status=200):
        return Mock(status_code=status, json=Mock(return_value=data))

    def test_legacy_file_and_vault_use_the_same_service_account_validation(self):
        key = self.bundle.parent / "playstore.json"
        for uri in ("https://oauth2.googleapis.com/token", "https://example.invalid/token"):
            account = {"type": "service_account", "token_uri": uri, "private_key": "sample-private"}
            key.write_text(json.dumps(account))
            with patch.object(sys, "stdin", io.StringIO(key.read_text())):
                for source in (key, Path("-")):
                    if uri.startswith("https://oauth2.googleapis.com/"):
                        self.assertEqual(play.service_account(source), account)
                    else:
                        with self.assertRaises(play.PlayError) as error:
                            play.service_account(source)
                        self.assertNotIn("sample-private", str(error.exception))

    def test_submit_validated_bundle_with_user_notes(self):
        self.session.request.side_effect = [
            self.reply({"id": "edit123"}), self.reply({"versionCode": 14, "sha256": self.digest}),
            self.reply({}), self.reply({}), self.reply({"id": "edit123"})]
        self.play.publish(self.bundle, VERSION, 14, self.notes)
        calls = self.session.request.call_args_list
        self.assertEqual([call.args[0] for call in calls], ["POST", "POST", "PUT", "POST", "POST"])
        self.assertIn("/upload/androidpublisher/v3/", calls[1].args[1])
        self.assertTrue(calls[1].args[1].endswith("/edits/edit123/bundles"))
        self.assertEqual(calls[1].kwargs["params"], {"uploadType": "media"})
        self.assertTrue(calls[2].args[1].endswith("/edits/edit123/tracks/production"))
        release = calls[2].kwargs["json"]["releases"][0]
        self.assertEqual(release["versionCodes"], ["14"])
        self.assertEqual(release["status"], "completed")
        self.assertEqual({n["language"]: n["text"] for n in release["releaseNotes"]}, self.notes)
        self.assertTrue(calls[3].args[1].endswith(":validate"))
        self.assertTrue(calls[4].args[1].endswith(":commit"))
        self.assertEqual(calls[4].kwargs["params"]["changesNotSentForReview"], "false")
        self.assertEqual(calls[4].kwargs["params"]["changesInReviewBehavior"], "ERROR_IF_IN_REVIEW")

    def test_bad_upload_discards_edit_and_never_commits(self):
        for reply in [self.reply({"versionCode": 7}), self.reply({"versionCode": 14}),
                      self.reply({"versionCode": 14, "sha256": "wrong"}),
                      self.reply({"error": {"message": "denied"}}, 403)]:
            self.session.reset_mock()
            self.session.request.side_effect = [self.reply({"id": "abc"}), reply, self.reply({}, 204)]
            with self.assertRaises(play.PlayError):
                self.play.publish(self.bundle, VERSION, 14, self.notes)
            self.assertEqual([c.args[0] for c in self.session.request.call_args_list], ["POST", "POST", "DELETE"])

    def test_status_reads_only_and_finds_highest_code(self):
        self.session.request.return_value = self.reply({"releases": [
            {"releaseName": VERSION, "activeArtifacts": [{"versionCode": 14}, {"versionCode": 15}],
             "releaseLifecycleState": "RELEASE_LIFECYCLE_STATE_IN_REVIEW"},
            {"releaseName": "old", "activeArtifacts": [{"versionCode": 9}]}]})
        output = io.StringIO()
        with redirect_stdout(output):
            self.play.status()
        self.assertIn("2.0.0 (14, 15) — in review", output.getvalue())
        with self.assertRaisesRegex(play.PlayError, "in review"):
            self.play.check("2.1.0")
        self.session.request.return_value.json.return_value["releases"][0]["releaseLifecycleState"] = "RELEASE_LIFECYCLE_STATE_PUBLISHED"
        with self.assertRaisesRegex(play.PlayError, "already has release"):
            self.play.check(VERSION)
        machine = io.StringIO()
        with redirect_stdout(machine):
            self.play.check()
        self.assertEqual(json.loads(machine.getvalue()), {"name": VERSION, "code": 15})
        for call in self.session.request.call_args_list:
            self.assertEqual(call.args[0], "GET")
            self.assertTrue(call.args[1].endswith(("/tracks/production/releases", "/generatedApks/15")))

    def test_status_finds_play_signing_certificate_without_requiring_download_access(self):
        releases = {"releases": [
            {"releaseName": VERSION, "activeArtifacts": [{"versionCode": 19}],
             "releaseLifecycleState": "RELEASE_LIFECYCLE_STATE_PUBLISHED"},
            {"releaseName": "next", "activeArtifacts": [{"versionCode": 20}]}]}
        keys = self.reply({"generatedApks": [{"certificateSha256Hash": CERT.upper()}]})
        for result, expected in [(keys, CERT), (self.reply({}, 403), "unavailable")]:
            self.session.request.side_effect = [self.reply(releases), result]
            output = io.StringIO()
            with redirect_stdout(output):
                self.play.status(VERSION)
            self.assertIn("2.0.0 (19) — published", output.getvalue())
            self.assertIn("Play signing certificate (19): " + expected, output.getvalue())
            self.assertNotIn("next", output.getvalue())
            self.assertEqual(self.session.request.call_args.args, ("GET",
                f"{play.HOST}/androidpublisher/v3/applications/{APP}/generatedApks/19"))


class FDroidSourceTest(unittest.TestCase):
    def test_github_ssh_origin_uses_signed_in_client_and_checks_commit(self):
        recipe = {"Repo": "https://github.com/example/sample.git"}
        with patch.object(fdroid.shutil, "which", return_value="/bin/gh"), \
             patch.object(fdroid.subprocess, "check_output", return_value="git@github.com:example/sample\n") as git, \
             patch.object(fdroid.subprocess, "run", return_value=Mock(returncode=0, stdout=COMMIT)) as gh:
            fdroid.validate_source(recipe, COMMIT)
            git.assert_called_once_with(["git", "remote", "get-url", "origin"], text=True, timeout=60)
            self.assertEqual(gh.call_args.args[0], ["gh", "api", f"repos/example/sample/commits/{COMMIT}", "--jq", ".sha"])
            gh.return_value.stdout = "different"
            with self.assertRaisesRegex(fdroid.SubmissionError, "Push the release commit"):
                fdroid.validate_source(recipe, COMMIT)
            git.return_value = "git@github.com:someone/another.git"
            with self.assertRaisesRegex(fdroid.SubmissionError, "differs from origin"):
                fdroid.validate_source(recipe, COMMIT)


class FDroidApiTest(unittest.TestCase):
    recipe = """Categories:
  - Internet
License: MIT
RepoType: git
Repo: https://example.invalid/app.git

# Keep this comment and the old build.
Builds:
  - versionName: 1.0.0
    versionCode: 10
    commit: old
    subdir: app
    gradle:
      - yes

AutoUpdateMode: None
UpdateCheckMode: None
CurrentVersion: 1.0.0
CurrentVersionCode: 10
"""

    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.work / "notes").mkdir()
        (self.work / "notes/en-US.txt").write_text("Shared notes")
        self.fork = {"id": 25, "path_with_namespace": "me/fdroiddata", "forked_from_project": {"id": fdroid.UPSTREAM}}
        self.mr = {"iid": 44, "state": "opened", "source_project_id": 25, "source_branch": APP + "-" + VERSION,
                   "target_branch": "master", "sha": "a" * 40, "web_url": "https://example.invalid/44"}
        self.requests = []
        self.published = []
        self.enterContext(patch.object(fdroid, "api", side_effect=self.api))
        self.enterContext(patch.object(fdroid, "validate_source"))
        self.raw = self.enterContext(patch.object(fdroid, "raw", return_value=self.recipe))

    def api(self, path, payload=None, *, method="POST"):
        if payload:
            self.published.append((path, payload))
            if path.endswith("/commits"):
                return {"id": "b" * 40}
            if path.endswith("/merge_requests"):
                return self.mr
            if method == "PUT" and path.endswith("/merge_requests/44"):
                return self.mr
        if path == "user":
            return {"username": "me"}
        if path.startswith("projects?"):
            return [self.fork]
        if path == "projects/25":
            return self.fork
        if "/merge_requests?" in path:
            return self.requests
        if "/diffs?" in path:
            return [{"new_path": f"metadata/{APP}.yml"},
                    {"new_path": f"metadata/{APP}/en-US/changelogs/11.txt", "new_file": True},
                    {"new_path": f"metadata/{APP}/tr-TR/changelogs/11.txt", "new_file": False},
                    {"new_path": f"metadata/{APP}/en-US/changelogs/10.txt", "new_file": True}]
        if path.endswith("/merge_requests/44"):
            return self.mr
        if path.endswith("/branches/master"):
            return {"commit": {"id": "c" * 40}}
        if "/repository/branches?" in path:
            return [{"name": mr["source_branch"], "commit": {"id": mr["sha"]}} for mr in self.requests]
        self.fail(f"Unexpected GitLab request {path}")

    def prepare(self, correction=False):
        fdroid.prepare(self.work, APP, VERSION, COMMIT, self.work, republish=correction, custom=False)

    def test_new_request_only_submits_the_recipe(self):
        self.prepare()
        self.assertEqual(self.published, [])
        self.assertEqual(fdroid.submit(self.work, 11), {"iid": 44, "sha": "b" * 40})
        self.assertEqual([p for p, _ in self.published], ["projects/25/repository/commits", "projects/25/merge_requests"])
        update = self.published[0][1]
        self.assertNotIn("force", update)
        self.assertEqual(update["start_project"], fdroid.UPSTREAM)
        text = update["actions"][0]["content"]
        self.assertIn("# Keep this comment", text)
        recipe = fdroid.read_recipe(text)
        self.assertEqual([b["versionCode"] for b in recipe["Builds"]], [10, 11])
        self.assertEqual(recipe["Builds"][-1]["commit"], COMMIT)
        self.assertEqual(recipe["Builds"][-1]["gradle"], ["yes"])
        self.assertIn("      - yes", text)
        self.assertEqual(recipe["CurrentVersion"], VERSION)
        self.assertEqual(len(update["actions"]), 1)
        self.assertEqual(self.published[1][1]["target_project_id"], fdroid.UPSTREAM)

    def split_apks(self, root=None):
        apks = []
        for abi in fdroid.FLUTTER_TARGETS:
            path = self.work / f"sample-v{VERSION}-{abi}.apk"
            with ZipFile(path, "w") as apk:
                directory = root or RUNNER
                apk.writestr(f"lib/{abi}/libapp.so", f"file://{directory}/apps/flutter/"
                             ".dart_tool/flutter_build/dart_plugin_registrant.dart")
            apks.append(str(path))
        return apks

    def test_flutter_preserves_all_split_builds_and_binary_urls(self):
        self.raw.return_value = split_recipe()
        with patch.object(fdroid, "flutter_version", return_value=11) as read:
            self.prepare()
        read.assert_called_once_with(COMMIT, "apps/flutter", VERSION, minimum=11)
        plan = json.loads((self.work / "fdroid.json").read_text())
        self.assertEqual(plan["previousBase"], 10)
        self.assertEqual(plan["allowedSigners"], [CERT])
        self.assertEqual(plan["githubBinary"], "example/sample")
        with self.assertRaisesRegex(fdroid.SubmissionError, "different directory"):
            fdroid.check(self.work, 11, self.split_apks("/tmp/random"))
        apks = self.split_apks()
        for bad in [apks[:-1], apks + apks[:1], ["sample-v2.0.0.apk"]]:
            with self.assertRaises(fdroid.SubmissionError):
                fdroid.check(self.work, 11, bad)
        with self.assertRaisesRegex(fdroid.SubmissionError, "pubspec"):
            fdroid.check(self.work, 12)
        self.assertFalse(self.published)
        fdroid.check(self.work, 11, apks[::-1])
        fdroid.submit(self.work, 11)
        actions = self.published[0][1]["actions"]
        self.assertEqual(len(actions), 1)
        recipe = fdroid.read_recipe(actions[0]["content"])
        self.assertEqual(recipe["Builds"][:-3], fdroid.read_recipe(self.raw.return_value)["Builds"])
        self.assertEqual(recipe["CurrentVersionCode"], 113)
        self.assertEqual(recipe["VercodeOperation"], fdroid.SPLIT_OPERATIONS)
        for n, (abi, target) in enumerate(fdroid.FLUTTER_TARGETS.items(), 1):
            build = recipe["Builds"][n + 2]
            self.assertEqual(build["versionCode"], 110 + n)
            self.assertEqual(build["commit"], COMMIT)
            self.assertIn(f"app-{abi}-release.apk", build["output"])
            self.assertTrue(build["binary"].endswith(f"/v%v/sample-v%v-{abi}.apk"))
            self.assertEqual(build["sudo"], recipe["Builds"][n - 1]["sudo"])
            for step in ("prebuild", "build"):
                self.assertEqual(build[step], recipe["Builds"][n - 1][step])
            self.assertIn(f"flutter build apk --release --split-per-abi --target-platform={target}", build["build"])

    def test_flutter_republish_restores_splits_then_replaces_all_three(self):
        self.requests.append(self.mr)
        pending = split_recipe().replace("VercodeOperation:\n  - 10 * %c + 1\n  - 10 * %c + 2\n  - 10 * %c + 3\n", "")
        pending = pending.replace("AllowedAPKSigningKeys:", """  - versionName: 2.0.0
    versionCode: 106
    commit: wrong
    output: build/app/outputs/flutter-apk/app-release.apk
    build:
      - flutter build apk --target-platform=android-arm64

AllowedAPKSigningKeys:""")
        self.raw.side_effect = [split_recipe(), pending]
        with patch.object(fdroid.subprocess, "run", return_value=Mock(returncode=0, stdout="version: 1.9.0+105")):
            with self.assertRaisesRegex(fdroid.SubmissionError, r"version: 2\.0\.0\+107 or higher"):
                self.prepare(correction=True)
        for base in (107, 108):
            self.raw.side_effect = [split_recipe(), pending]
            with patch.object(fdroid, "flutter_version", return_value=base):
                self.prepare(correction=True)
            self.assertEqual(json.loads((self.work / "fdroid.json").read_text())["previousBase"], base - 1)
            fdroid.check(self.work, base, self.split_apks())
            fdroid.submit(self.work, base)
            pending = self.published[-1][1]["actions"][0]["content"]
            data = fdroid.read_recipe(pending)
            self.assertEqual(data["VercodeOperation"], fdroid.SPLIT_OPERATIONS)
            self.assertEqual([b["versionCode"] for b in data["Builds"]],
                             [101, 102, 103, base * 10 + 1, base * 10 + 2, base * 10 + 3])
            self.assertNotIn("commit: wrong", pending)

    def test_flutter_checks_the_pushed_pubspec_and_rejects_incomplete_recipes(self):
        self.raw.return_value = split_recipe()
        with patch.object(fdroid.subprocess, "run", return_value=Mock(returncode=0, stdout="version: 1.9.0+10")) as git:
            with self.assertRaisesRegex(fdroid.SubmissionError, "pubspec.yaml.*1.9.0"):
                self.prepare()
            self.assertEqual(git.call_args.args[0], ["git", "show", f"{COMMIT}:apps/flutter/pubspec.yaml"])
        with patch.object(fdroid, "flutter_version", return_value=11):
            for broken in ["10 * %c + 2", "app-x86_64-release.apk", "--target-platform=android-arm64"]:
                self.raw.return_value = split_recipe().replace(broken, "wrong")
                with self.assertRaises(fdroid.SubmissionError):
                    self.prepare()
        self.assertFalse(self.published)

    def test_flutter_only_accepts_a_consistent_repository_path(self):
        with patch.object(fdroid, "flutter_version", return_value=11):
            for replacement in ("/home/runner/work/other/other", "/tmp/random", "$(pwd)", RUNNER + "/.."):
                self.raw.return_value = split_recipe().replace(RUNNER, replacement, 1)
                with self.assertRaisesRegex(fdroid.SubmissionError, "checkout paths"):
                    self.prepare()
            self.raw.return_value = split_recipe() + "UpdateCheckData: other/pubspec.yaml|version|.|name\n"
            with self.assertRaisesRegex(fdroid.SubmissionError, "different pubspec"):
                self.prepare()
            self.raw.return_value = split_recipe().replace(RUNNER, f"/tmp/pmc-fdroid-{APP}")
            self.prepare()
            fdroid.check(self.work, 11, self.split_apks(f"/tmp/pmc-fdroid-{APP}"))

    def test_single_flutter_apk_checks_the_snapshot_before_using_its_filename(self):
        recipe = fdroid.read_recipe(split_recipe())
        arm = recipe["Builds"][1]
        arm.update(versionCode=10, output="build/app/outputs/flutter-apk/app-release.apk")
        arm["build"] = [s.replace(" --split-per-abi", "") for s in arm["build"]]
        recipe["Builds"] = [arm]
        del recipe["VercodeOperation"]
        self.raw.return_value = fdroid.yaml.dump(recipe, Dumper=fdroid.RecipeDumper, sort_keys=False)
        with patch.object(fdroid, "flutter_version", return_value=11):
            self.prepare()
        with self.assertRaisesRegex(fdroid.SubmissionError, "different directory"):
            fdroid.check(self.work, 11, self.split_apks("/tmp/random/sample")[1])
        path = self.split_apks()[1]
        fdroid.check(self.work, 11, path)
        plan = json.loads((self.work / "fdroid.json").read_text())
        self.assertEqual(plan["apks"], {"": Path(path).name})

    def test_correction_updates_only_existing_request(self):
        pending = fdroid.update_recipe(self.recipe, {"version": VERSION, "commit": "old",
                                       "request": None, "exists": True}, 11)
        self.requests.append(self.mr)
        self.raw.side_effect = [self.recipe, pending]
        self.prepare(correction=True)
        fdroid.submit(self.work, 12)
        self.assertEqual(len(self.published), 1)
        update = self.published[0][1]
        self.assertNotIn("start_sha", update)
        self.assertNotIn("force", update)
        recipe = fdroid.read_recipe(update["actions"][0]["content"])
        self.assertEqual([b["versionCode"] for b in recipe["Builds"]], [10, 12])
        self.assertEqual(update["actions"][-1], {
            "action": "delete", "file_path": f"metadata/{APP}/en-US/changelogs/11.txt"})

    def test_retargeted_request_matches_its_current_version_on_the_original_branch(self):
        self.mr.update(source_branch=f"{APP}-1.9.0", title=f"Update {APP} to {VERSION}")
        self.requests.append(self.mr)
        with self.assertRaisesRegex(fdroid.SubmissionError, "different version"):
            self.prepare(correction=True)
        pending = fdroid.update_recipe(self.recipe, {"version": VERSION, "commit": "old",
                                       "request": None, "exists": True}, 11)
        self.raw.side_effect = [self.recipe, pending]
        self.prepare(correction=True)
        fdroid.submit(self.work, 12)
        self.assertEqual(len(self.published), 1)
        self.assertEqual(self.published[0][1]["branch"], self.mr["source_branch"])

    def test_no_missing_or_wrong_request_is_edited(self):
        with self.assertRaisesRegex(fdroid.SubmissionError, "No open"):
            self.prepare(correction=True)
        self.requests.append(self.mr)
        with self.assertRaisesRegex(fdroid.SubmissionError, "different version"):
            self.prepare(correction=True)
        self.assertEqual(self.published, [])

    def test_only_the_selected_fork_and_author_are_editable(self):
        self.requests.append(dict(self.mr, author={"username": "update-bot"}))
        with self.assertRaisesRegex(fdroid.SubmissionError, "No open"):
            self.prepare(correction=True)
        self.requests[0]["author"] = {"username": "me"}
        with patch.dict(fdroid.os.environ, PMC_FDROID_FORK_ID="81"):
            with self.assertRaisesRegex(fdroid.SubmissionError, "different fork"):
                self.prepare(correction=True)
        self.assertEqual(self.published, [])

    def test_orphan_branch_and_concurrent_request_changes_block_writes(self):
        self.prepare()
        self.requests.append(self.mr)
        with self.assertRaisesRegex(fdroid.SubmissionError, "already exists"):
            fdroid.submit(self.work, 11)
        pending = fdroid.update_recipe(self.recipe, {"version": VERSION, "commit": "old",
                                       "request": None, "exists": True}, 11)
        self.raw.side_effect = [self.recipe, pending]
        self.prepare(correction=True)
        self.mr["sha"] = "d" * 40
        with self.assertRaisesRegex(fdroid.SubmissionError, "changed"):
            fdroid.submit(self.work, 12)
        self.assertEqual(self.published, [])

    def test_generated_description_tracks_the_corrected_build(self):
        pending = fdroid.update_recipe(self.recipe, {"version": VERSION, "commit": "old",
                                       "request": None, "exists": True}, 11)
        self.mr["description"] = f"{APP} {VERSION} (11)\n\nSource commit: old"
        self.requests.append(self.mr)
        self.raw.side_effect = [self.recipe, pending]
        self.prepare(correction=True)
        fdroid.submit(self.work, 12)
        self.assertEqual(self.published[-1], (f"projects/{fdroid.UPSTREAM}/merge_requests/44",
                         {"description": f"{APP} {VERSION} (12)\n\nSource commit: {COMMIT}"}))


if __name__ == "__main__":
    unittest.main()

