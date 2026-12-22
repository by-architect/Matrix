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


def advisories(system, packages, early):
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
    findings = set()
    for row in rows:
        ids = row["affected_by"]
        if not isinstance(ids, list) or not ids or not all(CVE.fullmatch(i) for i in ids):
            raise ValueError("invalid vulnix report")
        for ident in ids:
            findings.add((row["pname"], row["version"], ident))
    by_name = {}
    for ident, bounds in early.items():
        for name, start, end in bounds:
            by_name.setdefault(name, []).append((number(start), number(end), ident))
    for name, version in packages.values():
        for start, end, ident in by_name.get(name.lower(), []):
            value = number(version)
            if value and start <= value < end:
                findings.add((name, version, ident))
    return sorted(findings)


def scan(work):
    print("Checking the running system and its dependencies for security updates.")
    system = CURRENT.resolve(strict=True)
    packages = inventory(system)
    early = recent_ranges()
    findings = advisories(system, packages, early)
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
    after = advisories(system, packages, early)
    remaining = {(name, ident) for name, _, ident in after}
    previous = {(name, ident) for name, _, ident in before["findings"]}
    old = {tuple(pkg) for pkg in before["old"].values()}
    unchanged = {packages[drv] for drv in before["old"] if drv in packages}
    versions = {}
    for name, version in packages.values():
        versions.setdefault(name, set()).add(version)
    fixed = []
    fixed_names = set()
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
        fixed_names.add(name)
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
    # Only names matched to real store derivations can reach the journal.
    (work / "approved").write_text(", ".join(sorted(fixed_names)))


if __name__ == "__main__":
    try:
        {"scan": scan, "verify": verify}[sys.argv[1]](Path(sys.argv[2]))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f"Security check failed. No update approved. {exc}")
