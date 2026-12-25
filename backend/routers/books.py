import asyncio
import shutil
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, File, Form, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel

from backend.core.auth import resolve_safe_path
from backend.core.config import AUDIO_MIME_TYPES, BOOK_COVER_DIR, CHUNK_SIZE, DRIVES, find_ffmpeg
from backend.core.database import _db_lock, get_db
from books import (
    BOOK_EXTS,
    AudiobookManager,
    ensure_placeholder_cover,
    get_books_status,
    index_book_file,
    init_books_db,
    scan_books_drives,
)

router = APIRouter()

init_books_db(get_db, _db_lock)
audiobook_manager = AudiobookManager(DRIVES, BOOK_COVER_DIR, get_db, _db_lock, find_ffmpeg)


class BookConvertRequest(BaseModel):
    voice: str = "af_heart"
    speed: float = 1.0


class BookProgressRequest(BaseModel):
    resume_position_seconds: float = 0.0
    resume_chapter_index: int = 0
    playback_speed: Optional[float] = None


class BookImportRequest(BaseModel):
    drive: str
    path: str


@router.get("/api/books/status")
async def books_status():
    return get_books_status(DRIVES, find_ffmpeg)


@router.get("/api/books/jobs")
async def list_book_jobs():
    return {"jobs": audiobook_manager.list_jobs()}


