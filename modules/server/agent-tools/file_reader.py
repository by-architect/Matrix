#!/usr/bin/env python3
"""Any file as text a model can read: documents, sheets, slides, images, voice.

The chat tools hand it an attachment (a photo sent on WhatsApp, the PDF an
email brought, a voice message), the Nextcloud tools a file from the cloud.
What comes back is text, because text is all the agent reads:

  text, code, CSV, JSON     as it is
  PDF                       its text (pdftotext); a scanned one, its first
                            pages read by the vision model
  Word, OpenDocument text,  pandoc's plain text
  EPUB, RTF, HTML
  Excel                     each sheet as tab-separated rows (openpyxl)
  PowerPoint                each slide's text (python-pptx)
  images                    described, and every piece of text in them
                            written out, by the vision model
  voice and other audio     a transcript: the voice service's Whisper on
                            this machine, or the vision model without one
  video                     a transcript of its sound and a look at a frame
  zip                       the names inside

The vision model is any OpenAI-style chat endpoint that takes pictures
(`vision`; Gemini Flash-Lite on OpenRouter by default, which reads images,
audio and video, and a full page of text in seconds). A question about the file goes with it, so "what
time is the exam on this poster" is answered from the poster itself.
"""

import asyncio
import base64
import codecs
import io
import os
import re
import tempfile
import zipfile

import aiohttp

from agent_common import ToolError, clip

TEXT_LIMIT = 20000
MAX_BYTES = 40 * 1024 * 1024

THINKING = re.compile(r"<think>.*?</think>", re.S)

TEXT_EXTENSIONS = {
    ".txt", ".text", ".log", ".csv", ".tsv", ".json", ".jsonl", ".xml", ".yaml", ".yml",
    ".toml", ".ini", ".cfg", ".conf", ".env", ".md", ".markdown", ".nix", ".py", ".js",
    ".ts", ".tsx", ".jsx", ".java", ".kt", ".kts", ".gradle", ".c", ".h", ".cpp", ".hpp",
    ".cs", ".go", ".rs", ".rb", ".php", ".sh", ".bash", ".zsh", ".fish", ".sql", ".css",
    ".scss", ".lua", ".dart", ".swift", ".vue", ".svelte", ".srt", ".vtt", ".ics", ".vcf",
    ".gpx", ".tex", ".bib", ".patch", ".diff", ".svg",
}
PANDOC_FORMATS = {
    ".docx": "docx", ".odt": "odt", ".epub": "epub", ".rtf": "rtf", ".html": "html",
    ".htm": "html", ".xhtml": "html", ".rst": "rst", ".org": "org", ".ipynb": "ipynb",
    ".fb2": "fb2", ".docbook": "docbook",
}
IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".tif", ".tiff",
                    ".heic", ".heif", ".avif"}
AUDIO_EXTENSIONS = {".ogg", ".oga", ".opus", ".mp3", ".m4a", ".aac", ".wav", ".flac",
                    ".amr", ".wma", ".weba"}
VIDEO_EXTENSIONS = {".mp4", ".mov", ".mkv", ".webm", ".avi", ".3gp", ".m4v", ".wmv", ".mpeg",
                    ".mpg"}

NAMES = {
    "text": "text", "pdf": "PDF", "pandoc": "document", "xlsx": "spreadsheet",
    "pptx": "slides", "image": "image", "audio": "audio", "video": "video", "zip": "zip archive",
    "binary": "file",
}

IMAGE_PROMPT = (
    "Describe this image for someone who cannot see it, in a few sentences: what it shows, "
    "and anything a person would act on (dates, times, places, prices, names, phone numbers, "
    "addresses, links). Then, after a line 'Text:', write out every piece of readable text in "
    "it exactly as written, in its original language, keeping its lines. Write 'Text: none' "
    "when there is no text."
)
PAGES_PROMPT = (
    "These are the pages of a scanned document. Write out all of their text exactly, in "
    "reading order and in the original language, page by page (a line 'Page N:' before "
    "each). Describe a picture or a table briefly where there is one."
)
FRAME_PROMPT = "Describe this frame of a video in two or three sentences, and write out any text in it."
TRANSCRIBE_PROMPT = ("Transcribe this recording exactly, in the language that is spoken. "
                     "Answer with the transcript only.")


def size_text(size):
    size = float(size or 0)
    for unit in ("bytes", "KB", "MB", "GB"):
        if size < 1024 or unit == "GB":
            return f"{size:.0f} {unit}" if unit == "bytes" else f"{size:.1f} {unit}"
        size /= 1024
    return f"{size:.1f} GB"


