# Included by vault-script.nix for matrix config and the build worker.
# Edit a single hidden JSON field on an existing host note. The item's other
# fields (including the login), aliases and revision belong to nx-vault.
from pathlib import Path


HOST_FIELDS = ("description", "ip", "sshPort", "public", "adbKey", "adbPort", "hostKeyPub",
               "interface", "ipv4", "ipv6")
USER_FIELDS = ("name", "fullName", "password-vault", "hashedPassword-vault")
HOST_NIX = """{ config, lib, pkgs, ... }:
{
  # Root host options. Use lib.mkForce to override an existing definition.
  # services.printing.enable = true;
}
"""


def edit_config(original, filetype="jsonc"):
    if not sys.stdin.isatty():
        return sys.stdin.read()
    try:
        with tempfile.TemporaryDirectory(prefix="matrix-config-", dir=os.getenv("XDG_RUNTIME_DIR") or "/dev/shm") as work:
            path = Path(work, "host.nix" if filetype == "nix" else "settings.jsonc")
            path.touch(mode=0o600)
            path.write_text(original.rstrip("\n") + "\n", encoding="utf-8")
            before = path.stat()
            subprocess.run(["vim", "-N", "-u", "NONE", "-n", "-i", "NONE",
                            "--cmd", "set nomodeline nobackup nowritebackup noundofile",
                            "-c", "set filetype=" + filetype, "-c", "syntax on", str(path)], check=True)
            # A new module can be saved with its defaults. Merely closing the
            # buffer (including :q!) must not add it to the next build.
            after = path.stat()
            if (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns):
                return None
            return path.read_text(encoding="utf-8")
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise Failure("Could not edit the settings in Vim. Nothing changed.") from None


def check_nix(source):
    # Parse only. Do not evaluate code or print source lines in diagnostics.
    try:
        result = subprocess.run(["nix-instantiate", "--store", "dummy://", "--parse", "-"],
                                input=source.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    except OSError:
        raise Failure("Could not run the Nix parser. Nothing changed.") from None
    if result.returncode:
        location = re.search(rb"stdin[^\n]*?:(\d+):(\d+):", result.stderr)
        where = " at line %d, column %d" % tuple(map(int, location.groups())) if location else ""
        raise Failure(f"Invalid Nix{where}. Nothing changed.")


def config_options(repo, host, module="", check=None, schemas=None, machine=None, migrate=None):
    # The checkout supplies declarations, never the live vault or any of
    # the host's credentials. Keep even edited JSON out of argv and stderr.
    program = repo / "matrix/system/nx-vault/config-options.nix"
    cmd = ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json",
           str(program), "--argstr", "hostName", host, "--argstr", "module", module]
    if machine and "system" in machine:
        cmd += ["--argstr", "system", machine["system"]]
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "NIX_PATH": os.getenv("NIX_PATH", ""),
           "MATRIX_VAULT_FILE": "/dev/null/matrix-vault", "MATRIX_VAULT_ACCESS": "/dev/null/matrix-access"}
    try:
        with tempfile.TemporaryDirectory(prefix="matrix-options-", dir=os.getenv("XDG_RUNTIME_DIR") or "/dev/shm") as work:
            if migrate is not None:
                # Only the names of imported modules and a placeholder user
                # are needed to locate option declarations in the old file.
                cmd += ["--argstr", "migrate", json.dumps(migrate)]
                sample = Path(work, "sample.json")
                sample.write_text(json.dumps({"version": 3, "items": {"host-" + host: {"user": "example"}}}))
                env["MATRIX_VAULT_FILE"] = str(sample)
            if check is not None or schemas is not None:
                path = Path(work, "options.json")
                path.touch(mode=0o600)
                data = {"machine": machine or {}, "modules": check} if check is not None else schemas
                path.write_text(json.dumps(data), encoding="utf-8")
                cmd += ["--argstr", "checkFile" if check is not None else "schemaFile", str(path)]
            result = subprocess.run(cmd, env=env, capture_output=True, check=True)
            return json.loads(result.stdout)
    except (OSError, subprocess.CalledProcessError, ValueError):
        if check is not None:
            raise Failure("Check the machine settings, module names, option types and -vault fields. Nothing changed.") from None
        raise Failure("Could not read the Matrix declarations. Check ~/Matrix or MATRIX_CONFIG_REPO.") from None