@router.post("/api/books/jobs/{job_id}/cancel")
async def cancel_book_job(job_id: str):
    ok = audiobook_manager.cancel_job(job_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Job not found")
    return {"status": "cancelled", "job_id": job_id}


@router.get("/api/books")
async def list_books(
    q: str = Query(""),
    drive: Optional[str] = Query(None),
    status: Optional[str] = Query(None),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT * FROM books ORDER BY id DESC").fetchall()
        finally:
            conn.close()

    items = [dict(r) for r in rows]
    ql = q.strip().lower()
    if ql:
        items = [b for b in items if ql in b["title"].lower() or ql in (b["author"] or "").lower()]
    if drive and drive != "ALL":
        items = [b for b in items if b["drive"] == drive]
    if status and status != "ALL":
        items = [b for b in items if b["audiobook_status"] == status]

    continue_listening = sorted(
        [b for b in [dict(r) for r in rows] if b.get("last_played_at") and b.get("resume_position_seconds", 0) > 0],
        key=lambda x: x.get("last_played_at") or "",
        reverse=True,
    )[:12]

    total = len(items)
    paged = items[offset : offset + limit]
    return {"total": total, "items": paged, "continue_listening": continue_listening}


@router.post("/api/books/import")
async def import_book_from_hdd(payload: BookImportRequest):
    root, target = resolve_safe_path(payload.drive, payload.path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found on drive")
    if target.suffix.lower() not in BOOK_EXTS:
        raise HTTPException(status_code=400, detail="Unsupported book format (expected .pdf, .epub, or .txt)")
    rec = index_book_file(payload.drive, root, target, BOOK_COVER_DIR, get_db, _db_lock)
    if not rec:
        raise HTTPException(status_code=500, detail="Failed to index book")
    return {"status": "ok", "book": rec}


@router.post("/api/books/upload")
async def upload_book(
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
        dest = books_dir / safe_name
        try:
            with open(dest, "wb") as out:
                while True:
                    chunk = await upload.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    out.write(chunk)
        finally:
            await upload.close()
        rec = index_book_file(drive, root, dest, BOOK_COVER_DIR, get_db, _db_lock)
        if rec:
            uploaded.append(rec)
    return {"status": "ok", "uploaded_count": len(uploaded), "uploaded": uploaded}


@router.post("/api/books/scan")
async def scan_books():
    count = await asyncio.to_thread(scan_books_drives, DRIVES, BOOK_COVER_DIR, get_db, _db_lock, find_ffmpeg)
    return {"status": "done", "indexed": count}


@router.get("/api/books/{book_id}")
async def get_book_detail(book_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            chapters = conn.execute(
                "SELECT * FROM book_chapters WHERE book_id = ? ORDER BY chapter_index ASC",
                (book_id,),
            ).fetchall()
        finally:
            conn.close()
    book = dict(row)
    book["chapters"] = [dict(c) for c in chapters]
    book["jobs"] = [j for j in audiobook_manager.list_jobs() if j["book_id"] == book_id]
    return book


@router.get("/api/books/{book_id}/cover")
async def get_book_cover(book_id: int):
    cover_path = BOOK_COVER_DIR / f"{book_id}.webp"
    if cover_path.exists():
        return FileResponse(cover_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})
    placeholder = ensure_placeholder_cover(BOOK_COVER_DIR)
    return FileResponse(placeholder, media_type="image/webp", headers={"Cache-Control": "public, max-age=86400"})


@router.post("/api/books/{book_id}/convert")
async def convert_book(book_id: int, payload: BookConvertRequest):
    try:
        speed = max(0.5, min(2.0, float(payload.speed)))
        job_id = audiobook_manager.enqueue(book_id, voice=payload.voice.strip() or "af_heart", speed=speed)
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))
    return {"job_id": job_id, "status": "queued"}


@router.get("/api/books/{book_id}/stream")
async def stream_book(book_id: int, chapter_index: Optional[int] = Query(None)):
    with _db_lock:
        conn = get_db()
        try:
            book = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not book:
                raise HTTPException(status_code=404, detail="Book not found")
            target_path = ""
            if chapter_index is not None:
                ch = conn.execute(
                    "SELECT audio_path FROM book_chapters WHERE book_id = ? AND chapter_index = ?",
                    (book_id, chapter_index),
                ).fetchone()
                if ch and ch["audio_path"]:
                    target_path = ch["audio_path"]
            if not target_path and book["audiobook_path"]:
                target_path = book["audiobook_path"]
            if not target_path:
                first_ch = conn.execute(
                    "SELECT audio_path FROM book_chapters WHERE book_id = ? AND audio_path != '' ORDER BY chapter_index ASC LIMIT 1",
                    (book_id,),
                ).fetchone()
                if first_ch:
                    target_path = first_ch["audio_path"]
        finally:
            conn.close()

    if not target_path:
        raise HTTPException(status_code=404, detail="No converted audio available yet")
    tp = Path(target_path)
    if not tp.exists():
        raise HTTPException(status_code=404, detail="Audio file missing on disk")
    ext = tp.suffix.lower()
    media_type = "audio/mpeg" if ext == ".mp3" else "audio/mp4" if ext in {".m4b", ".m4a"} else AUDIO_MIME_TYPES.get(ext, "audio/mp4")
    return FileResponse(path=tp, media_type=media_type)


@router.post("/api/books/{book_id}/progress")
async def save_book_progress(book_id: int, payload: BookProgressRequest):
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            if payload.playback_speed is not None:
                conn.execute(
                    "UPDATE books SET resume_position_seconds = ?, resume_chapter_index = ?, speed = ?, last_played_at = ? WHERE id = ?",
                    (max(0.0, payload.resume_position_seconds), max(0, payload.resume_chapter_index), payload.playback_speed, now_str, book_id),
                )
            else:
                conn.execute(
                    "UPDATE books SET resume_position_seconds = ?, resume_chapter_index = ?, last_played_at = ? WHERE id = ?",
                    (max(0.0, payload.resume_position_seconds), max(0, payload.resume_chapter_index), now_str, book_id),
                )
            conn.commit()
        finally:
            conn.close()
    return {"status": "saved"}


@router.delete("/api/books/{book_id}")
async def delete_book(book_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM books WHERE id = ?", (book_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Book not found")
            book = dict(row)
            conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (book_id,))
            conn.execute("DELETE FROM books WHERE id = ?", (book_id,))
            conn.commit()
        finally:
            conn.close()

    try:
        drive_raw = DRIVES.get(book["drive"])
        if drive_raw:
            root = Path(drive_raw).resolve()
            src = (root / book["file_path"]).resolve()
            if src.exists():
                src.unlink(missing_ok=True)
            ab_dir = root / "Books" / "Audiobooks" / str(book_id)
            if ab_dir.exists():
                shutil.rmtree(ab_dir, ignore_errors=True)
    except Exception:
        pass
    (BOOK_COVER_DIR / f"{book_id}.webp").unlink(missing_ok=True)
    return {"status": "deleted", "id": book_id}
