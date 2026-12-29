"""Exercise pmc build-publish offline with temporary projects and fake publishers."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

# Render the sandbox command with its real help and script library, without
# fetching any packages or evaluating a host configuration.
PMC = r"""
let
  module = import ./matrix/home/project-manager {
    config.services.project-manager.pmc.buildMemory = "25%";
    lib = {
      mkOption = x: x;
      escapeShellArg = builtins.toJSON;
      makeBinPath = _: "";
      concatStrings = builtins.concatStringsSep "";
    };
    pkgs = {
      writeText = _: text: "<<'HELP'\n${text}\nHELP\n";
      writeShellApplication = args: args.text;
      runCommand = _: _: _: "/unused";
      python3 = "/unused";
    };
  };
in builtins.elemAt module.options.services.project-manager.sandboxPackages.default 1
"""

SCRIPT = """PMC_AS_LIB=1 source "$(command -v pmc)"
pmc_script "Example"
"""


class PmcCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.command = subprocess.check_output([
            "nix-instantiate", "--store", "dummy://", "--eval", "--raw", "--expr", PMC,
        ], cwd=ROOT, text=True)

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.project = self.home / "Projects/Sample"
        self.branch = self.project / "branches/main"
        self.scripts = self.project / "scripts"
        self.builds = self.project / "builds"
        self.repo = self.home / "tests"
        for folder in [self.branch, self.scripts, self.builds, self.repo]:
            folder.mkdir(parents=True)
        self.log = self.home / "calls"
        self.log.touch()
        self.env = dict(HOME=str(self.home), PATH=f"{self.home}:{os.environ['PATH']}",
                        PROJECT_BUILDS="1", LOG=str(self.log), PMC_FDROID_TEST_REPO=str(self.repo),
                        PMC_FDROID_REPO=str(self.home / "releases"), NO_COLOR="1")
        # Substitute only the read-only kernel file, as in test_shell_builds.py.
        (self.home / "group").write_text("0::/pmc.slice/project-builds.service")
        script = self.command.replace("/sandbox/Projects", str(self.home / "Projects"))
        script = script.replace('"/proc/${1:-$BASHPID}/cgroup"', '"$HOME/group"')
        self.tool("pmc", "set -euo pipefail\n" + script)
        self.tool("git", """
case "$*" in
    *'remote get-url origin') echo https://github.com/example/sample.git ;;
    'rev-parse HEAD') echo sample-commit ;;
    'rev-parse --show-toplevel') pwd ;;
    'branch --show-current') echo "${BRANCH:-main}" ;;
    'status --porcelain'*) exit 0 ;;
    'ls-remote --tags origin '*) echo sample-tag ;;
    log*) echo 'Improve the display' ;;
    *) exit 1 ;;
esac
""")
        self.tool("gh", """
case "$*" in
    'api repos/example/sample/commits/'*) echo sample-commit ;;
    'api --paginate '*|*'matching-refs/'*) echo '[]' ;;
    'auth status'|api*) exit 0 ;;
    'release view '*) exit 1 ;;
    *) echo "gh $*" >> "$LOG" ;;
esac
""")
        self.tool("aapt2", """
if [[ $3 == */other.apk ]]; then ID=other.test; fi
echo "package: name='${ID:-org.example.test.v1_2_4}' versionCode='${CODE:-1001020401}' versionName='${VERSION:-1.2.4-test.1}'"
echo "application-label:'Example'"
""")
        self.tool("apksigner", """
if [[ $1 == sign ]]; then cp "${@: -1}" "${@: -2:1}"
elif [[ -n ${UNSIGNED:-} ]]; then exit 1
else printf 'certificate SHA-256 digest: %064d\n' 11; fi
""")

    def tool(self, name, body):
        path = self.home / name
        path.write_text("#!/usr/bin/env bash\n" + body + "\n")
        path.chmod(0o700)

    def pmc(self, *args, success=True, **env):
        result = subprocess.run(["pmc", *args], cwd=self.branch, env=dict(self.env, **env),
                                capture_output=True, stdin=subprocess.DEVNULL, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn("Cancelled.", result.stderr)
        return result


class BuildPublishTest(PmcCase):
    def test_help_and_invalid_arguments(self):
        result = self.pmc("apk", "build-publish", "test", "-h")
        self.assertIn("pmc apk build-publish test", result.stdout)
        self.assertIn("--memory", result.stdout)
        for args in [(), ("debug",), ("test", "old.apk"), ("test", "--", "old.apk"), ("test", "-m")]:
            with self.subTest(args=args):
                self.pmc("apk", "build-publish", *args, success=False)
        self.assertEqual(self.log.read_text(), "")

    def test_test_repository_and_scripts_receive_only_their_new_files(self):
        old = self.builds / "old.apk"
        old.touch()
        (self.scripts / "build-apk-test.sh").write_text(SCRIPT + """