def module_path(requested, paths):
    # Store canonical paths so adding a second module of the same name later
    # cannot change what gets imported on an existing host.
    if requested in paths:
        return requested
    if not re.fullmatch(r"[\w.-]+(?:/[\w.-]+)*", requested) or set(requested.split("/")) & {".", ".."}:
        raise Failure("Expected a module name or a repository-relative module path.")
    suffix = "/" + requested.removesuffix("/default.nix").removesuffix(".nix")
    matches = [p for p in paths if ("/" + p.removesuffix(".nix")).endswith(suffix)]
    if not matches:
        raise Failure("Unknown module for this host. Check the import path in the Matrix checkout.")
    if len(matches) > 1:
        raise Failure("Several modules match. Use one of " + ", ".join(matches) + ".")
    return matches[0]


def host_login(host, item, opened):
    # Like vault.nix's withLogin, prefer the host note for each field.
    # Its canonical name survives both organize and a backup's change of IDs.
    logins = [it for _, it in opened if it["name"] in ("login-" + host, "matrix-login-" + host)]
    legacy = logins[0] if len(logins) == 1 and not logins[0].get("_archived") else {}
    user = {"name": item.get("user") or legacy.get("user"), "fullName": item.get("fullName", "")}
    for field in ("password", "hashedPassword"):
        value = item.get(field, legacy.get(field))
        user[field + "-vault"] = "host-" + host if isinstance(value, str) and value else None
    return user


def host_document(item, login):
    if "settings" in item:
        doc = ConfigText(item["settings"])
        check_host(doc.data)
        return doc
    return ConfigText(json.dumps({
        "host": {k: item[k] for k in HOST_FIELDS if k in item},
        "user": login,
        # Editing one module must not pin the checkout's current sync and
        # log lists. The host and main/matrix views fill them on demand.
        "machine": {},
        "modules": {},
    }, ensure_ascii=False, indent=2))


def host_copy(item):
    # Cache strict JSON for Nix. Readers of the flat cache (including the
    # social service) also need to see the effective address and user.
    doc = ConfigText(item["settings"])
    copy = dict(item, settings=doc.clean)
    if doc.data.get("version") == 2:
        check_host(doc.data)
        copy["_moduleOrder"] = list(doc.data["modules"])
    host, user = doc.data.get("host"), doc.data.get("user")
    if isinstance(host, dict):
        copy.update({name: host[name] for name in HOST_FIELDS if name in host})
    if isinstance(user, dict):
        for field, target in (("name", "user"), ("fullName", "fullName")):
            if field in user:
                copy[target] = user[field]
    return copy


def write_host_modules(copy):
    """Materialize only trusted host notes, alongside the private build copy."""
    for name, item in copy.get("items", {}).items():
        match = re.fullmatch(r"(?:matrix-)?host-([\w][\w.-]*)", name)
        if not match or "settings" not in item:
            continue
        source = json.loads(item["settings"]).get("hostNix")
        path = Path(f"{COPY_FILE}.{match[1]}.nix")
        if not source:
            path.unlink(missing_ok=True)
            continue
        check_note(item.get("_id"), item)
        if not isinstance(source, str):
            raise Failure("Expected Nix source for main/host.")
        write_private(path, source, raw=True)


