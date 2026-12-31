# Included by vault-script.nix for matrix config and the build worker.
# Edit a single hidden JSON field on an existing host note. The item's other
# fields (including the login), aliases and revision belong to nx-vault.
from pathlib import Path


HOST_FIELDS = ("description", "ip", "sshPort", "public", "adbKey", "adbPort", "hostKeyPub",
               "interface", "ipv4", "ipv6")
USER_FIELDS = ("name", "fullName", "password-vault", "hashedPassword-vault")
MACHINE_FIELDS = ("access", "batteryExist", "consumableNetwork", "sudoReaders")


def edit_jsonc(original):
    if not sys.stdin.isatty():
        return ConfigText(sys.stdin.read())
    try:
        with tempfile.TemporaryDirectory(prefix="matrix-config-", dir=os.getenv("XDG_RUNTIME_DIR") or "/dev/shm") as work:
            path = Path(work, "settings.jsonc")
            path.touch(mode=0o600)
            path.write_text(original.rstrip("\n") + "\n", encoding="utf-8")
            before = path.stat()
            subprocess.run(["vim", "-N", "-u", "NONE", "-n", "-i", "NONE",
                            "--cmd", "set nomodeline nobackup nowritebackup noundofile",
                            "-c", "set filetype=jsonc", "-c", "syntax on", str(path)], check=True)
            # A new module can be saved with its defaults. Merely closing the
            # buffer (including :q!) must not add it to the next build.
            after = path.stat()
            if (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns):
                return None
            return ConfigText(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise Failure("Could not edit the settings in Vim. Nothing changed.") from None


def config_options(repo, host, module="", check=None, schemas=None):
    # The checkout supplies declarations, never the live vault or any of
    # the host's credentials. Keep even edited JSON out of argv and stderr.
    program = repo / "matrix/system/nx-vault/config-options.nix"
    cmd = ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json",
           str(program), "--argstr", "hostName", host, "--argstr", "module", module]
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "NIX_PATH": os.getenv("NIX_PATH", ""),
           "MATRIX_VAULT_FILE": "/dev/null/matrix-vault", "MATRIX_VAULT_ACCESS": "/dev/null/matrix-access"}
    try:
        with tempfile.TemporaryDirectory(prefix="matrix-options-", dir=os.getenv("XDG_RUNTIME_DIR") or "/dev/shm") as work:
            if check is not None or schemas is not None:
                path = Path(work, "options.json")
                path.touch(mode=0o600)
                path.write_text(json.dumps(check if check is not None else schemas), encoding="utf-8")
                cmd += ["--argstr", "checkFile" if check is not None else "schemaFile", str(path)]
            result = subprocess.run(cmd, env=env, capture_output=True, check=True)
            return json.loads(result.stdout)
    except (OSError, subprocess.CalledProcessError, ValueError):
        if check is not None:
            raise Failure("Check the module names, option types and -vault fields. Nothing changed.") from None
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


def host_document(host, item, opened, machine):
    if "settings" in item:
        return ConfigText(item["settings"])
    # Older installations may still keep the username on a separate login.
    user = item.get("user")
    if not user:
        logins = [it for _, it in opened if it["name"] in ("login-" + host, "matrix-login-" + host)]
        if len(logins) == 1:
            user = logins[0].get("user")
    return ConfigText(json.dumps({
        "host": {k: item[k] for k in HOST_FIELDS if k in item},
        "user": {"name": user, "fullName": item.get("fullName", ""),
                 "password-vault": None, "hashedPassword-vault": None},
        "machine": machine,
        "modules": {},
    }, ensure_ascii=False, indent=2))


def host_copy(item):
    # Cache strict JSON for Nix. Readers of the flat cache (including the
    # social service) also need to see the effective address and user.
    doc = ConfigText(item["settings"])
    copy = dict(item, settings=doc.clean)
    host, user = doc.data.get("host"), doc.data.get("user")
    if isinstance(host, dict):
        copy.update({name: host[name] for name in HOST_FIELDS if name in host})
    if isinstance(user, dict):
        for field, target in (("name", "user"), ("fullName", "fullName")):
            if field in user:
                copy[target] = user[field]
    return copy


