"""Paths exposed by the assistant's device and Nextcloud file tools."""

import re


PRIVATE = {
    "android", "appdata", "app-secrets.json", "credentials", "credentials.json",
    "secrets", "key.properties", "local.properties", "authorized_keys", "known_hosts",
    "seraph", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "adbkey", "ssh", "vault",
    "auth.json", "rclone.conf", "service-account.json", "google-services.json",
}
KEY_SUFFIXES = (".key", ".pem", ".p12", ".pfx", ".kdbx", ".jks", ".keystore", ".adb_key", "-adbkey")
SENSITIVE = re.compile(r"(^|[._ -])(passwords?|passphrases?|tokens?|secrets?|credentials?|"
                       r"(private|api|adb)[-_ ]?key|id_(rsa|dsa|ed25519|ecdsa))([._ -]|$)")


def user_path(parts):
    """Check every component, including parents when listing a folder."""
    previous = ""
    for part in parts:
        name = part.casefold()
        if (not part or part.startswith(".") or not part.isprintable() or "/" in part or "\\" in part
                or name in PRIVATE or name.endswith(KEY_SUFFIXES) or SENSITIVE.search(name)
                or (previous == "storage" and name == "data")):
            return False
        previous = name
    return True