echo "build $PMC_MODULE $PMC_FLAVOR $PMC_KEY" >> "$LOG"
echo concurrent > "$SCRIPT_HOME/builds/unrelated.apk"
echo fresh > "$WORK/a"
save_file "$WORK/a" "new app.apk"
save_file "$WORK/a" "new app.sha256"
""")
        for name, app in [("Another", "other.test"), ("Store", "org.example.test")]:
            folder = self.project.parent / name / "scripts"
            folder.mkdir(parents=True)
            (folder / "publish-apk-test.sh").write_text(SCRIPT + f"""
# PMC_FDROID_TEST_REPO
APP_ID={app}
pick_files "APKs" "$(output_dir)" set '*.apk'
echo "$APP_ID $PMC_ANSWER_VERSION $PMC_ANSWER_UPLOAD ${{PICKED[*]}}" >> "$LOG"
""")
        (self.scripts / "publish-apk-release.sh").write_text('echo release >> "$LOG"')
        (self.scripts / "publish-apk-test-copy.sh").write_text(SCRIPT + """
echo "copy $PMC_ANSWER_TAG $PMC_ANSWER_UPLOAD" >> "$LOG"
echo "$PMC_ANSWER_FILES" >> "$LOG"
""")
        self.pmc("apk", "build-publish", "test", "--module", "app", "--flavor=store",
                 "--key", "example", "--output", str(self.builds), PMC_ANSWER_FILES=str(old))
        apk = self.builds / "new app.apk"
        self.assertEqual(apk.read_text(), "fresh\n")
        self.assertEqual(self.log.read_text().splitlines(), [
            "build app store example", f"org.example.test 1.2.4-test.1 y {apk}",
            "copy v1.2.4-test.1 y", str(apk), str(self.builds / "new app.sha256")])
        self.assertIn("Improve the display", (self.repo / "notes/1.2.4-test.1.txt").read_text())

    def test_no_fallback_or_upload_after_build_or_signature_failure(self):
        (self.builds / "old.apk").touch()
        (self.scripts / "publish-apk-test.sh").write_text('echo uploaded >> "$LOG"')
        new = 'touch "$PMC_OUTPUT/new.apk"\n'
        for script, env in [("true", {}), (new + "exit 3", {}), (new, {"UNSIGNED": "1"}),
                            (new + 'touch "$PMC_OUTPUT/other.apk"', {}),
                            (new, {"ID": "org.example", "VERSION": "1.0.0"}),
                            (new, {"PROJECT_BUILDS": ""})]:
            with self.subTest(script=script, env=env):
                (self.scripts / "build-apk-test.sh").write_text(script)
                self.pmc("build-publish", "test", success=False, **env)
                self.assertEqual(self.log.read_text(), "")

    def test_no_test_destination_never_falls_back_to_github(self):
        (self.scripts / "build-apk-test.sh").write_text('touch "$PMC_OUTPUT/sample.apk"')
        result = self.pmc("apk", "build-publish", "test", success=False)
        self.assertIn("No configured destination", result.stderr)
        self.assertEqual(self.log.read_text(), "")
        (self.scripts / "publish-apk-test.sh").write_text("""
