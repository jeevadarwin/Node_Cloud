import importlib.util
import os
import queue
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import uuid
import zipfile
from collections import deque
from datetime import datetime
from pathlib import Path
from typing import Callable, Optional
from xml.etree import ElementTree as ET

from PIL import Image, ImageDraw

BOOK_EXTS = {".epub", ".pdf", ".txt", ".md", ".py", ".docx", ".doc", ".pptx", ".ppt"}
AUDIOBOOK_EXTS = {".m4b", ".m4a", ".mp3", ".wav", ".ogg"}

KOKORO_VOICES = [
    {"id": "af_heart", "label": "Heart (US Female)", "lang": "en-us"},
    {"id": "af_sky", "label": "Sky (US Female)", "lang": "en-us"},
    {"id": "af_bella", "label": "Bella (US Female)", "lang": "en-us"},
    {"id": "am_michael", "label": "Michael (US Male)", "lang": "en-us"},
    {"id": "am_fenrir", "label": "Fenrir (US Male)", "lang": "en-us"},
    {"id": "bf_emma", "label": "Emma (UK Female)", "lang": "en-gb"},
    {"id": "bm_george", "label": "George (UK Male)", "lang": "en-gb"},
]

PCT_RE = re.compile(r"(\d{1,3}(?:\.\d+)?)\s*%")
ETA_RE = re.compile(r"(?:eta|remaining|etr)[:\s]+([0-9:hmss]+)", re.IGNORECASE)
CHAPTER_RE = re.compile(r"(chapter\s+\d+[^\n\r]*|converting\s+[^\n\r]+)", re.IGNORECASE)
TXT_CHAPTER_SPLIT_RE = re.compile(r"^(?:chapter|part|book)\s+(?:\d+|[ivxlcdm]+)\b.*$", re.IGNORECASE | re.MULTILINE)


def find_espeak() -> Optional[str]:
    found = shutil.which("espeak-ng") or shutil.which("espeak")
    if found:
        return found
    for candidate in (
        Path(r"C:\Program Files\eSpeak NG\espeak-ng.exe"),
        Path(r"C:\Program Files (x86)\eSpeak NG\espeak-ng.exe"),
    ):
        if candidate.exists():
            return str(candidate)
    return None


def find_audiblez() -> Optional[str]:
    found = shutil.which("audiblez")
    if found:
        return found
    candidates = [
        Path(sys.executable).parent / "Scripts" / "audiblez.exe",
    ]
    try:
        spec = importlib.util.find_spec("audiblez")
        if spec and spec.origin:
            # Windows Store / user site-packages: .../Python312/site-packages/audiblez/__init__.py -> .../Python312/Scripts/audiblez.exe
            candidates.append(Path(spec.origin).resolve().parents[2] / "Scripts" / "audiblez.exe")
    except Exception:
        pass
    for c in candidates:
        if c.exists():
            return str(c)
    return None


def get_books_status(drives: dict[str, str], find_ffmpeg: Callable[[], Optional[str]]) -> dict:
    audiblez_bin = find_audiblez()
    audiblez_mod = importlib.util.find_spec("audiblez") is not None
    espeak_bin = find_espeak()
    ffmpeg_bin = find_ffmpeg()
    return {
        "audiblez_available": bool(audiblez_bin or audiblez_mod),
        "espeak_available": bool(espeak_bin),
        "ffmpeg_available": bool(ffmpeg_bin),
        "ebooklib_available": importlib.util.find_spec("ebooklib") is not None,
        "pymupdf_available": importlib.util.find_spec("fitz") is not None,
        "pypdf_available": importlib.util.find_spec("pypdf") is not None,
        "install_commands": {
            "audiblez": "pip install audiblez ebooklib beautifulsoup4 pymupdf",
            "espeak": "winget install eSpeak-NG.eSpeak-NG",
            "ffmpeg": "winget install Gyan.FFmpeg",
        },
        "voices": KOKORO_VOICES,
        "drives": [
            {"drive": k, "path": v, "available": Path(v).exists()}
            for k, v in drives.items()
        ],
    }


