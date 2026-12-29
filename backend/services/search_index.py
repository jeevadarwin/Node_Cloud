import os
import re
import shlex
import sqlite3
import threading
import xml.etree.ElementTree as ET
import zipfile
from datetime import datetime
from pathlib import Path
from typing import Optional

from backend.core.auth import get_online_drives, is_file_available
from backend.core.config import BASE_DIR, CACHE_DIR, CACHE_SUBDIR_NAMES, DATA_DIR, DRIVES, SKIP_SCAN_DIRS
from backend.core.database import _db_lock, get_db, sql_path_prefix_clause

DOC_EXTS = {".txt", ".md", ".csv", ".json", ".log", ".pdf", ".docx", ".epub"}
MAX_DOC_EXTRACT_BYTES = 25 * 1024 * 1024
MAX_EXCERPT_CHARS = 40000

_EXTRA_SKIP_DIRS = {
    "$recycle.bin",
    "system volume information",
    ".nodecloud_cache",
    ".nodecloud_trash",
    ".nodecloud_uploads",
    ".nodecloud_revisions",
    ".transcode_cache",
    "lost+found",
} | CACHE_SUBDIR_NAMES
_HTML_TAG_RE = re.compile(r"<[^>]+>")
_WHITESPACE_RE = re.compile(r"\s+")
_SIZE_OP_RE = re.compile(r"^(>=|<=|>|<)?\s*(\d+(?:\.\d+)?)\s*(b|kb|mb|gb)?$", re.IGNORECASE)
_FTS_STRIP_RE = re.compile(r"[^\w\s]+", re.UNICODE)

_index_status_lock = threading.Lock()
_indexing_in_progress = False
_last_indexed_at: Optional[str] = None


def get_search_status() -> dict:
    """Return current FTS5 index count and background indexing status."""
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT COUNT(*) AS c FROM search_fts").fetchone()
            cnt = int(row["c"]) if row else 0
        finally:
            conn.close()
    with _index_status_lock:
        return {
            "indexed_count": cnt,
            "last_indexed_at": _last_indexed_at,
            "indexing_in_progress": _indexing_in_progress,
        }


def _should_skip_dir(dirname: str, full_path: Optional[Path] = None) -> bool:
    low = dirname.lower()
    if dirname.startswith(".") or low.startswith(".trash-"):
        return True
    if low in SKIP_SCAN_DIRS or low in _EXTRA_SKIP_DIRS:
        return True
    if full_path is not None:
        try:
            key = os.path.normcase(os.path.realpath(str(full_path)))
            for ex in (BASE_DIR, DATA_DIR, CACHE_DIR):
                exk = os.path.normcase(os.path.realpath(str(ex)))
                if key == exk or key.startswith(exk + os.sep):
                    return True
        except OSError:
            pass
    return False


def extract_document_text(file_path: Path) -> str:
    """Extract up to 40,000 chars of clean text from supported document formats."""
    ext = file_path.suffix.lower()
    if ext not in DOC_EXTS:
        return ""
    try:
        if file_path.stat().st_size > MAX_DOC_EXTRACT_BYTES:
            return ""
    except OSError:
        return ""

    try:
        if ext in {".txt", ".md", ".csv", ".json", ".log"}:
            with file_path.open("r", encoding="utf-8", errors="ignore") as f:
                raw = f.read(MAX_EXCERPT_CHARS)
            return _WHITESPACE_RE.sub(" ", raw).strip()[:MAX_EXCERPT_CHARS]

        if ext == ".pdf":
            try:
                import fitz  # PyMuPDF
            except ImportError:
                return ""
            chunks: list[str] = []
            total = 0
            with fitz.open(str(file_path)) as doc:
                for i, page in enumerate(doc):
                    if i >= 30 or total >= MAX_EXCERPT_CHARS:
                        break
                    txt = page.get_text("text") or ""
                    if txt:
                        chunks.append(txt)
                        total += len(txt)
            return _WHITESPACE_RE.sub(" ", " ".join(chunks)).strip()[:MAX_EXCERPT_CHARS]

        if ext == ".docx":
            with zipfile.ZipFile(file_path, "r") as zf:
                if "word/document.xml" not in zf.namelist():
                    return ""
                xml_bytes = zf.read("word/document.xml")
            root = ET.fromstring(xml_bytes)
            parts = [elem.text for elem in root.iter() if elem.text]
            return _WHITESPACE_RE.sub(" ", " ".join(parts)).strip()[:MAX_EXCERPT_CHARS]

        if ext == ".epub":
            parts: list[str] = []
            total = 0
            with zipfile.ZipFile(file_path, "r") as zf:
                names = sorted(
                    n for n in zf.namelist() if n.lower().endswith((".xhtml", ".html", ".htm"))
                )
                for name in names:
                    if total >= MAX_EXCERPT_CHARS:
                        break
                    html_txt = zf.read(name).decode("utf-8", errors="ignore")
                    stripped = _HTML_TAG_RE.sub(" ", html_txt)
                    if stripped.strip():
                        parts.append(stripped)
                        total += len(stripped)
            return _WHITESPACE_RE.sub(" ", " ".join(parts)).strip()[:MAX_EXCERPT_CHARS]
    except Exception:
        return ""
    return ""