def extension(name):
    return os.path.splitext(str(name or ""))[1].lower()


def sniff(data, name="", mime=""):
    """What kind of file this is: text, pdf, pandoc (with its format), xlsx,
    pptx, image, audio, video, zip or binary. The bytes are believed first,
    then the type the sender gave, then the file's name."""
    ext = extension(name)
    mime = str(mime or "").split(";")[0].strip().lower()
    head = data[:16]

    if head.startswith(b"%PDF"):
        return "pdf"
    if (head.startswith(b"\x89PNG") or head.startswith(b"\xff\xd8\xff")
            or head[:6] in (b"GIF87a", b"GIF89a")
            or (head[:4] == b"RIFF" and data[8:12] == b"WEBP")):
        return "image"
    if head[:4] == b"RIFF" and data[8:12] == b"WAVE":
        return "audio"
    if head[:4] in (b"OggS", b"fLaC") or head[:3] == b"ID3" or head[:6] == b"#!AMR\n":
        return "video" if ext in VIDEO_EXTENSIONS or mime.startswith("video/") else "audio"
    if data[4:8] == b"ftyp":
        brand = data[8:12]
        if brand in (b"heic", b"heix", b"mif1", b"msf1", b"avif"):
            return "image"
        if brand in (b"M4A ", b"M4B ") or mime.startswith("audio/") or ext in AUDIO_EXTENSIONS:
            return "audio"
        return "video"
    if head[:4] == b"\x1aE\xdf\xa3":   # Matroska / WebM
        return "audio" if mime.startswith("audio/") or ext in (".weba",) else "video"
    if head[:4] == b"PK\x03\x04":
        try:
            names = set(zipfile.ZipFile(io.BytesIO(data)).namelist())
        except zipfile.BadZipFile:
            names = set()
        if "word/document.xml" in names:
            return "pandoc:docx"
        if "xl/workbook.xml" in names:
            return "xlsx"
        if "ppt/presentation.xml" in names:
            return "pptx"
        if "mimetype" in names:
            kind = zipfile.ZipFile(io.BytesIO(data)).read("mimetype").decode(errors="replace")
            if "opendocument.text" in kind:
                return "pandoc:odt"
            if "epub" in kind:
                return "pandoc:epub"
        return "zip"

    if mime.startswith("image/"):
        return "image"
    if mime.startswith("audio/"):
        return "audio"
    if mime.startswith("video/"):
        return "video"
    if ext in IMAGE_EXTENSIONS:
        return "image"
    if ext in AUDIO_EXTENSIONS:
        return "audio"
    if ext in VIDEO_EXTENSIONS:
        return "video"
    if ext in PANDOC_FORMATS:
        return "pandoc:" + PANDOC_FORMATS[ext]
    if mime == "text/html":
        return "pandoc:html"
    if ext in TEXT_EXTENSIONS or mime.startswith("text/") or mime in (
            "application/json", "application/xml", "application/x-yaml"):
        return "text"
    return "text" if looks_like_text(data) else "binary"


def looks_like_text(data):
    sample = data[:4096]
    if not sample:
        return True
    if b"\x00" in sample and not sample.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        return False
    try:
        sample.decode("utf-8")
        return True
    except UnicodeDecodeError as error:
        # Cut in the middle of a character at the end of the sample is fine.
        return error.start > len(sample) - 4


def decode(data):
    if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        return data.decode("utf-16", errors="replace")
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        # Turkish files from old Windows programs, then anything at all.
        for encoding in ("cp1254", "latin-1"):
            try:
                return data.decode(encoding)
            except UnicodeDecodeError:
                continue
    return data.decode("utf-8", errors="replace")


