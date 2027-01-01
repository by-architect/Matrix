"""Compare the running and proposed NixOS systems, locally, under pmc."""

import io
import json
import re
import subprocess
import sys
import time
import zipfile
from pathlib import Path


CVE = re.compile(r"CVE-[0-9]{4}-[0-9]{4,}")
DERIVER = re.compile(r"[a-z0-9]{32}-(.+?)-([0-9].*)\.drv")
CURRENT = Path("/run/current-system")
# Open reports and recent installations for `matrix security shield packages`.
OPEN = Path.home() / ".local/state/matrix/security-open.json"


def defer(reason):
    print(f"Deferring automatic security update. {reason} Will retry on the next timer run. "
          "Run matrix security-update manually to proceed with the security checks.")
    sys.exit(75)


def pressure(_work):
    proc = Path("/proc")
    memory = dict(re.findall(r"^(MemTotal|MemAvailable):\s+(\d+)", (proc / "meminfo").read_text(), re.M))
    if int(memory["MemAvailable"]) * 100 < int(memory["MemTotal"]) * 15:
        defer("Less than 15% of RAM is available.")
    # Linux PSI measures time with at least one stalled task over the last
    # ten seconds. Kernels without PSI still get the available RAM check.
    for resource, limit in (("cpu", 50), ("memory", 10), ("io", 20)):
        try:
            data = (proc / "pressure" / resource).read_text()
        except FileNotFoundError:
            continue
        match = re.search(r"^some avg10=([0-9.]+)", data, re.M)
        if not match:
            defer(f"Cannot read {resource} pressure.")
        if float(match[1]) >= limit:
            defer(f"{resource} pressure is {match[1]}% (threshold {limit}%).")


# Match package derivations only. Wrappers, units and kernel module lists
# can mention the same package but cost little to build.
EXPENSIVE = re.compile(
    r"(?:linux-\d+(?:\.\d+)+(?:-rc\d+)?|"
    r"(?:matrix-monitor|matrix-path-picker|quickshell|t3code-server|chromium|firefox|"
    r"firefox-unwrapped|qtwebengine|llvm|gcc|rustc)-\d.*)"
)


def plan(target):
    # --json describes only the requested output. The dry-run logger lists
    # the complete build and fetch sets, including transitive dependencies.
    result = subprocess.run([
        "nix", "build", "--impure", "--no-update-lock-file", "--dry-run", "--no-link",
        "--log-format", "internal-json", "--json", str(target),
    ], capture_output=True, text=True)
    if result.returncode:
        defer("Nix could not evaluate the candidate build plan.")
    expected = 0
    builds = []
    fetched = set()
    for line in result.stderr.splitlines():
        if not line.startswith("@nix "):
            continue
        event = json.loads(line[5:])
        if event.get("action") != "msg" or event.get("level") != 0:
            continue
        message = event["msg"].strip()
        header = re.fullmatch(r"(?:this derivation|these (\d+) derivations) will be built:", message)
        if header:
            expected = int(header[1] or 1)
        elif message.startswith("/"):
            if message.endswith(".drv"):
                builds.append(Path(message).name.partition("-")[2][:-4])
            else:
                fetched.add(message)
        elif "will be fetched" not in message:
            defer("Unrecognized Nix build plan.")
    output = json.loads(result.stdout)[0]["outputs"]["out"]
    if len(builds) != expected or (not builds and output not in fetched and not Path(output).exists()):
        defer("Incomplete Nix build plan.")
    heavy = sorted(name for name in builds if EXPENSIVE.fullmatch(name))
    print(f"Candidate needs {len(builds)} local builds.")
    if heavy:
        defer("Expensive local builds include " + ", ".join(heavy[:5]) + ".")
    if len(builds) > 100:
        defer("More than 100 local builds are required.")


def download(url):
    return subprocess.check_output([
        "curl", "--disable", "--proto", "=https", "--location", "--fail", "--silent", "--show-error",
        "--max-time", "90", "--max-filesize", "33554432", url,
    ])


def number(version):
    """Compare dotted numeric releases only. Leave other schemes to vulnix."""
    if not re.fullmatch(r"[0-9]{1,10}(?:\.[0-9]{1,10}){0,7}", version):
        return None
    parts = tuple(map(int, version.split(".")))
    return parts + (0,) * (8 - len(parts))


