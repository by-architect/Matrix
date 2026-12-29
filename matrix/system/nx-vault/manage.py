# Included in the single-file nx-vault client by vault-script.nix.
# Use the same normalized names, encrypted fields and live revisions as organize.

def management_commands(sub):
    create = sub.add_parser("create-key", help="list available keys or refresh one in Vaultwarden",
                            description="Use list to see available keys. A website or manual key waits for "
                            "a hidden replacement. Automatic generators save the new value immediately.")
    create.add_argument("name", nargs="?", default="list", help="list, a maker, key-name or short name")
    create.add_argument("maker_args", nargs=argparse.REMAINDER, help="arguments for an installed maker")
    for group, about in (("config", "JSON settings"), ("key", "keys and their generation rules"),
                         ("item", "Matrix items and their custom fields")):
        parser = sub.add_parser(group, help=f"manage {about}")
        actions = parser.add_subparsers(dest="action", required=True)
        for action, description in (("list", "show names without values"), ("add", "create a new entry"),
                                    ("edit", "change an existing entry"), ("remove", "remove after confirmation")):
            details = None
            if group == "config" and action in ("add", "edit"):
                description += " in Vim or from piped JSON"
                details = "Open the selected JSON in Vim. You can also pipe in JSON."
            cmd = actions.add_parser(action, help=description, description=details)
            if action == "list":
                cmd.add_argument("name", nargs="?", help="limit the list to this name")
                continue
            cmd.add_argument("name", help="full item name" if group == "item" else f"name with or without {group}-")
            if group == "config":
                cmd.add_argument("setting", nargs="?", help="one property in the settings object")
                cmd.add_argument("--field", default="settings", help="JSON field in the note (default settings)")
            if group == "item" and action != "remove":
                cmd.add_argument("field", help="custom field to write, with the value supplied privately")
            if group == "key" and action != "remove":
                cmd.add_argument("--generate", help="manual, a web address, or a generator such as hex:64")
                cmd.add_argument("--expiry", help="YYYY-MM-DD, never or unknown")
            if action == "remove":
                cmd.add_argument("--yes", action="store_true", help="skip the confirmation")


def makers():
    path = os.environ.get("MATRIX_VAULT_KEY_MAKERS")
    return read_json(path, {}) if path else {}


def run_maker(name, args):
    maker = makers().get(name)
    if not maker:
        raise Failure("This key needs a maker that is unavailable here. Check matrix vault create-key list.")
    # Only executable paths from this machine's Nix configuration may run.
    try:
        result = subprocess.run([maker["program"], *args], stdout=subprocess.PIPE, check=True)
        data = json.loads(result.stdout)
        if not isinstance(data, dict) or not isinstance(data.get("items"), list):
            raise ValueError
    except (OSError, subprocess.CalledProcessError, ValueError):
        raise Failure(f"The {name} maker failed or returned an invalid request.") from None
    # Some makers store their own result.
    return put_items(result.stdout, maker=True) if data["items"] else 0


def generator(spec):
    """Only accept known generator syntax. Never interpret vault text as a command."""
    if not isinstance(spec, str):
        raise Failure("Invalid generate field.")
    spec = spec.strip()
    if not spec or spec == "manual":
        return "manual", ""
    if re.fullmatch(r"https?://[^\s\x00-\x1f\x7f]+", spec, re.I):
        try:
            url = urllib.parse.urlsplit(spec)
            if url.hostname and url.username is None:
                return "website", spec
        except ValueError:
            pass
        raise Failure("Invalid generator address. Use a public sign-in page without credentials.")
    maker = re.fullmatch(r"matrix vault create-key ([a-zA-Z0-9_.-]+)", spec)
    if maker:
        return "maker", maker[1]
    match = re.fullmatch(r"(hex|base64|base64url|alnum|password|rsa)(?::([1-9][0-9]{0,4}))?", spec.lower())
    if match:
        size = int(match[2]) if match[2] else None
        if size and (size > 16384 or (match[1] == "rsa" and size not in (2048, 3072, 4096, 8192))):
            raise Failure("Check the generator size. RSA supports 2048, 3072, 4096 or 8192 bits.")
    elif spec.lower() not in ("sha1", "sha256", "sha512", "uuid", "wireguard", "ed25519"):
        raise Failure("Unknown generation rule. Use manual, a website, an installed maker, hex, base64, "
                      "base64url, alnum, password, uuid, sha1, sha256, sha512, wireguard, ed25519 or rsa.")
    return "automatic", spec.lower()


