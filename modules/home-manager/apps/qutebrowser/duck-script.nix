# qute-duck — new private Duck Addresses (@duck.com) from qutebrowser.
#
# Returns the program text; default.nix builds it with writePython3Bin, which
# runs flake8 over it at build time. Written without the two sequences a Nix
# '' string treats specially, so nothing here is escaped.
#
# accountFile: the vault's Duck account as JSON { user, key } ("" when the
#   vault has none). vaultItem: the vault item `qute-duck login` writes the
#   token into, with nx-vault. fillJs: the file page-fill.nix's script is
#   written to, which types the address into the focused field for the runner.
{ accountFile, vaultItem, fillJs }:

''
"""qute-duck: new private Duck Addresses (@duck.com) from qutebrowser.

DuckDuckGo Email Protection has no browser extension for qutebrowser, so this
does what the extension's "Generate Private Duck Address" button does.

  qute-duck          as a qutebrowser userscript (Alt+Shift+e): makes a new
                     address, copies it, and types it into the focused field
                     when called from insert mode (qute-duck insert)
  qute-duck runner   the same from the runner (Alt+Enter, New Duck Address):
                     copies it, and types it into the focused field if one is
  qute-duck new      prints a new address
  qute-duck login    signs in with the one-time passphrase Duck emails and
                     puts the token it gets into the vault (nx-vault set);
                     Duck accounts have no password

The token comes from the vault (the ${vaultItem} item), else from the copy
the last `qute-duck login` saved on this machine.
"""

import base64
import json
import os
import pathlib
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

API = "https://quack.duckduckgo.com/api"
VAULT_ACCOUNT = "${accountFile}"
VAULT_ITEM = "${vaultItem}"
FILL_JS = "${fillJs}"
# Duck's sign-in answers a browser; the tools that work all send one.
USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"
LOGIN_HINT = "run qute-duck login in a terminal"
TOKEN_REJECTED = "Duck did not accept the token: " + LOGIN_HINT


class DuckError(Exception):
    pass


def local_account():
    data = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    return pathlib.Path(data) / "qute-duck" / "account.json"


def load_account():
    for path in (VAULT_ACCOUNT, local_account()):
        if path and os.path.exists(path):
            with open(path) as f:
                account = json.load(f)
            if account.get("key"):
                return account
    raise DuckError("no Duck account yet: " + LOGIN_HINT)


def call(method, path, token=None, query=None, rejected=TOKEN_REJECTED):
    url = API + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(url, method=method, headers={"User-Agent": USER_AGENT})
    if method == "POST":
        request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.load(response)
    except urllib.error.HTTPError as e:
        if e.code == 401:
            raise DuckError(rejected)
        if e.code == 429:
            raise DuckError("Duck says too many requests: wait a minute and try again")
        raise DuckError(f"Duck answered {e.code} {e.reason} for {path}")
    except urllib.error.URLError as e:
        raise DuckError(f"cannot reach Duck: {e.reason}")


def new_address():
    answer = call("POST", "/email/addresses", token=load_account()["key"])
    if not answer.get("address"):
        raise DuckError(f"Duck gave no address: {answer}")
    return answer["address"] + "@duck.com"


def save(path, account):
    path = pathlib.Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(account, indent=2) + "\n")
    path.chmod(0o600)


def login():
    user = input("Your Duck Address (or the part before @duck.com): ").strip()
    user = user.removesuffix("@duck.com")
    call("GET", "/auth/loginlink", query={"user": user})
    print("Duck emailed a one-time passphrase to the inbox your Duck Address forwards to.")
    # Duck takes the words with spaces (sent as +), not the dashes of the
    # email's link, so either is turned into spaces.
    passphrase = " ".join(input("Passphrase: ").replace("-", " ").split())
    auth = call("GET", "/auth/login", query={"user": user, "otp": passphrase}, rejected=(
        "Duck did not accept the passphrase. It works once and only for a few "
        "minutes: run qute-duck login again and use the newest email"
    ))
    if not auth.get("token"):
        raise DuckError(f"Duck did not sign you in: {auth}")
    dashboard = call("GET", "/email/dashboard", token=auth["token"], rejected=(
        "Duck signed you in but would not hand over the token: run qute-duck login again"
    ))
    token = dashboard.get("user", {}).get("access_token")
    if not token:
        raise DuckError("Duck's dashboard gave no token")
    save(local_account(), {"user": user, "key": token})
    print(f"Saved on this machine: {local_account()} (qute-duck works now)")
    to_vault(user + "@duck.com", token)


def to_vault(address, token):
    """The token and address into the vault item, so every build has them."""
    writes = [
        (["key", "--expire", "never"], token),
        (["user", "--text"], address),
    ]
    try:
        for args, value in writes:
            subprocess.run(["nx-vault", "set", VAULT_ITEM] + args, input=value + "\n",
                           text=True, check=True)
    except (OSError, subprocess.CalledProcessError):
        print(f"Could not write it into the vault: run matrix vault set {VAULT_ITEM} key, and paste the token")
        print(f"from {local_account()}; the next rebuild then takes it from the vault.")
        return
    print(f"In the vault as {VAULT_ITEM}; the next rebuild takes it from there.")


def qute(*commands):
    with open(os.environ["QUTE_FIFO"], "w") as fifo:
        for command in commands:
            fifo.write(command + "\n")


def userscript(mode):
    try:
        address = new_address()
    except DuckError as e:
        qute(f"message-error {json.dumps('Duck: ' + str(e), ensure_ascii=False)}")
        return
    commands = [f"yank --quiet inline {address}",
                f"message-info {json.dumps('New Duck Address, copied: ' + address, ensure_ascii=False)}"]
    if mode == "insert":
        commands.append(f"insert-text {address}")
    elif mode == "runner":
        # page-fill types it into the focused field, or says no field is.
        typed = base64.b64encode(address.encode()).decode()
        commands += [f"jseval --quiet --file {FILL_JS}", f'jseval matrixType("{typed}", "Duck Address")']
    qute(*commands)


def main():
    args = sys.argv[1:]
    if "QUTE_FIFO" in os.environ and args in ([], ["insert"], ["runner"]):
        userscript(args[0] if args else "copy")
        return 0
    try:
        if args == ["new"]:
            print(new_address())
        elif args == ["login"]:
            login()
        else:
            print(__doc__.strip())
            return 0 if args in ([], ["-h"], ["--help"]) else 2
    except DuckError as e:
        print(f"qute-duck: {e}", file=sys.stderr)
        return 1
    except (KeyboardInterrupt, EOFError):
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
