import asyncio
import os
import uuid
from datetime import datetime, timedelta
from difflib import SequenceMatcher
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel

from backend.core.auth import (
    get_allowed_online_drives,
    get_online_drives,
    get_request_profile_id,
    is_file_available,
    resolve_safe_path,
)
import backend.core.config as cfg_mod
from backend.core.config import BOOK_COVER_DIR, DRIVES, find_ffmpeg


def _active_book_cover_dir() -> Path:
    if BOOK_COVER_DIR != cfg_mod.BOOK_COVER_DIR:
        return BOOK_COVER_DIR
    return cfg_mod.get_cache_books_dir()
from backend.core.database import _db_lock, get_db
from backend.services.audit import record_audit
from backend.services.trash import move_to_trash
from backend.services.uploads import save_upload_atomically
from books import (
    BOOK_EXTS,
    compute_fast_book_hash,
    ensure_placeholder_cover,
    extract_book_chapters,
    get_books_status,
    get_pdf_page_count,
    get_pdf_toc,
    index_book_file,
    init_books_db,
    render_pdf_page_png,
    render_pdf_page_thumb_webp,
    scan_books_drives,
)

router = APIRouter()

init_books_db(get_db, _db_lock)


class BookProgressRequest(BaseModel):
    resume_position_seconds: float = 0.0
    resume_chapter_index: int = 0
    playback_speed: Optional[float] = None
    current_page: Optional[int] = None
    current_chapter: Optional[int] = None
    scroll_ratio: Optional[float] = None
    progress_pct: Optional[float] = None
    completed: Optional[bool] = None


class BookImportRequest(BaseModel):
    drive: str
    path: str


class BookRelinkRequest(BaseModel):
    drive: str
    rel_path: str


class BookmarkCreateRequest(BaseModel):
    page_number: int = 0
    chapter_index: int = 0
    scroll_ratio: float = 0.0
    label: str = ""


class AnnotationCreateRequest(BaseModel):
    page_number: int = 0
    chapter_index: int = 0
    selected_text: str
    note: str = ""
    color: str = "amber"


class AnnotationUpdateRequest(BaseModel):
    note: Optional[str] = None
    color: Optional[str] = None


class ReadingSessionRequest(BaseModel):
    duration_sec: int
    pages_delta: int = 0
    started_at: Optional[str] = None


def _ensure_book_uid_and_hash(conn, book: dict, target: Optional[Path] = None) -> dict:
    uid = (book.get("book_uid") or "").strip()
    fhash = (book.get("file_hash") or "").strip()
    changed = False
    if not uid:
        uid = str(uuid.uuid4())
        book["book_uid"] = uid
        changed = True
    if not fhash and target is not None and target.exists() and target.is_file():
        fhash = compute_fast_book_hash(target)
        book["file_hash"] = fhash
        changed = True
    if changed:
        conn.execute(
            "UPDATE books SET book_uid = ?, file_hash = ? WHERE id = ?",
            (uid, fhash, book["id"]),
        )
    return book


def _resolve_book_or_error(book_id: int) -> tuple[Optional[dict], Optional[Path], Optional[JSONResponse]]:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                return None, None, JSONResponse(status_code=404, content={"error": "book_not_found", "detail": "Book not found"})
            book = dict(row)
            online = get_online_drives()
            if book["drive"] not in online:
                return None, None, JSONResponse(
                    status_code=503,
                    content={"error": "drive_offline", "drive": book["drive"], "book_id": book_id},
                )
            root = online[book["drive"]]
            target = (root / book["file_path"].replace("\\", "/").strip("/")).resolve()
            if not target.is_relative_to(root) or not target.exists() or not target.is_file():
                book = _ensure_book_uid_and_hash(conn, book, None)
                conn.commit()
                return None, None, JSONResponse(
                    status_code=404,
                    content={
                        "error": "book_file_missing",
                        "book_id": book_id,
                        "book_uid": book["book_uid"],
                        "relink_supported": True,
                    },
                )
            book = _ensure_book_uid_and_hash(conn, book, target)
            conn.commit()
            return book, target, None
        finally:
            conn.close()


@router.get("/api/books/status")
async def books_status():
    return get_books_status(DRIVES, find_ffmpeg)