def index_folders_and_docs_for_drive(drive: str, root: Path) -> tuple[int, int]:
    """Walk an online drive recursively, updating folders and indexed_documents."""
    if not root.exists():
        return 0, 0
    root = root.resolve()
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    seen_folders: list[tuple[str, str, str, str]] = []
    doc_candidates: list[tuple[Path, str, str, int, str]] = []

    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        cur_dir = Path(dirpath)
        dirnames[:] = [d for d in dirnames if not _should_skip_dir(d, cur_dir / d)]
        if cur_dir != root:
            rel_dir = cur_dir.relative_to(root).as_posix()
            parent_rel = cur_dir.parent.relative_to(root).as_posix() if cur_dir.parent != root else ""
            try:
                mtime = datetime.fromtimestamp(cur_dir.stat().st_mtime).strftime("%Y-%m-%d %H:%M:%S")
            except OSError:
                mtime = now_str
            seen_folders.append((rel_dir, cur_dir.name, parent_rel, mtime))

        for fname in filenames:
            if fname.startswith("."):
                continue
            fpath = cur_dir / fname
            ext = fpath.suffix.lower()
            if ext not in DOC_EXTS:
                continue
            try:
                st = fpath.stat()
            except OSError:
                continue
            rel_file = fpath.relative_to(root).as_posix()
            mtime = datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
            doc_candidates.append((fpath, rel_file, fname, st.st_size, mtime))

    with _db_lock:
        conn = get_db()
        try:
            existing_folders = {
                r["rel_path"]
                for r in conn.execute("SELECT rel_path FROM folders WHERE drive = ?", (drive,)).fetchall()
            }
            seen_folder_set = {f[0] for f in seen_folders}
            for rel_dir, name, parent_rel, mtime in seen_folders:
                conn.execute(
                    """
                    INSERT INTO folders (drive, rel_path, name, parent_rel_path, modified_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(drive, rel_path) DO UPDATE SET
                        name=excluded.name,
                        parent_rel_path=excluded.parent_rel_path,
                        modified_at=excluded.modified_at
                    """,
                    (drive, rel_dir, name, parent_rel, mtime),
                )
            for stale_f in existing_folders - seen_folder_set:
                conn.execute("DELETE FROM folders WHERE drive = ? AND rel_path = ?", (drive, stale_f))

            existing_docs = {
                r["rel_path"]: (r["size_bytes"], r["modified_at"])
                for r in conn.execute(
                    "SELECT rel_path, size_bytes, modified_at FROM indexed_documents WHERE drive = ?",
                    (drive,),
                ).fetchall()
            }
            seen_doc_set: set[str] = set()
            docs_to_extract: list[tuple[Path, str, str, int, str]] = []
            for item in doc_candidates:
                _, rel_file, _, fsize, mtime = item
                seen_doc_set.add(rel_file)
                prev = existing_docs.get(rel_file)
                if prev and prev[0] == fsize and prev[1] == mtime:
                    continue
                docs_to_extract.append(item)

            for stale_d in set(existing_docs.keys()) - seen_doc_set:
                conn.execute("DELETE FROM indexed_documents WHERE drive = ? AND rel_path = ?", (drive, stale_d))
            conn.commit()
        finally:
            conn.close()

    # Extract text outside the DB lock to avoid blocking concurrent requests
    extracted_rows: list[tuple[str, str, str, str, int, str, str, str]] = []
    for fpath, rel_file, fname, fsize, mtime in docs_to_extract:
        excerpt = extract_document_text(fpath)
        extracted_rows.append((drive, rel_file, fname, fpath.suffix.lower(), fsize, mtime, excerpt, now_str))

    if extracted_rows:
        with _db_lock:
            conn = get_db()
            try:
                conn.executemany(
                    """
                    INSERT INTO indexed_documents (
                        drive, rel_path, filename, ext, size_bytes, modified_at, content_excerpt, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(drive, rel_path) DO UPDATE SET
                        filename=excluded.filename,
                        ext=excluded.ext,
                        size_bytes=excluded.size_bytes,
                        modified_at=excluded.modified_at,
                        content_excerpt=excluded.content_excerpt,
                        updated_at=excluded.updated_at
                    """,
                    extracted_rows,
                )
                conn.commit()
            finally:
                conn.close()

    return len(seen_folders), len(doc_candidates)


