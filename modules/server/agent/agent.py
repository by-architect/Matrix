#!/usr/bin/env python3
"""The agent: a Claude model through CLIProxyAPI, with the agent tools.

The assistant room and the voice service both ask it. One question goes in;
the model either answers or calls tools from agent-tools (an MCP server:
calendar, tasks, chats, mail, GitHub, music, the web, files), whose answers go
back to it, until it answers in words. Claude makes real tool calls, so there
is nothing to parse out of its text.

Each conversation (a Matrix room, a phone) is a file of its own: the last
`historyTurns` exchanges. The newest `fullTurns` keep their tool calls and
results, so "reply to that one" still finds the message id a tool returned;
older ones keep only what was asked and what was answered, so a long chat does
not make every new question cost more.

When the subscription's limit is reached, nothing waits: LimitReached reaches
the caller, which tells the person (and when the limit resets). The turn that
was cut short is not kept, so asking again later starts it over.
"""

import asyncio
import hashlib
import itertools
import json
import logging
import os
import re
import time

import aiohttp

from llm_client import LimitReached, LLMError, complete, retry_after_seconds

log = logging.getLogger("agent")

THINKING = re.compile(r"<think>.*?</think>", re.S)
# A tool's answer as the model sees it now, and as it is kept in older turns.
MAX_TOOL_CHARS = 40000
MAX_KEPT_TOOL_CHARS = 4000
PROTOCOL = "2025-06-18"

__all__ = ["Agent", "connect", "LimitReached", "LLMError"]


class AskUser(Exception):
    """No more actions this turn, even if the model sent several together."""


def connect(session, config, state_dir):
    if config.get("shellSocket"):
        from assistant_client import ShellClient
        return ShellClient(config["shellSocket"], config["httpTimeout"])
    return Agent(session, config, state_dir)


def text_of(content):
    """A message's text, whether it came as a string or as content blocks."""
    if isinstance(content, list):
        content = "".join(part.get("text", "") for part in content if isinstance(part, dict))
    content = THINKING.sub("", content or "").strip()
    if "</think>" in content:
        content = content.rsplit("</think>", 1)[1].strip()
    return content


def clipped(text, limit):
    return text if len(text) <= limit else text[:limit] + f"\n… ({len(text) - limit} more characters cut)"


def read_token(config):
    """agent-tools' token: systemd's copy (LoadCredential), else the file itself."""
    paths = []
    if os.environ.get("CREDENTIALS_DIRECTORY") and config.get("mcpTokenCredential"):
        paths.append(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], config["mcpTokenCredential"]))
    if config.get("mcpTokenFile"):
        paths.append(config["mcpTokenFile"])
    for path in paths:
        try:
            with open(path, encoding="utf-8") as handle:
                token = handle.read().strip()
        except OSError:
            continue
        if token:
            return token
    raise SystemExit("cannot read agent-tools' token (" + ", ".join(paths) + ")")