def generator_label(spec):
    try:
        kind, value = generator(spec)
    except Failure:
        return "check generate field"
    if kind == "maker":
        return f"maker {value}"
    return value if kind == "automatic" else kind


def private_value(prompt):
    if sys.stdin.isatty():
        # getpass otherwise falls back to echoing input on an unsuitable terminal.
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            try:
                value = getpass.getpass(prompt + " (hidden): ")
            except getpass.GetPassWarning:
                raise Failure("Cannot hide input here. Use a terminal or supply the value on stdin.") from None
    else:
        value = sys.stdin.read().rstrip("\r\n")
    if not value.strip():
        raise Failure("No value supplied. Nothing changed.")
    return value


def config_value(original):
    """Edit just the selected JSON. Keep the temporary file in private runtime storage."""
    if not sys.stdin.isatty():
        text = sys.stdin.read()
    else:
        directory = os.environ.get("XDG_RUNTIME_DIR") or "/dev/shm"
        try:
            with tempfile.TemporaryDirectory(prefix="matrix-vault-", dir=directory) as work:
                path = os.path.join(work, "settings.json")
                with open(path, "x", encoding="utf-8") as out:
                    os.chmod(path, 0o600)
                    json.dump(original, out, ensure_ascii=False, indent=2)
                    out.write("\n")
                subprocess.run(["vim", "-n", "-i", "NONE", "-c", "set nobackup nowritebackup noundofile", path],
                               check=True)
                with open(path, encoding="utf-8") as source:
                    text = source.read()
        except (OSError, subprocess.CalledProcessError, ValueError):
            raise Failure("Could not edit the settings in Vim. Nothing changed.") from None

    def unique(pairs):
        obj = dict(pairs)
        if len(obj) != len(pairs):
            raise Failure("Duplicate JSON property. Nothing changed.")
        return obj

    try:
        result = json.loads(text, object_pairs_hook=unique)
        json.dumps(result, allow_nan=False, ensure_ascii=False).encode()
        return result
    except (ValueError, RecursionError):
        raise Failure("Expected valid JSON. Nothing changed.") from None


def canonical_target(group, name, names):
    target = names.get(name)
    if group in ("key", "config") and not target.startswith(group + "-"):
        target = group + "-" + name
    if not PREFIXES.fullmatch(target) or not re.fullmatch(r"[\w.-]+", target):
        raise Failure("Use a Matrix name beginning with config-, key-, host-, login-, server-, service- or ssh-.")
    return target


def website_keys(opened):
    """The same pre-migration key locations that vault.nix and organize respect."""
    _, settings = accounts_note(opened)
    sites = {**OWN_KEYS, "key-github": settings.get("gitItem") or OWN_KEYS["key-github"]}
    for name, site in sites.items():
        for item_id, item in opened:
            if (item.get("kind") == "login" and item.get("key") and not item.get("_archived")
                    and site in (item["name"], f"{item['name']}/{item.get('user') or item.get('mail')}")):
                yield name, (item_id, item)


def generation_rule(name, item):
    # A Deezer ARL comes from an existing browser session. A random string cannot replace it.
    return item.get("generate") or ("https://www.deezer.com/" if name == "key-deezer" else "manual")