def index_all_folders_and_documents() -> dict:
    online = get_online_drives()
    total_folders = 0
    total_docs = 0
    for drv, root in online.items():
        fc, dc = index_folders_and_docs_for_drive(drv, root)
        total_folders += fc
        total_docs += dc
    return {"folders": total_folders, "documents": total_docs}


def _sync_fts_conn(conn: sqlite3.Connection) -> None:
    conn.execute("DELETE FROM search_fts")
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'folder', id, drive, rel_path, name, parent_rel_path, '', 0, modified_at
        FROM folders
        """
    )
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'photo', id, drive, rel_path, filename, media_type, '', COALESCE(file_size, 0), COALESCE(taken_at, '')
        FROM media
        """
    )
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'music', id, drive, rel_path, COALESCE(NULLIF(title, ''), filename),
               TRIM(COALESCE(artist, '') || ' ' || COALESCE(album, '')), COALESCE(genre, ''),
               COALESCE(file_size, 0), COALESCE(added_at, '')
        FROM tracks
        """
    )
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'video', id, drive, rel_path, title,
               TRIM(COALESCE(series_name, '') || ' ' || COALESCE(folder_category, '')), '',
               COALESCE(size_bytes, 0), COALESCE(added_at, '')
        FROM videos
        """
    )
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'book', id, drive, file_path, title, COALESCE(author, ''), COALESCE(format, ''),
               0, COALESCE(added_at, '')
        FROM books
        """
    )
    conn.execute(
        """
        INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
        SELECT 'document', id, drive, rel_path, filename, ext, content_excerpt,
               COALESCE(size_bytes, 0), COALESCE(modified_at, '')
        FROM indexed_documents
        """
    )


def rebuild_search_index(scan_files: bool = True) -> dict:
    global _indexing_in_progress, _last_indexed_at
    with _index_status_lock:
        _indexing_in_progress = True
    try:
        counts = {"folders": 0, "documents": 0}
        if scan_files:
            counts = index_all_folders_and_documents()
        with _db_lock:
            conn = get_db()
            try:
                _sync_fts_conn(conn)
                conn.commit()
            finally:
                conn.close()
        with _index_status_lock:
            _last_indexed_at = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        return counts
    finally:
        with _index_status_lock:
            _indexing_in_progress = False


def upsert_folder_index(drive: str, rel_path: str, modified_at: Optional[str] = None) -> None:
    clean = rel_path.replace("\\", "/").strip("/")
    if not clean:
        return
    name = clean.rsplit("/", 1)[-1]
    parent = clean.rsplit("/", 1)[0] if "/" in clean else ""
    mtime = modified_at or datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO folders (drive, rel_path, name, parent_rel_path, modified_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    name=excluded.name,
                    parent_rel_path=excluded.parent_rel_path,
                    modified_at=excluded.modified_at
                """,
                (drive, clean, name, parent, mtime),
            )
            row = conn.execute("SELECT id FROM folders WHERE drive=? AND rel_path=?", (drive, clean)).fetchone()
            if row:
                fid = row["id"]
                conn.execute("DELETE FROM search_fts WHERE entity_type='folder' AND entity_id=?", (fid,))
                conn.execute(
                    """
                    INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
                    VALUES ('folder', ?, ?, ?, ?, ?, '', 0, ?)
                    """,
                    (fid, drive, clean, name, parent, mtime),
                )
            conn.commit()
        finally:
            conn.close()