def check_host(doc):
    for group, fields in (("host", HOST_FIELDS), ("user", USER_FIELDS), ("machine", MACHINE_FIELDS)):
        if not isinstance(doc.get(group), dict) or doc[group].keys() - set(fields):
            raise Failure(f"Check the {group} settings. Nothing changed.")
    if set(doc) != {"host", "user", "machine", "modules"} or not isinstance(doc["modules"], dict):
        raise Failure("Expected host, user, machine and modules objects. Nothing changed.")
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
    for key, value in doc["machine"].items():
        if key == "access" and value in ("all", "none"):
            continue
        if key in ("access", "sudoReaders"):
            if not isinstance(value, list) or not all(isinstance(h, str) and h for h in value):
                raise Failure(f"Check the host list in machine.{key}.")
        elif not isinstance(value, bool):
            raise Failure(f"machine.{key} must be true or false.")
    for spec in doc["modules"].values():
        if (not isinstance(spec, dict) or set(spec) != {"enabled", "options"}
                or not isinstance(spec["enabled"], bool) or not isinstance(spec["options"], dict)):
            raise Failure("Each module needs an enabled boolean and an options object.")


def check_references(doc, opened):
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


def configure_host(host, module):
    repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
    if (not re.fullmatch(r"[\w][\w.-]*", host) or host in ("add", "create", "remove")
            or not (repo / "hosts" / host / "default.nix").is_file()):
        raise Failure("Expected an existing host in ~/Matrix/hosts. Check the name or MATRIX_CONFIG_REPO.")
    info = config_options(repo, host)
    path = module_path(module, info["paths"]) if module is not None else None
    server, entry, device, opened, token, user_key = primary("config")
    _, found = named_items(opened, "host-" + host)
    if not found:
        raise Failure("This host has no host- note in the primary vault.")
    item_id, item = found[0]
    check_note(item_id, item)
    doc = host_document(host, item, opened, info["machine"])
    if path or "settings" in item:
        check_host(doc.data)
    exists = path in doc.data["modules"] if path else "settings" in item
    if not path:
        original = doc.text
    elif exists:
        original = doc.module(path)
    else:
        defaults = config_options(repo, host, module=path)
        original = json.dumps({"enabled": True, "options": defaults}, ensure_ascii=False, indent=2)
    edited = edit_jsonc(original)
    if edited is None or (exists and edited.text.strip() == original.strip()):
        say("The settings are unchanged.")
        return 0
    doc = doc.replace_module(path, edited) if path else edited
    check_host(doc.data)
    check_references(doc.data, opened)
    config_options(repo, host, check={path: edited.data} if path else doc.data["modules"])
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
    schemas = config_options(repo, host, schemas=list(modules))
    updated = doc.reconcile(schemas)
    if updated is doc:
        return None
    config_options(repo, host, check=updated.data["modules"])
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
    updated = changed_settings(host, item)
    if not updated:
        return False
    configured = listed_servers()
    if not configured or server != configured[0] or is_bitwarden(server):
        # A backup is read-only. Let this build use the current declarations,
        # and wait for a primary pull to update the persistent document.
        say("Module options changed. Vault update deferred until a build can reach the primary.")
        item["settings"] = updated.text
        return False
    if left["unreadable"]:
        raise Failure("Some items could not be read. Cannot safely update the host configuration.")
    check_note(item_id, item)
    check_references(updated.data, opened)
    say(f"Updating changed module options for {host}.")
    save_config(server, entry, device, token, user_key, item_id, item, updated)
    return True


def config_main():
    parser = argparse.ArgumentParser(prog="matrix config", description="Edit an existing host or one module in Vim.")
    parser.add_argument("host")
    parser.add_argument("module", nargs="?")
    args = parser.parse_args()
    try:
        return configure_host(args.host, args.module)
    except Failure as error:
        say(f"matrix config: {error}")
        return 1
    except KeyboardInterrupt:
        say("")
        return 130