def check_host(doc):
    for group, fields in (("host", HOST_FIELDS), ("user", USER_FIELDS)):
        if not isinstance(doc.get(group), dict) or doc[group].keys() - set(fields):
            raise Failure(f"Check the {group} settings. Nothing changed.")
    if (set(doc) - {"hostNix", "version"} != {"host", "user", "machine", "modules"}
            or not isinstance(doc["modules"], dict) or not isinstance(doc["machine"], dict)
            or not isinstance(doc.get("hostNix", ""), str)):
        raise Failure("Expected host, user, machine and modules objects. Nothing changed.")
    if "version" in doc and (doc["version"] != 2 or not doc.get("hostNix", "").strip()
                             or not {"system", "architecture"} <= doc["machine"].keys()):
        raise Failure("A migrated host needs main/host, machine.system and machine.architecture.")
    user = doc["user"]
    if not isinstance(user.get("name"), str) or not re.fullmatch(r"[a-zA-Z_][\w.-]*", user["name"]):
        raise Failure("Check the login name. Nothing changed.")
    if not isinstance(user.get("fullName", ""), str):
        raise Failure("The user's fullName must be a string.")
    for key, value in doc["host"].items():
        if key in ("sshPort", "adbPort"):
            if type(value) is not int or not 1 <= value <= 65535:
                raise Failure("Host ports must be integers between 1 and 65535.")
        elif not isinstance(value, bool if key == "public" else str):
            raise Failure(f"Check the type of host.{key}.")
    # The Nix module checks the complete machine schema. Check the shapes
    # needed by the editor before walking source offsets or passing arguments.
    machine = doc["machine"]
    if machine.get("system", "nixos") not in ("nixos", "nix", "android"):
        raise Failure("Check machine.system.")
    for key in ("sync", "logs", "syncthing"):
        if not isinstance(machine.get(key, {}), dict):
            raise Failure(f"Expected an object for machine.{key}.")
    for key in ("access", "sudoReaders"):
        value = machine.get(key, [])
        if key == "access" and value in ("all", "none"):
            continue
        if not isinstance(value, list) or not all(isinstance(h, str) and h for h in value):
            raise Failure(f"Check the host list in machine.{key}.")
    for spec in doc["modules"].values():
        if (not isinstance(spec, dict) or set(spec) != {"enabled", "options"}
                or not isinstance(spec["enabled"], bool) or not isinstance(spec["options"], dict)):
            raise Failure("Each module needs an enabled boolean and an options object.")


def check_references(doc, opened, login):
    names = matrix_names(opened)
    keys = {}
    for item_id, item in opened:
        name = names.get(item["name"])
        if name.startswith("key-"):
            keys.setdefault(name, []).append((item_id, item))

    def visit(value):
        if isinstance(value, list):
            for child in value:
                visit(child)
        if not isinstance(value, dict):
            return
        for key, child in value.items():
            if not key.endswith("-vault") or (key == "nx-vault" and isinstance(child, dict)):
                visit(child)
                continue
            if child is None:
                continue
            # Only the user's own matching login field may use the host note.
            if (value is doc["user"] and doc.get("version") != 2
                    and isinstance(child, str) and child.startswith("host-")):
                if child == login.get(key):
                    continue
                raise Failure(f"Use this host's own stored {key.removesuffix('-vault')} or a key- item for user.{key}.")
            if isinstance(child, str) and child:
                # Only cipher IDs, never arbitrary custom id fields.
                groups = [found for name, found in keys.items()
                          if name == child or any(item_id == child for item_id, _ in found)]
                if len(groups) == 1 and len(groups[0]) == 1:
                    item = groups[0][0][1]
                    if not item.get("_archived"):
                        if key in ("publicKey-vault", "allowedSigningKey-vault"):
                            if not item.get("pub"):
                                raise Failure("For public keys, choose a key- item with a public key field.")
                            material = item["pub"]
                        else:
                            material = item.get("key") or item.get("password")
                        if isinstance(material, str) and material:
                            continue
            raise Failure("Use a unique, active key- item name or its vault ID in each -vault field.")
    visit(doc["user"])
    for spec in doc["modules"].values():
        visit(spec["options"])


def pick_config(host, paths):
    choices = ["main/host", "main/matrix", *paths]
    try:
        result = subprocess.run(["fzf", "--no-multi", "--prompt", f"{host} > "],
                                input="\n".join(choices) + "\n", text=True, stdout=subprocess.PIPE)
    except OSError:
        raise Failure("Could not start fzf.") from None
    if result.returncode in (1, 130):
        return None
    selected = result.stdout.rstrip("\n")
    if result.returncode or selected not in choices:
        raise Failure("Could not select a configuration with fzf.")
    return selected