def upsert_document_index(drive: str, root: Path, fpath: Path) -> None:
    if not fpath.exists() or not fpath.is_file() or fpath.suffix.lower() not in DOC_EXTS:
        return
    try:
        st = fpath.stat()
        rel = fpath.relative_to(root).as_posix()
    except Exception:
        return
    mtime = datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    excerpt = extract_document_text(fpath)
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO indexed_documents (
                    drive, rel_path, filename, ext, size_bytes, modified_at, content_excerpt, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    filename=excluded.filename,
                    ext=excluded.ext,
                    size_bytes=excluded.size_bytes,
                    modified_at=excluded.modified_at,
                    content_excerpt=excluded.content_excerpt,
                    updated_at=excluded.updated_at
                """,
                (drive, rel, fpath.name, fpath.suffix.lower(), st.st_size, mtime, excerpt, now_str),
            )
            row = conn.execute("SELECT id FROM indexed_documents WHERE drive=? AND rel_path=?", (drive, rel)).fetchone()
            if row:
                did = row["id"]
                conn.execute("DELETE FROM search_fts WHERE entity_type='document' AND entity_id=?", (did,))
                conn.execute(
                    """
                    INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
                    VALUES ('document', ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (did, drive, rel, fpath.name, fpath.suffix.lower(), excerpt, st.st_size, mtime),
                )
            conn.commit()
        finally:
            conn.close()


def upsert_track_fts(track_id: int) -> None:
    """Insert or refresh a single track row inside search_fts immediately."""
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                """
                SELECT id, drive, rel_path, title, artist, album, genre, file_size, added_at
                FROM tracks WHERE id = ?
                """,
                (track_id,),
            ).fetchone()
            conn.execute("DELETE FROM search_fts WHERE entity_type='music' AND entity_id=?", (track_id,))
            if row:
                sub = f"{row['artist'] or ''} {row['album'] or ''}".strip()
                conn.execute(
                    """
                    INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
                    VALUES ('music', ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        row["id"],
                        row["drive"],
                        row["rel_path"],
                        row["title"] or "",
                        sub,
                        row["genre"] or "",
                        int(row["file_size"] or 0),
                        row["added_at"] or "",
                    ),
                )
            conn.commit()
        finally:
            conn.close()


def remove_path_from_index(drive: str, rel_path: str, is_dir: bool = False) -> None:
    clean = rel_path.replace("\\", "/").strip("/")
    if not clean:
        return
    with _db_lock:
        conn = get_db()
        try:
            if is_dir:
                self_clause, self_params = sql_path_prefix_clause("rel_path", clean, include_self=True)
                desc_clause, desc_params = sql_path_prefix_clause("rel_path", clean, include_self=False)
                conn.execute(f"DELETE FROM folders WHERE drive=? AND {self_clause}", (drive, *self_params))
                conn.execute(f"DELETE FROM indexed_documents WHERE drive=? AND {desc_clause}", (drive, *desc_params))
                conn.execute(f"DELETE FROM search_fts WHERE drive=? AND {self_clause}", (drive, *self_params))
            else:
                conn.execute("DELETE FROM indexed_documents WHERE drive=? AND rel_path=?", (drive, clean))
                conn.execute("DELETE FROM search_fts WHERE drive=? AND rel_path=?", (drive, clean))
            conn.commit()
        finally:
            conn.close()


def rename_path_in_index(drive: str, old_rel: str, new_rel: str, is_dir: bool = False) -> None:
    old_c = old_rel.replace("\\", "/").strip("/")
    new_c = new_rel.replace("\\", "/").strip("/")
    if not old_c or not new_c:
        return
    with _db_lock:
        conn = get_db()
        try:
            if is_dir:
                old_prefix = f"{old_c}/"
                self_clause, self_params = sql_path_prefix_clause("rel_path", old_c, include_self=True)
                desc_clause, desc_params = sql_path_prefix_clause("rel_path", old_c, include_self=False)
                rows = conn.execute(
                    f"SELECT id, rel_path FROM folders WHERE drive=? AND {self_clause}",
                    (drive, *self_params),
                ).fetchall()
                for r in rows:
                    rp = r["rel_path"]
                    nrp = new_c if rp == old_c else f"{new_c}/{rp[len(old_prefix):]}"
                    nname = nrp.rsplit("/", 1)[-1]
                    npar = nrp.rsplit("/", 1)[0] if "/" in nrp else ""
                    conn.execute(
                        "UPDATE folders SET rel_path=?, name=?, parent_rel_path=? WHERE id=?",
                        (nrp, nname, npar, r["id"]),
                    )
                drows = conn.execute(
                    f"SELECT id, rel_path FROM indexed_documents WHERE drive=? AND {desc_clause}",
                    (drive, *desc_params),
                ).fetchall()
                for r in drows:
                    nrp = f"{new_c}/{r['rel_path'][len(old_prefix):]}"
                    conn.execute("UPDATE indexed_documents SET rel_path=? WHERE id=?", (nrp, r["id"]))
            else:
                nname = new_c.rsplit("/", 1)[-1]
                conn.execute(
                    "UPDATE indexed_documents SET rel_path=?, filename=? WHERE drive=? AND rel_path=?",
                    (new_c, nname, drive, old_c),
                )
            _sync_fts_conn(conn)
            conn.commit()
        finally:
            conn.close()


def _parse_size_expr(expr: str) -> tuple[Optional[int], Optional[int]]:
    m = _SIZE_OP_RE.match(expr.strip())
    if not m:
        return None, None
    op = (m.group(1) or ">=").strip()
    num = float(m.group(2))
    unit = (m.group(3) or "b").lower()
    mult = {"b": 1, "kb": 1024, "mb": 1024**2, "gb": 1024**3}.get(unit, 1)
    val = int(num * mult)
    if op in {">", ">="}:
        return (val + 1 if op == ">" else val), None
    if op in {"<", "<="}:
        return None, (max(0, val - 1) if op == "<" else val)
    return val, None


_TYPE_ALIASES = {
    "folder": "folder",
    "folders": "folder",
    "dir": "folder",
    "photo": "photo",
    "photos": "photo",
    "image": "photo",
    "images": "photo",
    "music": "music",
    "track": "music",
    "tracks": "music",
    "audio": "music",
    "video": "video",
    "videos": "video",
    "movie": "video",
    "book": "book",
    "books": "book",
    "doc": "document",
    "docs": "document",
    "document": "document",
    "documents": "document",
}


def parse_search_query(raw_q: str) -> dict:
    """Parse inline operators (type:, drive:, year:, after:, before:, size:) & quoted phrases."""
    parsed = {
        "free_text": "",
        "phrases": [],
        "type": None,
        "drive": None,
        "date_from": None,
        "date_to": None,
        "min_size": None,
        "max_size": None,
    }
    raw = (raw_q or "").strip()
    if not raw:
        return parsed

    try:
        tokens = shlex.split(raw)
    except ValueError:
        tokens = raw.split()

    free_parts: list[str] = []
    for tok in tokens:
        if ":" in tok and not tok.startswith(":"):
            k, v = tok.split(":", 1)
            kl = k.lower().strip()
            v_clean = v.strip()
            if kl == "type" and v_clean.lower() in _TYPE_ALIASES:
                parsed["type"] = _TYPE_ALIASES[v_clean.lower()]
                continue
            if kl == "drive" and v_clean:
                parsed["drive"] = v_clean
                continue
            if kl == "year" and v_clean.isdigit() and len(v_clean) == 4:
                parsed["date_from"] = f"{v_clean}-01-01"
                parsed["date_to"] = f"{v_clean}-12-31"
                continue
            if kl == "after" and v_clean:
                parsed["date_from"] = v_clean
                continue
            if kl == "before" and v_clean:
                parsed["date_to"] = v_clean
                continue
            if kl == "size" and v_clean:
                mn, mx = _parse_size_expr(v_clean)
                if mn is not None:
                    parsed["min_size"] = mn
                if mx is not None:
                    parsed["max_size"] = mx
                continue

        if " " in tok:
            parsed["phrases"].append(tok)
        free_parts.append(tok)

    parsed["free_text"] = " ".join(free_parts).strip()
    return parsed


def _build_fts_match_expr(free_text: str, phrases: list[str]) -> str:
    parts: list[str] = []
    for ph in phrases:
        cleaned = _FTS_STRIP_RE.sub(" ", ph).strip()
        if cleaned:
            parts.append('"' + cleaned.replace('"', '""') + '"')
    # Remaining words
    for word in free_text.split():
        cleaned = _FTS_STRIP_RE.sub(" ", word).strip()
        for sub in cleaned.split():
            if sub:
                parts.append('"' + sub.replace('"', '""') + '"*')
    # Deduplicate while preserving order
    seen: set[str] = set()
    uniq: list[str] = []
    for p in parts:
        if p not in seen:
            seen.add(p)
            uniq.append(p)
    return " ".join(uniq)


def _damerau_levenshtein(a: str, b: str, max_dist: int = 2) -> int:
    if abs(len(a) - len(b)) > max_dist:
        return max_dist + 1
    la, lb = len(a), len(b)
    d = [[0] * (lb + 1) for _ in range(la + 1)]
    for i in range(la + 1):
        d[i][0] = i
    for j in range(lb + 1):
        d[0][j] = j
    for i in range(1, la + 1):
        row_min = max_dist + 1
        for j in range(1, lb + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            val = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                val = min(val, d[i - 2][j - 2] + cost)
            d[i][j] = val
            if val < row_min:
                row_min = val
        if row_min > max_dist:
            return max_dist + 1
    return d[la][lb]


def _score_relevance(title: str, rel_path: str, free_q: str, bm25_val: float, is_fuzzy: bool = False) -> float:
    if is_fuzzy:
        return -1000.0 + bm25_val
    ql = free_q.lower().strip()
    tl = (title or "").lower().strip()
    stem = Path(tl).stem if tl else ""
    if not ql:
        return 0.0
    score = 0.0
    if tl == ql or stem == ql:
        score += 10000.0
    elif tl.startswith(ql) or stem.startswith(ql):
        score += 5000.0
    elif ql in tl:
        score += 1000.0
    elif ql in (rel_path or "").lower():
        score += 300.0
    # bm25 in SQLite FTS5 is negative (more negative = better match)
    score += max(0.0, -bm25_val) * 10.0
    return score


_CAT_TO_ENTITY = {
    "folders": "folder",
    "photos": "photo",
    "music": "music",
    "tracks": "music",
    "videos": "video",
    "books": "book",
    "documents": "document",
}
_ENTITY_TO_CAT = {
    "folder": "folders",
    "photo": "photos",
    "music": "tracks",
    "video": "videos",
    "book": "books",
    "document": "documents",
}


def execute_global_search(
    q: str = "",
    category: str = "all",
    page: int = 1,
    limit: int = 20,
    drive: Optional[str] = None,
    item_type: Optional[str] = None,
    date_from: Optional[str] = None,
    date_to: Optional[str] = None,
    min_size: Optional[int] = None,
    max_size: Optional[int] = None,
    fuzzy: bool = True,
    profile: Optional[dict] = None,
    allowed_online: Optional[dict[str, Path]] = None,
) -> dict:
    parsed = parse_search_query(q)
    eff_type = _TYPE_ALIASES.get((item_type or "").strip().lower()) or parsed["type"]
    if category != "all" and category in _CAT_TO_ENTITY:
        eff_type = _CAT_TO_ENTITY[category]
    eff_drive = (drive or "").strip() or parsed["drive"]
    eff_from = (date_from or "").strip() or parsed["date_from"]
    eff_to = (date_to or "").strip() or parsed["date_to"]
    eff_min = min_size if min_size is not None else parsed["min_size"]
    eff_max = max_size if max_size is not None else parsed["max_size"]
    free_q = parsed["free_text"]
    fts_expr = _build_fts_match_expr(free_q, parsed["phrases"])

    has_any_filter = any([eff_type, eff_drive, eff_from, eff_to, eff_min is not None, eff_max is not None])
    if not free_q and not has_any_filter:
        empty_totals = {"folders": 0, "photos": 0, "music": 0, "videos": 0, "books": 0, "documents": 0}
        empty_more = {k: False for k in empty_totals}
        return {
            "query": q,
            "folders": [],
            "photos": [],
            "tracks": [],
            "videos": [],
            "books": [],
            "documents": [],
            "totals": empty_totals,
            "has_more": empty_more,
            "page": page,
            "limit": limit,
            "parsed_filters": parsed,
            "total": 0,
        }

    online = allowed_online if allowed_online is not None else get_online_drives()
    if not online or (eff_drive and eff_drive not in online):
        empty_totals = {"folders": 0, "photos": 0, "music": 0, "videos": 0, "books": 0, "documents": 0}
        empty_more = {k: False for k in empty_totals}
        return {
            "query": q,
            "folders": [],
            "photos": [],
            "tracks": [],
            "videos": [],
            "books": [],
            "documents": [],
            "totals": empty_totals,
            "has_more": empty_more,
            "page": page,
            "limit": limit,
            "parsed_filters": parsed,
            "total": 0,
        }

    where_parts: list[str] = []
    params: list = []

    if eff_drive:
        where_parts.append("drive = ?")
        params.append(eff_drive)
    else:
        ph = ",".join("?" for _ in online.keys())
        where_parts.append(f"drive IN ({ph})")
        params.extend(online.keys())

    if eff_type:
        where_parts.append("entity_type = ?")
        params.append(eff_type)
    if eff_from:
        where_parts.append("substr(item_date, 1, 10) >= ?")
        params.append(eff_from[:10])
    if eff_to:
        where_parts.append("substr(item_date, 1, 10) <= ? AND item_date != ''")
        params.append(eff_to[:10])
    if eff_min is not None:
        where_parts.append("size_bytes >= ?")
        params.append(eff_min)
    if eff_max is not None:
        where_parts.append("size_bytes <= ?")
        params.append(eff_max)

    with _db_lock:
        conn = get_db()
        try:
            fts_cnt = conn.execute("SELECT COUNT(*) AS c FROM search_fts").fetchone()["c"]
        finally:
            conn.close()

    if fts_cnt == 0:
        rebuild_search_index(scan_files=True)

    offset = max(0, (page - 1) * limit)
    sql_paged_total: Optional[int] = None

    with _db_lock:
        conn = get_db()
        try:
            candidates: list[dict] = []
            if eff_type:
                # Single-category query: use SQL-level COUNT(*) + LIMIT/OFFSET (no 600-row ceiling)
                if fts_expr:
                    cnt_sql = f"SELECT COUNT(*) AS c FROM search_fts WHERE search_fts MATCH ? AND {' AND '.join(where_parts)}"
                    sql = f"""
                        SELECT entity_type, entity_id, drive, rel_path, title, subtitle, size_bytes, item_date,
                               bm25(search_fts, 0.0, 1.5, 5.0, 2.5, 1.0) AS rank_score,
                               snippet(search_fts, 6, '[', ']', '...', 14) AS body_snippet
                        FROM search_fts
                        WHERE search_fts MATCH ? AND {' AND '.join(where_parts)}
                        ORDER BY rank_score ASC
                        LIMIT ? OFFSET ?
                    """
                    try:
                        sql_paged_total = int(conn.execute(cnt_sql, [fts_expr, *params]).fetchone()["c"])
                        rows = conn.execute(sql, [fts_expr, *params, limit, offset]).fetchall()
                        for r in rows:
                            d = dict(r)
                            d["fuzzy_match"] = False
                            d["score"] = _score_relevance(d["title"], d["rel_path"], free_q, float(d["rank_score"] or 0.0))
                            candidates.append(d)
                    except sqlite3.OperationalError:
                        candidates = []
                        sql_paged_total = None
                else:
                    cnt_sql = f"SELECT COUNT(*) AS c FROM search_fts WHERE {' AND '.join(where_parts)}"
                    sql = f"""
                        SELECT entity_type, entity_id, drive, rel_path, title, subtitle, size_bytes, item_date,
                               0.0 AS rank_score, '' AS body_snippet
                        FROM search_fts
                        WHERE {' AND '.join(where_parts)}
                        ORDER BY LOWER(title) ASC
                        LIMIT ? OFFSET ?
                    """
                    sql_paged_total = int(conn.execute(cnt_sql, params).fetchone()["c"])
                    rows = conn.execute(sql, [*params, limit, offset]).fetchall()
                    for r in rows:
                        d = dict(r)
                        d["fuzzy_match"] = False
                        d["score"] = 0.0
                        candidates.append(d)
            elif fts_expr:
                sql = f"""
                    SELECT entity_type, entity_id, drive, rel_path, title, subtitle, size_bytes, item_date,
                           bm25(search_fts, 0.0, 1.5, 5.0, 2.5, 1.0) AS rank_score,
                           snippet(search_fts, 6, '[', ']', '...', 14) AS body_snippet
                    FROM search_fts
                    WHERE search_fts MATCH ? AND {' AND '.join(where_parts)}
                    LIMIT 600
                """
                try:
                    rows = conn.execute(sql, [fts_expr, *params]).fetchall()
                    for r in rows:
                        d = dict(r)
                        d["fuzzy_match"] = False
                        d["score"] = _score_relevance(d["title"], d["rel_path"], free_q, float(d["rank_score"] or 0.0))
                        candidates.append(d)
                except sqlite3.OperationalError:
                    candidates = []
            else:
                sql = f"""
                    SELECT entity_type, entity_id, drive, rel_path, title, subtitle, size_bytes, item_date,
                           0.0 AS rank_score, '' AS body_snippet
                    FROM search_fts
                    WHERE {' AND '.join(where_parts)}
                    LIMIT 600
                """
                rows = conn.execute(sql, params).fetchall()
                for r in rows:
                    d = dict(r)
                    d["fuzzy_match"] = False
                    d["score"] = 0.0
                    candidates.append(d)

            # Fuzzy fallback when strict FTS returns fewer than limit (and not already deep-paged)
            if fuzzy and free_q and len(free_q) >= 3 and offset == 0 and len(candidates) < limit and (sql_paged_total or 0) == 0:
                seen_keys = {(c["entity_type"], c["entity_id"]) for c in candidates}
                max_dist = 1 if len(free_q) <= 5 else 2
                ql = free_q.lower()
                q_tokens = [t for t in _FTS_STRIP_RE.sub(" ", ql).split() if len(t) >= 3]
                if q_tokens:
                    pool_sql = f"""
                        SELECT entity_type, entity_id, drive, rel_path, title, subtitle, size_bytes, item_date
                        FROM search_fts
                        WHERE {' AND '.join(where_parts)}
                        LIMIT 1500
                    """
                    pool_rows = conn.execute(pool_sql, params).fetchall()
                    for r in pool_rows:
                        key = (r["entity_type"], r["entity_id"])
                        if key in seen_keys:
                            continue
                        tl = (r["title"] or "").lower()
                        stem = Path(tl).stem
                        t_words = [w for w in _FTS_STRIP_RE.sub(" ", stem).split() if len(w) >= 3]
                        best = max_dist + 1
                        for qt in q_tokens:
                            for tw in t_words or [stem]:
                                dist = _damerau_levenshtein(qt, tw, max_dist)
                                if dist < best:
                                    best = dist
                        if best <= max_dist:
                            d = dict(r)
                            d["fuzzy_match"] = True
                            d["body_snippet"] = ""
                            d["score"] = _score_relevance(d["title"], d["rel_path"], free_q, -float(best), is_fuzzy=True)
                            candidates.append(d)
                            seen_keys.add(key)

            # Hydrate full rows per entity type
            ids_by_type: dict[str, list[int]] = {}
            for c in candidates:
                ids_by_type.setdefault(c["entity_type"], []).append(int(c["entity_id"]))

            hydrated: dict[tuple[str, int], dict] = {}
            if ids_by_type.get("folder"):
                ph = ",".join("?" for _ in ids_by_type["folder"])
                for r in conn.execute(f"SELECT id, drive, rel_path, name, parent_rel_path, modified_at FROM folders WHERE id IN ({ph})", ids_by_type["folder"]).fetchall():
                    hydrated[("folder", r["id"])] = dict(r)
            if ids_by_type.get("photo"):
                ph = ",".join("?" for _ in ids_by_type["photo"])
                for r in conn.execute(f"SELECT id, drive, rel_path, filename, media_type, taken_at, file_size FROM media WHERE id IN ({ph})", ids_by_type["photo"]).fetchall():
                    hydrated[("photo", r["id"])] = dict(r)
            if ids_by_type.get("music"):
                ph = ",".join("?" for _ in ids_by_type["music"])
                for r in conn.execute(f"SELECT id, drive, rel_path, filename, title, artist, album, duration, file_size FROM tracks WHERE id IN ({ph})", ids_by_type["music"]).fetchall():
                    hydrated[("music", r["id"])] = dict(r)
            if ids_by_type.get("video"):
                ph = ",".join("?" for _ in ids_by_type["video"])
                for r in conn.execute(f"SELECT id, drive, rel_path, title, folder_category, duration, resolution, resume_position_seconds, size_bytes FROM videos WHERE id IN ({ph})", ids_by_type["video"]).fetchall():
                    hydrated[("video", r["id"])] = dict(r)
            if ids_by_type.get("book"):
                ph = ",".join("?" for _ in ids_by_type["book"])
                for r in conn.execute(f"SELECT id, drive, file_path, title, author, format, audiobook_status FROM books WHERE id IN ({ph})", ids_by_type["book"]).fetchall():
                    hydrated[("book", r["id"])] = dict(r)
            if ids_by_type.get("document"):
                ph = ",".join("?" for _ in ids_by_type["document"])
                for r in conn.execute(f"SELECT id, drive, rel_path, filename, ext, size_bytes, modified_at FROM indexed_documents WHERE id IN ({ph})", ids_by_type["document"]).fetchall():
                    hydrated[("document", r["id"])] = dict(r)
        finally:
            conn.close()

    # Verify live online availability & group sorted results
    buckets: dict[str, list[dict]] = {
        "folders": [],
        "photos": [],
        "tracks": [],
        "videos": [],
        "books": [],
        "documents": [],
    }
    candidates.sort(key=lambda c: (-c["score"], str(c.get("title") or "").lower()))

    for c in candidates:
        et = c["entity_type"]
        eid = int(c["entity_id"])
        row = hydrated.get((et, eid))
        if not row:
            continue
        drv = row["drive"]
        root = online.get(drv)
        if root is None:
            continue
        if et == "folder":
            fp = (root / row["rel_path"]).resolve()
            if not (fp == root or fp.is_relative_to(root)) or not fp.is_dir():
                continue
        else:
            rp = row.get("rel_path") or row.get("file_path") or ""
            if not is_file_available(drv, rp, online):
                continue

        out_item = dict(row)
        out_item["fuzzy_match"] = c["fuzzy_match"]
        if et in {"document", "book"} and c.get("body_snippet"):
            out_item["snippet"] = c["body_snippet"]
        buckets[_ENTITY_TO_CAT[et]].append(out_item)

    totals = {
        "folders": len(buckets["folders"]),
        "photos": len(buckets["photos"]),
        "music": len(buckets["tracks"]),
        "videos": len(buckets["videos"]),
        "books": len(buckets["books"]),
        "documents": len(buckets["documents"]),
    }

    paged: dict[str, list[dict]] = {}
    has_more: dict[str, bool] = {}
    if sql_paged_total is not None and eff_type:
        target_bkey = _ENTITY_TO_CAT[eff_type]
        for bkey, tkey in [
            ("folders", "folders"),
            ("photos", "photos"),
            ("tracks", "music"),
            ("videos", "videos"),
            ("books", "books"),
            ("documents", "documents"),
        ]:
            items = buckets[bkey]
            paged[bkey] = items
            if bkey == target_bkey:
                totals[tkey] = max(sql_paged_total, len(items))
                has_more[tkey] = (offset + len(items)) < totals[tkey]
            else:
                has_more[tkey] = False
    else:
        for bkey, tkey in [
            ("folders", "folders"),
            ("photos", "photos"),
            ("tracks", "music"),
            ("videos", "videos"),
            ("books", "books"),
            ("documents", "documents"),
        ]:
            items = buckets[bkey]
            paged[bkey] = items[offset : offset + limit]
            has_more[tkey] = (offset + limit) < len(items)

    return {
        "query": q,
        "folders": paged["folders"],
        "photos": paged["photos"],
        "tracks": paged["tracks"],
        "videos": paged["videos"],
        "books": paged["books"],
        "documents": paged["documents"],
        "totals": totals,
        "has_more": has_more,
        "page": page,
        "limit": limit,
        "parsed_filters": parsed,
        "total": sum(totals.values()),
    }