# PMC_FDROID_TEST_REPO
APP_ID=org.example.test
exit 3
""")
        result = self.pmc("apk", "build-publish", "test", success=False)
        self.assertIn("Publishing to the test repository failed", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_builtin_non_android_ignores_stale_programs(self):
        (self.branch / "go.mod").touch()
        old = self.branch / "build/release/old"
        old.parent.mkdir(parents=True)
        old.touch(mode=0o700)
        os.utime(old, (1, 1))
        self.tool("go", "touch build/release/new && chmod +x build/release/new")
        self.pmc("go", "build-publish", "release", "-o", "my files", PMC_ANSWER_VERSION="1.2.3")
        path = self.branch / "my files/new"
        self.assertTrue(path.is_file())
        self.assertIn(f"gh release create v1.2.3 {path} --target sample-commit", self.log.read_text())
        self.assertNotIn("old", self.log.read_text())

    def test_custom_kind_and_publisher_failure(self):
        (self.scripts / "build-web-test.sh").write_text('echo new > "$PMC_OUTPUT/site.zip"')
        (self.scripts / "publish-web-release.sh").write_text('echo release >> "$LOG"')
        self.pmc("web", "build-publish", "test", success=False)
        self.assertEqual(self.log.read_text(), "")
        (self.scripts / "publish-web-test.sh").write_text('cat "$PMC_ANSWER_FILES" >> "$LOG"\nexit 42')
        self.pmc("web", "build-publish", "test", success=False)
        self.assertEqual(self.log.read_text(), "new\n")

    def test_builtin_android_uses_next_test_number_and_rejects_stale_outputs(self):
        (self.branch / "settings.gradle").touch()
        (self.branch / "build.gradle").write_text('versionName "1.2.3"\nversionCode 123\n')
        (self.branch / "gradlew").write_text("""
if [ -z "$STALE" ]; then
  mkdir -p build/outputs/apk/release
  echo built > build/outputs/apk/release/sample.apk
fi
""")
        self.tool("keytool", 'echo "example, PrivateKeyEntry"')
        self.tool("zipalign", 'cp "$4" "$5"')
        (self.project / "secrets").mkdir()
        (self.project / "secrets/example.key").touch()
        (self.scripts / "publish-apk-test.sh").write_text('echo "$PMC_ANSWER_FILES" >> "$LOG"')
        for number in [1, 2]:
            version = f"1.2.4-test.{number}"
            result = self.pmc("apk", "build-publish", "test", VERSION=version, CODE=str(1001020400 + number),
                              ANDROID_KEYSTORE_PASSWORD="fake")
            self.assertIn("Test version " + version, result.stderr)
        self.pmc("apk", "build-publish", "test", STALE="1", success=False,
                 ANDROID_KEYSTORE_PASSWORD="fake")
        self.assertEqual(self.log.read_text().splitlines(),
                         [str(self.builds / f"example-v1.2.4-test.{n}.apk") for n in [1, 2]])

    def test_release_publishes_to_github_configured_repo_and_project(self):
        apps = self.home / "releases/apps"
        apps.mkdir(parents=True)
        (apps / "sample.conf").write_text("APP_ID=org.example\nTAG=v{v}\nASSETS=sample-{v}.apk\n")
        (self.scripts / "build-apk-release.sh").write_text('touch "$PMC_OUTPUT/sample-1.2.3.apk"')
        (self.scripts / "publish-apk-test.sh").write_text('echo test >> "$LOG"')
        (self.scripts / "publish-apk-release.sh").write_text("""
# PMC_FDROID_REPO
echo "repo $PMC_ANSWER_APP $PMC_ANSWER_VERSION $PMC_ANSWER_UPLOAD" >> "$LOG"
""")
        (self.scripts / "publish-apk-release-copy.sh").write_text('echo "copy $PMC_ANSWER_FILES" >> "$LOG"')
        result = self.pmc("apk", "build-publish", "release", BRANCH="v1.2.3", success=False)
        self.assertIn("release-1.2.3.json", result.stderr)
        self.assertEqual(self.log.read_text(), "")
        (self.builds / "release-1.2.3.json").write_text(
            '{"version":"1.2.3","versionCode":1001020401,"applicationId":"org.example","fdroid":{"en-US":"Changes"}}')
        self.pmc("apk", "build-publish", "release", BRANCH="v1.2.3", ID="org.example", VERSION="1.2.3")
        calls = self.log.read_text().splitlines()
        path = self.builds / "sample-1.2.3.apk"
        self.assertIn(f"gh release create v1.2.3 {path} --target sample-commit", calls[0])
        self.assertEqual(calls[1:], ["repo sample 1.2.3 y", f"copy {path}"])


if __name__ == "__main__":
    unittest.main()
