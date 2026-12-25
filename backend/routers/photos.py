import hashlib
import mimetypes
import os
import shutil
import threading
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, BackgroundTasks, File, Form, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from PIL import Image, ImageDraw
from pydantic import BaseModel

from backend.core.auth import resolve_safe_path
from backend.core.config import CHUNK_SIZE, IMAGE_EXTS, THUMB_DIR, VIDEO_EXTS
from backend.core.database import _db_lock, get_db
from backend.services.scanner import index_media_file, scan_all_drives
from backend.services.thumbnails import extract_exif_and_thumb, generate_gallery_video_thumb

router = APIRouter()


class PhotoDeleteBatchRequest(BaseModel):
    ids: List[int]


@router.get("/api/photos")
async def get_photos(
    drive: Optional[str] = Query(None, description="Optional drive filter"),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    with _db_lock:
        conn = get_db()
        try:
            if drive and drive != "ALL":
                rows = conn.execute(
                    """
                    SELECT * FROM media
                    WHERE drive = ?
                    ORDER BY taken_at DESC, id DESC
                    LIMIT ? OFFSET ?
                    """,
                    (drive, limit, offset),
                ).fetchall()
                total = conn.execute("SELECT COUNT(*) FROM media WHERE drive = ?", (drive,)).fetchone()[0]
            else:
                rows = conn.execute(
                    """
                    SELECT * FROM media
                    ORDER BY taken_at DESC, id DESC
                    LIMIT ? OFFSET ?
                    """,
                    (limit, offset),
                ).fetchall()
                total = conn.execute("SELECT COUNT(*) FROM media").fetchone()[0]
        finally:
            conn.close()

    groups_map: dict[str, list[dict]] = {}
    flat_items: list[dict] = []
    for r in rows:
        item = dict(r)
        date_key = item["taken_at"][:10]
        groups_map.setdefault(date_key, []).append(item)
        flat_items.append(item)

    groups = [{"date": d, "items": items} for d, items in groups_map.items()]
    return {"total": total, "groups": groups, "items": flat_items}


@router.post("/api/photos/scan")
async def trigger_photo_scan(background_tasks: BackgroundTasks):
    background_tasks.add_task(scan_all_drives)
    return {"status": "scanning"}


@router.post("/api/photos/check_existing")
async def check_existing_photos(payload: dict):
    """Given {items: [{path, filename, size}]}, return paths not yet in media table."""
    items = payload.get("items") or []
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT filename, file_size FROM media").fetchall()
        finally:
            conn.close()
    existing_by_size: dict[int, list[str]] = {}
    for r in rows:
        existing_by_size.setdefault(int(r["file_size"] or 0), []).append((r["filename"] or "").lower())

    new_paths = []
    for it in items:
        fname = (it.get("filename") or "").lower()
        fsize = int(it.get("size") or 0)
        path = it.get("path")
        if not path or not fname:
            continue
        matches = existing_by_size.get(fsize, [])
        if any(m == fname or m.endswith(f"_{fname}") for m in matches):
            continue
        new_paths.append(path)
    return {"new_paths": new_paths}


@router.get("/api/photos/{photo_id}/thumb")
async def get_photo_thumb(photo_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Media not found")

    if row["media_type"] == "video":
        thumb_path = THUMB_DIR / f"{row['hash']}.webp"
        if not thumb_path.exists() or thumb_path.stat().st_size < 2500:
            _, orig_path = resolve_safe_path(row["drive"], row["rel_path"])
            generate_gallery_video_thumb(orig_path, row["hash"])
        if not thumb_path.exists():
            poster = Image.new("RGB", (400, 400), (30, 41, 59))
            draw = ImageDraw.Draw(poster)
            draw.rounded_rectangle((24, 24, 376, 376), radius=28, outline=(100, 116, 139), width=4)
            draw.ellipse((145, 145, 255, 255), fill=(56, 189, 248))
            draw.polygon([(185, 170), (185, 230), (235, 200)], fill=(15, 23, 42))
            return_tmp = THUMB_DIR / f"{row['hash']}_poster.webp"
            poster.save(return_tmp, format="WEBP", quality=85)
            return FileResponse(return_tmp, media_type="image/webp", headers={"Cache-Control": "public, max-age=300"})
        return FileResponse(thumb_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})

    thumb_path = THUMB_DIR / f"{row['hash']}.webp"
    if not thumb_path.exists():
        _, orig_path = resolve_safe_path(row["drive"], row["rel_path"])
        if orig_path.exists():
            extract_exif_and_thumb(orig_path, row["hash"])

    if not thumb_path.exists():
        raise HTTPException(status_code=404, detail="Thumbnail unavailable")

    return FileResponse(
        thumb_path,
        media_type="image/webp",
        headers={"Cache-Control": "public, max-age=604800"},
    )


@router.get("/api/photos/{photo_id}/full")
async def get_photo_full(photo_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Media not found")

    _, target = resolve_safe_path(row["drive"], row["rel_path"])
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found on disk")

    media_type = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
    return FileResponse(target, media_type=media_type)


def _delete_photo_by_id(photo_id: int) -> bool:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
            if not row:
                return False
            drive = row["drive"]
            rel_path = row["rel_path"]
            file_hash = row["hash"]
            conn.execute("DELETE FROM media WHERE id = ?", (photo_id,))
            remaining = conn.execute("SELECT COUNT(*) FROM media WHERE hash = ?", (file_hash,)).fetchone()[0]
            conn.commit()
        finally:
            conn.close()

    try:
        _, target = resolve_safe_path(drive, rel_path)
        if target.exists() and target.is_file():
            target.unlink()
    except (HTTPException, OSError):
        pass

    if remaining == 0:
        thumb_path = THUMB_DIR / f"{file_hash}.webp"
        thumb_path.unlink(missing_ok=True)
    return True


@router.delete("/api/photos/{photo_id}")
async def delete_photo(photo_id: int):
    """Delete a single indexed photo/video from disk and SQLite."""
    if not _delete_photo_by_id(photo_id):
        raise HTTPException(status_code=404, detail="Media not found")
    return {"status": "deleted", "id": photo_id}


@router.post("/api/photos/delete")
async def delete_photos_batch(payload: PhotoDeleteBatchRequest):
    """Batch delete multiple indexed photos/videos."""
    deleted = [pid for pid in payload.ids if _delete_photo_by_id(pid)]
    return {"status": "deleted", "deleted_count": len(deleted), "deleted_ids": deleted}


@router.post("/api/photos/upload")
async def upload_photos(
    drive: str = Form(...),
    files: List[UploadFile] = File(...),
):
    """Batch upload photos/videos with SHA-256 deduplication and immediate indexing."""
    root, _ = resolve_safe_path(drive, "")
    photos_dir = root / "Photos"
    photos_dir.mkdir(parents=True, exist_ok=True)

    uploaded = []
    skipped = []

    for upload in files:
        if not upload.filename:
            continue
        safe_name = Path(upload.filename).name
        if not safe_name or safe_name in {".", ".."}:
            await upload.close()
            continue

        ext = Path(safe_name).suffix.lower()
        if ext not in IMAGE_EXTS and ext not in VIDEO_EXTS:
            await upload.close()
            continue

        tmp_path = photos_dir / f".tmp_{os.getpid()}_{threading.get_ident()}_{safe_name}"
        hasher = hashlib.sha256()
        try:
            with open(tmp_path, "wb") as out_file:
                while True:
                    chunk = await upload.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    out_file.write(chunk)
                    hasher.update(chunk)
        finally:
            await upload.close()

        file_hash = hasher.hexdigest()

        with _db_lock:
            conn = get_db()
            try:
                dup = conn.execute(
                    "SELECT id, drive, rel_path FROM media WHERE hash = ?",
                    (file_hash,),
                ).fetchone()
            finally:
                conn.close()

        if dup:
            tmp_path.unlink(missing_ok=True)
            skipped.append({"filename": safe_name, "existing_id": dup["id"]})
            continue

        if ext in IMAGE_EXTS:
            taken_at, _, _, lat, lon = extract_exif_and_thumb(tmp_path, file_hash)
        else:
            taken_at = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            lat, lon = None, None

        year_str = taken_at[:4]
        date_str = taken_at[:10]
        time_str = taken_at[11:19].replace(":", "-")
        loc_part = f"_{lat},{lon}" if (lat is not None and lon is not None) else ""
        dest_dir = photos_dir / year_str / date_str
        dest_dir.mkdir(parents=True, exist_ok=True)
        dest_name = f"{date_str}_{time_str}{loc_part}_{safe_name}"
        dest_path = dest_dir / dest_name

        if dest_path.exists():
            stem = dest_path.stem
            suffix = dest_path.suffix
            dest_path = dest_dir / f"{stem}_{file_hash[:8]}{suffix}"

        shutil.move(str(tmp_path), str(dest_path))
        record = index_media_file(drive, root, dest_path, precomputed_hash=file_hash)
        if record:
            uploaded.append(record)

    return {
        "status": "ok",
        "uploaded_count": len(uploaded),
        "skipped_count": len(skipped),
        "uploaded": uploaded,
        "skipped": skipped,
    }