def init_books_db(get_db: Callable[[], sqlite3.Connection], db_lock: threading.Lock) -> None:
    with db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS books (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    title TEXT NOT NULL,
                    author TEXT DEFAULT 'Unknown',
                    drive TEXT NOT NULL,
                    file_path TEXT NOT NULL,
                    format TEXT NOT NULL,
                    cover_path TEXT DEFAULT '',
                    chapter_count INTEGER DEFAULT 0,
                    audiobook_path TEXT DEFAULT '',
                    audiobook_status TEXT DEFAULT 'none',
                    voice TEXT DEFAULT 'af_heart',
                    speed REAL DEFAULT 1.0,
                    duration_seconds REAL DEFAULT 0,
                    resume_position_seconds REAL DEFAULT 0,
                    resume_chapter_index INTEGER DEFAULT 0,
                    last_played_at TEXT DEFAULT '',
                    added_at TEXT NOT NULL,
                    UNIQUE(drive, file_path)
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS book_chapters (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    book_id INTEGER NOT NULL,
                    chapter_index INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    audio_path TEXT DEFAULT '',
                    start_seconds REAL DEFAULT 0,
                    duration_seconds REAL DEFAULT 0,
                    status TEXT DEFAULT 'pending',
                    UNIQUE(book_id, chapter_index)
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_book_chapters_book ON book_chapters(book_id)")
            conn.commit()
        finally:
            conn.close()


def _save_cover_webp(raw_bytes: bytes, out_path: Path) -> bool:
    try:
        from io import BytesIO
        with Image.open(BytesIO(raw_bytes)) as img:
            img = img.convert("RGB")
            img.thumbnail((360, 520), Image.Resampling.LANCZOS)
            img.save(out_path, format="WEBP", quality=82)
        return out_path.exists()
    except Exception:
        return False


def ensure_placeholder_cover(cover_dir: Path) -> Path:
    placeholder = cover_dir / "_placeholder.webp"
    if not placeholder.exists():
        img = Image.new("RGB", (300, 420), (20, 20, 24))
        draw = ImageDraw.Draw(img)
        draw.rounded_rectangle((22, 22, 278, 398), radius=20, outline=(63, 63, 70), width=3)
        draw.rectangle((66, 96, 234, 246), outline=(56, 189, 248), width=4)
        draw.line((86, 290, 214, 290), fill=(161, 161, 170), width=5)
        draw.line((106, 320, 194, 320), fill=(113, 113, 122), width=4)
        img.save(placeholder, format="WEBP", quality=82)
    return placeholder


def _clean_text(raw: str) -> str:
    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    # Remove isolated page numbers
    lines = [ln.strip() for ln in text.split("\n")]
    cleaned = []
    for ln in lines:
        if re.fullmatch(r"\d{1,5}", ln):
            continue
        if re.fullmatch(r"page\s+\d+(?:\s+of\s+\d+)?", ln, flags=re.IGNORECASE):
            continue
        cleaned.append(ln)
    text = "\n".join(cleaned)
    # Rejoin single broken line wraps while keeping paragraph breaks
    text = re.sub(r"(?<!\n)\n(?!\n)", " ", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    text = re.sub(r"[ \t]{2,}", " ", text)
    return text.strip()


def _split_into_chapters(text: str, fallback_title: str) -> list[tuple[str, str]]:
    matches = list(TXT_CHAPTER_SPLIT_RE.finditer(text))
    if len(matches) >= 2:
        chapters: list[tuple[str, str]] = []
        for idx, m in enumerate(matches):
            start = m.start()
            end = matches[idx + 1].start() if idx + 1 < len(matches) else len(text)
            heading = m.group(0).strip()[:120]
            body = text[m.end():end].strip()
            if body:
                chapters.append((heading, body))
        if chapters:
            return chapters

    # Fallback: chunk every ~12,000 characters on paragraph boundary
    paragraphs = [p.strip() for p in text.split("\n\n") if p.strip()]
    if not paragraphs:
        return [(fallback_title, text.strip() or fallback_title)]
    chunks: list[tuple[str, str]] = []
    buf: list[str] = []
    buf_len = 0
    for p in paragraphs:
        buf.append(p)
        buf_len += len(p)
        if buf_len >= 12000:
            idx = len(chunks) + 1
            chunks.append((f"Part {idx}", "\n\n".join(buf)))
            buf = []
            buf_len = 0
    if buf:
        idx = len(chunks) + 1
        title = fallback_title if not chunks else f"Part {idx}"
        chunks.append((title, "\n\n".join(buf)))
    return chunks


def _extract_epub_metadata(file_path: Path, cover_path: Path) -> tuple[str, str, list[str], bool]:
    title = file_path.stem.replace("_", " ").strip()
    author = "Unknown"
    chapters: list[str] = []
    has_cover = False

    # Try ebooklib + bs4 first
    if importlib.util.find_spec("ebooklib") is not None:
        try:
            import ebooklib
            from ebooklib import epub
            from bs4 import BeautifulSoup

            book = epub.read_epub(str(file_path))
            t_meta = book.get_metadata("DC", "title")
            if t_meta and t_meta[0][0]:
                title = str(t_meta[0][0]).strip()
            a_meta = book.get_metadata("DC", "creator")
            if a_meta and a_meta[0][0]:
                author = str(a_meta[0][0]).strip()

            for item in book.get_items_of_type(ebooklib.ITEM_COVER):
                if _save_cover_webp(item.get_content(), cover_path):
                    has_cover = True
                    break
            if not has_cover:
                for item in book.get_items_of_type(ebooklib.ITEM_IMAGE):
                    if "cover" in (item.get_name() or "").lower():
                        if _save_cover_webp(item.get_content(), cover_path):
                            has_cover = True
                            break

            for item in book.get_items_of_type(ebooklib.ITEM_DOCUMENT):
                soup = BeautifulSoup(item.get_content(), "html.parser")
                heading = soup.find(["h1", "h2", "h3", "title"])
                ch_title = heading.get_text(" ", strip=True)[:120] if heading else ""
                if not ch_title:
                    text_len = len(soup.get_text(" ", strip=True))
                    if text_len < 120:
                        continue
                    ch_title = f"Chapter {len(chapters) + 1}"
                chapters.append(ch_title)
            return title, author, chapters, has_cover
        except Exception:
            pass

    # Fallback: read OPF metadata and cover directly from zip
    try:
        with zipfile.ZipFile(file_path, "r") as zf:
            names = zf.namelist()
            opf_name = next((n for n in names if n.lower().endswith(".opf")), None)
            if opf_name:
                root = ET.fromstring(zf.read(opf_name))
                for elem in root.iter():
                    tag = elem.tag.split("}")[-1].lower()
                    if tag == "title" and elem.text and elem.text.strip():
                        title = elem.text.strip()
                    elif tag == "creator" and elem.text and elem.text.strip():
                        author = elem.text.strip()
            img_name = next(
                (n for n in names if "cover" in n.lower() and Path(n).suffix.lower() in {".jpg", ".jpeg", ".png", ".webp"}),
                None,
            )
            if img_name and _save_cover_webp(zf.read(img_name), cover_path):
                has_cover = True
            html_docs = [n for n in names if Path(n).suffix.lower() in {".xhtml", ".html", ".htm"}]
            chapters = [f"Chapter {i + 1}" for i in range(max(1, len(html_docs)))]
    except Exception:
        pass
    return title, author, chapters, has_cover


def _extract_pdf_text_and_cover(file_path: Path, cover_path: Path) -> tuple[str, str, str, bool]:
    title = file_path.stem.replace("_", " ").strip()
    author = "Unknown"
    has_cover = False
    pages_text: list[str] = []

    if importlib.util.find_spec("fitz") is not None:
        try:
            import fitz
            doc = fitz.open(str(file_path))
            meta = doc.metadata or {}
            if meta.get("title"):
                title = str(meta["title"]).strip()
            if meta.get("author"):
                author = str(meta["author"]).strip()
            if len(doc) > 0:
                pix = doc[0].get_pixmap(matrix=fitz.Matrix(1.2, 1.2))
                if _save_cover_webp(pix.tobytes("png"), cover_path):
                    has_cover = True
            for p in doc:
                pages_text.append(p.get_text("text"))
            doc.close()
            return title, author, _clean_text("\n\n".join(pages_text)), has_cover
        except Exception:
            pass

    if importlib.util.find_spec("pypdf") is not None:
        try:
            from pypdf import PdfReader
            reader = PdfReader(str(file_path))
            meta = reader.metadata
            if meta:
                if meta.title:
                    title = str(meta.title).strip()
                if meta.author:
                    author = str(meta.author).strip()
            for page in reader.pages:
                pages_text.append(page.extract_text() or "")
        except Exception:
            pass
    return title, author, _clean_text("\n\n".join(pages_text)), has_cover


def _extract_docx_text(file_path: Path) -> str:
    try:
        with zipfile.ZipFile(file_path, "r") as zf:
            if "word/document.xml" not in zf.namelist():
                return ""
            xml_bytes = zf.read("word/document.xml")
        root = ET.fromstring(xml_bytes)
        paras: list[str] = []
        for p in root.iter():
            if p.tag.split("}")[-1] == "p":
                texts = [t.text for t in p.iter() if t.tag.split("}")[-1] == "t" and t.text]
                line = "".join(texts).strip()
                if line:
                    paras.append(line)
        return _clean_text("\n\n".join(paras))
    except Exception:
        return ""


def _extract_pptx_chapters(file_path: Path) -> list[tuple[str, str]]:
    slides_out: list[tuple[str, str]] = []
    try:
        with zipfile.ZipFile(file_path, "r") as zf:
            slide_names = [
                n for n in zf.namelist()
                if re.match(r"^ppt/slides/slide\d+\.xml$", n)
            ]
            slide_names.sort(key=lambda n: int(re.search(r"slide(\d+)\.xml$", n).group(1)))
            for idx, sname in enumerate(slide_names, start=1):
                root = ET.fromstring(zf.read(sname))
                texts = [t.text.strip() for t in root.iter() if t.tag.split("}")[-1] == "t" and t.text and t.text.strip()]
                body = _clean_text("\n\n".join(texts))
                if body:
                    slides_out.append((f"Slide {idx}", body))
    except Exception:
        pass
    return slides_out


def _extract_document_chapters(fmt: str, file_path: Path, title: str, cover_path: Path) -> tuple[str, str, list[tuple[str, str]], bool]:
    author = "Unknown"
    has_cover = False
    if fmt == "epub":
        t, a, ch_titles, hc = _extract_epub_metadata(file_path, cover_path)
        return t, a, [(ct, "") for ct in ch_titles], hc
    if fmt == "pdf":
        t, a, cleaned, hc = _extract_pdf_text_and_cover(file_path, cover_path)
        chapters = _split_into_chapters(cleaned, t) if cleaned else [(t, "")]
        return t, a, chapters, hc
    if fmt == "docx":
        cleaned = _extract_docx_text(file_path)
        chapters = _split_into_chapters(cleaned, title) if cleaned else [(title, "")]
        return title, author, chapters, has_cover
    if fmt == "pptx":
        slides = _extract_pptx_chapters(file_path)
        return title, author, (slides if slides else [(title, "")]), has_cover
    if fmt in {"txt", "md", "py"}:
        try:
            raw = file_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            raw = ""
        if fmt == "md":
            raw = re.sub(r"^#{1,6}\s*", "", raw, flags=re.MULTILINE)
        cleaned = _clean_text(raw)
        chapters = _split_into_chapters(cleaned, title) if cleaned else [(title, "")]
        return title, author, chapters, has_cover
    # Legacy binary .doc / .ppt fallback: extract readable ASCII/UTF-8 runs
    try:
        raw_bytes = file_path.read_bytes()
        runs = re.findall(rb"[\x20-\x7e\r\n]{6,}", raw_bytes)
        cleaned = _clean_text("\n".join(r.decode("ascii", errors="ignore") for r in runs))
    except Exception:
        cleaned = ""
    chapters = _split_into_chapters(cleaned, title) if cleaned else [(title, "")]
    return title, author, chapters, has_cover


def _package_chapters_to_epub(title: str, author: str, chapters: list[tuple[str, str]], out_epub: Path) -> Path:
    if importlib.util.find_spec("ebooklib") is None:
        raise RuntimeError("ebooklib is required to package PDF/TXT for Audiblez. Run: pip install ebooklib")
    from ebooklib import epub
    import html

    book = epub.EpubBook()
    book.set_identifier(f"nodecloud-{uuid.uuid4().hex[:10]}")
    book.set_title(title)
    book.set_language("en")
    book.add_author(author or "Unknown")

    epub_chapters = []
    for idx, (ch_title, body) in enumerate(chapters, start=1):
        c = epub.EpubHtml(title=ch_title, file_name=f"chap_{idx:03d}.xhtml", lang="en")
        paras = "".join(f"<p>{html.escape(p)}</p>" for p in body.split("\n\n") if p.strip())
        c.content = f"<h1>{html.escape(ch_title)}</h1>{paras}"
        book.add_item(c)
        epub_chapters.append(c)

    book.toc = tuple(epub_chapters)
    book.add_item(epub.EpubNcx())
    book.add_item(epub.EpubNav())
    book.spine = ["nav", *epub_chapters]
    epub.write_epub(str(out_epub), book, {})
    return out_epub


def index_book_file(
    drive: str,
    root: Path,
    file_path: Path,
    cover_dir: Path,
    get_db: Callable[[], sqlite3.Connection],
    db_lock: threading.Lock,
) -> Optional[dict]:
    ext = file_path.suffix.lower()
    if ext not in BOOK_EXTS:
        return None
    rel_path = file_path.relative_to(root).as_posix()
    fmt = ext.lstrip(".")
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    tmp_cover = cover_dir / f"tmp_{uuid.uuid4().hex[:8]}.webp"

    title = file_path.stem.replace("_", " ").strip()
    author = "Unknown"
    chapter_titles: list[str] = []
    has_cover = False

    title, author, extracted_chapters, has_cover = _extract_document_chapters(fmt, file_path, title, tmp_cover)
    chapter_titles = [ct for ct, _ in extracted_chapters]

    with db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO books (title, author, drive, file_path, format, chapter_count, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, file_path) DO UPDATE SET
                    title=excluded.title,
                    author=excluded.author,
                    format=excluded.format,
                    chapter_count=CASE WHEN books.chapter_count = 0 THEN excluded.chapter_count ELSE books.chapter_count END
                """,
                (title, author, drive, rel_path, fmt, len(chapter_titles), now_str),
            )
            row = conn.execute(
                "SELECT * FROM books WHERE drive = ? AND file_path = ?",
                (drive, rel_path),
            ).fetchone()
            book_id = row["id"]

            if has_cover and tmp_cover.exists():
                final_cover = cover_dir / f"{book_id}.webp"
                shutil.move(str(tmp_cover), str(final_cover))
                conn.execute("UPDATE books SET cover_path = ? WHERE id = ?", (str(final_cover), book_id))
            else:
                tmp_cover.unlink(missing_ok=True)

            # Seed chapter stubs if none exist yet
            existing_ch = conn.execute("SELECT COUNT(*) FROM book_chapters WHERE book_id = ?", (book_id,)).fetchone()[0]
            if existing_ch == 0 and chapter_titles:
                for idx, ch_t in enumerate(chapter_titles):
                    conn.execute(
                        "INSERT OR IGNORE INTO book_chapters (book_id, chapter_index, title, status) VALUES (?, ?, ?, 'pending')",
                        (book_id, idx, ch_t),
                    )
            conn.commit()
            updated = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            return dict(updated) if updated else None
        finally:
            conn.close()


def _probe_audio_duration(path: Path, find_ffmpeg: Callable[[], Optional[str]]) -> float:
    try:
        import mutagen
        mf = mutagen.File(str(path))
        if mf is not None and mf.info is not None and getattr(mf.info, "length", None):
            return float(mf.info.length)
    except Exception:
        pass
    ffmpeg_bin = find_ffmpeg()
    if ffmpeg_bin:
        ffprobe = str(Path(ffmpeg_bin).with_name("ffprobe.exe" if os.name == "nt" else "ffprobe"))
        if Path(ffprobe).exists():
            try:
                proc = subprocess.run(
                    [ffprobe, "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", str(path)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
                return float((proc.stdout or "0").strip() or 0)
            except Exception:
                pass
    return 0.0


def scan_books_drives(
    drives: dict[str, str],
    cover_dir: Path,
    get_db: Callable[[], sqlite3.Connection],
    db_lock: threading.Lock,
    find_ffmpeg: Callable[[], Optional[str]],
) -> int:
    count = 0
    for drive, raw_path in drives.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()
        books_root = root / "Books"
        if not books_root.exists():
            continue

        seen_paths: set[str] = set()
        for dirpath, dirnames, filenames in os.walk(books_root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d.lower() != "audiobooks"]
            for fname in filenames:
                if fname.startswith("."):
                    continue
                fpath = Path(dirpath) / fname
                if fpath.suffix.lower() not in BOOK_EXTS:
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)
                rec = index_book_file(drive, root, fpath, cover_dir, get_db, db_lock)
                if rec:
                    count += 1
                    # Index existing audiobook files if present
                    ab_dir = books_root / "Audiobooks" / f"{rec['id']}"
                    if ab_dir.exists():
                        _sync_audiobook_outputs(rec["id"], ab_dir, get_db, db_lock, find_ffmpeg, mark_ready=False)

        with db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, file_path FROM books WHERE drive = ?", (drive,)).fetchall()
                for r in rows:
                    if r["file_path"] not in seen_paths:
                        conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (r["id"],))
                        conn.execute("DELETE FROM books WHERE id = ?", (r["id"],))
                        (cover_dir / f"{r['id']}.webp").unlink(missing_ok=True)
                conn.commit()
            finally:
                conn.close()
    return count


def _sync_audiobook_outputs(
    book_id: int,
    out_dir: Path,
    get_db: Callable[[], sqlite3.Connection],
    db_lock: threading.Lock,
    find_ffmpeg: Callable[[], Optional[str]],
    mark_ready: bool = False,
) -> tuple[int, float, str]:
    if not out_dir.exists():
        return 0, 0.0, ""
    ffmpeg_bin = find_ffmpeg()

    # Convert any finished chapter .wav files into compact .m4a via FFmpeg
    if ffmpeg_bin:
        for wav in sorted(out_dir.glob("*.wav")):
            m4a = wav.with_suffix(".m4a")
            if m4a.exists() and m4a.stat().st_size > 0:
                continue
            try:
                subprocess.run(
                    [
                        ffmpeg_bin, "-y", "-i", str(wav),
                        "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart",
                        str(m4a),
                    ],
                    capture_output=True,
                    timeout=180,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0),
                )
            except Exception:
                pass

    m4b_files = sorted(out_dir.glob("*.m4b"))
    m4b_path = str(m4b_files[0]) if m4b_files else ""

    chapter_files = sorted(
        [p for p in out_dir.iterdir() if p.is_file() and p.suffix.lower() in {".m4a", ".mp3", ".ogg"}]
    )
    if not chapter_files:
        chapter_files = sorted(out_dir.glob("*.wav"))

    total_dur = 0.0
    with db_lock:
        conn = get_db()
        try:
            if chapter_files:
                start_acc = 0.0
                for idx, cf in enumerate(chapter_files):
                    dur = _probe_audio_duration(cf, find_ffmpeg)
                    ch_title = cf.stem.replace("_", " ").strip() or f"Chapter {idx + 1}"
                    conn.execute(
                        """
                        INSERT INTO book_chapters (book_id, chapter_index, title, audio_path, start_seconds, duration_seconds, status)
                        VALUES (?, ?, ?, ?, ?, ?, 'ready')
                        ON CONFLICT(book_id, chapter_index) DO UPDATE SET
                            audio_path=excluded.audio_path,
                            start_seconds=excluded.start_seconds,
                            duration_seconds=excluded.duration_seconds,
                            status='ready'
                        """,
                        (book_id, idx, ch_title, str(cf), start_acc, dur),
                    )
                    start_acc += dur
                total_dur = start_acc
            elif m4b_path:
                total_dur = _probe_audio_duration(Path(m4b_path), find_ffmpeg)

            if m4b_path:
                conn.execute("UPDATE books SET audiobook_path = ? WHERE id = ?", (m4b_path, book_id))
            if total_dur > 0:
                conn.execute("UPDATE books SET duration_seconds = ? WHERE id = ?", (total_dur, book_id))
            if chapter_files:
                conn.execute("UPDATE books SET chapter_count = ? WHERE id = ?", (len(chapter_files), book_id))
            if mark_ready and (m4b_path or chapter_files):
                conn.execute("UPDATE books SET audiobook_status = 'ready' WHERE id = ?", (book_id,))
            conn.commit()
        finally:
            conn.close()

    return len(chapter_files), total_dur, m4b_path


class AudiobookManager:
    """Strict single-worker sequential Audiblez queue safe for 8 GB RAM CPU-only Windows laptops."""

    def __init__(
        self,
        drives: dict[str, str],
        cover_dir: Path,
        get_db: Callable[[], sqlite3.Connection],
        db_lock: threading.Lock,
        find_ffmpeg: Callable[[], Optional[str]],
    ):
        self._drives = drives
        self._cover_dir = cover_dir
        self._get_db = get_db
        self._db_lock = db_lock
        self._find_ffmpeg = find_ffmpeg

        self._jobs: dict[str, dict] = {}
        self._procs: dict[str, subprocess.Popen] = {}
        self._queue: queue.Queue[str] = queue.Queue()
        self._lock = threading.Lock()
        self._worker = threading.Thread(target=self._worker_loop, daemon=True)
        self._worker.start()

    def list_jobs(self) -> list[dict]:
        with self._lock:
            return [dict(j) for j in reversed(list(self._jobs.values()))]

    def enqueue(self, book_id: int, voice: str = "af_heart", speed: float = 1.0) -> str:
        with self._db_lock:
            conn = self._get_db()
            try:
                row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
                if not row:
                    raise ValueError("Book not found")
                book = dict(row)
                conn.execute(
                    "UPDATE books SET audiobook_status = 'queued', voice = ?, speed = ? WHERE id = ?",
                    (voice, speed, book_id),
                )
                conn.commit()
            finally:
                conn.close()

        job_id = uuid.uuid4().hex[:10]
        job = {
            "job_id": job_id,
            "book_id": book_id,
            "title": book["title"],
            "voice": voice,
            "speed": speed,
            "status": "queued",
            "progress_percent": 0.0,
            "current_chapter": "Waiting in queue...",
            "eta": "",
            "log_tail": [],
            "drive": book["drive"],
        }
        with self._lock:
            self._jobs[job_id] = job
        self._queue.put(job_id)
        return job_id

    def cancel_job(self, job_id: str) -> bool:
        with self._lock:
            job = self._jobs.get(job_id)
            if not job:
                return False
            job["status"] = "cancelled"
            job["current_chapter"] = "Cancelled"
            proc = self._procs.get(job_id)
            book_id = job["book_id"]

        if proc and proc.poll() is None:
            if os.name == "nt":
                subprocess.run(
                    ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                    capture_output=True,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
            else:
                proc.terminate()

        with self._db_lock:
            conn = self._get_db()
            try:
                conn.execute("UPDATE books SET audiobook_status = 'none' WHERE id = ? AND audiobook_status IN ('queued', 'converting')", (book_id,))
                conn.commit()
            finally:
                conn.close()
        return True

    def _worker_loop(self) -> None:
        while True:
            job_id = self._queue.get()
            try:
                self._run_job(job_id)
            finally:
                self._queue.task_done()

    def _run_job(self, job_id: str) -> None:
        with self._lock:
            job = self._jobs.get(job_id)
            if not job or job["status"] == "cancelled":
                return
            job["status"] = "converting"
            job["current_chapter"] = "Preparing book..."
            book_id = job["book_id"]
            voice = job["voice"]
            speed = float(job["speed"])

        with self._db_lock:
            conn = self._get_db()
            try:
                row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
                if not row:
                    raise RuntimeError("Book record missing")
                book = dict(row)
                conn.execute("UPDATE books SET audiobook_status = 'converting' WHERE id = ?", (book_id,))
                conn.commit()
            finally:
                conn.close()

        tail: deque[str] = deque(maxlen=50)
        tmp_dir_obj = None
        try:
            audiblez_bin = find_audiblez()
            if not audiblez_bin and importlib.util.find_spec("audiblez") is None:
                raise RuntimeError("audiblez is not installed. Run: pip install audiblez")
            if not find_espeak():
                raise RuntimeError("espeak-ng is not installed. Run: winget install eSpeak-NG.eSpeak-NG")

            drive_raw = self._drives.get(book["drive"])
            if not drive_raw:
                raise RuntimeError(f"Drive {book['drive']} not configured")
            drive_root = Path(drive_raw).resolve()
            src_path = (drive_root / book["file_path"]).resolve()
            if not src_path.exists():
                raise RuntimeError(f"Source file not found: {src_path}")

            out_dir = drive_root / "Books" / "Audiobooks" / str(book_id)
            out_dir.mkdir(parents=True, exist_ok=True)

            input_epub = src_path
            if book["format"] != "epub":
                tmp_dir_obj = tempfile.TemporaryDirectory(prefix="nodecloud_book_")
                tmp_epub = Path(tmp_dir_obj.name) / f"book_{book_id}.epub"
                t, a, chapters, _ = _extract_document_chapters(
                    book["format"],
                    src_path,
                    book["title"],
                    self._cover_dir / f"{book_id}.webp",
                )
                input_epub = _package_chapters_to_epub(t, a, chapters, tmp_epub)

            cmd = (
                [audiblez_bin]
                if audiblez_bin
                else [sys.executable, "-c", "from audiblez.cli import cli_main; cli_main()"]
            )
            cmd.extend([str(input_epub), "-v", voice, "-s", f"{speed:.2f}", "-o", str(out_dir)])

            env = os.environ.copy()
            espeak_bin = find_espeak()
            if espeak_bin:
                espeak_dir = str(Path(espeak_bin).parent)
                if espeak_dir not in env.get("PATH", ""):
                    env["PATH"] = espeak_dir + os.pathsep + env.get("PATH", "")
            ffmpeg_bin = self._find_ffmpeg()
            if ffmpeg_bin:
                ff_dir = str(Path(ffmpeg_bin).parent)
                if ff_dir not in env.get("PATH", ""):
                    env["PATH"] = ff_dir + os.pathsep + env.get("PATH", "")

            creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=env,
                creationflags=creation_flags,
            )
            with self._lock:
                self._procs[job_id] = proc

            last_sync = 0
            if proc.stdout:
                for raw in proc.stdout:
                    line = raw.strip()
                    if not line:
                        continue
                    tail.append(line)
                    with self._lock:
                        j = self._jobs[job_id]
                        j["log_tail"] = list(tail)
                        m_pct = PCT_RE.search(line)
                        if m_pct:
                            val = float(m_pct.group(1))
                            if 0.0 <= val <= 100.0:
                                j["progress_percent"] = val
                        m_eta = ETA_RE.search(line)
                        if m_eta:
                            j["eta"] = m_eta.group(1)
                        m_ch = CHAPTER_RE.search(line)
                        if m_ch:
                            j["current_chapter"] = m_ch.group(1)[:120]

                    # Incrementally convert newly finished .wav chapters so user can listen early
                    wav_count = len(list(out_dir.glob("*.wav")))
                    if wav_count > last_sync:
                        last_sync = wav_count
                        _sync_audiobook_outputs(book_id, out_dir, self._get_db, self._db_lock, self._find_ffmpeg, mark_ready=False)

            rc = proc.wait()
            with self._lock:
                self._procs.pop(job_id, None)
                cancelled = self._jobs[job_id]["status"] == "cancelled"

            if cancelled:
                return

            ch_count, total_dur, m4b_path = _sync_audiobook_outputs(
                book_id, out_dir, self._get_db, self._db_lock, self._find_ffmpeg, mark_ready=(rc == 0)
            )
            if rc == 0 and (ch_count > 0 or m4b_path):
                with self._lock:
                    j = self._jobs[job_id]
                    j["status"] = "completed"
                    j["progress_percent"] = 100.0
                    j["current_chapter"] = f"Ready ({ch_count} chapters)"
                    j["eta"] = "0s"
            else:
                raise RuntimeError(f"Audiblez exited with code {rc}")
        except Exception as exc:
            tail.append(f"ERROR: {exc}")
            with self._lock:
                self._procs.pop(job_id, None)
                j = self._jobs[job_id]
                if j["status"] != "cancelled":
                    j["status"] = "failed"
                    j["current_chapter"] = str(exc)
                    j["log_tail"] = list(tail)
            with self._db_lock:
                conn = self._get_db()
                try:
                    conn.execute("UPDATE books SET audiobook_status = 'failed' WHERE id = ?", (book_id,))
                    conn.commit()
                finally:
                    conn.close()
        finally:
            if tmp_dir_obj is not None:
                tmp_dir_obj.cleanup()
