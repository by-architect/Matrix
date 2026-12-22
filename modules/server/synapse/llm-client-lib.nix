# llm-client-lib — shared Python code for asking an AI model.
#
# Speaks OpenAI-style chat completions, which CLIProxyAPI (the Claude
# subscription, modules/server/cliproxyapi) accepts. Used by room-analyzer,
# oracle and the assistant's agent. When the subscription's limit is reached it
# waits for the reset and asks again (a queue), unless the caller asks to be
# told instead (the assistant, which says so in its room).
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "llm_client.py" ''
#!/usr/bin/env python3
"""One way to ask a model.

Every module here that asks an LLM anything goes through this, in one dialect:
OpenAI chat completions, against CLIProxyAPI on this machine --

  CLIProxyAPI   http://127.0.0.1:<port>/v1/chat/completions
                model = a Claude model: claude-haiku-5-5, claude-sonnet-5-5, ...
                "<model>(xhigh)" runs it at that thinking effort

-- so moving a module to another model is a name, not a rewrite.

The limit. The Claude subscription has usage windows; when one is used up,
CLIProxyAPI answers 429 with Retry-After: the seconds until it resets. What
happens then is the caller's choice (cfg["waitOnLimit"], on by default):

  waiting   (room-analyzer, oracle) sleep until the reset and ask again, as
            often as it takes. A caller that handles one thing at a time thus
            queues the rest behind it, in order, until the limit is back.
  telling   (the assistant) raise LimitReached at once, with the reset time,
            so a person who is waiting for an answer hears why there is none.
"""

import asyncio
import email.utils
import json
import logging
import random
import time

import aiohttp

log = logging.getLogger("llm_client")

# A 429 without Retry-After (a short per-minute limit, not the subscription's):
# how long to wait before asking again.
DEFAULT_RETRY_SECONDS = 60
# Waits are re-checked at least this often, so a reset that comes early (the
# limit raised, a window reset by hand) is not slept through.
MAX_SLEEP_SECONDS = 15 * 60


class LLMError(RuntimeError):
    """The server refused, phrased for a log rather than a stack trace."""


class LimitReached(LLMError):
    """The subscription's limit is used up until reset_at (a Unix time)."""

    def __init__(self, message, retry_after):
        super().__init__(message)
        self.retry_after = max(0, int(retry_after))
        self.reset_at = time.time() + self.retry_after

    def reset_text(self):
        """The reset as a local clock time ("18:40"), or the day too when it is not today."""
        reset = time.localtime(self.reset_at)
        if time.strftime("%Y-%m-%d", reset) == time.strftime("%Y-%m-%d"):
            return time.strftime("%H:%M", reset)
        return time.strftime("%d.%m %H:%M", reset)


def retry_after_seconds(headers):
    """Retry-After as seconds: a number, or an HTTP date. None when absent or unreadable."""
    value = (headers.get("Retry-After") or "").strip()
    if not value:
        return None
    if value.isdigit():
        return int(value)
    try:
        when = email.utils.parsedate_to_datetime(value)
    except (TypeError, ValueError):
        return None
    return max(0, int(when.timestamp() - time.time()))


def messages_for(system, user, history=None):
    """The usual shape: a system prompt, some history, then the question."""
    messages = []
    if system:
        messages.append({"role": "system", "content": system})
    messages.extend(history or [])
    messages.append({"role": "user", "content": user})
    return messages


def content_of(payload):
    """The answer out of a chat completion, whichever way it is wrapped.

    A string is the ordinary case. A list of content blocks is what some
    proxies return instead, and one that is dropped reads as the model having
    answered nothing at all.
    """
    choices = payload.get("choices") or []
    if not choices:
        return ""

    message = choices[0].get("message") or {}
    content = message.get("content")

    if isinstance(content, list):
        return "".join(
            part.get("text", "") for part in content if isinstance(part, dict)
        )
    return content or ""


async def complete(session, cfg, payload):
    """One chat completion request with payload as given; the parsed reply.

    Raises LimitReached on a 429 (the caller decides whether to wait), and
    LLMError on anything else that is not a 200.
    """
    headers = {"Content-Type": "application/json"}
    if cfg.get("apiKey"):
        headers["Authorization"] = "Bearer " + cfg["apiKey"]

    try:
        async with session.post(
            cfg["endpoint"], json=payload, headers=headers,
            timeout=aiohttp.ClientTimeout(total=cfg["httpTimeout"]),
        ) as response:
            body = await response.text()
            if response.status == 429:
                wait = retry_after_seconds(response.headers)
                raise LimitReached(
                    f"{cfg['endpoint']} -> 429 {body.strip()[:300]}",
                    DEFAULT_RETRY_SECONDS if wait is None else wait,
                )
            if response.status != 200:
                # The body, not just the code: it names the model or key that
                # was wrong, which is the whole diagnosis and is lost if only
                # the status is logged.
                raise LLMError(
                    f"{cfg['endpoint']} -> {response.status} "
                    f"{body.strip()[:300] or response.reason}"
                )
            return json.loads(body)
    except aiohttp.ClientError as error:
        raise LLMError(f"{cfg['endpoint']}: {error.__class__.__name__}: {error}")


async def wait_out(limit):
    """Sleeps until the limit's reset, a little after it (callers queued on it do not all ask at once)."""
    remaining = limit.reset_at - time.time()
    log.warning("The model's limit is reached; waiting until %s to ask again (%s)",
                limit.reset_text(), str(limit)[:200])
    while remaining > 0:
        await asyncio.sleep(min(remaining, MAX_SLEEP_SECONDS))
        remaining = limit.reset_at - time.time()
    await asyncio.sleep(random.uniform(1, 10))


async def complete_queued(session, cfg, payload):
    """complete(), waiting out the limit as often as it takes unless cfg["waitOnLimit"] is off."""
    while True:
        try:
            return await complete(session, cfg, payload)
        except LimitReached as limit:
            if not cfg.get("waitOnLimit", True):
                raise
            await wait_out(limit)


async def ask(session, cfg, messages):
    """One completion; its text. Waits out the limit, or raises LimitReached (see above)."""
    payload = {
        "model": cfg["model"],
        "messages": messages,
        "stream": False,
    }
    # Omitted rather than defaulted: the model's own default is the right one,
    # and with thinking on CLIProxyAPI drops a temperature it cannot use.
    if cfg.get("temperature") is not None:
        payload["temperature"] = cfg["temperature"]
    if cfg.get("maxTokens"):
        payload["max_tokens"] = cfg["maxTokens"]
    return content_of(await complete_queued(session, cfg, payload))


async def ask_once(session, cfg, system, user):
    """A single question with no history, which is what most callers want."""
    return (await ask(session, cfg, messages_for(system, user))).strip()
''