def catalog(group, requested=None):
    installed = makers()
    if installed and group == "create-key":
        print("Installed makers")
        for name, maker in sorted(installed.items()):
            print(f"  {name:<24} {maker['description']}")
    copy = read_json(COPY_FILE, None)
    if not copy:
        try:
            pull(interactive_setup=False)
        except Failure as error:
            if group != "create-key" or not installed:
                raise
            say(f"Vault keys unavailable. {error}")
            return 0
        copy = read_json(COPY_FILE, {})
    opened = [(it.get("_id"), dict(it, name=name)) for name, it in copy.get("items", {}).items()
              if not it.get("_archived") and it.get("name", name) == name]
    names = matrix_names(opened)
    rows = {}
    for _, item in opened:
        name = names.get(item["name"])
        if group == "create-key":
            if not (name.startswith("key-") or (item.get("generate") and PREFIXES.fullmatch(name))):
                continue
        elif group == "item":
            if not PREFIXES.fullmatch(name):
                continue
        elif not name.startswith(group + "-"):
            continue
        rows.setdefault(name, []).append(item)
    if group in ("key", "create-key"):
        for name, (_, item) in website_keys(opened):
            rows.setdefault(name, []).append(item)
    if requested:
        name = canonical_target(group, requested, names)
        if name not in rows:
            raise Failure(f"{name} was not found in the local copy. Try matrix vault pull.")
        rows = {name: rows[name]}
    print("Vault items" if rows else "No matching vault items.")
    for name, found in sorted(rows.items()):
        item = found[0]
        if len(found) != 1 or item.get("_duplicates"):
            detail = "multiple matches, check the vault"
        elif group in ("key", "create-key"):
            detail = generator_label(generation_rule(name, item))
            if detail.startswith("maker ") and detail[6:] not in installed:
                detail += " (not installed here)"
        else:
            fields = sorted(k for k in item if k not in RESERVED and not k.startswith("_"))
            detail = ", ".join(fields)
            if group == "config" and "settings" in item:
                try:
                    settings = json.loads(item["settings"])
                    if isinstance(settings, dict):
                        detail = "settings  " + ", ".join(sorted(settings))
                except (TypeError, ValueError):
                    detail = "check settings JSON"
        if name != item["name"]:
            detail += f"  (stored as {item['name']})"
        print(f"  {name:<32} {detail}")
    return 0


def confirm_remove(args, target):
    # NX_VAULT_YES lets renew run unattended. It cannot authorize removals.
    if not args.yes and ask(f"Remove {target}? [y/N]").lower() not in ("y", "yes", "e", "evet"):
        raise Failure("Cancelled. Nothing changed.")


def config_fields(args, name, item):
    field = custom_field(args.field)
    setting = args.setting
    exists = field in item
    try:
        original = json.loads(item[field]) if exists else {}
    except (TypeError, ValueError):
        raise Failure("The current field is not valid JSON. Check it in Vaultwarden.") from None
    if setting == "":
        raise Failure("Use a nonempty setting name.")
    if setting and not isinstance(original, dict):
        raise Failure("Only a JSON object has named settings.")
    present = setting in original if setting else exists
    if args.action == "add" and present:
        raise Failure("This setting already exists. Use config edit.")
    if args.action != "add" and not present:
        raise Failure("No matching setting. See matrix vault config list.")
    if args.action == "remove":
        confirm_remove(args, f"{setting} from {item['name']}")
        del original[setting]
    else:
        before = original.get(setting) if setting else original
        value = config_value(before)
        if not setting and field == "settings" and not isinstance(value, dict):
            raise Failure("The settings field must be a JSON object.")
        if setting:
            original[setting] = value
        else:
            original = value
    if field == "settings":
        schema = settings_schema().get(name, {})
        if not isinstance(original, dict) or any(
                key in original and not isinstance(original[key], expected) for key, expected in schema.items()):
            raise Failure("A setting has the wrong JSON type. Nothing changed.")
        if name == "config-services" and "roomIds" in original and not all(
                isinstance(room, str) and re.fullmatch(r"![^:\s]+", room) for room in original["roomIds"]):
            raise Failure("Use local room IDs beginning with ! and leave out the server name.")
    encoded = json.dumps(original, ensure_ascii=False, separators=(",", ":"))
    if exists and encoded == json.dumps(json.loads(item[field]), ensure_ascii=False, separators=(",", ":")):
        return {}
    return {field: encoded}