def ranges(record):
    # Early reports can arrive before NVD has product/version metadata.
    # Use only explicit, bounded ranges without exceptions or platform rules.
    if record["cveMetadata"]["state"] != "PUBLISHED":
        return
    for product in record["containers"]["cna"]["affected"]:
        name = product.get("packageName") or product["product"]
        if (product.get("defaultStatus") != "unaffected" or product.get("platforms")
                or product.get("modules") or product.get("programFiles") or product.get("programRoutines")
                or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]+", name)):
            continue
        versions = product.get("versions", [])
        if all(v["status"] == "affected" and not v.get("changes")
               and v.get("versionType") in ("semver", "python")
               and number(v["version"]) and number(v.get("lessThan", "")) for v in versions):
            for v in versions:
                yield [name.lower(), v["version"], v["lessThan"]]


def read_delta(data, records, now):
    # Never extract archive paths or use URLs/commands from an advisory.
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if sum(f.file_size for f in archive.infolist()) > 160 * 1024 * 1024:
            raise ValueError("CVE List update too large")
        for entry in archive.infolist():
            ident = Path(entry.filename).stem
            if not CVE.fullmatch(ident):
                continue
            record = json.loads(archive.read(entry))
            if record["cveMetadata"]["cveId"] != ident:
                raise ValueError("CVE List identifier mismatch")
            records.pop(ident, None)  # includes withdrawn and corrected reports
            bounds = list(ranges(record))
            if bounds:
                records[ident] = [now, bounds]


def recent_ranges():
    """Keep recent CVE List ranges across the hourly feed's midnight reset."""
    cache = Path.home() / ".cache/matrix/security-cves.json"
    cache.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    saved = json.loads(cache.read_text()) if cache.exists() else {}
    now = int(time.time())
    records = {key: row for key, row in saved.get("records", {}).items()
               if row[0] > now - 30 * 86400}
    try:
        meta = json.loads(download("https://api.github.com/repos/CVEProject/cvelistV5/releases/latest"))
        tag = meta["tag_name"]
        match = re.fullmatch(r"cve_(\d{4}-\d{2}-\d{2})_(\d{4}Z)", tag)
        if not match:
            raise ValueError("unexpected CVE List release")
        if tag != saved.get("tag"):
            day, hour = match.groups()
            url = (f"https://github.com/CVEProject/cvelistV5/releases/download/{tag}/"
                   f"{day}_delta_CVEs_at_{hour}.zip")
            read_delta(download(url), records, now)
            tmp = cache.with_suffix(".tmp")
            tmp.write_text(json.dumps(dict(tag=tag, records=records)))
            tmp.replace(cache)
        print(f"Checked CVE List release {tag}.")
    except (subprocess.CalledProcessError, KeyError, TypeError, ValueError, zipfile.BadZipFile) as error:
        # No approval based on a stale supplemental feed. NVD is required.
        print(f"CVE List unavailable ({error}). Checking with vulnix alone.", file=sys.stderr)
        return {}
    return {ident: bounds for ident, (_, bounds) in records.items()}


def inventory(system):
    """Versions and derivations reachable from this system, excluding old generations."""
    data = json.loads(subprocess.check_output(["nix", "path-info", "-r", "--json", str(system)]))
    packages = {}
    for info in data.values() if isinstance(data, dict) else data:
        drv = Path(info.get("deriver") or "")
        match = DERIVER.fullmatch(drv.name)
        # A store entry may name a derivation that has been collected.
        # Vulnix cannot inspect it, so it cannot demonstrate a fix.
        if match and drv.is_file():
            name, version = match.groups()
            packages[drv.name] = (name, version)
    if not packages:
        raise ValueError("no package metadata in the system closure")
    return packages


def report():
    """The last scans by system, and the latest security updates on this host."""
    try:
        saved = json.loads(OPEN.read_text())
        if isinstance(saved, dict) and isinstance(saved.get("systems"), dict):
            return saved
    except (OSError, ValueError):
        pass
    return {"systems": {}}