async def run(argv, data=None, timeout=90):
    """A program, without a shell. (exit status, stdout bytes, stderr text)."""
    try:
        process = await asyncio.create_subprocess_exec(
            *argv, stdin=asyncio.subprocess.PIPE if data is not None else asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except FileNotFoundError:
        raise ToolError(f"{argv[0]} is not installed on the tool server")
    try:
        out, err = await asyncio.wait_for(process.communicate(data), timeout)
    except asyncio.TimeoutError:
        process.kill()
        await process.wait()
        raise ToolError(f"{argv[0]} took longer than {timeout}s on this file")
    return process.returncode, out, err.decode(errors="replace").strip()


def xlsx_text(data):
    import openpyxl  # noqa: PLC0415 -- only for spreadsheets
    book = openpyxl.load_workbook(io.BytesIO(data), read_only=True, data_only=True)
    parts = []
    for sheet in book.worksheets[:10]:
        rows = []
        for row in sheet.iter_rows(values_only=True):
            if len(rows) >= 300:
                rows.append("… (more rows)")
                break
            cells = ["" if value is None else str(value) for value in row]
            while cells and cells[-1] == "":
                cells.pop()
            if cells:
                rows.append("\t".join(cells))
        parts.append(f"Sheet {sheet.title}:\n" + ("\n".join(rows) or "(empty)"))
    return "\n\n".join(parts)


def pptx_text(data):
    from pptx import Presentation  # noqa: PLC0415 -- only for slides
    deck = Presentation(io.BytesIO(data))
    parts = []
    for number, slide in enumerate(deck.slides, 1):
        lines = []
        for shape in slide.shapes:
            if getattr(shape, "has_text_frame", False) and shape.text_frame.text.strip():
                lines.append(shape.text_frame.text.strip())
            if getattr(shape, "has_table", False):
                for row in shape.table.rows:
                    lines.append("\t".join(cell.text.strip() for cell in row.cells))
        if slide.has_notes_slide and slide.notes_slide.notes_text_frame.text.strip():
            lines.append("Notes: " + slide.notes_slide.notes_text_frame.text.strip())
        parts.append(f"Slide {number}:\n" + ("\n".join(lines) or "(no text)"))
    return "\n\n".join(parts)


def jpeg_of(data, longest=2000):
    """(JPEG bytes, (width, height)) of an image, turned upright and kept to
    a size a model takes; None when Pillow cannot open it."""
    try:
        from PIL import Image, ImageOps  # noqa: PLC0415 -- only for images
    except ImportError:
        return None
    try:
        with Image.open(io.BytesIO(data)) as image:
            image = ImageOps.exif_transpose(image)
            size = image.size
            if image.mode not in ("RGB", "L"):
                image = image.convert("RGB")
            image.thumbnail((longest, longest))
            out = io.BytesIO()
            image.save(out, "JPEG", quality=85)
            return out.getvalue(), size
    except Exception:  # noqa: BLE001 -- the caller tries another way
        return None


class Reader:
    def __init__(self, config, context):
        self.context = context
        vision = config.get("vision") or {}
        self.vision_url = (vision.get("url") or "").rstrip("/")
        self.vision_model = vision.get("model") or ""
        self.vision_key = vision.get("apiKey") or ""
        transcribe = config.get("transcribe") or {}
        self.transcribe_url = transcribe.get("url") or ""
        self.transcribe_token = transcribe.get("token") or ""

    # -- the models ------------------------------------------------------

    async def ask_vision(self, parts, prompt, max_tokens=6000):
        if not (self.vision_url and self.vision_model and self.vision_key):
            raise ToolError("no vision model is set up to read pictures "
                            "(services.agentTools.vision, cliproxyapi.apiKey in the vault)")
        body = {
            "model": self.vision_model,
            "messages": [{"role": "user", "content": [{"type": "text", "text": prompt}] + parts}],
            "max_tokens": max_tokens,
            "temperature": 0.1,
            # A thinking model otherwise spends the whole budget thinking about
            # a page of text and answers nothing (OpenRouter's setting; other
            # endpoints ignore it).
            "reasoning": {"effort": "low", "exclude": True},
        }
        headers = {"Authorization": f"Bearer {self.vision_key}", "X-Title": "Matrix agent tools"}
        try:
            async with self.context.session.post(
                f"{self.vision_url}/chat/completions", json=body, headers=headers,
                timeout=aiohttp.ClientTimeout(total=150),
            ) as response:
                status = response.status
                retry_after = response.headers.get("Retry-After", "")
                data = await response.json(content_type=None)
        except asyncio.TimeoutError:
            raise ToolError("the vision model did not answer within 150 seconds")
        except (aiohttp.ClientError, ValueError) as error:
            raise ToolError(f"cannot reach the vision model: {error}")
        if status == 429:
            # The Claude subscription's limit (CLIProxyAPI): said as such, so
            # the agent passes it on instead of retrying.
            wait = f" for about {int(retry_after) // 60 + 1} more minutes" if retry_after.isdigit() else ""
            raise ToolError(f"limit reached: the Claude usage limit is used up{wait}, so the picture "
                            "cannot be read now")
        if status != 200 or not isinstance(data, dict) or data.get("error"):
            problem = (data.get("error") if isinstance(data, dict) else None) or data
            if isinstance(problem, dict):
                problem = problem.get("message") or problem
            raise ToolError(f"the vision model ({self.vision_model}) refused: {str(problem)[:300]}")
        choice = (data.get("choices") or [{}])[0]
        content = (choice.get("message") or {}).get("content") or ""
        if isinstance(content, list):
            content = "".join(part.get("text", "") for part in content if isinstance(part, dict))
        content = THINKING.sub("", content).strip()
        if "</think>" in content:
            content = content.rsplit("</think>", 1)[1].strip()
        if not content:
            # Said as a failure: an empty answer is not "there is no text".
            raise ToolError(f"the vision model ({self.vision_model}) gave no answer "
                            f"(finish reason {choice.get('finish_reason')}); try again, or ask about "
                            "one part of the picture with question=")
        if choice.get("finish_reason") == "length":
            content += "\n… (the answer was cut off here)"
        return content

    async def transcribe(self, data, mime=""):
        """(transcript, language) of a recording."""
        if self.transcribe_url:
            headers = {"Content-Type": mime or "application/octet-stream"}
            if self.transcribe_token:
                headers["Authorization"] = f"Bearer {self.transcribe_token}"
            try:
                async with self.context.session.post(
                    self.transcribe_url, data=data, headers=headers,
                    timeout=aiohttp.ClientTimeout(total=300),
                ) as response:
                    answer = await response.json(content_type=None)
                    if response.status != 200:
                        raise ToolError("the voice service could not transcribe it: "
                                        f"{(answer or {}).get('error') or response.status}")
                    return (answer.get("text") or "").strip(), answer.get("language") or ""
            except asyncio.TimeoutError:
                raise ToolError("the voice service did not finish within 5 minutes")
            except (aiohttp.ClientError, ValueError) as error:
                raise ToolError(f"cannot reach the voice service: {error}")
        # No Whisper here: the vision model hears too, given mp3.
        with tempfile.TemporaryDirectory() as folder:
            source = os.path.join(folder, "in")
            with open(source, "wb") as handle:
                handle.write(data)
            code, mp3, err = await run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", source,
                                        "-vn", "-ac", "1", "-ar", "16000", "-b:a", "48k",
                                        "-f", "mp3", "pipe:1"], timeout=120)
        if code != 0 or not mp3:
            raise ToolError(f"cannot read the sound of this file: {err[-300:]}")
        text = await self.ask_vision([{"type": "input_audio", "input_audio": {
            "data": base64.b64encode(mp3).decode(), "format": "mp3"}}], TRANSCRIBE_PROMPT)
        return text, ""

    # -- the kinds -------------------------------------------------------

    async def image(self, data, mime, question):
        prepared = jpeg_of(data)
        if prepared:
            picture, (width, height) = prepared
            kind, size = "image/jpeg", f"{width}×{height}"
        else:
            picture, kind, size = data, (mime if str(mime).startswith("image/") else "image/jpeg"), ""
        prompt = IMAGE_PROMPT + (f"\n\nAlso answer this about it: {question}" if question else "")
        text = await self.ask_vision([{"type": "image_url", "image_url": {
            "url": f"data:{kind};base64,{base64.b64encode(picture).decode()}"}}], prompt)
        return (f"image {size}" if size else "image"), text

    async def pdf(self, data, question):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "in.pdf")
            with open(path, "wb") as handle:
                handle.write(data)
            _, info, _ = await run(["pdfinfo", path], timeout=30)
            pages = re.search(rb"Pages:\s+(\d+)", info)
            pages = int(pages.group(1)) if pages else 0
            code, out, err = await run(["pdftotext", "-layout", "-enc", "UTF-8", "-l", "80", path, "-"],
                                       timeout=90)
            if code != 0:
                raise ToolError(f"pdftotext could not read it: {err[-300:]}")
            text = out.decode("utf-8", errors="replace").strip()
            label = f"PDF, {pages} page{'s' if pages != 1 else ''}"
            if len(re.sub(r"\s+", "", text)) >= 25 * max(1, min(pages, 3)):
                return label, text + ("\n… (only the first 80 pages read)" if pages > 80 else "")
            # Little or no text: a scan. Its first pages, as pictures.
            code, _, err = await run(["pdftoppm", "-r", "110", "-png", "-f", "1", "-l", "3", path,
                                      os.path.join(folder, "page")], timeout=90)
            images = sorted(name for name in os.listdir(folder) if name.startswith("page"))
            if code != 0 or not images:
                return label, text or "(no text, and its pages could not be turned into pictures)"
            parts = []
            for name in images:
                with open(os.path.join(folder, name), "rb") as handle:
                    prepared = jpeg_of(handle.read(), longest=1800)
                if prepared:
                    parts.append({"type": "image_url", "image_url": {
                        "url": "data:image/jpeg;base64," + base64.b64encode(prepared[0]).decode()}})
        prompt = PAGES_PROMPT + (f"\n\nAlso answer this about it: {question}" if question else "")
        read = await self.ask_vision(parts, prompt, max_tokens=8000)
        more = f"\n… (a scan: only the first {len(parts)} of {pages} pages were read)" if pages > len(parts) else ""
        return label + ", scanned", read + more

    async def pandoc(self, data, form):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "in." + form)
            with open(path, "wb") as handle:
                handle.write(data)
            code, out, err = await run(["pandoc", "-f", form, "-t", "plain", "--wrap=none", path],
                                       timeout=90)
        if code != 0:
            raise ToolError(f"pandoc could not read this {form} file: {err[-300:]}")
        return out.decode("utf-8", errors="replace").strip()

    async def audio(self, data, mime):
        text, language = await self.transcribe(data, mime)
        return ("voice/audio" + (f", spoken in {language}" if language else "")), (
            text or "(nothing could be heard in it)")

    async def video(self, data, mime, question):
        lines = []
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "in")
            with open(path, "wb") as handle:
                handle.write(data)
            _, out, _ = await run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                   "-of", "default=nw=1:nk=1", path], timeout=30)
            try:
                duration = float(out.decode().strip() or 0)
            except ValueError:
                duration = 0.0
            if duration:
                lines.append(f"Length: {int(duration // 60)}:{int(duration % 60):02d}")
            frame = os.path.join(folder, "frame.jpg")
            code, _, _ = await run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-ss",
                                    f"{duration / 3:.1f}", "-i", path, "-frames:v", "1", frame],
                                   timeout=60)
            picture = None
            if code == 0 and os.path.exists(frame):
                with open(frame, "rb") as handle:
                    picture = jpeg_of(handle.read(), longest=1400)
        if picture:
            prompt = FRAME_PROMPT + (f"\n\nAlso answer this if you can: {question}" if question else "")
            seen = await self.ask_vision([{"type": "image_url", "image_url": {
                "url": "data:image/jpeg;base64," + base64.b64encode(picture[0]).decode()}}], prompt,
                max_tokens=1500)
            lines.append("A frame from it: " + seen)
        try:
            text, _ = await self.transcribe(data, mime)
            lines.append("What is said in it: " + (text or "(nothing, or no sound)"))
        except ToolError as error:
            lines.append(f"Its sound could not be read: {error}")
        return "video", "\n".join(lines)

    # -- the one entry ---------------------------------------------------

    async def read(self, data, name="", mime="", question="", limit=TEXT_LIMIT):
        """The file as text, headed by what it is."""
        if len(data) > MAX_BYTES:
            raise ToolError(f"{name or 'the file'} is {size_text(len(data))}; files over "
                            f"{size_text(MAX_BYTES)} are not read")
        kind = sniff(data, name, mime)
        label, text = NAMES.get(kind.split(":")[0], "file"), ""
        if kind == "text":
            text = decode(data)
        elif kind == "pdf":
            label, text = await self.pdf(data, question)
        elif kind.startswith("pandoc:"):
            text = await self.pandoc(data, kind.split(":", 1)[1])
        elif kind == "xlsx":
            text = await asyncio.get_running_loop().run_in_executor(None, xlsx_text, data)
        elif kind == "pptx":
            text = await asyncio.get_running_loop().run_in_executor(None, pptx_text, data)
        elif kind == "image":
            label, text = await self.image(data, mime, question)
        elif kind == "audio":
            label, text = await self.audio(data, mime)
        elif kind == "video":
            label, text = await self.video(data, mime, question)
        elif kind == "zip":
            names = zipfile.ZipFile(io.BytesIO(data)).namelist()
            text = f"{len(names)} files inside:\n" + "\n".join(names[:150]) + (
                "\n…" if len(names) > 150 else "")
        else:
            ext = extension(name)
            hint = {".doc": "an old Word file", ".xls": "an old Excel file", ".ppt": "an old PowerPoint file",
                    ".ods": "an OpenDocument spreadsheet", ".odp": "OpenDocument slides"}.get(ext)
            text = (f"This is {hint}, which cannot be read here; saved as .docx/.xlsx/.pptx it can."
                    if hint else "It is not a kind of file that can be read as text.")
        head = f"{name or 'The file'} ({label}, {size_text(len(data))})"
        return f"{head}:\n" + clip((text or "").strip() or "(empty)", limit)