def custom_field(name):
    # Field names must round-trip through open_item. Do not shadow login attributes.
    field = COMMON.get(simple(name), camel(name))
    if not field or field in RESERVED or not re.fullmatch(r"[\w .-]+", name):
        raise Failure("Use a custom field name, without a chunk number or reserved name.")
    return field


def key_fields(args, name, item):
    fields = {}
    if args.expiry is not None:
        fields["expire"] = checked_expiry(args.expiry)
    if args.generate is not None:
        if not args.generate.strip():
            raise Failure("Use manual to disable automatic generation.")
        generator(args.generate)
        fields["generate"] = args.generate.strip()
    if args.action == "edit":
        # Changing the recipe or date alone must never rotate an existing key.
        return fields or {"key": private_value("New key")}
    spec = args.generate or generation_rule(name, item)
    kind, value = generator(spec)
    if kind == "maker":
        raise Failure("Run the installed maker with matrix vault create-key instead.")
    fields.setdefault("expire", "never" if kind == "automatic" else "unknown")
    fields["generate"] = spec
    fields.update(new_values(name, kind, value))
    fields.pop("fingerprint", None)  # computed by Bitwarden for native SSH items
    return fields


def checked_expiry(value):
    if value not in ("never", "unknown"):
        try:
            return datetime.date.fromisoformat(value).isoformat()
        except ValueError:
            raise Failure("Use YYYY-MM-DD, never or unknown for the expiry.") from None
    return value


def new_values(name, kind, value):
    if kind == "automatic":
        return make_value(value)
    if kind == "website":
        say(f"Get the replacement at {value}")
    if name == "key-deezer":
        say("Sign in to Deezer in your browser and copy only the value of the arl cookie.")
    if os.environ.get("NX_VAULT_NEW_VALUE", "").strip():
        return {"key": os.environ["NX_VAULT_NEW_VALUE"]}
    return {"key": private_value("Paste the new ARL" if name == "key-deezer" else "Paste the new key")}


def resolve_target(args, opened):
    names = matrix_names(opened)
    group = args.command
    if group == "create-key":
        # Keep explicit generator names such as ssh-main and service-foo working.
        requested = names.get(args.name)
        explicit = [it for _, it in opened if names.get(it["name"]) == requested]
        if requested.startswith("key-") or any(it.get("generate") for it in explicit):
            name = requested
        else:
            name = canonical_target("key", args.name, names)
    else:
        name = canonical_target(group, args.name, names)
    _, found = named_items(opened, name)
    if group == "key" or (args.command == "create-key" and name.startswith("key-")):
        found.extend(pair for target, pair in website_keys(opened) if target == name)
        if len(found) > 1:
            raise Failure(f"Multiple items provide {name}. Resolve duplicates in Vaultwarden first.")
    if found:
        item_id, item = found[0]
        if not item_id or item.get("_archived") or not item.get("updated"):
            raise Failure(f"Cannot safely update {name}. Check its revision and archive status.")
        legacy_key = (name in OWN_KEYS and item["kind"] == "login" and group == "key"
                      and getattr(args, "action", "") != "remove")
        if not in_matrix_folder(item) and group != "create-key" and not legacy_key:
            raise Failure(f"Check {name} in Vaultwarden. It is outside the Matrix folder.")
        return name, item_id, item
    if getattr(args, "action", None) != "add":
        raise Failure(f"No item called {name}. See matrix vault {args.command} list.")
    return name, None, {}


def verify_changes(server, entry, device, changes):
    latest, left, _, _ = fetch(server, entry, device)
    by_id = dict(latest)
    for item_id, name, expected in changes:
        saved = by_id.get(item_id)
        matches = saved is None if expected is None else (
            saved is not None and all(saved.get(k) == value for k, value in expected.items()))
        if left["unreadable"] or not matches:
            raise Failure(f"Could not verify {name} on Vaultwarden. Check it before retrying.")
    write_private(COPY_FILE, copy_of(latest, server, left))
    say("Verified " + ", ".join(name for _, name, _ in changes) + " on Vaultwarden and refreshed the local copy.")
    return 0


