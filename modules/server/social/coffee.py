"""List messages from Buy Me a Coffee supporters and members.

The API is read-only and doesn't show replies, so these tasks are checked by hand.
"""

from datetime import datetime, timezone

PAGE = "https://studio.buymeacoffee.com/"


async def check(api, state):
    for path, kind, message in (("/supporters", "support", "support_note"),
                                ("/subscriptions", "subscription", "subscription_message")):
        page = 1
        while True:
            data = await api.get(path, page=page, **({"status": "all"} if kind == "subscription" else {}))
            rows = data.get("data") or []
            recent = False
            for row in rows:
                created = datetime.fromisoformat(row[kind + "_created_on"])
                # The API omits the time zone. Recover messages back to installation,
                # even if the live checks or the token were added later.
                if created.replace(tzinfo=created.tzinfo or timezone.utc).timestamp() < state.start:
                    continue
                recent = True
                note = " ".join((row.get(message) or "").split())
                if note:
                    name = row.get("supporter_name") or row.get("payer_name") or "Someone"
                    state.record(f"buymeacoffee/{kind}/{row[kind + '_id']}", 1, 0, False,
                                 f"Buy Me a Coffee · {name} · {note}", PAGE)
            # The newest come first.
            if not recent or page >= int(data.get("last_page") or 1):
                break
            page += 1