def configure_host(host, module, pick=False, migrate=False):
    repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
    if not re.fullmatch(r"[\w][\w.-]*", host) or host in ("add", "create", "remove"):
        raise Failure("Expected an existing host name.")
    server, entry, device, opened, token, user_key = primary("config")
    _, found = named_items(opened, "host-" + host)
    if not found:
        raise Failure("This host has no host- note in the primary vault.")
    item_id, item = found[0]
    check_note(item_id, item)
    login = host_login(host, item, opened)
    doc = host_document(item, login)
    migrated = doc.data.get("version") == 2
    if not migrated and not (repo / "hosts" / host / "default.nix").is_file():
        raise Failure("No migrated configuration or host file. Check the name or MATRIX_CONFIG_REPO.")
    if migrate:
        if migrated:
            say(f"{host} is already migrated.")
            return 0
        return migrate_host(repo, host, doc, server, entry, device, opened, token, user_key, item_id, item)
    machine = doc.data["machine"]
    selected = {}
    info = None
    if pick:
        info = config_options(repo, host, machine=machine)
        module = pick_config(host, info["paths"])
        if module is None:
            return 0
    if module == "main/host":
        original = doc.data.get("hostNix", HOST_NIX)
        edited = edit_config(original, "nix")
        if edited is None or edited == doc.data.get("hostNix", ""):
            say("The settings are unchanged.")
            return 0
        if edited.strip():
            check_nix(edited)
        elif migrated:
            raise Failure("A migrated machine needs its main/host module. Nothing changed.")
        doc, _ = doc.pop_field("hostNix")
        if edited.strip():
            doc = doc.add_field("hostNix", json.dumps(edited, ensure_ascii=False))
    elif module in (None, "main/matrix"):
        # Keep executable Nix out of both JSONC views. main/matrix also
        # leaves the entire modules object (including its comments) alone.
        view, nix = doc.pop_field("hostNix")
        view, version = view.pop_field("version")
        modules = None
        if module == "main/matrix":
            view, modules = view.pop_field("modules")
        defaults = config_options(repo, host, machine=machine if migrated else None)["machine"]
        complete = view.complete_host(defaults, {} if migrated else login)
        edited = edit_config(complete.text)
        if edited is None or ("settings" in item and edited.strip() == view.text.strip()):
            say("The settings are unchanged.")
            return 0
        doc = ConfigText(edited)
        if "hostNix" in doc.data or "version" in doc.data or (modules is not None and "modules" in doc.data):
            raise Failure("Use main/host for Nix and a module path for module settings.")
        doc = doc.add_field("modules", modules).add_field("hostNix", nix).add_field("version", version)
        selected = doc.data.get("modules", {})
    else:
        info = info or config_options(repo, host, machine=machine)
        path = module_path(module, info["paths"])
        exists = path in doc.data["modules"]
        if exists:
            original = doc.module(path)
        else:
            defaults = config_options(repo, host, module=path, machine=machine)
            original = json.dumps({"enabled": True, "options": defaults}, ensure_ascii=False, indent=2)
        edited = edit_config(original)
        if edited is None or (exists and edited.strip() == original.strip()):
            say("The settings are unchanged.")
            return 0
        updated = ConfigText(edited)
        doc = doc.replace_module(path, updated)
        selected = {path: updated.data}
    check_host(doc.data)
    check_references(doc.data, opened, login)
    config_options(repo, host, check=selected, machine=doc.data["machine"])
    save_config(server, entry, device, token, user_key, item_id, item, doc)
    say(f"Saved for the next build of {host}.")
    return 0


def check_note(item_id, item):
    if (not item_id or item.get("_archived") or not item.get("updated")
            or not in_matrix_folder(item) or item["kind"] != "note"):
        raise Failure("Expected an active host note with a revision in the Matrix folder.")


