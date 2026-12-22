#!/usr/bin/env python3
"""Talk to the agent: a recording in, the agent's answer spoken back.

The phone app (the stripped-down Dicio) records what was said and posts it
here. Everything that understands or produces speech runs on this machine:

  1. faster-whisper turns the recording into text. Only the configured
     languages count (Turkish and English by default): Whisper sometimes
     takes a short Turkish sentence for Azerbaijani, so when it guesses a
     language outside the list, the most likely one inside it is used.
  2. The text goes to the agent (agent.py: Claude through CLIProxyAPI) --
     the same one the Matrix assistant room uses, with every agent tool --
     with a note to answer in a few short spoken sentences in that language.
     When the Claude subscription's limit is used up, the answer is that the
     limit is reached and when it resets.
  3. Piper speaks the answer with the voice for that language.

One JSON answer carries all three: what was heard, what the agent said, and
the audio (base64 WAV). /v1/transcribe does the first step alone, for the
agent tools, which read voice messages from chats with it. Things that went wrong in a way a person should
hear -- nothing was heard, the agent failed, the limit is reached -- come back the same way, with
the problem spoken, so the phone always has something to play.

Who may ask: callers from the configured tailnet addresses, which WireGuard
has already authenticated, and with the token when one is set.
"""

import argparse
import asyncio
import base64
import hmac
import io
import json
import logging
import os
import re
import tempfile
import threading
import time

import aiohttp
from aiohttp import web

from agent import connect, LimitReached

log = logging.getLogger("voice")

THINKING = re.compile(r"<think>.*?</think>", re.S)

LANGUAGE_NAMES = {"tr": "Turkish", "en": "English", "de": "German", "fr": "French",
                  "es": "Spanish", "ru": "Russian", "ar": "Arabic"}

# What is said when something goes wrong, in the language that was spoken.
PHRASES = {
    "nothing_heard": {"tr": "Seni duyamadım, tekrar söyler misin?",
                      "en": "I did not hear anything. Could you say that again?"},
    "agent_failed": {"tr": "Şu anda cevap veremiyorum, bir sorun oluştu.",
                     "en": "I cannot answer right now; something went wrong."},
    "limit_reached": {"tr": "Kullanım sınırı saat {time} itibarıyla yenilenecek. Durdum. Önceki işlemleri kontrol et.",
                      "en": "Limit reached until {time}. I stopped. Check earlier actions before repeating them."},
    "limit_unknown": {"tr": "Kullanım sınırına ulaşıldı. Durdum. Önceki işlemleri kontrol et.",
                      "en": "Limit reached. I stopped. Check earlier actions before repeating them."},
    "link": {"tr": "bir bağlantı", "en": "a link"},
    "more_on_screen": {"tr": "Devamı ekranda.", "en": "The rest is on the screen."},
}


def phrase(key, language):
    table = PHRASES[key]
    return table.get(language) or table["en"]


TURKISH_LETTERS = re.compile(r"[çğıöşüÇĞİÖŞÜ]")
ENGLISH_WORDS = re.compile(r"\b(the|is|are|was|what|whats|my|me|on|of|to|in|and|please|how|who|"
                           r"where|when|play|send|show|tell|turn|open|any|do|does|can|did)\b", re.I)


def guess_language(text, allowed):
    """Turkish or English for typed text, which has no recording to tell.

    The first configured language unless the text plainly reads as English:
    Turkish typed without its own letters ("son maili oku") still has no
    English words in it.
    """
    first = allowed[0] if allowed else "en"
    if "tr" in allowed and TURKISH_LETTERS.search(text):
        return "tr"
    if "en" in allowed and ENGLISH_WORDS.search(text):
        return "en"
    return first


# ---------------------------------------------------------------------------
# Speech to text
# ---------------------------------------------------------------------------