@router.get("/api/books/analytics")
async def get_books_analytics(request: Request):
    pid = get_request_profile_id(request)
    cutoff_30d = (datetime.now() - timedelta(days=30)).strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            books_rows = conn.execute(
                """
                SELECT b.id AS book_id, b.book_uid, b.title, b.format,
                       COALESCE(s.progress_pct, 0.0) AS progress_pct,
                       COALESCE(s.completed, 0) AS completed,
                       COALESCE(s.total_read_seconds, 0) AS total_read_seconds,
                       COALESCE(s.updated_at, b.added_at) AS updated_at
                FROM books b
                LEFT JOIN book_reading_state s ON s.book_uid = b.book_uid AND s.profile_id = ?
                ORDER BY updated_at DESC
                """,
                (pid,),
            ).fetchall()
            sess_rows = conn.execute(
                "SELECT * FROM book_reading_sessions WHERE profile_id = ? ORDER BY ended_at DESC LIMIT 30",
                (pid,),
            ).fetchall()
            days_row = conn.execute(
                "SELECT COUNT(DISTINCT substr(started_at, 1, 10)) AS days FROM book_reading_sessions WHERE profile_id = ? AND started_at >= ?",
                (pid, cutoff_30d),
            ).fetchone()
            tot_row = conn.execute(
                "SELECT COALESCE(SUM(total_read_seconds), 0) AS sec FROM book_reading_state WHERE profile_id = ?",
                (pid,),
            ).fetchone()
        finally:
            conn.close()

    stats = [dict(r) for r in books_rows]
    completed_cnt = sum(1 for s in stats if s["completed"] == 1)
    in_progress_cnt = sum(1 for s in stats if s["completed"] == 0 and float(s["progress_pct"] or 0) > 0)
    return {
        "total_read_seconds": int(tot_row["sec"] or 0),
        "books_total": len(stats),
        "books_completed": completed_cnt,
        "books_in_progress": in_progress_cnt,
        "active_days_30d": int(days_row["days"] or 0),
        "recent_sessions": [dict(r) for r in sess_rows],
        "book_stats": stats,
    }