def save_config(server, entry, device, token, user_key, item_id, item, doc):
    def update(cipher, key, set_field):
        set_field("settings", doc.text, True)

    name = item["name"]
    edit_item(server, entry, token, user_key, item_id, name, update, expected=item)
    verify_changes(server, entry, device, [(item_id, name, {"name": name, "settings": doc.text})])


def changed_settings(host, item):
    if "settings" not in item:
        return None
    doc = ConfigText(item["settings"])
    check_host(doc.data)
    modules = doc.data["modules"]
    if not modules:
        return None
    repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
    schemas = config_options(repo, host, schemas=list(modules), machine=doc.data["machine"])
    updated = doc.reconcile(schemas)
    if updated is doc:
        return None
    config_options(repo, host, check=updated.data["modules"], machine=updated.data["machine"])
    return updated


def reconcile_copy(host, copy):
    # No server responded. Keep the original fetch time and never upload
    # this comment-free copy. A later primary pull starts from fresh JSONC.
    for name in ("host-" + host, "matrix-host-" + host):
        item = copy["items"].get(name, {})
        updated = changed_settings(host, item)
        if updated:
            say("Using updated module options locally until a build can reach the primary.")
            item["settings"] = updated.clean
            write_private(COPY_FILE, copy)
            return


def sync_host_config(host, server, entry, device, opened, left, token, user_key):
    """Only a build may reconcile settings. Return true if verify_changes refreshed the copy."""
    _, found = named_items(opened, "host-" + host)
    if not found:
        return False
    item_id, item = found[0]
    configured = listed_servers()
    writable = configured and server == configured[0] and not is_bitwarden(server)
    if writable and os.getenv("MATRIX_CONFIG_ACTION") in ("build", "update"):
        check_note(item_id, item)
        doc = host_document(item, host_login(host, item, opened))
        if doc.data.get("version") != 2:
            if left["unreadable"] or not re.fullmatch(r"[\w][\w.-]*", host):
                raise Failure("Cannot safely migrate this host. Check the name and unreadable vault items.")
            repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
            migrate_host(repo, host, doc, server, entry, device, opened, token, user_key, item_id, item)
            return True
    updated = changed_settings(host, item)
    if not updated:
        return False
    if not writable:
        # A backup is read-only. Let this build use the current declarations,
        # and wait for a primary pull to update the persistent document.
        say("Module options changed. Vault update deferred until a build can reach the primary.")
        item["settings"] = updated.text
        return False
    if left["unreadable"]:
        raise Failure("Some items could not be read. Cannot safely update the host configuration.")
    check_note(item_id, item)
    check_references(updated.data, opened, host_login(host, item, opened))
    say(f"Updating changed module options for {host}.")
    save_config(server, entry, device, token, user_key, item_id, item, updated)
    return True


def config_main():
    parser = argparse.ArgumentParser(prog="matrix config", description="Edit an existing host or one module in Vim.")
    parser.add_argument("host", nargs="?")
    parser.add_argument("module", nargs="?", help="main/host (Nix), main/matrix (JSONC), or a module name or path")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pick", action="store_true", help="Choose a configuration with fzf")
    mode.add_argument("--migrate", action="store_true", help="Import one host or all checkout hosts into Vaultwarden")
    args = parser.parse_args()
    try:
        if args.module and (args.pick or args.migrate):
            raise Failure("Choose a module, --pick or --migrate.")
        if not args.host:
            if not args.migrate:
                raise Failure("Expected a host name.")
            repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
            hosts = sorted(path.parent.name for path in (repo / "hosts").glob("*/default.nix"))
            if not hosts:
                raise Failure("No checkout hosts to migrate. Check MATRIX_CONFIG_REPO.")
            for host in hosts:
                configure_host(host, None, migrate=True)
            return 0
        return configure_host(args.host, args.module, args.pick, args.migrate)
    except Failure as error:
        say(f"matrix config: {error}")
        return 1
    except KeyboardInterrupt:
        say("")
        return 130
