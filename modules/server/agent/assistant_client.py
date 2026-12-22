"""Room, voice and terminal clients of the same private OpenShell worker."""

import aiohttp

from llm_client import LimitReached, LLMError, retry_after_seconds


class ShellClient:
    def __init__(self, path, timeout):
        self.path = path
        self.timeout = timeout

    async def request(self, action, conversation, text=""):
        connector = aiohttp.UnixConnector(path=self.path)
        async with aiohttp.ClientSession(connector=connector) as session:
            try:
                async with session.post(
                    f"http://localhost/{action}", allow_redirects=False,
                    json={"conversation": conversation, "text": text},
                    timeout=aiohttp.ClientTimeout(total=self.timeout),
                ) as response:
                    if response.status == 429:
                        raise LimitReached("Claude limit reached", retry_after_seconds(response.headers))
                    if response.status != 200:
                        raise LLMError("Assistant stopped. Check earlier actions before repeating them.")
                    return (await response.json())["answer"]
            except aiohttp.ClientError as error:
                raise LLMError("Cannot reach the assistant shell. Check its status on the server.") from error

    async def ask(self, conversation, text):
        return await self.request("ask", conversation, text)

    async def reset(self, conversation):
        return await self.request("reset", conversation)
