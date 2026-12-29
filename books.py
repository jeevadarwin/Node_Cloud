import hashlib
import html
import importlib.util
import os
import re
import sqlite3
import threading
import uuid
import zipfile
from datetime import datetime
from pathlib import Path
from typing import Callable, Optional
from xml.etree import ElementTree as ET

from PIL import Image, ImageDraw

BOOK_EXTS = {".pdf", ".epub", ".txt", ".md"}
_SCRIPT_STYLE_RE = re.compile(r"<(?:script|style)\b[^>]*>.*?</(?:script|style)>", re.IGNORECASE | re.DOTALL)
_TAG_RE = re.compile(r"<[^>]+>")
_H_TITLE_RE = re.compile(r"<(?:h1|h2|title)[^>]*>(.*?)</(?:h1|h2|title)>", re.IGNORECASE | re.DOTALL)


def compute_fast_book_hash(file_path: Path) -> str:
    """Compute fast content fingerprint: SHA-256 of size + first 64 KB + last 64 KB."""
    h = hashlib.sha256()
    try:
        sz = file_path.stat().st_size
        h.update(f"{sz}:".encode("utf-8"))
        with open(file_path, "rb") as f:
            h.update(f.read(65536))
            if sz > 65536:
                f.seek(max(0, sz - 65536))
                h.update(f.read(65536))
    except OSError:
        return ""
    return h.hexdigest()


def get_books_status(drives: dict[str, str], find_ffmpeg: Optional[Callable[[], Optional[str]]] = None) -> dict:
    return {
        "pymupdf_available": importlib.util.find_spec("fitz") is not None,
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
            b_cols = {r["name"] for r in conn.execute("PRAGMA table_info(books)").fetchall()}
            if "book_uid" not in b_cols:
                conn.execute("ALTER TABLE books ADD COLUMN book_uid TEXT DEFAULT ''")
            if "file_hash" not in b_cols:
                conn.execute("ALTER TABLE books ADD COLUMN file_hash TEXT DEFAULT ''")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_books_uid ON books(book_uid)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_books_hash ON books(file_hash)")

            missing_uid_rows = conn.execute(
                "SELECT id FROM books WHERE book_uid IS NULL OR book_uid = ''"
            ).fetchall()
            for mr in missing_uid_rows:
                conn.execute("UPDATE books SET book_uid = ? WHERE id = ?", (str(uuid.uuid4()), mr["id"]))

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS book_reading_state (
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    book_uid TEXT NOT NULL,
                    file_hash TEXT DEFAULT '',
                    current_page INTEGER NOT NULL DEFAULT 1,
                    current_chapter INTEGER NOT NULL DEFAULT 0,
                    scroll_ratio REAL NOT NULL DEFAULT 0.0,
                    progress_pct REAL NOT NULL DEFAULT 0.0,
                    completed INTEGER NOT NULL DEFAULT 0,
                    completed_at TEXT DEFAULT NULL,
                    total_read_seconds INTEGER NOT NULL DEFAULT 0,
                    last_device_id INTEGER DEFAULT NULL,
                    last_device_name TEXT DEFAULT '',
                    updated_at TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (profile_id, book_uid)
                )
                """
            )
            brs_cols = {r["name"] for r in conn.execute("PRAGMA table_info(book_reading_state)").fetchall()}
            if "profile_id" not in brs_cols:
                conn.execute("ALTER TABLE book_reading_state RENAME TO book_reading_state_old")
                conn.execute(
                    """
                    CREATE TABLE book_reading_state (
                        profile_id INTEGER NOT NULL DEFAULT 1,
                        book_uid TEXT NOT NULL,
                        file_hash TEXT DEFAULT '',
                        current_page INTEGER NOT NULL DEFAULT 1,
                        current_chapter INTEGER NOT NULL DEFAULT 0,
                        scroll_ratio REAL NOT NULL DEFAULT 0.0,
                        progress_pct REAL NOT NULL DEFAULT 0.0,
                        completed INTEGER NOT NULL DEFAULT 0,
                        completed_at TEXT DEFAULT NULL,
                        total_read_seconds INTEGER NOT NULL DEFAULT 0,
                        last_device_id INTEGER DEFAULT NULL,
                        last_device_name TEXT DEFAULT '',
                        updated_at TEXT NOT NULL DEFAULT '',
                        PRIMARY KEY (profile_id, book_uid)
                    )
                    """
                )
                conn.execute(
                    """
                    INSERT INTO book_reading_state
                    (profile_id, book_uid, file_hash, current_page, current_chapter, scroll_ratio,
                     progress_pct, completed, completed_at, total_read_seconds, last_device_id, last_device_name, updated_at)
                    SELECT 1, book_uid, file_hash, current_page, current_chapter, scroll_ratio,
                           progress_pct, completed, completed_at, total_read_seconds, last_device_id, last_device_name, updated_at
                    FROM book_reading_state_old
                    """
                )
                conn.execute("DROP TABLE book_reading_state_old")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_brs_hash ON book_reading_state(file_hash)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_brs_profile_hash ON book_reading_state(profile_id, file_hash)")

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS book_bookmarks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    book_uid TEXT NOT NULL,
                    page_number INTEGER DEFAULT 0,
                    chapter_index INTEGER DEFAULT 0,
                    scroll_ratio REAL DEFAULT 0.0,
                    label TEXT DEFAULT '',
                    created_at TEXT NOT NULL
                )
                """
            )
            bm_cols = {r["name"] for r in conn.execute("PRAGMA table_info(book_bookmarks)").fetchall()}
            if "profile_id" not in bm_cols:
                conn.execute("ALTER TABLE book_bookmarks ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_bm_uid ON book_bookmarks(book_uid)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_bm_profile_uid ON book_bookmarks(profile_id, book_uid)")

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS book_annotations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    book_uid TEXT NOT NULL,
                    page_number INTEGER DEFAULT 0,
                    chapter_index INTEGER DEFAULT 0,
                    selected_text TEXT NOT NULL DEFAULT '',
                    note TEXT DEFAULT '',
                    color TEXT NOT NULL DEFAULT 'amber',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """
            )
            ann_cols = {r["name"] for r in conn.execute("PRAGMA table_info(book_annotations)").fetchall()}
            if "profile_id" not in ann_cols:
                conn.execute("ALTER TABLE book_annotations ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_ann_uid ON book_annotations(book_uid)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_ann_profile_uid ON book_annotations(profile_id, book_uid)")

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS book_reading_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    book_uid TEXT NOT NULL,
                    device_id INTEGER DEFAULT NULL,
                    device_name TEXT DEFAULT '',
                    duration_sec INTEGER NOT NULL DEFAULT 0,
                    pages_delta INTEGER NOT NULL DEFAULT 0,
                    started_at TEXT NOT NULL,
                    ended_at TEXT NOT NULL
                )
                """
            )
            brsess_cols = {r["name"] for r in conn.execute("PRAGMA table_info(book_reading_sessions)").fetchall()}
            if "profile_id" not in brsess_cols:
                conn.execute("ALTER TABLE book_reading_sessions ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_brsess_uid ON book_reading_sessions(book_uid)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_brsess_start ON book_reading_sessions(started_at)")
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


