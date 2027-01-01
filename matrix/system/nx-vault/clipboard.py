# Included in the single-file nx-vault client by vault-script.nix.
def clipboard_command(sub):
    parser = sub.add_parser("clipboard", help="use cached logins and cards without contacting the vault")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--json", action="store_true", help="list IDs, names, kinds and available fields only")
    action.add_argument("--copy", nargs=2, metavar=("ID", "FIELD"),
                        help="copy user, password, number, code or date (MM/YY) to the Wayland clipboard")


def clipboard_fields(item):
    names = ("user", "password") if item["kind"] == "login" else ("number", "code")
    fields = {key: item[key] for key in names if isinstance(item.get(key), str) and item[key]}
    if item["kind"] == "card":
        month, year = str(item.get("expMonth")), str(item.get("expYear"))
        if re.fullmatch(r"0?[1-9]|1[0-2]", month) and re.fullmatch(r"(?:[0-9]{2})?[0-9]{2}", year):
            fields["date"] = f"{month.zfill(2)}/{year[-2:]}"
    return fields


def clipboard_items():
    # A launcher must stay offline even when there is no copy yet.
    cache = read_json(COPY_FILE, None)
    if not isinstance(cache, dict) or not isinstance(cache.get("items"), dict):
        raise Failure("No local vault copy. Run matrix vault pull first.")
    blocks = cache.get("blocks", {})
    if not isinstance(blocks, dict) or not all(isinstance(group, list) for group in blocks.values()):
        raise Failure("Invalid local vault copy.")
    # Duplicate names live in blocks. An item's map key may include its username.
    seen = set()
    for group in (cache["items"].values(), *blocks.values()):
        for item in group:
            if not isinstance(item, dict) or item.get("_archived") or item.get("kind") not in ("login", "card"):
                continue
            ident, name = item.get("_id"), item.get("name")
            if not isinstance(ident, str) or not ident or ident in seen or not isinstance(name, str) or not name:
                continue
            seen.add(ident)
            yield item


def vault_clipboard(selection):
    if not selection:
        rows = []
        for item in clipboard_items():
            fields = list(clipboard_fields(item))
            if fields:
                rows.append(dict(id=item["_id"], name=item["name"], kind=item["kind"], fields=fields))
        rows.sort(key=lambda row: row["name"].casefold())
        print(json.dumps({"items": rows}))
        return 0

    ident, field = selection
    item = next((item for item in clipboard_items() if item["_id"] == ident), None)
    value = clipboard_fields(item).get(field) if item else None
    if not value:
        raise Failure("That item or field is no longer available.")
    try:
        subprocess.run(["wl-copy", "--sensitive", "--type", "text/plain;charset=utf-8"],
                       input=value.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       check=True, timeout=4)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        raise Failure("Could not copy to the Wayland clipboard.") from None
    return 0