def keep(saved):
    # The list is for people. Failing to write it must not stop an update.
    try:
        newest = sorted(saved["systems"].items(), key=lambda item: item[1]["checked"])[-3:]
        saved["systems"] = dict(newest)
        OPEN.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = OPEN.with_suffix(".tmp")
        tmp.write_text(json.dumps(saved))
        tmp.replace(OPEN)
    except OSError as error:
        print(f"Could not save the security report ({error}).", file=sys.stderr)


def remember(system, findings, details):
    """Keep a system's problems, each with the day it was first seen.

    By system, because an update is checked before the switch to it.
    """
    saved, now = report(), int(time.time())
    systems = saved["systems"]
    since, held = {}, set()
    for path, entry in systems.items():
        for problem in entry["problems"]:
            key = problem["name"], problem["cve"]
            since[key] = min(problem["since"], since.get(key, now))
            if problem["held"] and path == str(system):
                held.add(key)
    problems = []
    for name, version, ident in findings:
        score, text = details.get(ident, (None, ""))
        problems.append(dict(name=name, version=version, cve=ident, score=score, text=text,
                             since=since.get((name, ident), now), held=(name, ident) in held))
    systems[str(system)] = dict(checked=now, problems=problems)
    keep(saved)


def hold(system, fixes):
    """Separate known fixes from reports still waiting for one on this system."""
    saved = report()
    changed = False
    for problem in saved["systems"].get(system, {}).get("problems", []):
        held = (problem["name"], problem["cve"]) in fixes
        if problem["held"] != held:
            problem["held"] = held
            changed = True
    if changed:
        keep(saved)


def latest(work):
    """The running revisions are the newest. No earlier trial's fixes apply."""
    before = json.loads((work / "findings.json").read_text())
    hold(before["system"], set())


def plain(text):
    # An advisory's words end up in a terminal: one line, no control characters.
    return "".join(c for c in " ".join(str(text).split()) if c.isprintable())[:300]


def advisories(system, packages, early):
    """The matches in a system, and the score and words of each report."""
    # vulnix returns 2 for both findings and certain failures. Require
    # a complete, consistent JSON report before making any decision.
    result = subprocess.run(["vulnix", "--closure", "--json", str(system)],
                            stdout=subprocess.PIPE, timeout=1800)
    try:
        rows = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ValueError(f"vulnix returned no usable report (exit {result.returncode})") from error
    if not isinstance(rows, list) or result.returncode != (2 if rows else 0):
        raise ValueError(f"vulnix scan failed (exit {result.returncode})")
    findings, details = set(), {}
    for row in rows:
        ids = row["affected_by"]
        if not isinstance(ids, list) or not ids or not all(CVE.fullmatch(i) for i in ids):
            raise ValueError("invalid vulnix report")
        scores, texts = row.get("cvssv3_basescore") or {}, row.get("description") or {}
        for ident in ids:
            findings.add((row["pname"], row["version"], ident))
            score = scores.get(ident)
            details[ident] = (score if isinstance(score, (int, float)) else None, plain(texts.get(ident, "")))
    by_name = {}
    for ident, bounds in early.items():
        for name, start, end in bounds:
            by_name.setdefault(name, []).append((number(start), number(end), ident))
    for name, version in packages.values():
        for start, end, ident in by_name.get(name.lower(), []):
            value = number(version)
            if value and start <= value < end:
                findings.add((name, version, ident))
    return sorted(findings), details


def scan(work):
    print("Checking the running system and its dependencies for security updates.")
    system = CURRENT.resolve(strict=True)
    packages = inventory(system)
    early = recent_ranges()
    findings, details = advisories(system, packages, early)
    remember(system, findings, details)
    if not findings:
        print("No matching security reports.")
        return
    print(f"Found {len(findings)} package and advisory matches.")
    for name, version, ident in findings:
        print(f"  {name} {version}  {ident}")
    affected = {(name, version) for name, version, _ in findings}
    old = {drv: pkg for drv, pkg in packages.items() if pkg in affected}
    snapshot = dict(system=str(system), findings=findings, old=old)
    (work / "findings.json").write_text(json.dumps(snapshot, sort_keys=True))
    (work / "ranges.json").write_text(json.dumps(early))