class SpeechToText:
    """faster-whisper, loaded once (in the background, it may download)."""

    def __init__(self, config):
        self.config = config
        self.model = None
        self.problem = "the speech model is still loading"
        self.lock = threading.Lock()
        threading.Thread(target=self._load, daemon=True).start()

    def _load(self):
        try:
            from faster_whisper import WhisperModel
            started = time.monotonic()
            self.model = WhisperModel(
                self.config["model"],
                device=self.config.get("device", "cpu"),
                compute_type=self.config.get("computeType", "int8"),
                download_root=self.config["modelDir"],
                cpu_threads=self.config.get("cpuThreads", 0),
            )
            self.problem = ""
            log.info("speech model %s ready in %.0fs", self.config["model"], time.monotonic() - started)
        except Exception as error:  # noqa: BLE001 -- reported on every request
            self.problem = f"the speech model could not load: {error}"
            log.exception("loading the speech model failed")

    def transcribe(self, audio, hint=None):
        """(text, language) from audio bytes in any format ffmpeg/PyAV reads."""
        if self.model is None:
            raise RuntimeError(self.problem)
        allowed = self.config.get("languages") or []
        options = {
            "beam_size": self.config.get("beamSize", 5),
            "vad_filter": True,
            "condition_on_previous_text": False,
            "initial_prompt": self.config.get("prompt") or None,
        }
        with self.lock:
            language = hint if hint and hint != "auto" else None
            segments, info = self.model.transcribe(io.BytesIO(audio), language=language, **options)
            if language is None and allowed and info.language not in allowed:
                probabilities = dict(info.all_language_probs or [])
                language = max(allowed, key=lambda code: probabilities.get(code, 0.0))
                log.info("heard %s (%.2f); using %s instead", info.language,
                         info.language_probability, language)
                segments, info = self.model.transcribe(io.BytesIO(audio), language=language, **options)
            text = " ".join(segment.text.strip() for segment in segments).strip()
            return text, info.language


# ---------------------------------------------------------------------------
# Text to speech
# ---------------------------------------------------------------------------