def _extract_epub_basic_info(file_path: Path, cover_path: Path) -> tuple[str, str, int, bool]:
    title = file_path.stem.replace("_", " ").strip()
    author = "Unknown"
    has_cover = False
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
    except Exception:
        pass
    return title, author, 0, has_cover


def _extract_pdf_basic_info(file_path: Path, cover_path: Path) -> tuple[str, str, int, bool]:
    title = file_path.stem.replace("_", " ").strip()
    author = "Unknown"
    page_count = 0
    has_cover = False

    if importlib.util.find_spec("fitz") is not None:
        try:
            import fitz
            doc = fitz.open(str(file_path))
            page_count = len(doc)
            meta = doc.metadata or {}
            if meta.get("title"):
                title = str(meta["title"]).strip()
            if meta.get("author"):
                author = str(meta["author"]).strip()
            if page_count > 0:
                pix = doc[0].get_pixmap(matrix=fitz.Matrix(1.2, 1.2))
                if _save_cover_webp(pix.tobytes("png"), cover_path):
                    has_cover = True
            doc.close()
        except Exception:
            pass
    return title, author, page_count, has_cover


def get_pdf_page_count(file_path: Path) -> int:
    if importlib.util.find_spec("fitz") is None:
        return 0
    try:
        import fitz
        doc = fitz.open(str(file_path))
        count = len(doc)
        doc.close()
        return count
    except Exception:
        return 0


def get_pdf_toc(file_path: Path) -> tuple[list[dict], int]:
    if importlib.util.find_spec("fitz") is None:
        return [], 0
    try:
        import fitz
        doc = fitz.open(str(file_path))
        try:
            raw_toc = doc.get_toc() or []
            toc = [
                {"level": int(item[0]), "title": str(item[1]).strip(), "page": max(0, int(item[2]) - 1)}
                for item in raw_toc
                if len(item) >= 3
            ]
            return toc, len(doc)
        finally:
            doc.close()
    except Exception:
        return [], 0


