#!/usr/bin/env python3
"""One-time migrations of Matrix host settings and local NixOS hardware."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import textwrap
import types


class MigrationError(Exception):
    pass


# Query source positions using the checkout and a fictional user. No private
# vault values are available to the evaluator during option extraction.
POSITIONS = r"""
{ repo, hostName, paths }:
  let
    root = /. + repo;
    lib = import <nixpkgs/lib>;
    machine = (import (root + "/matrix/helpers/machines.nix") { forEditor = true; }).${hostName};
    registry = import (root + "/matrix/helpers/config-modules.nix") {
      inherit lib hostName;
      inherit (machine) system;
    };
    inherit (registry) catalog;
    file = root + "/hosts/${hostName}/default.nix";
    host = import file;
    args = builtins.mapAttrs (name: _:
      if name == "lib" then lib else if name == "hostName" then hostName
      else throw "host-dependent value") (builtins.functionArgs host);
    body = host args;
    # Ask Nix where a declared option was set. Never evaluate the value.
    # The caller only moves self-contained assignments from these lines.
    locate = source: schema: builtins.mapAttrs (key: child:
      let
        name = lib.removeSuffix "-vault" key;
        pos = builtins.unsafeGetAttrPos name source;
      in if builtins.isList child then
        if pos != null && pos.file == toString file then pos.line else null
      else let group = builtins.tryEval (source.${key} or { });
           in locate (if group.success && builtins.isAttrs group.value then group.value else { }) child
    ) schema;
    home = body.home-manager.users.example or { };
    options = path:
      let source = if catalog.${path} != "home" || machine.system == "nix" then body
                   else if builtins.isFunction home then home { config = { }; } else home;
      in locate source (registry.schema path);
  in lib.genAttrs (builtins.fromJSON paths) options