@router.get("/api/books")
async def list_books(
    request: Request,
    q: str = Query(""),
    drive: Optional[str] = Query(None),
    include_offline: bool = Query(False),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT b.*,
                       COALESCE(s.progress_pct, 0.0) AS progress_pct,
                       COALESCE(s.current_page, 1) AS current_page,
                       COALESCE(s.current_chapter, 0) AS current_chapter,
                       COALESCE(s.total_read_seconds, 0) AS total_read_seconds,
                       COALESCE(s.completed, 0) AS completed
                FROM books b
                LEFT JOIN book_reading_state s ON s.book_uid = b.book_uid AND s.profile_id = ?
                ORDER BY b.id DESC
                """,
                (pid,),
            ).fetchall()
        finally:
            conn.close()

    items: list[dict] = []
    for r in rows:
        d = dict(r)
        drv = d["drive"]
        if drv not in online:
            d["available"] = False
            d["unavailable_reason"] = "drive_offline"
        elif not is_file_available(drv, d["file_path"], online):
            d["available"] = False
            d["unavailable_reason"] = "file_missing"
        else:
            d["available"] = True
            d["unavailable_reason"] = None
        if include_offline or d["available"]:
            items.append(d)

    ql = q.strip().lower()
    if ql:
        items = [b for b in items if ql in b["title"].lower() or ql in (b["author"] or "").lower()]
    if drive and drive != "ALL":
        items = [b for b in items if b["drive"] == drive]

    total = len(items)
    paged = items[offset : offset + limit]
    return {"total": total, "items": paged, "continue_listening": []}


@router.post("/api/books/import")
async def import_book_from_hdd(payload: BookImportRequest):
    root, target = resolve_safe_path(payload.drive, payload.path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found on drive")
    if target.suffix.lower() not in BOOK_EXTS:
        raise HTTPException(status_code=400, detail="Unsupported book format (expected .pdf, .epub, .txt, or .md)")
    rec = index_book_file(payload.drive, root, target, _active_book_cover_dir(), get_db, _db_lock)
    if not rec:
        raise HTTPException(status_code=500, detail="Failed to index book")
    return {"status": "ok", "book": rec}


@router.post("/api/books/upload")
async def upload_book(
    request: Request,
    drive: str = Form(...),
    files: List[UploadFile] = File(...),
):
    root, _ = resolve_safe_path(drive, "")
    books_dir = root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    uploaded = []
    for upload in files:
        if not upload.filename:
            continue
        safe_name = Path(upload.filename).name
        if not safe_name or safe_name in {".", ".."}:
            await upload.close()
            continue
        ext = Path(safe_name).suffix.lower()
        if ext not in BOOK_EXTS:
            await upload.close()
            continue
        res = await save_upload_atomically(
            upload,
            books_dir,
            root,
            drive,
            safe_name=safe_name,
            conflict_mode="overwrite",
            overwrite=True,
        )
        rec = index_book_file(drive, root, res["path"], _active_book_cover_dir(), get_db, _db_lock)
        if rec:
            uploaded.append(rec)
    if uploaded:
        record_audit("file_uploaded", target=f"{drive}/Books", details=f"count={len(uploaded)}", request=request)
    return {"status": "ok", "uploaded_count": len(uploaded), "uploaded": uploaded}


@router.post("/api/books/scan")
async def scan_books():
    count = await asyncio.to_thread(scan_books_drives, DRIVES, _active_book_cover_dir(), get_db, _db_lock, find_ffmpeg)
    return {"status": "done", "indexed": count}


@router.get("/api/books/{book_id}")
async def get_book_detail(book_id: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    if book["format"] == "pdf" and (not book.get("chapter_count") or book["chapter_count"] <= 0):
        page_count = get_pdf_page_count(target)
        if page_count > 0:
            book["chapter_count"] = page_count
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE books SET chapter_count = ? WHERE id = ?", (page_count, book_id))
                    conn.commit()
                finally:
                    conn.close()
    book["chapters"] = []
    book["jobs"] = []
    return book


@router.get("/api/books/{book_id}/relink-candidates")
async def get_relink_candidates(book_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
        finally:
            conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="Book not found")
    book = dict(row)
    target_hash = (book.get("file_hash") or "").strip().lower()
    target_name = Path(book["file_path"]).name.lower()
    target_stem = Path(book["file_path"]).stem.lower()
    online = get_online_drives()

    candidates: list[dict] = []
    skip = {".nodecloud_trash", ".nodecloud_uploads", ".transcode_cache", "$recycle.bin", "system volume information"}
    for drv, root in online.items():
        for dp, dns, fns in os.walk(root, followlinks=False):
            dns[:] = [d for d in dns if not d.startswith(".") and d.lower() not in skip]
            for fn in fns:
                if fn.startswith("."):
                    continue
                fp = Path(dp) / fn
                if fp.suffix.lower() not in BOOK_EXTS:
                    continue
                rel = fp.relative_to(root).as_posix()
                try:
                    sz = fp.stat().st_size
                except OSError:
                    continue
                exact = bool(target_hash) and compute_fast_book_hash(fp).lower() == target_hash
                sim = SequenceMatcher(None, target_stem, fp.stem.lower()).ratio()
                if exact or fn.lower() == target_name or sim >= 0.45:
                    candidates.append({
                        "drive": drv,
                        "rel_path": rel,
                        "size_bytes": sz,
                        "exact_hash_match": exact,
                        "_score": (10.0 if exact else sim),
                    })

    candidates.sort(key=lambda c: (-c["_score"], c["rel_path"].lower()))
    for c in candidates:
        c.pop("_score", None)
    return {"candidates": candidates[:15]}


@router.post("/api/books/{book_id}/relink")
async def relink_book(book_id: int, payload: BookRelinkRequest, request: Request):
    root, target = resolve_safe_path(payload.drive, payload.rel_path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="Relink target file not found")
    if target.suffix.lower() not in BOOK_EXTS:
        raise HTTPException(status_code=400, detail="Unsupported book format")

    rel = target.relative_to(root).as_posix()
    fmt = target.suffix.lstrip(".").lower()
    new_hash = compute_fast_book_hash(target)
    page_count = get_pdf_page_count(target) if fmt == "pdf" else len(extract_book_chapters(target, fmt))

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            book = _ensure_book_uid_and_hash(conn, dict(row), target)
            conn.execute(
                """
                UPDATE books
                SET drive = ?, file_path = ?, format = ?, file_hash = ?, chapter_count = ?
                WHERE id = ?
                """,
                (payload.drive, rel, fmt, new_hash, page_count, book_id),
            )
            conn.execute(
                "UPDATE book_reading_state SET file_hash = ? WHERE book_uid = ?",
                (new_hash, book["book_uid"]),
            )
            conn.commit()
            updated = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
        finally:
            conn.close()

    record_audit("book_relinked", target=f"{payload.drive}/{rel}", details=f"book_id={book_id}", request=request)
    return {"status": "relinked", "book": dict(updated)}


@router.get("/api/books/{book_id}/cover")
async def get_book_cover(book_id: int):
    bdir = _active_book_cover_dir()
    cover_path = bdir / f"{book_id}.webp"
    if not cover_path.exists():
        cover_path = BOOK_COVER_DIR / f"{book_id}.webp"
    if cover_path.exists():
        return FileResponse(cover_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})
    bdir.mkdir(parents=True, exist_ok=True)
    placeholder = ensure_placeholder_cover(bdir)
    return FileResponse(placeholder, media_type="image/webp", headers={"Cache-Control": "public, max-age=86400"})


@router.get("/api/books/{book_id}/chapters")
async def get_book_chapters_toc(book_id: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    fmt = (book.get("format") or target.suffix.lstrip(".")).lower()
    chapters = await asyncio.to_thread(extract_book_chapters, target, fmt)
    meta = [
        {
            "chapter_index": c["chapter_index"],
            "title": c["title"],
            "char_count": c["char_count"],
            "word_count": c["word_count"],
        }
        for c in chapters
    ]
    return {"book_id": book_id, "total_chapters": len(meta), "chapters": meta}


@router.get("/api/books/{book_id}/chapters/{chapter_index}")
async def get_book_single_chapter(book_id: int, chapter_index: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    fmt = (book.get("format") or target.suffix.lstrip(".")).lower()
    chapters = await asyncio.to_thread(extract_book_chapters, target, fmt)
    if not chapters or chapter_index < 0 or chapter_index >= len(chapters):
        raise HTTPException(status_code=404, detail="Chapter not found")
    ch = chapters[chapter_index]
    return {
        "book_id": book_id,
        "chapter_index": ch["chapter_index"],
        "title": ch["title"],
        "total_chapters": len(chapters),
        "content": ch["content"],
        "prev_index": chapter_index - 1 if chapter_index > 0 else None,
        "next_index": chapter_index + 1 if chapter_index + 1 < len(chapters) else None,
    }


@router.get("/api/books/{book_id}/content")
async def get_book_content(book_id: int, chapter: Optional[int] = Query(None, ge=0)):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    fmt = (book.get("format") or target.suffix.lstrip(".")).lower()
    if fmt == "pdf":
        page_count = get_pdf_page_count(target)
        return {
            "kind": "pdf",
            "title": book["title"],
            "author": book.get("author") or "Unknown",
            "page_count": page_count,
            "resume_page": int(book.get("resume_chapter_index") or 0),
        }
    if chapter is not None:
        chapters = await asyncio.to_thread(extract_book_chapters, target, fmt)
        if not chapters or chapter >= len(chapters):
            raise HTTPException(status_code=404, detail="Chapter not found")
        ch = chapters[chapter]
        return {
            "kind": "text",
            "title": book["title"],
            "author": book.get("author") or "Unknown",
            "chapter_index": chapter,
            "total_chapters": len(chapters),
            "content": ch["content"],
        }
    if fmt in {"txt", "md"}:
        text = target.read_text(encoding="utf-8", errors="replace")
        return {
            "kind": "text",
            "title": book["title"],
            "author": book.get("author") or "Unknown",
            "content": text,
        }
    return {
        "kind": "file",
        "format": fmt,
        "title": book["title"],
        "author": book.get("author") or "Unknown",
    }


@router.get("/api/books/{book_id}/toc")
async def get_book_pdf_toc(book_id: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    if target.suffix.lower() != ".pdf":
        raise HTTPException(status_code=400, detail="Book is not a PDF")
    toc, page_count = await asyncio.to_thread(get_pdf_toc, target)
    return {"book_id": book_id, "page_count": page_count, "toc": toc}


@router.get("/api/books/{book_id}/page/{page_num}/thumb")
async def get_book_pdf_page_thumb(book_id: int, page_num: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    if target.suffix.lower() != ".pdf":
        raise HTTPException(status_code=400, detail="Book is not a PDF")
    bdir = _active_book_cover_dir()
    bdir.mkdir(parents=True, exist_ok=True)
    out_path = bdir / "pages" / book["book_uid"] / f"{page_num}.webp"
    res = await asyncio.to_thread(render_pdf_page_thumb_webp, target, page_num, out_path)
    if res is None or not res.exists():
        raise HTTPException(status_code=404, detail="Page not found or PyMuPDF unavailable")
    return FileResponse(res, media_type="image/webp")


@router.get("/api/books/{book_id}/page/{page_num}")
async def get_book_pdf_page_by_path(
    book_id: int,
    page_num: int,
    scale: float = Query(1.6, ge=0.5, le=2.5),
):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    if target.suffix.lower() != ".pdf":
        raise HTTPException(status_code=400, detail="Book is not a PDF")
    png_bytes = await asyncio.to_thread(render_pdf_page_png, target, page_num, scale)
    if png_bytes is None:
        raise HTTPException(status_code=404, detail="Page not found or PyMuPDF unavailable")
    return Response(content=png_bytes, media_type="image/png", headers={"Cache-Control": "public, max-age=3600"})


@router.get("/api/books/{book_id}/page")
async def get_book_pdf_page(
    book_id: int,
    page: int = Query(0, ge=0),
    scale: float = Query(1.6, ge=0.5, le=2.5),
):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    if target.suffix.lower() != ".pdf":
        raise HTTPException(status_code=400, detail="Book is not a PDF")
    png_bytes = await asyncio.to_thread(render_pdf_page_png, target, page, scale)
    if png_bytes is None:
        raise HTTPException(status_code=404, detail="Page not found or PyMuPDF unavailable")
    return Response(content=png_bytes, media_type="image/png", headers={"Cache-Control": "public, max-age=3600"})


@router.get("/api/books/{book_id}/raw")
async def get_book_raw(book_id: int):
    book, target, err = _resolve_book_or_error(book_id)
    if err:
        return err
    media_type = "application/pdf" if target.suffix.lower() == ".pdf" else "application/octet-stream"
    return FileResponse(
        path=target,
        media_type=media_type,
        headers={"Content-Disposition": f'inline; filename="{target.name}"'},
    )


@router.post("/api/books/{book_id}/progress")
async def save_book_progress(book_id: int, payload: BookProgressRequest, request: Request):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    auth_ctx = getattr(request.state, "auth", {}) or {}
    dev_id = auth_ctx.get("device_id")
    dev_name = auth_ctx.get("device_name") or "Unknown Device"

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            book = _ensure_book_uid_and_hash(conn, dict(row), None)
            uid = book["book_uid"]
            fhash = book.get("file_hash") or ""

            cur_chap = payload.current_chapter if payload.current_chapter is not None else max(0, payload.resume_chapter_index)
            cur_page = payload.current_page if payload.current_page is not None else (cur_chap + 1)
            scroll = max(0.0, min(1.0, float(payload.scroll_ratio if payload.scroll_ratio is not None else 0.0)))
            total_units = max(1, int(book.get("chapter_count") or 1))
            pct = (
                max(0.0, min(100.0, float(payload.progress_pct)))
                if payload.progress_pct is not None
                else round(min(100.0, ((cur_chap + 1) / total_units) * 100.0), 1)
            )
            done = 1 if (payload.completed is True or pct >= 99.0) else 0
            comp_at = now_str if done else None

            conn.execute(
                """
                INSERT INTO book_reading_state (
                    profile_id, book_uid, file_hash, current_page, current_chapter, scroll_ratio,
                    progress_pct, completed, completed_at, last_device_id, last_device_name, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(profile_id, book_uid) DO UPDATE SET
                    file_hash = CASE WHEN excluded.file_hash != '' THEN excluded.file_hash ELSE book_reading_state.file_hash END,
                    current_page = excluded.current_page,
                    current_chapter = excluded.current_chapter,
                    scroll_ratio = excluded.scroll_ratio,
                    progress_pct = excluded.progress_pct,
                    completed = CASE WHEN excluded.completed = 1 THEN 1 ELSE book_reading_state.completed END,
                    completed_at = COALESCE(book_reading_state.completed_at, excluded.completed_at),
                    last_device_id = excluded.last_device_id,
                    last_device_name = excluded.last_device_name,
                    updated_at = excluded.updated_at
                """,
                (pid, uid, fhash, cur_page, cur_chap, scroll, pct, done, comp_at, dev_id, dev_name, now_str),
            )
            if pid == 1:
                conn.execute(
                    "UPDATE books SET resume_position_seconds = ?, resume_chapter_index = ?, last_played_at = ? WHERE id = ?",
                    (max(0.0, payload.resume_position_seconds), cur_chap, now_str, book_id),
                )
            conn.commit()
        finally:
            conn.close()
    return {"status": "saved", "book_uid": uid}


@router.get("/api/books/{book_id}/state")
async def get_book_state(book_id: int, request: Request):
    pid = get_request_profile_id(request)
    auth_ctx = getattr(request.state, "auth", {}) or {}
    caller_dev_id = auth_ctx.get("device_id")

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            book = _ensure_book_uid_and_hash(conn, dict(row), None)
            conn.commit()
            st = conn.execute(
                "SELECT * FROM book_reading_state WHERE profile_id = ? AND book_uid = ?",
                (pid, book["book_uid"]),
            ).fetchone()
        finally:
            conn.close()

    if not st:
        return {"state": None, "is_other_device": False}
    state = dict(st)
    is_other = (
        caller_dev_id is not None
        and state.get("last_device_id") is not None
        and int(state["last_device_id"]) != int(caller_dev_id)
    )
    return {"state": state, "is_other_device": is_other}


def _book_uid_for_id(conn, book_id: int) -> str:
    row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="Book not found")
    book = _ensure_book_uid_and_hash(conn, dict(row), None)
    return book["book_uid"]


@router.get("/api/books/{book_id}/bookmarks")
async def list_bookmarks(book_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            conn.commit()
            rows = conn.execute(
                "SELECT * FROM book_bookmarks WHERE profile_id = ? AND book_uid = ? ORDER BY created_at DESC, id DESC",
                (pid, uid),
            ).fetchall()
        finally:
            conn.close()
    return {"bookmarks": [dict(r) for r in rows]}


@router.post("/api/books/{book_id}/bookmarks")
async def create_bookmark(book_id: int, payload: BookmarkCreateRequest, request: Request):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            cur = conn.execute(
                """
                INSERT INTO book_bookmarks (profile_id, book_uid, page_number, chapter_index, scroll_ratio, label, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (pid, uid, payload.page_number, payload.chapter_index, payload.scroll_ratio, payload.label.strip(), now_str),
            )
            conn.commit()
            row = conn.execute("SELECT * FROM book_bookmarks WHERE id = ?", (cur.lastrowid,)).fetchone()
        finally:
            conn.close()
    return {"bookmark": dict(row)}


@router.delete("/api/books/{book_id}/bookmarks/{bookmark_id}")
async def delete_bookmark(book_id: int, bookmark_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            cur = conn.execute(
                "DELETE FROM book_bookmarks WHERE id = ? AND book_uid = ? AND profile_id = ?",
                (bookmark_id, uid, pid),
            )
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Bookmark not found")
        finally:
            conn.close()
    return {"status": "deleted"}


@router.get("/api/books/{book_id}/annotations")
async def list_annotations(book_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            conn.commit()
            rows = conn.execute(
                "SELECT * FROM book_annotations WHERE profile_id = ? AND book_uid = ? ORDER BY chapter_index ASC, page_number ASC, id DESC",
                (pid, uid),
            ).fetchall()
        finally:
            conn.close()
    return {"annotations": [dict(r) for r in rows]}


@router.post("/api/books/{book_id}/annotations")
async def create_annotation(book_id: int, payload: AnnotationCreateRequest, request: Request):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    color = payload.color if payload.color in {"amber", "green", "blue", "pink"} else "amber"
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            cur = conn.execute(
                """
                INSERT INTO book_annotations (profile_id, book_uid, page_number, chapter_index, selected_text, note, color, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (pid, uid, payload.page_number, payload.chapter_index, payload.selected_text.strip(), payload.note.strip(), color, now_str, now_str),
            )
            conn.commit()
            row = conn.execute("SELECT * FROM book_annotations WHERE id = ?", (cur.lastrowid,)).fetchone()
        finally:
            conn.close()
    return {"annotation": dict(row)}


@router.patch("/api/books/{book_id}/annotations/{annotation_id}")
async def update_annotation(book_id: int, annotation_id: int, payload: AnnotationUpdateRequest, request: Request):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            row = conn.execute(
                "SELECT * FROM book_annotations WHERE id = ? AND book_uid = ? AND profile_id = ?",
                (annotation_id, uid, pid),
            ).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Annotation not found")
            new_note = payload.note.strip() if payload.note is not None else row["note"]
            new_color = payload.color if payload.color in {"amber", "green", "blue", "pink"} else row["color"]
            conn.execute(
                "UPDATE book_annotations SET note = ?, color = ?, updated_at = ? WHERE id = ?",
                (new_note, new_color, now_str, annotation_id),
            )
            conn.commit()
            updated = conn.execute("SELECT * FROM book_annotations WHERE id = ?", (annotation_id,)).fetchone()
        finally:
            conn.close()
    return {"annotation": dict(updated)}


@router.delete("/api/books/{book_id}/annotations/{annotation_id}")
async def delete_annotation(book_id: int, annotation_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            uid = _book_uid_for_id(conn, book_id)
            cur = conn.execute(
                "DELETE FROM book_annotations WHERE id = ? AND book_uid = ? AND profile_id = ?",
                (annotation_id, uid, pid),
            )
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Annotation not found")
        finally:
            conn.close()
    return {"status": "deleted"}


@router.post("/api/books/{book_id}/reading-session")
async def record_reading_session(book_id: int, payload: ReadingSessionRequest, request: Request):
    pid = get_request_profile_id(request)
    dur = max(0, min(14400, int(payload.duration_sec)))
    pages = max(0, min(500, int(payload.pages_delta)))
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    started = payload.started_at or now_str
    auth_ctx = getattr(request.state, "auth", {}) or {}
    dev_id = auth_ctx.get("device_id")
    dev_name = auth_ctx.get("device_name") or "Unknown Device"

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            book = _ensure_book_uid_and_hash(conn, dict(row), None)
            uid = book["book_uid"]
            conn.execute(
                """
                INSERT INTO book_reading_sessions (profile_id, book_uid, device_id, device_name, duration_sec, pages_delta, started_at, ended_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (pid, uid, dev_id, dev_name, dur, pages, started, now_str),
            )
            conn.execute(
                """
                INSERT INTO book_reading_state (profile_id, book_uid, file_hash, total_read_seconds, last_device_id, last_device_name, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(profile_id, book_uid) DO UPDATE SET
                    total_read_seconds = book_reading_state.total_read_seconds + excluded.total_read_seconds,
                    updated_at = excluded.updated_at
                """,
                (pid, uid, book.get("file_hash") or "", dur, dev_id, dev_name, now_str),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "recorded", "duration_sec": dur}


@router.delete("/api/books/{book_id}")
async def delete_book(book_id: int, request: Request, permanent: bool = Query(False)):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Book not found")
    book = dict(row)

    root, src = resolve_safe_path(book["drive"], book["file_path"])

    if not permanent:
        if src.exists() and src.is_file():
            rec = move_to_trash(book["drive"], src, root, item_type="book")
            record_audit("item_trashed", target=f"{book['drive']}/{book['file_path']}", details=f"trash_id={rec['id']}", request=request)
            return {"status": "trashed", "id": book_id, "trash_id": rec["id"], "trash": rec}
        # Only remove DB rows if drive is online and file is already confirmed absent on disk.
        (_active_book_cover_dir() / f"{book_id}.webp").unlink(missing_ok=True)
        (BOOK_COVER_DIR / f"{book_id}.webp").unlink(missing_ok=True)
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (book_id,))
                conn.execute("DELETE FROM books WHERE id = ?", (book_id,))
                conn.commit()
            finally:
                conn.close()
        return {"status": "deleted", "id": book_id}

    if src.exists() and src.is_file():
        src.unlink(missing_ok=True)
    (_active_book_cover_dir() / f"{book_id}.webp").unlink(missing_ok=True)
    (BOOK_COVER_DIR / f"{book_id}.webp").unlink(missing_ok=True)
    with _db_lock:
        conn = get_db()
        try:
            conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (book_id,))
            conn.execute("DELETE FROM books WHERE id = ?", (book_id,))
            conn.commit()
        finally:
            conn.close()
    record_audit("book_deleted", target=f"{book['drive']}/{book['file_path']}", details="permanent=true", request=request)
    return {"status": "deleted", "id": book_id}
