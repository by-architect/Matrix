# JSON with line and block comments. Keep source offsets while decoding so
# editing one section leaves the rest of the host document byte for byte intact.
import textwrap

JSONC_TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|//[^\r\n]*|/\*.*?\*/', re.DOTALL)
JSONC_SPACE = re.compile(r"[ \t\r\n]*")


def mask_comments(text):
    def mask(match):
        token = match[0]
        return token if token.startswith('"') else re.sub(r"[^\r\n]", " ", token)
    return JSONC_TOKEN.sub(mask, text)


def without_trailing_commas(clean):
    # Skip strings, and leave a comma after an opening delimiter in place
    # so the decoder rejects an empty entry such as {,} or [,].
    return re.sub(r'"(?:[^"\\]|\\.)*"|[{\[][ \t\r\n]*,|,(?=[ \t\r\n]*[}\]])',
                  lambda m: " " if m[0] == "," else m[0], clean)


def unique_properties(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise Failure("Duplicate JSON property. Nothing changed.")
    return obj


class ConfigText:
    decoder = json.JSONDecoder(object_pairs_hook=unique_properties)

    def __init__(self, text):
        try:
            self.text = text
            self.masked = mask_comments(text)
            self.clean = without_trailing_commas(self.masked)
            self.data = self.decoder.decode(self.clean)
            if not isinstance(self.data, dict):
                raise ValueError
            json.dumps(self.data, allow_nan=False, ensure_ascii=False).encode()
        except json.JSONDecodeError as error:
            raise Failure(f"Invalid JSONC at line {error.lineno}, column {error.colno}. Nothing changed.") from None
        except (ValueError, TypeError, RecursionError):
            raise Failure("Expected a valid JSONC object. Nothing changed.") from None

    def skip(self, start):
        return JSONC_SPACE.match(self.clean, start).end()

    def members(self, start):
        """Offsets of each key and its value in a validated object."""
        pos = self.skip(start + 1)
        found = {}
        while self.clean[pos] != "}":
            key, end = self.decoder.raw_decode(self.clean, pos)
            value = self.skip(self.skip(end) + 1)
            _, end = self.decoder.raw_decode(self.clean, value)
            found[key] = (pos, value, end)
            pos = self.skip(end)
            if self.clean[pos] == ",":
                pos = self.skip(pos + 1)
        return found

    def modules(self):
        return self.members(self.skip(0))["modules"][1]

    def pop_field(self, name, start=None):
        """Hide one section while editing another, keeping its source."""
        fields = self.members(self.skip(0) if start is None else start)
        if name not in fields:
            return self, None
        pos, start, end = fields[name]
        raw = self.text[start:end]
        if pos == self.skip(0) + 4 and self.text[pos - 3:pos] == "\n  ":
            pos -= 3
        comma = JSONC_SPACE.match(self.masked, end).end()
        if self.masked[comma] == ",":
            text = self.text[:pos] + self.text[end:comma] + self.text[comma + 1:]
        else:
            text = self.text[:pos] + self.text[end:]
            if len(fields) > 1:
                previous = list(fields.values())[-2][2]
                comma = self.skip(previous)
                text = text[:comma] + text[comma + 1:]
        return ConfigText(text), raw

    def add_field(self, name, raw):
        if raw is None:
            return self
        start = self.skip(0) + 1
        field = json.dumps(name) + ": " + raw
        return ConfigText(self.text[:start] + "\n  " + field + ("," if self.data else "") + self.text[start:])

    def host_field(self, name, value, replace=None):
        """Insert or rename a host field, retaining surrounding JSONC."""
        start = self.members(self.skip(0))["host"][1]
        fields = self.members(start)
        if replace in fields:
            pos, first, last = fields[replace]
            _, end = self.decoder.raw_decode(self.clean, pos)
            return ConfigText(self.text[:pos] + json.dumps(name) + self.text[end:first]
                              + json.dumps(value) + self.text[last:])
        first, last, text = self.insert(start, 1, {name: json.dumps(value)}, fields)
        return ConfigText(self.text[:first] + text + self.text[last:])

    def complete_host(self, defaults, login):
        # Older host documents contain just the first four machine settings.
        # A saved folder map or list is authoritative, including an empty one.
        def fill(start, depth, template):
            fields = self.members(start)
            missing = {k: json.dumps(v, ensure_ascii=False, indent=2)
                       for k, v in template.items() if k not in fields}
            if missing:
                edits.append(self.insert(start, depth, missing, fields))
            if depth == 1:
                for key in ("sync", "logs"):
                    if key in fields and key in template:
                        fill(fields[key][1], depth + 1, template[key])

        edits = []
        root = self.members(self.skip(0))
        if "enabled" not in root:
            edits.append(self.insert(self.skip(0), 0, {"enabled": "true"}, root))
        fill(root["machine"][1], 1, defaults)
        # Older editors wrote null even for an existing login. Replace only
        # that token so comments and explicit key references survive.
        start = root["user"][1]
        fields = self.members(start)
        missing = {}
        for key, ref in login.items():
            if not key.endswith("-vault") or self.data["user"].get(key) is not None:
                continue
            if key not in fields:
                missing[key] = json.dumps(ref)
            elif ref is not None:
                _, value, end = fields[key]
                edits.append((value, end, json.dumps(ref)))
        if missing:
            edits.append(self.insert(start, 1, missing, fields))
        result = self.text
        for start, end, text in sorted(edits, reverse=True):
            result = result[:start] + text + result[end:]
        return ConfigText(result) if edits else self

    def module(self, path, offsets=None):
        _, start, end = (offsets or self.members(self.modules()))[path]
        return self.text[start:end].replace("\n    ", "\n")

    @staticmethod
    def defaults(node):
        return node[0] if isinstance(node, list) else {k: ConfigText.defaults(v) for k, v in node.items()}

    def module_view(self, path, schema, saved):
        """Annotate inherited values without turning them into overrides."""
        state = "Saved module" if saved else "New module. Write to add it"
        header = f"// {path} — {state}.\n"
        if schema:
            header += "// null uses main/host or the module default. Replace it to override.\n"
        else:
            header += "// This module only exposes enabled. It declares no editable options.\n"
        hints = set()
        edits = []

        def visit(start, tree, values):
            for key, (_, pos, end) in self.members(start).items():
                node, value = tree[key], values[key]
                if isinstance(node, dict):
                    visit(pos, node, value)
                    continue
                if value is not None and (value != {} or node[0] != {}):
                    continue
                default = node[0]
                doc = " ".join(node[1].split()) if len(node) > 1 else ""
                if default == {}:
                    doc = doc.partition(". ")[0]
                if value is None and key.endswith("-vault"):
                    doc = "Use a key- item name" + (". Default " + doc if doc else "")
                elif value is None and default is not None:
                    rendered = json.dumps(default, ensure_ascii=False)
                    doc = "Default " + rendered + (". " + doc if doc else "")
                elif value is None and doc:
                    doc = "Default " + doc
                if doc:
                    doc = doc.replace("*/", "* /")
                    hint = "/* " + (doc if len(doc) <= 120 else doc[:117] + "...") + " */"
                    if hint not in self.text:
                        hints.add(hint)
                        edits.append((end, " " + hint))

        visit(self.members(self.skip(0))["options"][1], schema, self.data["options"])
        text = self.text
        for pos, hint in reversed(edits):
            text = text[:pos] + hint + text[pos:]

        def clean(edited):
            # Match whole comment tokens only, never text inside JSON strings.
            edited = edited.replace(header, "", 1)
            if not hints:
                return edited
            chunks = []
            start = 0
            for match in JSONC_TOKEN.finditer(edited):
                if match[0] in hints:
                    chunks.append(edited[start:match.start()].removesuffix(" "))
                    start = match.end()
            return "".join(chunks) + edited[start:]

        return header + text, clean

    @staticmethod
    def insert(start, depth, fields, populated):
        pad = "  " * (depth + 1)
        entries = [json.dumps(k, ensure_ascii=False) + ": " + v for k, v in fields.items()]
        body = textwrap.indent(",\n".join(entries), pad)
        return start + 1, start + 1, "\n" + body + ("," if populated else "\n" + pad[2:])

    def replace_module(self, path, edited):
        pos = self.modules()
        entries = self.members(pos)
        # Keep comments before or after a standalone object with that module
        # when nesting it, including a final line comment without a newline.
        first = edited.skip(0)
        _, last = self.decoder.raw_decode(edited.clean, first)
        body = edited.text[first:last]
        comments = (edited.text[:first] + "\n" + edited.text[last:]).strip()
        if comments:
            body = "{\n" + textwrap.indent(comments, "  ") + "\n" + body[1:].lstrip("\r\n")
        if path in entries:
            _, start, end = entries[path]
            replacement = body.replace("\n", "\n    ")
        else:
            start, end, replacement = self.insert(pos, 1, {path: body}, entries)
        return ConfigText(self.text[:start] + replacement + self.text[end:])

    def reconcile(self, schemas):
        # A list marks an option leaf. Never edit the contents
        # of a list, free-form object, or another user-defined option value.
        edits = []

        def visit(start, depth, schema):
            fields = self.members(start)
            missing = {k: json.dumps(self.defaults(v), ensure_ascii=False, indent=2)
                       for k, v in schema.items() if k not in fields}
            if missing:
                edits.append(self.insert(start, depth, missing, fields))
            for key, (pos, value, end) in fields.items():
                if key not in schema:
                    # Retain retired settings and their comments for recovery.
                    # JSONC permits a trailing comma after the previous field.
                    comma = JSONC_SPACE.match(self.masked, end).end()
                    if self.masked[comma] == ",":
                        edits.append((comma, comma + 1, ""))
                    pad = "  " * (depth + 1)
                    old = textwrap.indent(self.text[pos:end], "// ")
                    edits.append((pos, end, "// Removed option\n" + pad + old + "\n" + pad))
                elif isinstance(schema[key], dict):
                    if self.clean[value] != "{":
                        raise Failure("An option became a group. Review the host with matrix config.")
                    visit(value, depth + 1, schema[key])

        for path, (_, spec, _) in self.members(self.modules()).items():
            if path in schemas:
                visit(self.members(spec)["options"][1], 3, schemas[path])
        result = self.text
        for start, end, replacement in sorted(edits, reverse=True):
            result = result[:start] + replacement + result[end:]
        return ConfigText(result) if edits else self
