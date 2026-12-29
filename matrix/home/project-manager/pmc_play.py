"""Read Google Play release status and submit a signed bundle for review."""

import hashlib
import json
from pathlib import Path
import re
import sys
from urllib.parse import quote

import requests


HOST = "https://androidpublisher.googleapis.com"
SCOPE = "https://www.googleapis.com/auth/androidpublisher"


class PlayError(Exception):
    pass


def service_account(key):
    """A dash selects the private pipe from the Matrix vault reader."""
    try:
        info = json.load(sys.stdin) if key == Path("-") else json.loads(key.read_text(encoding="utf-8"))
        if info["type"] != "service_account" or info["token_uri"] != "https://oauth2.googleapis.com/token":
            raise ValueError
        return info
    except (ValueError, KeyError, TypeError, OSError):
        source = "the key-playstore vault entry" if key == Path("-") else str(key)
        raise PlayError(f"Expected one Google Play service account JSON key in {source}.") from None


def connect(key):
    from google.auth.transport.requests import AuthorizedSession, Request
    from google.oauth2.service_account import Credentials

    info = service_account(key)
    try:
        credentials = Credentials.from_service_account_info(info, scopes=[SCOPE])
    except (ValueError, KeyError, TypeError):
        raise PlayError("Invalid Google Play service account. Import the complete JSON key from Google Cloud.") from None
    # Do this before a build so an invalid key cannot waste a build or a release.
    credentials.refresh(Request())
    return AuthorizedSession(credentials)


class Play:
    def __init__(self, session, package, track):
        if not re.fullmatch(r"[a-zA-Z]\w*(?:\.[a-zA-Z]\w*)+", package, re.ASCII):
            raise PlayError("A Google Play application ID is required.")
        if not track.strip() or "/" in track or track in {".", ".."}:
            raise PlayError("Set PMC_PLAY_TRACK to a Google Play track name.")
        self.session = session
        self.path = f"/androidpublisher/v3/applications/{package}"
        self.track = track
        self.track_path = "/tracks/" + quote(track, safe="")

    def request(self, method, suffix, *, upload=False, **kwargs):
        url = HOST + ("/upload" if upload else "") + self.path + suffix
        response = self.session.request(method, url, timeout=(15, 600 if upload else 60),
                                        allow_redirects=False, **kwargs)
        if not 200 <= response.status_code < 300:
            try:
                message = response.json()["error"]["message"]
            except (ValueError, KeyError, TypeError):
                message = "Check the application ID and Play Console permissions."
            raise PlayError(f"Google Play {method} {suffix} ({response.status_code}): {message}")
        return {} if response.status_code == 204 else response.json()

    def releases(self):
        # This read-only endpoint also reports submissions awaiting review.
        # Opening an edit just to read a track could invalidate another edit.
        return self.request("GET", self.track_path + "/releases").get("releases", [])

    def check(self, version=""):
        latest = {}
        for release in self.releases():
            if release.get("releaseLifecycleState") == "RELEASE_LIFECYCLE_STATE_IN_REVIEW":
                raise PlayError(f"Google Play already has an update in review on {self.track}.")
            if version and release.get("releaseName") in {version, f"v{version}"}:
                raise PlayError(f"Google Play already has release {version} on {self.track}. Use a new version.")
            for artifact in release.get("activeArtifacts", []):
                code = int(artifact["versionCode"])
                if code > latest.get("code", 0):
                    latest = {"code": code, "name": release.get("releaseName", "")}
        print(json.dumps(latest))

    def status(self, version=""):
        releases = self.releases()
        if version:
            releases = [r for r in releases if r.get("releaseName") in {version, f"v{version}"}]
        if not releases:
            print(f"{self.track}: no active releases")
        latest = 0
        for release in releases:
            state = release.get("releaseLifecycleState", "unknown")
            state = state.removeprefix("RELEASE_LIFECYCLE_STATE_").lower().replace("_", " ")
            active = [int(a["versionCode"]) for a in release.get("activeArtifacts", [])]
            latest = max([latest, *active])
            codes = ", ".join(map(str, active))
            print(f"{self.track}: {release.get('releaseName', '?')} ({codes or 'no artifacts'}) — {state}")
        if latest:
            # Play signs the APKs it distributes. This public certificate
            # is for reporting only and can differ from the upload key.
            try:
                generated = self.request("GET", f"/generatedApks/{latest}")
                certificates = {key["certificateSha256Hash"].replace(":", "").lower()
                                for key in generated.get("generatedApks", []) if key.get("certificateSha256Hash")}
            except (PlayError, requests.RequestException):
                certificates = set()
            valid = sorted(value for value in certificates if re.fullmatch("[0-9a-f]{64}", value))
            print(f"Play signing certificate ({latest}): {', '.join(valid) or 'unavailable'}")

    def publish(self, bundle, version, code, notes):
        if bundle.suffix != ".aab" or not bundle.is_file():
            raise PlayError("A signed Android App Bundle (.aab) is required.")
        release = {
            "name": version,
            "versionCodes": [str(code)],
            "status": "completed",
            "releaseNotes": [{"language": lang, "text": text} for lang, text in notes.items()],
        }
        edit_id = self.request("POST", "/edits", json={})["id"]
        edit = "/edits/" + quote(edit_id, safe="")
        try:
            with bundle.open("rb") as data:
                digest = hashlib.file_digest(data, "sha256").hexdigest()
                data.seek(0)
                uploaded = self.request("POST", edit + "/bundles", upload=True, data=data,
                                        params={"uploadType": "media"},
                                        headers={"Content-Type": "application/octet-stream"})
            if str(uploaded.get("versionCode")) != str(code) or uploaded.get("sha256", "").lower() != digest:
                raise PlayError("The uploaded bundle differs from this build.")
            self.request("PUT", edit + self.track_path, json={"track": self.track, "releases": [release]})
            self.request("POST", edit + ":validate")
            self.request("POST", edit + ":commit", params={
                "changesNotSentForReview": "false",
                "changesInReviewBehavior": "ERROR_IF_IN_REVIEW",
            })
        except BaseException:
            try:
                self.request("DELETE", edit)
            except Exception:
                print("Could not cancel the Play edit. Check pmc publish --status before retrying.", file=sys.stderr)
            raise
        print(f"Submitted {version} ({code}) to Google Play for review on {self.track}.")


def main(action, key, package="", track="production", *args):
    with connect(Path(key)) as session:
        play = Play(session, package, track)
        if action == "check":
            play.check(*args)
        elif action == "status":
            play.status(*args)
        elif action == "publish":
            bundle, version, code, release = args
            notes = json.loads(Path(release).read_text(encoding="utf-8"))["playstore"]
            play.publish(Path(bundle), version, code, notes)
        else:
            raise PlayError("Unknown Play action.")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except PlayError as error:
        sys.exit(str(error))
    except Exception as error:
        # Library exceptions can include credentials or HTTP headers.
        sys.exit(f"Google Play request failed ({type(error).__name__}). Check the service account and connection.")
