# Included by vault-script.nix for matrix config and the build worker.
# Edit a single hidden JSON field on an existing host note. The item's other
# fields (including the login), aliases and revision belong to nx-vault.
from pathlib import Path


HOST_FIELDS = ("description", "ip", "sshPort", "public", "adbPort", "hostKeyPub",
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


def config_options(repo, host, check=None, schemas=None, machine=None, editor=False):
    # The checkout supplies declarations, never the live vault or any of
    # the host's credentials. Keep even edited JSON out of argv and stderr.
    program = repo / "matrix/system/nx-vault/config-options.nix"
    cmd = ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json",
           str(program), "--argstr", "hostName", host]
    if editor:
        cmd += ["--arg", "editor", "true"]
    if machine and "system" in machine:
        cmd += ["--argstr", "system", machine["system"]]
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"],
           "MATRIX_VAULT_FILE": "/dev/null/matrix-vault", "MATRIX_VAULT_ACCESS": "/dev/null/matrix-access"}
    if "NIX_PATH" in os.environ:
        env["NIX_PATH"] = os.environ["NIX_PATH"]
    # Nix takes the JSON as a string, without interpreting it as code or
    # requiring a writable runtime directory on the migration machine.
    payload = None
    if check is not None or schemas is not None:
        data = {"machine": machine or {}, "modules": check} if check is not None else schemas
        payload = json.dumps(data).encode()
        cmd += ["--arg-from-stdin", "checkJSON" if check is not None else "schemaJSON"]
    try:
        result = subprocess.run(cmd, input=payload, env=env, capture_output=True, check=True)
        return json.loads(result.stdout)
    except OSError:
        raise Failure("Could not run nix-instantiate to check the Matrix options.") from None
    except (subprocess.CalledProcessError, ValueError) as error:
        # Nix diagnostics can include values from the private input.
        stderr = getattr(error, "stderr", b"") or b""
        if b"file 'nixpkgs/lib' was not found" in stderr:
            raise Failure("Nix cannot find nixpkgs/lib. Check NIX_PATH.") from None
        if b"unrecognised flag" in stderr and b"--arg-from-stdin" in stderr:
            raise Failure("This nix-instantiate lacks --arg-from-stdin. Use the Matrix Nix version.") from None
        if b"matrix config: use a -vault reference" in stderr:
            raise Failure("A credential needs a -vault reference. Nothing changed.") from None
        if b"matrix config: wrong option type" in stderr:
            raise Failure("The value has the wrong option type. Nothing changed.") from None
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


def option_aliases(doc):
    # Rename the field in place before presenting the editor or comparing
    # schemas. Reconciliation would otherwise retire the saved choice.
    module = "matrix/system/security-manager"
    path = ("options", "services", "security-manager")
    old, new = "protonProfile", "proton-key-vault"
    if module not in doc.data["modules"]:
        return doc
    pos = doc.members(doc.modules())[module][1]
    for part in path:
        fields = doc.members(pos)
        if part not in fields:
            return doc
        pos = fields[part][1]
        if doc.clean[pos] != "{":
            raise Failure("Expected an object in the security manager settings.")
    fields = doc.members(pos)
    if old not in fields:
        return doc
    if new in fields:
        raise Failure(f"Both {old} and {new} are set. Keep only {new}.")
    start, value, end = fields[old]
    _, after = doc.decoder.raw_decode(doc.clean, start)
    ref, _ = doc.decoder.raw_decode(doc.clean, value)
    if isinstance(ref, str):
        ref = MATRIX_NAMES.get(ref, ref)
    return ConfigText(doc.text[:start] + json.dumps(new) + doc.text[after:value] +
                      json.dumps(ref) + doc.text[end:])