class TextToSpeech:
    """Piper, one process per answer (a voice loads in well under a second)."""

    def __init__(self, config):
        self.voices = config["voices"]           # language -> path of the .onnx
        self.length_scale = config.get("lengthScale")
        self.max_chars = config.get("maxSpokenChars", 700)

    def voice_for(self, language):
        return self.voices.get(language) or self.voices.get("en") or next(iter(self.voices.values()))

    async def speak(self, text, language, audio_format="wav"):
        """Audio bytes and their media type."""
        with tempfile.TemporaryDirectory(prefix="voice-") as folder:
            wav = os.path.join(folder, "answer.wav")
            command = ["piper", "-m", self.voice_for(language), "-f", wav, "--sentence-silence", "0.15"]
            if self.length_scale:
                command += ["--length-scale", str(self.length_scale)]
            process = await asyncio.create_subprocess_exec(
                *command, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
            # One line per sentence: piper reads its text line by line.
            _, err = await asyncio.wait_for(process.communicate(text.encode()), 120)
            if process.returncode != 0 or not os.path.exists(wav):
                raise RuntimeError(f"piper failed: {err.decode(errors='replace')[-300:]}")
            if audio_format == "wav":
                with open(wav, "rb") as handle:
                    return handle.read(), "audio/wav"
            target = os.path.join(folder, "answer.out")
            codec = {"ogg": ["-c:a", "libopus", "-b:a", "32k", "-f", "ogg"],
                     "mp3": ["-c:a", "libmp3lame", "-b:a", "64k", "-f", "mp3"]}[audio_format]
            process = await asyncio.create_subprocess_exec(
                "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", wav, *codec, target,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
            _, err = await asyncio.wait_for(process.communicate(), 60)
            if process.returncode != 0:
                raise RuntimeError(f"ffmpeg failed: {err.decode(errors='replace')[-300:]}")
            with open(target, "rb") as handle:
                return handle.read(), {"ogg": "audio/ogg", "mp3": "audio/mpeg"}[audio_format]


def speakable(text, language, max_chars):
    """An answer written for a screen, made fit to be read aloud."""
    text = THINKING.sub("", text)
    text = re.sub(r"```.*?```", " ", text, flags=re.S)
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)              # [label](url) -> label
    text = re.sub(r"https?://\S+", phrase("link", language), text)
    text = re.sub(r"\bid=\S+", "", text)                                # tool ids
    text = re.sub(r"^\s*(?:[-*•]|\d+[.)])\s+", "", text, flags=re.M)    # list markers
    text = re.sub(r"[*_`#>|]+", "", text)
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    text = " ".join(line if line[-1] in ".!?:;…" else line + "." for line in lines)
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > max_chars:
        cut = text[:max_chars]
        end = max(cut.rfind(". "), cut.rfind("! "), cut.rfind("? "))
        text = (cut[:end + 1] if end > max_chars // 3 else cut.rstrip() + "…") + " " + \
            phrase("more_on_screen", language)
    # Piper reads line by line; a sentence per line keeps its pauses natural.
    return re.sub(r"(?<=[.!?])\s+", "\n", text)


# ---------------------------------------------------------------------------
# The agent
# ---------------------------------------------------------------------------


async def ask_agent(agent, session_id, text, language):
    name = LANGUAGE_NAMES.get(language, language)
    spoken = (f"[Spoken request: answer in {name}, in one to three short sentences meant to be "
              "read aloud. No lists, no markdown, no ids or links.]")
    return await agent.ask(session_id, f"{text}\n\n{spoken}")


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------


def session_of(request):
    device = re.sub(r"[^A-Za-z0-9_.-]", "", request.query.get("session", "phone"))[:64]
    return f"voice-{device or 'phone'}"


class Server:
    def __init__(self, config):
        self.config = config
        self.stt = SpeechToText(config["stt"])
        self.tts = TextToSpeech(config["tts"])
        self.allowed = set(config.get("allowedAddresses") or [])
        self.token = config.get("token") or ""
        self.http = None
        self.agent = None

    @web.middleware
    async def guard(self, request, handler):
        if request.remote not in self.allowed:
            log.warning("refused %s: not an allowed address", request.remote)
            return web.json_response({"error": "this address may not use the voice service"}, status=403)
        if self.token:
            header = request.headers.get("Authorization", "")
            given = header[7:].strip() if header.startswith("Bearer ") else request.query.get("key", "")
            if not hmac.compare_digest(given.encode(), self.token.encode()):
                return web.json_response({"error": "missing or wrong access key"}, status=401)
        return await handler(request)

    def wanted_format(self, request):
        fmt = request.query.get("format", "wav").lower()
        return fmt if fmt in ("wav", "ogg", "mp3") else "wav"

    async def answer(self, request, transcript, language, timings):
        """Agent, then speech; the JSON the app plays."""
        audio_format = self.wanted_format(request)
        started = time.monotonic()
        try:
            answer = await ask_agent(self.agent, session_of(request), transcript, language)
            ok, error = True, ""
        except LimitReached as limit:
            log.warning("agent: limit reached")
            answer = (phrase("limit_reached", language).format(time=limit.reset_text())
                      if limit.reset_known else phrase("limit_unknown", language))
            ok, error = False, "limit reached"
        except Exception as problem:  # noqa: BLE001 -- spoken to the user
            log.error("agent: %s", problem)
            answer, ok, error = phrase("agent_failed", language), False, str(problem)
        timings["agent"] = round(time.monotonic() - started, 2)
        return await self.spoken_reply(transcript, language, answer, ok, error, timings, audio_format)

    async def spoken_reply(self, transcript, language, answer, ok, error, timings, audio_format):
        started = time.monotonic()
        spoken = speakable(answer or "…", language, self.tts.max_chars)
        try:
            audio, audio_type = await self.tts.speak(spoken, language, audio_format)
        except Exception as problem:  # noqa: BLE001 -- the text still goes back
            log.error("tts: %s", problem)
            audio, audio_type = b"", ""
            error = error or f"speech output failed: {problem}"
        timings["tts"] = round(time.monotonic() - started, 2)
        log.info("%s %s %s", "ok" if ok else "FAIL", language, timings)
        return web.json_response({
            "ok": ok, "error": error, "transcript": transcript, "language": language,
            "answer": answer, "spoken": spoken.replace("\n", " "),
            "audio": base64.b64encode(audio).decode(), "audioType": audio_type,
            "timings": timings,
        }, dumps=lambda o: json.dumps(o, ensure_ascii=False))

    async def ask(self, request):
        audio = await request.read()
        if len(audio) < 1000:
            return web.json_response({"error": "send the recording as the request body"}, status=400)
        hint = request.query.get("lang") or None
        timings = {}
        started = time.monotonic()
        try:
            transcript, language = await asyncio.get_running_loop().run_in_executor(
                None, self.stt.transcribe, audio, hint)
        except Exception as problem:  # noqa: BLE001 -- told to the app
            log.error("stt: %s", problem)
            return web.json_response({"error": f"speech to text failed: {problem}"}, status=503)
        timings["stt"] = round(time.monotonic() - started, 2)
        default_language = (hint if hint and hint != "auto" else None) or \
            (self.config["stt"].get("languages") or ["en"])[0]
        if not transcript:
            language = language if language in self.tts.voices else default_language
            return await self.spoken_reply("", language, phrase("nothing_heard", language),
                                           False, "nothing was heard", timings,
                                           self.wanted_format(request))
        if language not in self.tts.voices:
            language = default_language
        return await self.answer(request, transcript, language, timings)

    async def transcribe(self, request):
        """Speech to text only: a recording in, {text, language} out."""
        audio = await request.read()
        if len(audio) < 100:
            return web.json_response({"error": "send the recording as the request body"}, status=400)
        hint = request.query.get("lang") or None
        started = time.monotonic()
        try:
            text, language = await asyncio.get_running_loop().run_in_executor(
                None, self.stt.transcribe, audio, hint)
        except Exception as problem:  # noqa: BLE001 -- told to the caller
            log.error("stt: %s", problem)
            return web.json_response({"error": f"speech to text failed: {problem}"}, status=503)
        log.info("transcribed %d bytes (%s) in %.1fs", len(audio), language, time.monotonic() - started)
        return web.json_response({"text": text, "language": language},
                                 dumps=lambda o: json.dumps(o, ensure_ascii=False))

    async def ask_text(self, request):
        try:
            body = await request.json()
        except ValueError:
            return web.json_response({"error": "send JSON: {\"text\": …, \"lang\": \"tr\"}"}, status=400)
        text = str(body.get("text") or "").strip()
        if not text:
            return web.json_response({"error": "text is empty"}, status=400)
        language = str(body.get("lang") or request.query.get("lang") or "")
        if language not in self.tts.voices:
            language = guess_language(text, [code for code in (self.config["stt"].get("languages") or ["en"])
                                             if code in self.tts.voices])
        return await self.answer(request, text, language, {})

    async def speak(self, request):
        body = await request.json()
        language = str(body.get("lang") or "en")
        audio, audio_type = await self.tts.speak(speakable(str(body.get("text") or ""), language,
                                                           self.tts.max_chars),
                                                 language, self.wanted_format(request))
        return web.Response(body=audio, content_type=audio_type)

    async def reset(self, request):
        await self.agent.reset(session_of(request))
        return web.json_response({"ok": True})

    async def health(self, _request):
        return web.json_response({
            "ok": self.stt.model is not None,
            "stt": self.config["stt"]["model"], "sttProblem": self.stt.problem,
            "languages": self.config["stt"].get("languages"),
            "voices": {code: os.path.basename(path) for code, path in self.tts.voices.items()},
            "model": self.config["agent"]["model"],
        })


async def run(config):
    server = Server(config)
    server.http = aiohttp.ClientSession()
    server.agent = connect(server.http, config["agent"], config["conversationsPath"])
    app = web.Application(middlewares=[server.guard], client_max_size=25 * 1024 * 1024)
    app.router.add_post("/v1/ask", server.ask)
    app.router.add_post("/v1/ask-text", server.ask_text)
    app.router.add_post("/v1/transcribe", server.transcribe)
    app.router.add_post("/v1/speak", server.speak)
    app.router.add_post("/v1/reset", server.reset)
    app.router.add_get("/v1/health", server.health)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, config["address"], config["port"]).start()
    log.info("voice service on http://%s:%s (agent %s)", config["address"], config["port"],
             config["agent"]["model"])
    try:
        await asyncio.Event().wait()
    finally:
        await server.http.close()
        await runner.cleanup()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    with open(args.config, encoding="utf-8") as handle:
        config = json.load(handle)
    token_file = config.get("tokenFile")
    if token_file and os.path.exists(token_file):
        with open(token_file, encoding="utf-8") as handle:
            config["token"] = handle.read().strip()
    try:
        asyncio.run(run(config))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
