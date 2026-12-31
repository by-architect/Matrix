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
            raise Failure(f"Unsupported machine declaration at {path.name}:{i + 1}.")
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
        elif re.fullmatch(r"\./[\w-]+\.nix", entry):
            # Host-local modules (e.g. disk layout) must survive removal of
            # the entire host directory. These are standalone expressions.
            local = (path.parent / entry).read_text(encoding="utf-8")
            if re.search(r"(?<![\w./])\.\.?/", local):
                raise Failure(f"Resolve relative imports in {entry} before migrating.")
            lines[i] = "    (\n" + local + "\n    )\n"
        elif not (module or entry.startswith(("(import ../../matrix/helpers/", "(modulesPath ", "inputs."))):
            raise Failure(f"Unsupported import at {path.name}:{i + 1}.")
    if not root or scope is not None or machine_end or len(set(paths)) != len(paths):
        raise Failure("Expected complete, distinct host and module imports.")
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
            raise Failure("An option became a group. Review it with matrix config before migrating.")
        result = {}
        for name, position in tree.items():
            if isinstance(position, dict):
                result[name] = walk(position, existing.get(name, {}))
            else:
                # A prior null explicitly inherits this binding from Nix.
                result[name] = [None if name in existing else lift(name, position)]
        return result

    return {path: walk(tree, saved.get(path, {}).get("options", {})) for path, tree in positions.items()}


def migrate_source(repo, host, doc, opened):
    path = repo / "hosts" / host / "default.nix"
    try:
        original = path.read_text(encoding="utf-8")
        lines, paths = split_host_source(path, original, doc.data.get("hostNix"))
        info = config_options(repo, host)
        modules = doc.data["modules"]
        machine = doc.data["machine"]
        catalog = config_options(repo, host, machine=machine)["paths"] if machine.get("system") else info["paths"]
        missing = sorted(set(paths + list(modules)) - set(catalog))
        if missing:
            raise Failure("Cannot migrate unknown modules: " + ", ".join(missing))
        positions = config_options(repo, host, migrate=paths)
        if path.read_text(encoding="utf-8") != original:
            raise Failure("Host file changed during migration. Try again.")
    except (OSError, UnicodeError):
        raise Failure(f"Could not read the checkout files for {host}.") from None

    names = matrix_names(opened)
    keys = {names.get(it["name"]) for _, it in opened if not it.get("_archived")}
    schemas = migrate_options(lines, positions, modules, keys)
    source = "".join(lines)
    # No dependency on the editor's absolute checkout or the old host folder.
    source, count = re.subn(r"^\{ (?=[\w-]+,)", "{ matrixRoot, ", source, count=1, flags=re.M)
    if not count:
        raise Failure("Expected a host module with named arguments.")
    source = REPO_PATH.sub(lambda m: '(matrixRoot + "/' + m[1] + '")', source)
    check_nix(source)

    # Add imports in checkout order. Preserve existing overrides, disabled
    # modules, comments, and any settings from the previous main/host.
    doc = doc.complete_host(info["machine"], {})
    new = {p: '{"enabled": true, "options": {}}' for p in paths if p not in modules}
    if new:
        start, end, text = doc.insert(doc.modules(), 1, new, modules)
        doc = ConfigText(doc.text[:start] + text + doc.text[end:])
    additional = [p for p in modules if p not in schemas]
    if additional:
        schemas.update(config_options(repo, host, schemas=additional, machine=machine))
    doc = doc.reconcile(schemas)
    doc, _ = doc.pop_field("hostNix")
    return doc.add_field("hostNix", json.dumps(source, ensure_ascii=False)).add_field("version", "2")


def login_keys(host, doc, item, opened):
    # Never rotate a login or overwrite an unrelated key. Keep the original
    # login usable by older clients while the machines are being upgraded.
    legacy = [it for _, it in opened if it["name"] in ("login-" + host, "matrix-login-" + host)]
    if len(legacy) > 1 or (legacy and not in_matrix_folder(legacy[0])):
        raise Failure(f"Check for duplicate logins or a login outside Matrix for {host} before migrating.")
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
        _, found = named_items(opened, name)
        if found:
            target = found[0][1]
            material = target.get("key") or target.get("password")
            if (not in_matrix_folder(target) or target.get("_archived") or not material
                    or (value is not None and material != value)):
                raise Failure(f"Check {name} before migrating. No existing key was overwritten.")
        elif isinstance(value, str) and value:
            pending[name] = value
        elif ref:
            raise Failure(f"Missing login field {field} for {host}.")
        else:
            continue
        refs[key] = name

    return doc.complete_host({}, refs, replace_login="host-" + host), pending


def migrate_host(repo, host, doc, server, entry, device, opened, token, user_key, item_id, item):
    doc = migrate_source(repo, host, doc, opened)
    doc, pending = login_keys(host, doc, item, opened)
    check_host(doc.data)
    config_options(repo, host, check=doc.data["modules"], machine=doc.data["machine"])
    planned = [(None, {"name": name, "key": value}) for name, value in pending.items()]
    check_references(doc.data, opened + planned, {})
    if pending:
        folder = folder_id(server, entry, token, user_key, "Matrix")
        made = {}
        for name, value in pending.items():
            made[name] = create_item(server, entry, token, user_key, {
                "name": name, "fields": [("key", value, True), ("expiry", "never", False),
                                         ("generate", "manual", False)]}, folder)
        # Verify the actual values and uniqueness before linking the note.
        # A failed or interrupted attempt can reuse matching keys on retry.
        latest, left, _, _ = fetch(server, entry, device)
        for name, expected in pending.items():
            _, found = named_items(latest, name)
            if (left["unreadable"] or not found or found[0][0] != made[name]
                    or found[0][1].get("key") != expected or not in_matrix_folder(found[0][1])):
                raise Failure(f"Could not verify {name}. The host note has not changed.")
        check_references(doc.data, latest, {})
    save_config(server, entry, device, token, user_key, item_id, item, doc)
    say(f"Migrated {host} with {len(doc.data['modules'])} modules. The old host files are no longer used.")
    return 0