"""


def option_positions(repo, host, paths):
    with tempfile.TemporaryDirectory() as work:
        sample = Path(work, "sample.json")
        sample.write_text(json.dumps({"version": 3, "items": {"host-" + host: {"user": "example"}}}))
        env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "NIX_PATH": os.getenv("NIX_PATH", ""),
               "MATRIX_VAULT_FILE": str(sample), "MATRIX_VAULT_ACCESS": "/dev/null/matrix-access"}
        result = subprocess.run(
            ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", POSITIONS,
             "--argstr", "repo", str(repo), "--argstr", "hostName", host, "--argstr", "paths", json.dumps(paths)],
            env=env, capture_output=True, check=False)
        if result.returncode:
            raise MigrationError(f"Cannot locate module options in the checkout for {host}.")
        return json.loads(result.stdout)


# One-way import of the checkout's hosts/<name>/default.nix layout.
# Nix locates declared options. Only simple, complete lines are lifted into
# JSONC. Keep arbitrary Nix (packages, scripts, computed values) as source.
LITERAL = r'(?:"[^"\\$]*"|true|false|(?:0|[1-9][0-9]*)(?:\.[0-9]+)?)'
ASSIGNMENT = re.compile(r'\s*([\w.-]+)\s*=\s*(.*?)\s*;\s*(?:#.*)?')
REPO_PATH = re.compile(r'(?<![\w./])\.\./\.\./((?:matrix|modules|profiles)/[\w./-]+)')


def split_host_source(path, original, extra):
    """Keep line numbers stable for the positions returned by Nix."""
    lines = original.splitlines(keepends=True)
    paths = []
    scope = machine_end = None
    root = False
    for i, line in enumerate(lines):
        code = line.partition("#")[0].rstrip()
        if machine_end:
            lines[i] = ""
            if code == machine_end:
                machine_end = None
            continue
        if re.fullmatch(r"  matrix\.machine(?:\.[\w.-]+)? = [\[{]", code):
            machine_end = "  ];" if code.endswith("[") else "  };"
            lines[i] = ""
            continue
        if code.startswith("  matrix.machine"):
            raise MigrationError(f"Unsupported machine declaration at {path.name}:{i + 1}.")
        if code in ("  imports = [", "    imports = [", "      imports = ["):
            scope = code.index("imports")
            root |= scope == 2
            continue
        if scope is None:
            continue
        if code == " " * scope + "];":
            if scope == 2 and extra:
                lines[i] = "    (\n" + extra + "\n    )\n" + line
            scope = None
            continue
        if not code:
            lines[i] = ""
            continue
        entry = code.strip()
        module = REPO_PATH.fullmatch(entry)
        if module and module[1] != "matrix/system/machine.nix":
            paths.append(module[1].removesuffix("/default.nix"))
            lines[i] = ""
        elif entry in ("./disk.nix", "./hibernation.nix", "./hardware-configuration.nix",
                       "inputs.disko.nixosModules.disko", "/etc/nixos/hardware-configuration.nix") or (
                entry.startswith("(import ../../matrix/helpers/hardware-configuration.nix ")):
            raise MigrationError(f"Remove the local hardware import at {path.name}:{i + 1} before migrating.")
        elif re.fullmatch(r"\./[\w-]+\.nix", entry):
            # Other host-local modules must survive removal of
            # the entire host directory. These are standalone expressions.
            local = (path.parent / entry).read_text(encoding="utf-8")
            if re.search(r"(?<![\w./])\.\.?/", local):
                raise MigrationError(f"Resolve relative imports in {entry} before migrating.")
            lines[i] = "    (\n" + local + "\n    )\n"
        elif not (module or entry.startswith(("(import ../../matrix/helpers/", "(modulesPath ", "inputs."))):
            raise MigrationError(f"Unsupported import at {path.name}:{i + 1}.")
    if not root or scope is not None or machine_end or len(set(paths)) != len(paths):
        raise MigrationError("Expected complete, distinct host and module imports.")
    return lines, paths


def migrate_options(lines, positions, saved, key_names):
    # Null delegates to native Nix and its defaults. Do not turn computed
    # values or defaults into overrides just because a module is imported.
    def lift(key, line):
        if not line:
            return None
        binding = ASSIGNMENT.fullmatch(lines[line - 1].strip())
        if not binding or binding[1].split(".")[-1] != key.removesuffix("-vault"):
            return None
        expr = binding[2]
        if key.endswith("-vault"):
            ref = re.fullmatch(r'vault\."(key-[\w.-]+)"\.(key|pub)', expr)
            public = key in ("publicKey-vault", "allowedSigningKey-vault")
            if not ref or ref[1] not in key_names or (ref[2] == "pub") != public:
                return None
            value = ref[1]
        elif re.fullmatch(LITERAL, expr):
            value = json.loads(expr)
        elif re.fullmatch(r"\[\s*(?:" + LITERAL + r"\s*)*\]", expr):
            value = [json.loads(token) for token in re.findall(LITERAL, expr)]
        else:
            return None
        lines[line - 1] = ""
        return value

    def walk(tree, existing):
        if not isinstance(existing, dict):
            raise MigrationError("An option became a group. Review it with matrix config before migrating.")
        result = {}
        for name, position in tree.items():
            if isinstance(position, dict):
                result[name] = walk(position, existing.get(name, {}))
            else:
                # A prior null explicitly inherits this binding from Nix.
                result[name] = [None if name in existing else lift(name, position)]
        return result

    return {path: walk(tree, saved.get(path, {}).get("options", {})) for path, tree in positions.items()}


def migrate_source(vault, repo, host, doc, opened):
    path = repo / "hosts" / host / "default.nix"
    try:
        original = path.read_text(encoding="utf-8")
        lines, paths = split_host_source(path, original, doc.data.get("hostNix"))
        info = vault.config_options(repo, host)
        modules = doc.data["modules"]
        machine = doc.data["machine"]
        catalog = vault.config_options(repo, host, machine=machine)["paths"] if machine.get("system") else info["paths"]
        missing = sorted(set(paths + list(modules)) - set(catalog))
        if missing:
            raise MigrationError("Cannot migrate unknown modules: " + ", ".join(missing))
        positions = option_positions(repo, host, paths)
        if path.read_text(encoding="utf-8") != original:
            raise MigrationError("Host file changed during migration. Try again.")
    except (OSError, UnicodeError):
        raise MigrationError(f"Could not read the checkout files for {host}.") from None

    names = vault.matrix_names(opened)
    keys = {names.get(it["name"]) for _, it in opened if not it.get("_archived")}
    schemas = migrate_options(lines, positions, modules, keys)
    source = "".join(lines)
    # No dependency on the editor's absolute checkout or the old host folder.
    source, count = re.subn(r"^\{ (?=[\w-]+,)", "{ matrixRoot, ", source, count=1, flags=re.M)
    if not count:
        raise MigrationError("Expected a host module with named arguments.")
    source = REPO_PATH.sub(lambda m: '(matrixRoot + "/' + m[1] + '")', source)
    vault.check_nix(source)

    # Add imports in checkout order. Preserve existing overrides, disabled
    # modules, comments, and any settings from the previous main/host.
    doc = doc.complete_host(info["machine"], {})
    new = {p: '{"enabled": true, "options": {}}' for p in paths if p not in modules}
    if new:
        start, end, text = doc.insert(doc.modules(), 1, new, modules)
        doc = vault.ConfigText(doc.text[:start] + text + doc.text[end:])
    additional = [p for p in modules if p not in schemas]
    if additional:
        schemas.update(vault.config_options(repo, host, schemas=additional, machine=machine))
    doc = doc.reconcile(schemas)
    doc, _ = doc.pop_field("hostNix")
    return doc.add_field("hostNix", json.dumps(source, ensure_ascii=False)).add_field("version", "2")


# These settings were already in Vaultwarden, but the original import left
# their values behind Nix expressions. Only copy the known service lists.
# In particular, never evaluate main/host or serialize an entire vault item.
SERVICE_LISTS = {
    "modules/server/synapse/github.nix": ("services.synapse.bridges.github", "bridges.github", {
        "repos": "repos", "follow": "follow", "issueCommentOwners": "githubOwners",
    }),
    "modules/server/karakeep/rss.nix": ("services.karakeep.rss", "rss", {
        "lists": "lists", "feedGroups": "feedGroups",
    }),
    "modules/server/assistant": ("services.assistant", None, {"rooms": "assistantRooms"}),
    "modules/server/assistant/reminders.nix": ("services.assistant.reminders", None, {"calendars": "calendars"}),
}


def service_placeholders(doc, module):
    source = doc.data["hostNix"]
    if "private.services" not in source:
        return
    # Recognize both a direct assignment and a shared "inherit" line. Skip
    # changed bindings rather than overriding a custom expression in Nix.
    source = re.sub(r"(?ms)^[ \t]*/\*.*?\*/", "", source)
    lines = [line.partition("#")[0].rstrip() for line in source.splitlines()]

    def group_lines(group, short):
        # Match the original host's block boundaries. An inherit in another
        # service must never turn a computed option into a saved override.
        headers = {group + " = {"}
        if short:
            headers.add(short + " = {")
        starts = [i for i, line in enumerate(lines) if line.strip() in headers]
        if len(starts) != 1:
            return set()
        start = starts[0]
        pad = re.match(r"\s*", lines[start])[0]
        try:
            end = lines.index(pad + "};", start + 1)
        except ValueError:
            return set()
        return {line.strip() for line in lines[start + 1:end]}

    def members_at(start, group):
        for part in ["options", *group.split(".")]:
            field = doc.members(start).get(part)
            if field is None:
                return {}
            start = field[1]
            if doc.clean[start] != "{":
                raise MigrationError(f"Check the option group {group}.")
        return doc.members(start)

    fields = doc.members(doc.modules())
    for path, (group, short, mapping) in SERVICE_LISTS.items():
        if path not in fields or (module and path != module):
            continue
        options = members_at(fields[path][1], group)
        block = group_lines(group, short)
        inherited = set()
        for line in block:
            match = re.fullmatch(r"inherit\s+\(private\.services\)\s+([\w\s]+);", line)
            if match:
                inherited.update(match[1].split())
        for key, selector in mapping.items():
            if key not in options:
                continue
            _, first, last = options[key]
            if doc.clean[first:last] != "null":
                continue  # Even an empty list is an explicit override.
            binding = f"{key} = private.services.{selector};"
            if key == "issueCommentOwners":
                if not {"issueCommentOwners = if private.services.githubOwners == [ ]",
                        "then [ private.github.user ] else private.services.githubOwners;"} <= block:
                    continue
            elif not ((key == selector and key in inherited) or binding in block
                      or any(line.strip() == f"{group}.{binding}" for line in lines)):
                continue
            yield first, last, path, group, key, selector


def service_lists(vault, repo, host, doc, opened, module):
    placeholders = list(service_placeholders(doc, module))
    if not placeholders:
        return doc, []
    _, found = vault.named_items(opened, "config-services")
    if not found:
        raise MigrationError("Missing config-services. The host note has not changed.")
    item_id, item = found[0]
    vault.check_note(item_id, item)
    settings = vault.ConfigText(item.get("settings", "")).data
    copied = []
    text = doc.text
    # Work backwards so only the null tokens change, preserving comments.
    for first, last, path, group, key, selector in sorted(placeholders, reverse=True):
        value = settings.get(selector)
        if not isinstance(value, dict if selector == "feedGroups" else list):
            raise MigrationError(f"Check config-services.settings.{selector}. The host note has not changed.")
        if key == "issueCommentOwners" and not value:
            continue  # Keep the live fallback to the GitHub login.
        # Validate exactly this change against the checkout. A migrated host
        # may still have old, unrelated options waiting for a build to update.
        options = {key: value}
        for name in reversed(group.split(".")):
            options = {name: options}
        spec = {path: {"enabled": True, "options": options}}
        try:
            vault.config_options(repo, host, check=spec, machine={"system": doc.data["machine"]["system"]})
            vault.check_references({"host": {}, "user": {}, "modules": spec}, opened, {})
        except vault.Failure as error:
            raise MigrationError(f"config-services.settings.{selector} → {path} ({group}.{key}): {error}") from None
        pad = "  " * (len(group.split(".")) + 4)
        replacement = json.dumps(value, ensure_ascii=False, indent=2).replace("\n", "\n" + pad)
        text = text[:first] + replacement + text[last:]
        copied.append(f"{group}.{key}")
    return (vault.ConfigText(text) if copied else doc), copied


def login_keys(vault, host, doc, item, opened):
    # Never rotate a login or overwrite an unrelated key. Keep the original
    # login usable by older clients while the machines are being upgraded.
    legacy = [it for _, it in opened if it["name"] in ("login-" + host, "matrix-login-" + host)]
    if len(legacy) > 1 or (legacy and not vault.in_matrix_folder(legacy[0])):
        raise MigrationError(f"Check for duplicate logins or a login outside Matrix for {host} before migrating.")
    login = legacy[0] if legacy and not legacy[0].get("_archived") else {}
    pending = {}
    refs = {"password-vault": None, "hashedPassword-vault": None}
    for field, suffix in (("password", "password"), ("hashedPassword", "hashed-password")):
        key = field + "-vault"
        ref = doc.data["user"].get(key)
        if ref is not None and ref != "host-" + host:
            continue
        value = item.get(field, login.get(field))
        name = f"key-{host}-{suffix}"
        _, found = vault.named_items(opened, name)
        if found:
            target = found[0][1]
            material = target.get("key") or target.get("password")
            if (not vault.in_matrix_folder(target) or target.get("_archived") or not material
                    or (value is not None and material != value)):
                raise MigrationError(f"Check {name} before migrating. No existing key was overwritten.")
        elif isinstance(value, str) and value:
            pending[name] = ("key", value)
        elif ref:
            raise MigrationError(f"Missing login field {field} for {host}.")
        else:
            continue
        refs[key] = name

    # Convert references to the old host note without replacing JSONC comments.
    start = doc.members(doc.skip(0))["user"][1]
    fields = doc.members(start)
    text = doc.text
    for key in reversed(list(fields)):
        if key in refs and doc.data["user"][key] == "host-" + host:
            _, first, last = fields[key]
            text = text[:first] + json.dumps(refs[key]) + text[last:]
    return vault.ConfigText(text).complete_host({}, refs), pending


def adb_key(vault, host, doc, item, opened, pending):
    # Also upgrade existing v2 notes, without regenerating their main/host.
    address = doc.data["host"]
    if "adbKey-vault" in address:
        return doc
    value = address.get("adbKey", item.get("adbKey"))
    if not value:
        return doc
    if not isinstance(value, str) or "PRIVATE KEY" in value or len(value.strip().splitlines()) != 1:
        raise MigrationError("Expected a single ADB public key. Check the host note.")
    name = f"key-{host}-adb"
    _, found = vault.named_items(opened, name)
    if found:
        target = found[0][1]
        if not vault.in_matrix_folder(target) or target.get("_archived") or target.get("pub") != value:
            raise MigrationError(f"Check {name} before migrating. No existing key was overwritten.")
    else:
        pending[name] = ("pub", value)
    return doc.host_field("adbKey-vault", name, "adbKey")


# These are the only two standalone modules the old importer embedded.
# Never install a remote machine's files, or run Nix from a vault note as root.
LOCAL_MODULES = {"nebuchadnezzar": "hibernation.nix", "osiris": "disk.nix"}
GENERATED_IMPORT = '    (import (matrixRoot + "/matrix/helpers/hardware-configuration.nix") /etc/nixos/hardware-configuration.nix)\n'


def install_hardware(target, content):
    if not os.path.lexists(target):
        # Write a complete file with root ownership, then link without
        # replacing anything that appeared since the existence check.
        subprocess.run(["sudo", "sh", "-ec", """
            mkdir -p -- "$(dirname -- "$1")"
            file=$(mktemp "$1.XXXXXX")
            trap 'rm -f -- "$file"' EXIT
            cat > "$file"
            chmod 0644 "$file"
            ln -T -- "$file" "$1"
        """, "matrix-hardware", str(target)], input=content.encode(), check=True)
    if not target.is_file() or target.read_bytes() != content.encode():
        raise MigrationError(f"Existing {target} differs. Nothing was overwritten. Review it before continuing.")


def inline_hibernation(source, content):
    # Insert a module expression in the generated imports list. This leaves
    # all existing definitions (including the swapDevices list) in place.
    marker = "# Matrix hibernation"
    block = f"\n      {marker}\n      (\n{textwrap.indent(content, '        ')}      )\n    "
    if block in source:
        return source
    if any(key in source for key in (marker, "boot.resumeDevice", "options.swapDevices", "hibernation.nix")):
        raise MigrationError("Custom hibernation settings in hardware-configuration.nix. Review them before continuing.")
    # Match only the outer module body, never an imports list in a nested option.
    body = re.match(r"(?:\s*#[^\n]*\n)*\s*(?:\{[^{}]*\}\s*:\s*)?\{", source)
    if not body:
        raise MigrationError("Expected a generated NixOS hardware module. Nothing changed.")
    pos = body.end()
    imports = re.compile(r"\s*imports\s*=\s*\[").match(source, pos)
    if imports:
        pos = imports.end()
        return source[:pos] + block + source[pos:]
    if re.search(r"\bimports\s*=", source):
        raise MigrationError("Custom imports in hardware-configuration.nix. Review them before continuing.")
    return source[:pos] + "\n  imports = [" + block + "];\n" + source[pos:]


def merge_hibernation(vault, directory, content):
    target = directory / "hardware-configuration.nix"
    if target.is_symlink() or not target.is_file():
        raise MigrationError(f"Expected a regular file at {target}. Nothing changed.")
    previous = directory / "hibernation.nix"
    if os.path.lexists(previous) and (not previous.is_file() or previous.read_bytes() != content.encode()):
        raise MigrationError(f"Custom settings in {previous}. Review them before continuing.")
    original = target.read_bytes()
    source = inline_hibernation(original.decode(), content)
    vault.check_nix(source)
    updated = source.encode()
    if original != updated:
        # Never run the generated module as root. Back up the exact file
        # we parsed and replace it atomically, preserving ownership and mode.
        subprocess.run(["sudo", "sh", "-ec", """
            file=$(mktemp "$1.new.XXXXXX")
            trap 'rm -f -- "$file"' EXIT
            cat > "$file"
            backup=$(mktemp "$1.before-hibernation.XXXXXX")
            cp -p -- "$1" "$backup"
            echo "Hardware backup: $backup" >&2
            printf '%s  %s\\n' "$2" "$backup" | sha256sum --check --status
            chown --reference="$backup" "$file"
            chmod --reference="$backup" "$file"
            test ! -L "$1" && cmp -s "$backup" "$1" || exit 1
            mv -T -- "$file" "$1"
        """, "matrix-hardware", str(target), hashlib.sha256(original).hexdigest()], input=updated, check=True)
    if target.read_bytes() != updated:
        raise MigrationError(f"Could not verify {target}. The host note has not changed.")
    vault.say(f"Verified hibernation in {target}.")


def local_hardware(vault, repo, host, doc, directory):
    if doc.data["machine"].get("system", "nixos") != "nixos":
        raise MigrationError("Local hardware files are only used on NixOS.")
    name = LOCAL_MODULES.get(host)
    if name != "disk.nix" and not any((directory / f).is_file() for f in ("hardware-configuration.nix", "disk.nix")):
        raise MigrationError(f"Missing hardware-configuration.nix or disk.nix in {directory}.")
    source = doc.data.get("hostNix", "")
    updated = source.replace(GENERATED_IMPORT, "", 1)
    if name:
        content = (repo / "scripts/hardware" / name).read_text(encoding="utf-8")
        block = "    (\n" + content + "\n    )\n"
        if name == "disk.nix":
            block = "    inputs.disko.nixosModules.disko\n" + block
        updated = updated.replace(block, "", 1)
        if any(marker in updated for marker in ("disko.devices", "inputs.disko.", "boot.resumeDevice",
                                                "/etc/nixos/hibernation.nix", "/etc/nixos/disk.nix")):
            raise MigrationError(f"Custom disk or resume settings in main/host. Review them before moving {name}.")
    if "/etc/nixos/hardware-configuration.nix" in updated:
        raise MigrationError("Custom hardware import in main/host. Review it before continuing.")
    if source != updated:
        vault.check_nix(updated)
    if name == "hibernation.nix":
        merge_hibernation(vault, directory, content)
    elif name:
        vault.check_nix(content)
        install_hardware(directory / name, content)
        vault.say(f"Verified {directory / name} on {host}.")
    if source == updated:
        return doc
    # Replace only the Nix string. Keep comments, module order and other
    # hand-edited JSONC byte for byte.
    _, start, end = doc.members(doc.skip(0))["hostNix"]
    return vault.ConfigText(doc.text[:start] + json.dumps(updated, ensure_ascii=False) + doc.text[end:])


def migrate_host(vault, repo, host, session, disable, hardware_dir, module):
    server, entry, device, opened, token, user_key = session
    _, found = vault.named_items(opened, "host-" + host)
    if not found:
        raise MigrationError(f"No host note for {host} in the primary vault.")
    item_id, item = found[0]
    vault.check_note(item_id, item)
    doc = vault.host_document(item, vault.host_login(host, item, opened))
    if hardware_dir is not None:
        updated = local_hardware(vault, repo, host, doc, hardware_dir)
        if updated is not doc:
            vault.save_config(server, entry, device, token, user_key, item_id, item, updated)
        vault.say(f"Local hardware ready on {host}.")
        return
    migrated = doc.data.get("version") == 2
    if module and (not migrated or module not in doc.data["modules"]):
        raise MigrationError(f"--module requires an existing {module} config on a migrated host.")
    original = doc
    pending = {}
    if not migrated:
        if not (repo / "hosts" / host / "default.nix").is_file():
            raise MigrationError("The first migration needs the checkout's host file.")
        doc = migrate_source(vault, repo, host, doc, opened)
        doc, pending = login_keys(vault, host, doc, item, opened)
    doc, copied_lists = service_lists(vault, repo, host, doc, opened, module)
    if module:
        # Leave the rest of the host note alone, including any pending
        # login, ADB or module schema migration.
        if not copied_lists:
            vault.say(f"{host}: no matching inherited null settings in {module}. Nothing changed.")
            return
        vault.check_host(doc.data)
        vault.save_config(server, entry, device, token, user_key, item_id, item, doc)
        vault.say(f"Copied from config-services into {host} module settings: " + ", ".join(sorted(copied_lists)))
        return
    address = doc.data["host"]
    doc = adb_key(vault, host, doc, item, opened, pending)
    moved_flat_adb = (item.get("adbKey") and "adbKey-vault" not in address
                      and address.get("adbKey", item["adbKey"]) == item["adbKey"])
    if not migrated and "adbKey-vault" not in doc.data["host"]:
        doc = doc.host_field("adbKey-vault", None, "adbKey")
    if disable and doc.data.get("enabled", True):
        doc, _ = doc.pop_field("enabled")
        doc = doc.add_field("enabled", "false")
    if doc is original:
        vault.say(f"Skipping {host}, already migrated.")
        return
    vault.check_host(doc.data)
    if not migrated:
        vault.config_options(repo, host, check=doc.data["modules"], machine=doc.data["machine"])
    planned = [(None, {"name": name, field: value}) for name, (field, value) in pending.items()]
    vault.check_references(doc.data, opened + planned, {})
    if pending:
        folder = vault.folder_id(server, entry, token, user_key, "Matrix")
        made = {}
        for name, (field, value) in pending.items():
            made[name] = vault.create_item(server, entry, token, user_key, {
                "name": name, "fields": [(field, value, field == "key"), ("expiry", "never", False),
                                         ("generate", "manual", False)]}, folder)
        # Verify the actual values and uniqueness before linking the note.
        # A failed or interrupted attempt can reuse matching keys on retry.
        latest, left, _, _ = vault.fetch(server, entry, device, token=token)
        for name, (field, expected) in pending.items():
            _, found = vault.named_items(latest, name)
            if (left["unreadable"] or not found or found[0][0] != made[name]
                    or found[0][1].get(field) != expected or not vault.in_matrix_folder(found[0][1])):
                raise MigrationError(f"Could not verify {name}. The host note has not changed.")
        vault.check_references(doc.data, latest, {})
    if moved_flat_adb:
        # Retire the original only in the same revision-checked write that
        # links the verified copy. Keep unrelated fields and login backups.
        def update(cipher, key, set_field):
            set_field("settings", doc.text, True)
            set_field("adbKey", "", False)
            cipher["fields"].remove(vault.field_for(cipher, key, "adbkey"))

        name = item["name"]
        vault.edit_item(server, entry, token, user_key, item_id, name, update, expected=item)
        expected = {"name": name, "settings": doc.text, "adbKey": None}
        vault.verify_changes(server, entry, device, [(item_id, name, expected)], token=token)
    else:
        vault.save_config(server, entry, device, token, user_key, item_id, item, doc)
    if copied_lists:
        vault.say(f"Copied from config-services into {host} module settings: " + ", ".join(sorted(copied_lists)))
    state = "enabled" if doc.data.get("enabled", True) else "disabled"
    vault.say(f"Migrated {host} with {len(doc.data['modules'])} modules ({state}). The old host files are no longer used.")


def resolve_nixpkgs(repo):
    # NixOS commonly sets NIX_PATH to nixpkgs=flake:nixpkgs. Resolve it
    # once with the normal store. The isolated evaluator cannot fetch a
    # flake into dummy://, even when --find-file succeeded here.
    lookup = subprocess.run(["nix-instantiate", "--find-file", "nixpkgs/lib"],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    if lookup.returncode == 0:
        return Path(lookup.stdout.strip()).parent
    pinned = subprocess.check_output([
        "nix", "--extra-experimental-features", "nix-command flakes", "eval", "--raw", "--impure",
        "--expr", "(builtins.getFlake (toString ./.)).inputs.nixpkgs.outPath",
    ], cwd=repo, text=True)
    return Path(pinned.strip())


def load_vault(repo):
    # Use the same client and revision checks as this checkout's build worker.
    # Evaluate only the reusable vault client. It never loads this script.
    file = repo / "matrix/system/nx-vault/vault-script.nix"
    source = subprocess.check_output([
        "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--raw",
        "--argstr", "file", str(file), "-E", "{ file }: import (/. + file) { }",
    ])
    vault = types.ModuleType("vault")
    exec(compile(source, str(file), "exec"), vault.__dict__)
    return vault


def migrate(vault, repo, hosts, disabled, hardware_dir=None, module=None):
    if module is not None:
        module = vault.module_path(module, SERVICE_LISTS)
    for host in hosts:
        if not re.fullmatch(r"[\w][\w.-]*", host):
            raise MigrationError(f"Expected a host name, got {host!r}.")
    if not hosts:
        raise MigrationError("No checkout hosts found.")
    # One primary login covers the whole batch, including verification reads.
    # Do not retry authentication on a rate limit or fall back to a backup.
    session = vault.primary("config")
    for host in dict.fromkeys(hosts):
        try:
            migrate_host(vault, repo, host, session, host in disabled, hardware_dir, module)
        except (vault.Failure, MigrationError) as error:
            raise MigrationError(f"{host}: {error}") from None


def main(argv=None, *, vault=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hosts", nargs="*", help="Import host files or fill inherited service lists on migrated hosts")
    parser.add_argument("--all", action="store_true", help="Migrate all checkout hosts, skipping completed ones")
    parser.add_argument("--disable", action="append", default=[], metavar="HOST",
                        help="Include this host and mark it disabled, even if already migrated")
    parser.add_argument("--local-hardware", action="store_true",
                        help="Move this NixOS machine's old hardware imports to /etc/nixos")
    parser.add_argument("--module", help="Only fill inherited service lists for one module, e.g. synapse/github")
    args = parser.parse_args(argv)
    if args.module is not None and (not args.hosts or args.all or args.disable or args.local_hardware):
        parser.error("Use --module with named migrated hosts only.")
    if args.local_hardware and (args.all or args.hosts or args.disable):
        parser.error("--local-hardware only operates on the current machine. Use it alone.")
    if (args.all and args.hosts) or not (args.all or args.hosts or args.disable or args.local_hardware):
        parser.error("Give one or more hosts or use --all.")
    repo = Path(__file__).resolve().parents[1]
    try:
        if vault is None:
            # nx-vault provides Python with cryptography on Matrix hosts.
            if importlib.util.find_spec("cryptography") is None:
                script = str(Path(__file__).resolve())
                if os.getenv("NX_VAULT_TOOL") == script:
                    raise MigrationError("The nx-vault Python environment needs cryptography.")
                os.execvpe("nx-vault", ["nx-vault", *sys.argv[1:]], dict(os.environ, NX_VAULT_TOOL=script))
            if not args.local_hardware:
                os.environ["NIX_PATH"] = "nixpkgs=" + str(resolve_nixpkgs(repo))
            vault = load_vault(repo)
        hosts = sorted(p.parent.name for p in (repo / "hosts").glob("*/default.nix")) if args.all else args.hosts
        try:
            if args.local_hardware:
                migrate(vault, repo, [socket.gethostname()], [], Path("/etc/nixos"))
            else:
                migrate(vault, repo, hosts + args.disable, args.disable, module=args.module)
        except vault.Failure as error:
            raise MigrationError(str(error)) from None
    except (MigrationError, OSError, subprocess.CalledProcessError) as error:
        print(f"migrate-hosts: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