def release(system):
    # Read the actual system output. system.stateVersion can stay unchanged
    # for the lifetime of a machine, including across release upgrades.
    for line in (system / "etc/os-release").read_text().splitlines():
        if line.startswith("VERSION_ID="):
            value = line.partition("=")[2].strip('"')
            if re.fullmatch(r"[0-9]{2}\.(05|11)", value):
                return value
    raise ValueError("cannot identify the stable NixOS release")


def verify(work):
    before = json.loads((work / "findings.json").read_text())
    if CURRENT.resolve(strict=True) != Path(before["system"]):
        raise ValueError("running system changed during the check")
    system = (work / "system").resolve(strict=True)
    if release(CURRENT) != release(system):
        raise ValueError("NixOS release changes require a manual upgrade")
    packages = inventory(system)
    early = json.loads((work / "ranges.json").read_text())
    after, details = advisories(system, packages, early)
    remaining = {(name, ident) for name, _, ident in after}
    previous = {(name, ident) for name, _, ident in before["findings"]}
    old = {tuple(pkg) for pkg in before["old"].values()}
    unchanged = {packages[drv] for drv in before["old"] if drv in packages}
    versions = {}
    for name, version in packages.values():
        versions.setdefault(name, set()).add(version)
    fixed = []
    fixed_versions, fixes = {}, set()
    for name, version, ident in before["findings"]:
        # Lost metadata or another vulnerable copy must not count as a fix.
        if (name, ident) in remaining or (name, version) not in old or (name, version) in unchanged:
            continue
        replacements = versions.get(name)
        if not replacements:
            continue
        # An unparseable version or a downgrade below an early report's
        # lower bound is not evidence of an upgrade to a fixed release.
        if ident in early and (not number(version) or not all(map(number, replacements))
                               or max(map(number, replacements)) <= number(version)):
            continue
        fixed.append(f"{name} {version} -> {', '.join(sorted(replacements))}  {ident}")
        fixed_versions.setdefault(name, set()).add(version)
        fixes.add((name, ident))
    # Until the switch succeeds the old system is still the one queried.
    # A failed push or switch must not turn known fixes into missing ones.
    hold(before["system"], fixes)
    if not fixed:
        print("No matching security fixes in the candidate. Leaving the system unchanged.")
        return
    if remaining - previous:
        print("Candidate introduces new security findings. Leaving the system unchanged.")
        for name, ident in sorted(remaining - previous):
            print(f"  {name}  {ident}")
        return
    print("Security reports cleared by the candidate:", *fixed, sep="\n  ")
    print(f"{len(remaining)} package and advisory matches remain.")
    remember(system, after, details)
    # Only names matched to real store derivations can reach the journal.
    updates = [dict(name=name, previous=", ".join(sorted(old_versions)), version=", ".join(sorted(versions[name])))
               for name, old_versions in sorted(fixed_versions.items())]
    (work / "updates.json").write_text(json.dumps(updates))
    (work / "approved").write_text(", ".join(sorted(fixed_versions)))


def installed(work):
    """A successful switch to the checked system, never a trial or a no-op scan."""
    if CURRENT.resolve(strict=True) != (work / "system").resolve(strict=True):
        print("The active system differs from the candidate. Skipping update history.", file=sys.stderr)
        return
    saved, now = report(), int(time.time())
    updates = json.loads((work / "updates.json").read_text())
    names = {p["name"] for p in updates}
    earlier = [p for p in saved.get("updated", []) if p["name"] not in names]
    saved["updated"] = ([dict(p, at=now) for p in updates] + earlier)[:20]
    keep(saved)


if __name__ == "__main__":
    try:
        {"pressure": pressure, "plan": plan, "scan": scan, "latest": latest,
         "verify": verify, "installed": installed}[sys.argv[1]](Path(sys.argv[2]))
    except (OSError, ValueError, KeyError, IndexError, TypeError, subprocess.SubprocessError) as exc:
        if sys.argv[1] in ("pressure", "plan"):
            defer(f"Cannot read the {sys.argv[1]} check result.")
        sys.exit(f"Security check failed. No update approved. {exc}")