def render_pdf_page_png(file_path: Path, page: int, scale: float = 1.6) -> Optional[bytes]:
    if importlib.util.find_spec("fitz") is None:
        return None
    clamped_scale = max(0.5, min(2.5, float(scale)))
    try:
        import fitz
        doc = fitz.open(str(file_path))
        try:
            if page < 0 or page >= len(doc):
                return None
            pix = doc[page].get_pixmap(matrix=fitz.Matrix(clamped_scale, clamped_scale))
            return pix.tobytes("png")
        finally:
            doc.close()
    except Exception:
        return None


def render_pdf_page_thumb_webp(file_path: Path, page: int, out_path: Path) -> Optional[Path]:
    if out_path.exists() and out_path.stat().st_size > 0:
        return out_path
    if importlib.util.find_spec("fitz") is None:
        return None
    try:
        import fitz
        from io import BytesIO
        doc = fitz.open(str(file_path))
        try:
            if page < 0 or page >= len(doc):
                return None
            p = doc[page]
            rect = p.rect
            scale = 180.0 / max(1.0, float(rect.width))
            pix = p.get_pixmap(matrix=fitz.Matrix(scale, scale))
            out_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = out_path.with_suffix(".tmp.webp")
            with Image.open(BytesIO(pix.tobytes("png"))) as img:
                img.convert("RGB").save(tmp, format="WEBP", quality=78)
            tmp.replace(out_path)
            return out_path
        finally:
            doc.close()
    except Exception:
        return None


def _clean_html_to_text(raw_html: str) -> tuple[str, str]:
    title = ""
    m = _H_TITLE_RE.search(raw_html)
    if m:
        title = html.unescape(_TAG_RE.sub("", m.group(1))).strip()
    no_script = _SCRIPT_STYLE_RE.sub(" ", raw_html)
    with_breaks = re.sub(r"</(?:p|div|h1|h2|h3|h4|li|br)\s*>", "\n", no_script, flags=re.IGNORECASE)
    text = html.unescape(_TAG_RE.sub(" ", with_breaks))
    lines = [re.sub(r"[ \t]+", " ", ln).strip() for ln in text.splitlines()]
    cleaned = "\n".join(ln for ln in lines if ln)
    return title, cleaned