def manage(args):
    action = getattr(args, "action", None)
    if action == "list":
        return catalog(args.command, args.name)
    if args.command == "create-key":
        if args.name == "list":
            if args.maker_args:
                raise Failure("Usage: matrix vault create-key list")
            return catalog("create-key")
        if args.name in makers():
            return run_maker(args.name, args.maker_args)

    server, entry, device, opened, token, user_key = primary(args.command)
    name, item_id, item = resolve_target(args, opened)
    stored = item.get("name", name)
    if action == "remove" and getattr(args, "setting", None) is None:
        if getattr(args, "field", "settings") != "settings":
            raise Failure("Specify a setting to remove from that field. The note was left unchanged.")
        if name != matrix_names(opened).get(stored):
            raise Failure("This key is still on a website login. Organize the vault before removing it.")
        confirm_remove(args, f"{stored} by moving the whole item to the trash")
        trash_item(server, token, user_key, item_id, item)
        return verify_changes(server, entry, device, [(item_id, name, None)])

    if args.command == "create-key":
        if not name.startswith("key-") and not item.get("generate"):
            raise Failure(f"No generation rule for {name}.")
        kind, value = generator(generation_rule(name, item))
        if kind == "maker":
            return run_maker(value, args.maker_args)
        if args.maker_args:
            raise Failure("Only installed makers accept extra arguments.")
        if item["kind"] not in ("note", "login", "ssh"):
            raise Failure("Only notes, logins and SSH keys can be refreshed.")
        if item["kind"] == "ssh" and value not in ("ed25519", "rsa") and not value.startswith("rsa:"):
            raise Failure("Use an SSH key pair generator for this item.")
        values = new_values(name, kind, value)
        expiry = item.get("expire", "never" if kind == "automatic" else "unknown")
        if due(item, days=0):
            expiry = "unknown"
        if os.environ.get("NX_VAULT_NEW_EXPIRE"):
            expiry = checked_expiry(os.environ["NX_VAULT_NEW_EXPIRE"])
        renew_one(server, entry, device, token, user_key, item_id, item, values, expiry)
        expected = {"name": stored, "expire": expiry}
        if item["kind"] == "login" and "key" not in item:
            expected["password"] = values["key"]
        else:
            expected["key"] = values["key"]
        if "pub" in values:
            expected["pub"] = values["pub"]
        return verify_changes(server, entry, device, [(item_id, name, expected)])

    if action == "add" and item and not getattr(args, "setting", None):
        raise Failure(f"{name} already exists. Use {args.command} edit.")
    if args.command == "config":
        if item and item["kind"] != "note":
            raise Failure("Use config for settings notes only.")
        changes = config_fields(args, name, item)
        if not changes:
            say("The settings are unchanged.")
            return 0
    elif args.command == "key":
        if item and item["kind"] not in ("note", "login"):
            raise Failure("Use create-key to refresh a native key pair.")
        changes = key_fields(args, name, item)
    else:
        field = custom_field(args.field)
        if item.get("kind", "note") != "note":
            raise Failure("Use item edit for custom fields on Matrix notes only.")
        changes = {field: private_value(f"Value for {field}")}
        if field == "expire":
            changes[field] = checked_expiry(changes[field])
        if field == "generate":
            generator(changes[field])
        if simple(field).endswith("port") and changes[field].strip().isdigit():
            changes[field] = int(changes[field])
    if not item:
        changes.setdefault("expire", "never")
    fields = [("expiry" if field == "expire" else field, value, field not in ("expire", "generate", "pub"))
              for field, value in changes.items()]
    if item_id:
        def update(cipher, key, set_field):
            for field in fields:
                set_field(*field)

        edit_item(server, entry, token, user_key, item_id, stored, update, expected=item)
    else:
        folder = folder_id(server, entry, token, user_key, "Matrix")
        item_id = create_item(server, entry, token, user_key, {"name": name, "fields": fields}, folder)
    return verify_changes(server, entry, device, [(item_id, name, {"name": stored, **changes})])