def host_document(item, login):
    if "settings" in item:
        doc = ConfigText(item["settings"])
        check_host(doc.data)
        return option_aliases(doc)
    return ConfigText(json.dumps({
        "enabled": True,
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
        if "adbKey-vault" in host:
            copy.pop("adbKey", None)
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
    if not isinstance(doc.get("enabled", True), bool):
        raise Failure("Host enabled must be true or false.")
    for group, fields in (("host", HOST_FIELDS + ("adbKey", "adbKey-vault")), ("user", USER_FIELDS)):
        if not isinstance(doc.get(group), dict) or doc[group].keys() - set(fields):
            raise Failure(f"Check the {group} settings. Nothing changed.")
    if (set(doc) - {"hostNix", "version", "enabled"} != {"host", "user", "machine", "modules"}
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
    if "adbKey" in doc["host"] and "adbKey-vault" in doc["host"]:
        raise Failure("Use only host.adbKey-vault for the ADB public key.")
    for key, value in doc["host"].items():
        if key == "adbKey-vault" and value is None:
            continue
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
                        if key in ("publicKey-vault", "allowedSigningKey-vault", "adbKey-vault"):
                            if not item.get("pub"):
                                raise Failure("For public keys, choose a key- item with a public key field.")
                            material = item["pub"]
                        elif key == "proton-key-vault":
                            # A complete WireGuard download may live in notes
                            # or config instead of separate private/peer fields.
                            material = next((item.get(k) for k in ("key", "privateKey", "config", "notes", "password")
                                             if isinstance(item.get(k), str) and
                                             (k in ("key", "privateKey") or "[Interface]" in item[k])), None)
                        else:
                            material = item.get("key") or item.get("password")
                        if isinstance(material, str) and material:
                            continue
            raise Failure("Use a unique, active key- item name or its vault ID in each -vault field.")
    visit(doc["host"])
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


def edit_configs(host, sections, modules, validate):
    """Stage the compatible sections privately for one Neovim session."""
    try:
        with tempfile.TemporaryDirectory(prefix="matrix-config-", dir=os.getenv("XDG_RUNTIME_DIR") or "/dev/shm") as work:
            root = Path(work)
            index = [f"Matrix {host}", "Enter opens a file    Backspace or - returns here    / searches",
                     ":w saves a buffer    :wqa applies saved edits    :cq cancels all",
                     "Write a new module with :w to add it with its defaults.", ""]
            files = {}
            for section, text in sections.items():
                filename = section + (".nix" if section == "main/host" else ".jsonc")
                path = root / filename
                if not path.resolve().is_relative_to(root.resolve()) or "\n" in filename or "\r" in filename:
                    raise Failure("Invalid configuration path.")
                path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                path.touch(mode=0o600, exist_ok=False)
                path.write_text(text.rstrip("\n") + "\n", encoding="utf-8")
                files[section] = path, path.stat()
                state = "main" if section.startswith("main/") else "new"
                if section in modules:
                    state = "on" if modules[section]["enabled"] else "off"
                index.append(f"[{state}]".ljust(7) + filename)

            for name, text in (("Matrix", "\n".join(index) + "\n"), ("editor.lua", CONFIG_EDITOR)):
                path = root / name
                path.touch(mode=0o600)
                path.write_text(text, encoding="utf-8")
            while True:
                result = subprocess.run([
                    "nvim", "-u", "NONE", "-n", "-i", "NONE", "--noplugin",
                    "--cmd", "set hidden noswapfile nomodeline nobackup nowritebackup noundofile",
                    "-c", "luafile editor.lua", "Matrix",
                ], cwd=work, env=dict(os.environ, XDG_STATE_HOME=work, XDG_CACHE_HOME=work))
                if result.returncode:
                    raise Failure("Neovim exited without applying changes.")
                edited = {}
                for section, (path, before) in files.items():
                    if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root.resolve()):
                        raise Failure(f"Missing or unsafe file for {section}. Nothing changed.")
                    after = path.stat()
                    if (before.st_ino, before.st_mtime_ns) != (after.st_ino, after.st_mtime_ns):
                        edited[section] = path.read_text(encoding="utf-8")
                try:
                    return validate(edited)
                except Failure as error:
                    if not sys.stdin.isatty() or not ask_yes(f"{error} Reopen the files to fix them?", default=True):
                        raise
    except (OSError, ValueError):
        raise Failure("Could not edit the settings in Neovim. Nothing changed.") from None


def matrix_view(doc, host, item, login, defaults, combined):
    # Both editors keep executable Nix out of the JSONC. The main/matrix
    # view also leaves the modules and their comments intact.
    view, nix = doc.pop_field("hostNix")
    view, version = view.pop_field("version")
    modules = None
    if not combined:
        view, modules = view.pop_field("modules")
    complete = view.complete_host(defaults, login)
    old_host = doc.data["host"]
    legacy_adb = old_host.get("adbKey", item.get("adbKey"))
    if "adbKey-vault" not in old_host:
        complete = complete.host_field("adbKey-vault", "host-" + host if legacy_adb else None, "adbKey")

    def apply(edited):
        if "settings" in item and edited.strip() == view.text.strip():
            return doc
        updated = ConfigText(edited)
        if "hostNix" in updated.data or "version" in updated.data or (modules is not None and "modules" in updated.data):
            raise Failure("Use main/host for Nix and a module path for module settings.")
        address = updated.data.get("host")
        if isinstance(address, dict):
            if "adbKey" in address:
                raise Failure("Use host.adbKey-vault with a public key item.")
            if (legacy_adb and "adbKey-vault" not in old_host
                    and address.get("adbKey-vault") == "host-" + host):
                if "adbKey" in old_host:
                    updated = updated.host_field("adbKey", legacy_adb, "adbKey-vault")
                else:
                    updated, _ = updated.pop_field("adbKey-vault", updated.members(updated.skip(0))["host"][1])
        return updated.add_field("modules", modules).add_field("hostNix", nix).add_field("version", version)

    return complete.text, apply


def apply_host_nix(doc, edited):
    if edited == doc.data.get("hostNix", ""):
        return doc
    if edited.strip():
        check_nix(edited)
    elif doc.data.get("version") == 2:
        raise Failure("A migrated machine needs its main/host module. Nothing changed.")
    doc, _ = doc.pop_field("hostNix")
    return doc.add_field("hostNix", json.dumps(edited, ensure_ascii=False)) if edited.strip() else doc


def cached_config(host):
    """Only the host and legacy login are needed to open the editor."""
    copy = read_json(COPY_FILE, None)
    servers = listed_servers()
    if (not servers or is_bitwarden(servers[0]) or not isinstance(copy, dict)
            or copy.get("server") != servers[0] or copy.get("version") != 3):
        return None
    items, sources, left = copy.get("items"), copy.get("hostJSONC"), copy.get("left")
    if (not isinstance(items, dict) or not isinstance(sources, dict)
            or not isinstance(left, dict) or left.get("unreadable") != 0):
        return None
    hosts = ("host-" + host, "matrix-host-" + host)
    if not any(name in items for name in hosts):
        return None
    opened = []
    for name in (*hosts, "login-" + host, "matrix-login-" + host):
        if name not in items:
            continue
        item = items[name]
        if (not isinstance(item, dict) or item.get("_duplicates") or item.get("name") != name
                or not isinstance(item.get("_id"), str)):
            return None
        item_id = item["_id"]
        if name in hosts and "settings" in item:
            # The build settings omit comments and may have been reconciled offline.
            source = sources.get(item_id)
            if not isinstance(source, str):
                return None
            item = dict(item, settings=source)
        opened.append((item_id, item))
    return opened


def config_note(host, opened):
    _, found = named_items(opened, "host-" + host)
    if not found:
        raise Failure("This host has no host- note in the primary vault.")
    item_id, item = found[0]
    check_note(item_id, item)
    return item_id, item


def configure_host(host, module, pick=False, nvim=False):
    repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
    if not re.fullmatch(r"[\w][\w.-]*", host) or host in ("add", "create", "remove"):
        raise Failure("Expected an existing host name.")
    session = None
    opened = cached_config(host)
    if opened is None:
        session = primary("config", refresh_copy=True)
        opened = session[3]
    item_id, item = config_note(host, opened)
    login = host_login(host, item, opened)
    doc = host_document(item, login)
    was_enabled = doc.data.get("enabled", True)
    migrated = doc.data.get("version") == 2
    if not migrated and not (repo / "hosts" / host / "default.nix").is_file():
        raise Failure("No migrated configuration or host file. Check the name or MATRIX_CONFIG_REPO.")
    machine = doc.data["machine"]
    info = None
    if pick or nvim:
        info = config_options(repo, host, machine=machine)
    if pick:
        module = pick_config(host, info["paths"])
        if module is None:
            return 0

    sections = {}
    clean_module = {}
    modules = doc.data["modules"]
    if nvim or module in (None, "main/matrix"):
        # Legacy defaults come from the checkout even if an older overlay
        # already specifies a system. A migrated host needs no host file.
        defaults = info if info and (migrated or not machine.get("system")) else config_options(
            repo, host, machine=machine if migrated else None)
        sections["main/matrix"], apply_matrix = matrix_view(
            doc, host, item, {} if migrated else login, defaults["machine"], combined=not nvim and module is None)
    if nvim or module == "main/host":
        sections["main/host"] = doc.data.get("hostNix", HOST_NIX)
    if nvim or module not in (None, "main/matrix", "main/host"):
        info = info or config_options(repo, host, machine=machine)
        paths = info["paths"] if nvim else [module_path(module, info["paths"])]
        # Reconcile a preview only. Keep the original for validation so that
        # browsing a module or writing a different buffer cannot update it.
        schemas = config_options(repo, host, schemas=paths, machine=machine, editor=True)
        preview = doc.reconcile(schemas)
        offsets = preview.members(preview.modules())
        for path in paths:
            if path in modules:
                text = preview.module(path, offsets)
            else:
                options = ConfigText.defaults(schemas[path])
                text = json.dumps({"enabled": True, "options": options}, ensure_ascii=False, indent=2)
            sections[path], clean_module[path] = ConfigText(text).module_view(path, schemas[path], path in modules)

    def validate(edits):
        # Apply main/matrix first so its hidden fields cannot overwrite other
        # edits. Keep the original intact in case an edit needs correction.
        updated = doc
        selected = {}
        for path, original in sections.items():
            if path not in edits:
                continue
            edited = edits[path]
            try:
                if path == "main/matrix":
                    updated = apply_matrix(edited)
                elif path == "main/host":
                    updated = apply_host_nix(updated, edited)
                elif path not in modules or edited.strip() != original.strip():
                    spec = ConfigText(clean_module[path](edited))
                    updated = updated.replace_module(path, spec)
                    selected[path] = spec.data
            except Failure as error:
                raise Failure(f"{path}: {error}") from None
        if updated is doc:
            return None
        check_host(updated.data)
        if "main/matrix" in edits:
            selected = updated.data["modules"]
        config_options(repo, host, check=selected, machine=updated.data["machine"])
        # Resolve references and conflicts on the primary only when saving.
        # edit_item also checks the revision immediately before the PUT.
        live = session or primary("config")
        latest = live[3]
        current_id, current = config_note(host, latest)
        if (current_id != item_id or current["updated"] != item["updated"]
                or current["name"] != item["name"] or current.get("settings") != item.get("settings")):
            raise Failure("Host changed since the preview. Run matrix vault pull and reopen the configuration.")
        check_references(updated.data, latest, host_login(host, current, latest))
        return updated, live

    if nvim:
        result = edit_configs(host, sections, modules, validate)
    else:
        path, original = next(iter(sections.items()))
        edited = edit_config(original, "nix") if path == "main/host" else edit_config(original)
        result = None if edited is None else validate({path: edited})
    if result is None:
        say("The settings are unchanged.")
        return 0
    updated, (server, entry, device, _, token, user_key) = result
    save_config(server, entry, device, token, user_key, item_id, item, updated)
    if not updated.data.get("enabled", True):
        say(f"{host} is disabled. Rebuild its peers to remove it from their targets.")
    elif not was_enabled:
        say(f"{host} is enabled. Rebuild its peers to restore their links.")
    else:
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
    verify_changes(server, entry, device, [(item_id, name, {"name": name, "settings": doc.text})], token=token)


def changed_settings(host, item):
    if "settings" not in item:
        return None
    doc = ConfigText(item["settings"])
    check_host(doc.data)
    if not doc.data.get("enabled", True):
        raise Failure(f"{host} is disabled. Enable it with matrix config {host} main/matrix before building.")
    modules = doc.data["modules"]
    if not modules:
        return None
    repo = Path(os.getenv("MATRIX_CONFIG_REPO") or Path.home() / "Matrix")
    schemas = config_options(repo, host, schemas=list(modules), machine=doc.data["machine"])
    updated = option_aliases(doc).reconcile(schemas)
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
    parser = argparse.ArgumentParser(prog="matrix config", description="Open the local vault copy and save edits to Vaultwarden.")
    parser.add_argument("host")
    parser.add_argument("module", nargs="?", help="main/host (Nix), main/matrix (JSONC), or a module name or path")
    parser.add_argument("--pick", action="store_true", help="Choose a configuration with fzf")
    parser.add_argument("--nvim", action="store_true", help="Edit in Neovim. Backspace or - in Normal mode returns to all configs")
    args = parser.parse_args()
    try:
        if sum((args.module is not None, args.pick, args.nvim)) > 1:
            raise Failure("Choose a module, --pick or --nvim.")
        return configure_host(args.host, args.module, args.pick, args.nvim)
    except Failure as error:
        say(f"matrix config: {error}")
        return 1
    except KeyboardInterrupt:
        say("")
        return 130