def extract_book_chapters(file_path: Path, fmt: str, chunk_chars: int = 15000) -> list[dict]:
    """Split TXT/MD into ~15k-char paragraph chapters or EPUB by spine items."""
    fmt_low = (fmt or file_path.suffix.lstrip(".")).lower()
    chapters: list[dict] = []
    if fmt_low == "epub":
        try:
            with zipfile.ZipFile(file_path, "r") as zf:
                names = zf.namelist()
                ordered: list[str] = []
                opf_name = next((n for n in names if n.lower().endswith(".opf")), None)
                if opf_name:
                    opf_dir = str(Path(opf_name).parent).replace("\\", "/")
                    root = ET.fromstring(zf.read(opf_name))
                    id_to_href: dict[str, str] = {}
                    for elem in root.iter():
                        if elem.tag.split("}")[-1].lower() == "item":
                            iid = elem.attrib.get("id", "")
                            href = elem.attrib.get("href", "")
                            if iid and href:
                                full = f"{opf_dir}/{href}" if opf_dir and opf_dir != "." else href
                                id_to_href[iid] = full.lstrip("./")
                    for elem in root.iter():
                        if elem.tag.split("}")[-1].lower() == "itemref":
                            idref = elem.attrib.get("idref", "")
                            cand = id_to_href.get(idref)
                            if cand and cand in names:
                                ordered.append(cand)
                if not ordered:
                    ordered = sorted(
                        n for n in names if n.lower().endswith((".xhtml", ".html", ".htm"))
                    )
                for idx, entry in enumerate(ordered):
                    raw_html = zf.read(entry).decode("utf-8", errors="ignore")
                    t, body = _clean_html_to_text(raw_html)
                    if not body.strip():
                        continue
                    c_idx = len(chapters)
                    chapters.append({
                        "chapter_index": c_idx,
                        "title": t or f"Chapter {c_idx + 1}",
                        "content": body,
                        "char_count": len(body),
                        "word_count": len(body.split()),
                    })
        except Exception:
            pass
        return chapters

    if fmt_low in {"txt", "md"}:
        try:
            text = file_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return []
        paragraphs = text.split("\n\n")
        buf: list[str] = []
        buf_len = 0
        for p in paragraphs:
            p_clean = p.strip()
            if not p_clean:
                continue
            if buf and buf_len + len(p_clean) > chunk_chars:
                chunk_text = "\n\n".join(buf)
                first_ln = buf[0].splitlines()[0].strip()
                title = (
                    first_ln.lstrip("#").strip()[:60]
                    if first_ln.startswith("#")
                    else f"Chapter {len(chapters) + 1}"
                )
                chapters.append({
                    "chapter_index": len(chapters),
                    "title": title or f"Chapter {len(chapters) + 1}",
                    "content": chunk_text,
                    "char_count": len(chunk_text),
                    "word_count": len(chunk_text.split()),
                })
                buf = [p_clean]
                buf_len = len(p_clean)
            else:
                buf.append(p_clean)
                buf_len += len(p_clean) + 2
        if buf:
            chunk_text = "\n\n".join(buf)
            first_ln = buf[0].splitlines()[0].strip()
            title = (
                first_ln.lstrip("#").strip()[:60]
                if first_ln.startswith("#")
                else f"Chapter {len(chapters) + 1}"
            )
            chapters.append({
                "chapter_index": len(chapters),
                "title": title or f"Chapter {len(chapters) + 1}",
                "content": chunk_text,
                "char_count": len(chunk_text),
                "word_count": len(chunk_text.split()),
            })
        return chapters

    return []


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
    page_count = 0
    has_cover = False

    if fmt == "pdf":
        title, author, page_count, has_cover = _extract_pdf_basic_info(file_path, tmp_cover)
    elif fmt == "epub":
        title, author, page_count, has_cover = _extract_epub_basic_info(file_path, tmp_cover)
        if page_count <= 0:
            page_count = len(extract_book_chapters(file_path, fmt))
    elif fmt in {"txt", "md"}:
        page_count = len(extract_book_chapters(file_path, fmt))

    file_hash = compute_fast_book_hash(file_path)

    with db_lock:
        conn = get_db()
        try:
            existing_here = conn.execute(
                "SELECT id, book_uid FROM books WHERE drive = ? AND file_path = ?",
                (drive, rel_path),
            ).fetchone()

            linked_uid = ""
            if existing_here and existing_here["book_uid"]:
                linked_uid = existing_here["book_uid"]
            elif file_hash:
                brs = conn.execute(
                    "SELECT book_uid FROM book_reading_state WHERE file_hash = ? LIMIT 1",
                    (file_hash,),
                ).fetchone()
                if brs and brs["book_uid"]:
                    linked_uid = brs["book_uid"]
            if not linked_uid:
                linked_uid = str(uuid.uuid4())

            conn.execute(
                """
                INSERT INTO books (title, author, drive, file_path, format, chapter_count, book_uid, file_hash, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, file_path) DO UPDATE SET
                    title=excluded.title,
                    author=excluded.author,
                    format=excluded.format,
                    chapter_count=excluded.chapter_count,
                    book_uid=CASE WHEN books.book_uid != '' THEN books.book_uid ELSE excluded.book_uid END,
                    file_hash=excluded.file_hash
                """,
                (title, author, drive, rel_path, fmt, page_count, linked_uid, file_hash, now_str),
            )
            row = conn.execute(
                "SELECT * FROM books WHERE drive = ? AND file_path = ?",
                (drive, rel_path),
            ).fetchone()
            book_id = row["id"]

            if has_cover and tmp_cover.exists():
                final_cover = cover_dir / f"{book_id}.webp"
                tmp_cover.replace(final_cover)
                conn.execute("UPDATE books SET cover_path = ? WHERE id = ?", (str(final_cover), book_id))
            else:
                tmp_cover.unlink(missing_ok=True)

            conn.commit()
            updated = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            return dict(updated) if updated else None
        finally:
            conn.close()


def scan_books_drives(
    drives: dict[str, str],
    cover_dir: Path,
    get_db: Callable[[], sqlite3.Connection],
    db_lock: threading.Lock,
    find_ffmpeg: Optional[Callable[[], Optional[str]]] = None,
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
            dirnames[:] = [
                d for d in dirnames
                if not d.startswith(".") and d.lower() not in {"audiobooks", ".nodecloud_trash"}
            ]
            for fname in filenames:
                if fname.startswith(".") or fname.lower().endswith(".tmp"):
                    continue
                fpath = Path(dirpath) / fname
                if fpath.suffix.lower() not in BOOK_EXTS:
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)
                rec = index_book_file(drive, root, fpath, cover_dir, get_db, db_lock)
                if rec:
                    count += 1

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