class Agent:
    def __init__(self, session, config, state_dir, *, command=None):
        self.session = session
        self.config = config
        self.state_dir = state_dir
        # Only the in-sandbox worker supplies the command runner and uses
        # a private Unix connector in place of bearer credentials.
        self.command = command
        self.token = None if command else read_token(config)
        self.ids = itertools.count(1)
        self.tool_list = None
        self.tool_list_at = 0.0
        self.instructions = ""
        os.makedirs(state_dir, exist_ok=True)

    # -- the tools (MCP: JSON-RPC in a POST, agent-tools' bearer token) -----

    async def rpc(self, method, params=None, timeout=60):
        body = {"jsonrpc": "2.0", "id": next(self.ids), "method": method, "params": params or {}}
        try:
            async with self.session.post(
                self.config["mcpUrl"], json=body,
                headers={"Authorization": f"Bearer {self.token}"} if self.token else {},
                allow_redirects=False,
                timeout=aiohttp.ClientTimeout(total=timeout),
            ) as response:
                raw = await response.text()
                if response.status != 200:
                    raise LLMError(f"agent-tools answered {response.status}: {raw.strip()[:200]}")
        except aiohttp.ClientError as error:
            raise LLMError(f"cannot reach agent-tools: {error}")
        data = json.loads(raw)
        if data.get("error"):
            raise LLMError(f"agent-tools: {data['error'].get('message', data['error'])}")
        return data.get("result") or {}

    async def tools(self):
        """The tools as the model is offered them; listed again every ten minutes."""
        if self.tool_list is None or time.monotonic() - self.tool_list_at > 600:
            started = await self.rpc("initialize", {
                "protocolVersion": PROTOCOL, "capabilities": {},
                "clientInfo": {"name": "matrix-agent", "version": "1.0.0"}})
            self.instructions = started.get("instructions") or ""
            listed = await self.rpc("tools/list")
            self.tool_list = [{
                "type": "function",
                "function": {
                    "name": tool["name"],
                    "description": tool.get("description") or "",
                    "parameters": tool.get("inputSchema") or {"type": "object", "properties": {}},
                },
            } for tool in listed.get("tools") or []]
            if self.command:
                self.tool_list.append({"type": "function", "function": {
                    "name": "shell",
                    "description": "Run a command inside the assistant OpenShell sandbox. "
                                   "Use one array element per argument. No shell expansion.",
                    "parameters": {"type": "object", "required": ["argv"], "properties": {
                        "argv": {"type": "array", "items": {"type": "string"}, "minItems": 1}}},
                }})
            self.tool_list_at = time.monotonic()
            log.info("%d tools from agent-tools", len(self.tool_list))
        return self.tool_list

    async def call_tool(self, name, arguments):
        """One tool call's answer as text; a failure is an answer too, for the model to read."""
        try:
            parsed = json.loads(arguments or "{}")
        except ValueError:
            return f"ERROR: the arguments were not valid JSON: {arguments[:200]}"
        if not isinstance(parsed, dict):
            return "ERROR: expected a JSON object."
        if name == "shell" and self.command:
            return await self.command(parsed.get("argv"))
        started = time.monotonic()
        try:
            result = await self.rpc("tools/call", {"name": name, "arguments": parsed},
                                    timeout=self.config.get("toolTimeout", 600))
        except (LLMError, asyncio.TimeoutError) as error:
            log.warning("tool %s failed: %s", name, error)
            raise AskUser(f"No result from {name}. Check for changes before repeating it.") from error
        text = "\n".join(part.get("text", "") for part in result.get("content") or []
                         if isinstance(part, dict) and part.get("type") == "text")
        meta = result.get("_meta") or {}
        if "matrix/limit" in meta:
            delay = retry_after_seconds({"Retry-After": meta["matrix/limit"]})
            raise LimitReached(text, delay)
        if meta.get("matrix/ask"):
            raise AskUser(text)
        log.info("tool %s %s in %.1fs", name, "FAIL" if result.get("isError") else "ok",
                 time.monotonic() - started)
        return ("ERROR: " + text) if result.get("isError") else text

    # -- conversations -------------------------------------------------------

    def path(self, conversation):
        if self.command:
            # Distinct room IDs can differ only by punctuation or beyond
            # the filename length limit. Never share their histories.
            name = hashlib.sha256(conversation.encode()).hexdigest()
            return os.path.join(self.state_dir, name + ".json")
        name = re.sub(r"[^A-Za-z0-9_.-]", "_", conversation)[:120]
        return os.path.join(self.state_dir, name + ".json")

    def load(self, conversation):
        try:
            with open(self.path(conversation), encoding="utf-8") as handle:
                turns = json.load(handle)
            return turns if isinstance(turns, list) else []
        except (OSError, ValueError):
            return []

    def save(self, conversation, turns):
        path = self.path(conversation)
        temporary = path + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(turns[-self.config.get("historyTurns", 12):], handle, ensure_ascii=False)
        os.replace(temporary, path)

    async def reset(self, conversation):
        try:
            os.remove(self.path(conversation))
        except FileNotFoundError:
            pass

    def history(self, turns):
        """Earlier turns as messages: the newest in full, older ones as question and answer."""
        full = self.config.get("fullTurns", 3)
        messages = []
        for index, turn in enumerate(turns):
            if not turn:
                continue
            if index >= len(turns) - full:
                for message in turn:
                    if message.get("role") == "tool":
                        message = dict(message, content=clipped(message.get("content") or "",
                                                                MAX_KEPT_TOOL_CHARS))
                    messages.append(message)
            else:
                messages.append(turn[0])
                messages.append({"role": "assistant", "content": turn[-1].get("content") or ""})
        return messages

    def system_prompt(self):
        if "promptFile" in self.config:
            with open(self.config["promptFile"], encoding="utf-8") as file:
                prompt = file.read()
        else:
            prompt = self.config["prompt"]
        prompt = prompt.replace("{datetime}", time.strftime("%A %d %B %Y, %H:%M"))
        if self.instructions:
            prompt += "\n\nAbout the tools:\n" + self.instructions
        return prompt

    # -- asking ----------------------------------------------------------------

    async def ask(self, conversation, text):
        """The model's answer to text, in that conversation; raises LimitReached and LLMError."""
        tools = await self.tools()
        turns = self.load(conversation)
        turn = [{"role": "user", "content": text}]
        steps = self.config.get("maxSteps", 16)
        prompt = self.system_prompt()
        ask_user = False
        for step in range(steps):
            payload = {
                "model": self.config["model"],
                "messages": [{"role": "system", "content": prompt}]
                + self.history(turns) + turn,
                "max_tokens": self.config.get("maxTokens", 32000),
                "stream": False,
            }
            if tools:
                payload["tools"] = tools
                # The last round answers with what it has, instead of one more call.
                payload["tool_choice"] = "none" if ask_user or step == steps - 1 else "auto"
            reply = await complete(self.session, self.config, payload)
            choice = (reply.get("choices") or [{}])[0]
            message = choice.get("message") or {}
            calls = message.get("tool_calls") or []
            words = text_of(message.get("content"))
            if not calls:
                answer = words or "(the model finished without saying anything)"
                if choice.get("finish_reason") == "length":
                    answer += "\n… (the answer was cut off here)"
                turn.append({"role": "assistant", "content": answer})
                self.save(conversation, turns + [turn])
                return answer
            if payload.get("tool_choice") != "auto":
                raise LLMError("The model requested another action when only an answer was allowed.")
            turn.append({"role": "assistant", "content": words or None, "tool_calls": calls})
            for call in calls:
                function = call.get("function") or {}
                if ask_user:
                    result = "Skipped pending clarification."
                else:
                    try:
                        result = await self.call_tool(function.get("name") or "", function.get("arguments"))
                    except AskUser as question:
                        ask_user = True
                        result = f"Ask the user to choose before continuing. {question}"
                turn.append({"role": "tool", "tool_call_id": call.get("id"),
                             "content": clipped(result, MAX_TOOL_CHARS)})
        # Unreachable while the last round forbids tool calls; kept as a stop.
        answer = "(the model kept calling tools without answering; ask again, or for less at once)"
        turn.append({"role": "assistant", "content": answer})
        self.save(conversation, turns + [turn])
        return answer
