import mimetypes
import os
import shutil
from datetime import datetime
from pathlib import Path
from typing import List

from fastapi import APIRouter, BackgroundTasks, File, Form, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel

from backend.core.auth import resolve_safe_path
from backend.core.config import AUDIO_MIME_TYPES, CHUNK_SIZE, VIDEO_THUMB_DIR
from backend.core.database import _db_lock, get_db
from backend.services.scanner import (
    classify_file,
    cleanup_track_ids,
    index_audio_file,
    index_media_file,
    scan_all_videos,
)

router = APIRouter()


class MkdirRequest(BaseModel):
    drive: str
    path: str = ""
    name: str


class MoveRequest(BaseModel):
    source_drive: str
    source_path: str
    dest_drive: str
    dest_path: str = ""


class RenameRequest(BaseModel):
    drive: str
    path: str
    new_name: str


@router.get("/api/files")
async def list_files(
    drive: str = Query(...),
    path: str = Query(""),
):
    root, target = resolve_safe_path(drive, path)
    if not target.exists():
        raise HTTPException(status_code=404, detail="Directory not found")
    if not target.is_dir():
        raise HTTPException(status_code=400, detail="Target path is not a directory")

    folders = []
    files = []

    try:
        entries = list(os.scandir(target))
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to read directory: {exc}")

    SYSTEM_HIDDEN_NAMES = {
        "system volume information",
        "$recycle.bin",
        "recovery",
        "config.msi",
        "pagefile.sys",
        "hiberfil.sys",
        "swapfile.sys",
        "dumpstack.log.tmp",
    }
    for entry in entries:
        if entry.name.startswith(".") or entry.name.lower() in SYSTEM_HIDDEN_NAMES:
            continue
        entry_path = Path(entry.path)
        rel = entry_path.relative_to(root).as_posix()
        try:
            is_dir = entry.is_dir(follow_symlinks=False)
        except OSError:
            continue

        if is_dir:
            folders.append({"name": entry.name, "size": 0, "type": "folder", "relative_path": rel})
        else:
            try:
                size = entry.stat(follow_symlinks=False).st_size
            except OSError:
                size = 0
            files.append(
                {
                    "name": entry.name,
                    "size": size,
                    "type": classify_file(entry_path),
                    "relative_path": rel,
                }
            )

    folders.sort(key=lambda x: x["name"].lower())
    files.sort(key=lambda x: x["name"].lower())
    current_rel = "" if target == root else target.relative_to(root).as_posix()
    return {"drive": drive, "path": current_rel, "items": folders + files}


@router.post("/api/mkdir")
async def create_folder(payload: MkdirRequest):
    folder_name = payload.name.strip()
    if (
        not folder_name
        or folder_name in {".", ".."}
        or "/" in folder_name
        or "\\" in folder_name
        or "\x00" in folder_name
    ):
        raise HTTPException(status_code=400, detail="Invalid folder name")

    root, parent = resolve_safe_path(payload.drive, payload.path)
    if not parent.exists() or not parent.is_dir():
        raise HTTPException(status_code=404, detail="Parent directory not found")

    new_dir = (parent / folder_name).resolve()
    if not new_dir.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Access denied")

    try:
        new_dir.mkdir(exist_ok=False)
    except FileExistsError:
        raise HTTPException(status_code=409, detail="Folder already exists")
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to create folder: {exc}")

    return {"status": "created", "relative_path": new_dir.relative_to(root).as_posix()}


@router.post("/api/upload")
async def upload_files(
    background_tasks: BackgroundTasks,
    drive: str = Form(...),
    path: str = Form(""),
    files: List[UploadFile] = File(...),
):
    root, target_dir = resolve_safe_path(drive, path)
    if not target_dir.exists() or not target_dir.is_dir():
        raise HTTPException(status_code=404, detail="Target directory not found")

    saved = []
    for upload in files:
        if not upload.filename:
            continue
        safe_name = Path(upload.filename).name
        if not safe_name or safe_name in {".", ".."}:
            await upload.close()
            continue

        dest_path = (target_dir / safe_name).resolve()
        if not dest_path.is_relative_to(target_dir):
            await upload.close()
            raise HTTPException(status_code=403, detail="Invalid filename")

        bytes_written = 0
        try:
            with open(dest_path, "wb") as out_file:
                while True:
                    chunk = await upload.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    out_file.write(chunk)
                    bytes_written += len(chunk)
        finally:
            await upload.close()

        if classify_file(dest_path) in ("image", "video"):
            index_media_file(drive, root, dest_path)
            if classify_file(dest_path) == "video":
                background_tasks.add_task(scan_all_videos)
        elif classify_file(dest_path) == "audio":
            index_audio_file(drive, root, dest_path)

        saved.append({"name": safe_name, "size": bytes_written})

    return {"status": "uploaded", "files": saved}


@router.get("/api/download")
async def download_file(drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_safe_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found")

    return FileResponse(path=target, filename=target.name, content_disposition_type="attachment")


@router.get("/api/stream")
async def stream_file(drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_safe_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found")

    ext = target.suffix.lower()
    media_type = AUDIO_MIME_TYPES.get(ext) or mimetypes.guess_type(target.name)[0] or "application/octet-stream"
    return FileResponse(path=target, media_type=media_type)


@router.delete("/api/files")
async def delete_item(drive: str = Query(...), path: str = Query(...)):
    root, target = resolve_safe_path(drive, path)
    if target == root:
        raise HTTPException(status_code=403, detail="Cannot delete drive root")
    if not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")

    rel = target.relative_to(root).as_posix()
    try:
        if target.is_dir():
            shutil.rmtree(target)
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        "DELETE FROM media WHERE drive = ? AND (rel_path = ? OR rel_path LIKE ?)",
                        (drive, rel, f"{rel}/%"),
                    )
                    track_rows = conn.execute(
                        "SELECT id FROM tracks WHERE drive = ? AND (rel_path = ? OR rel_path LIKE ?)",
                        (drive, rel, f"{rel}/%"),
                    ).fetchall()
                    cleanup_track_ids(conn, [r["id"] for r in track_rows])
                    vid_rows = conn.execute(
                        "SELECT id FROM videos WHERE drive = ? AND (rel_path = ? OR rel_path LIKE ?)",
                        (drive, rel, f"{rel}/%"),
                    ).fetchall()
                    for vr in vid_rows:
                        conn.execute("DELETE FROM videos WHERE id = ?", (vr["id"],))
                        (VIDEO_THUMB_DIR / f"{vr['id']}.jpg").unlink(missing_ok=True)
                    conn.commit()
                finally:
                    conn.close()
        else:
            target.unlink()
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("DELETE FROM media WHERE drive = ? AND rel_path = ?", (drive, rel))
                    track_rows = conn.execute(
                        "SELECT id FROM tracks WHERE drive = ? AND rel_path = ?",
                        (drive, rel),
                    ).fetchall()
                    cleanup_track_ids(conn, [r["id"] for r in track_rows])
                    vid_rows = conn.execute(
                        "SELECT id FROM videos WHERE drive = ? AND rel_path = ?",
                        (drive, rel),
                    ).fetchall()
                    for vr in vid_rows:
                        conn.execute("DELETE FROM videos WHERE id = ?", (vr["id"],))
                        (VIDEO_THUMB_DIR / f"{vr['id']}.jpg").unlink(missing_ok=True)
                    conn.commit()
                finally:
                    conn.close()
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Delete failed: {exc}")

    return {"status": "deleted", "path": path}


@router.post("/api/move")
async def move_item(payload: MoveRequest):
    src_root, src = resolve_safe_path(payload.source_drive, payload.source_path)
    if src == src_root:
        raise HTTPException(status_code=403, detail="Cannot move drive root")
    if not src.exists():
        raise HTTPException(status_code=404, detail="Source item not found")

    dest_root, dest_dir = resolve_safe_path(payload.dest_drive, payload.dest_path)
    if not dest_dir.exists() or not dest_dir.is_dir():
        raise HTTPException(status_code=404, detail="Destination folder not found")

    if src.is_dir() and (dest_dir == src or src in dest_dir.parents):
        raise HTTPException(status_code=400, detail="Cannot move a folder into itself")

    dest_target = (dest_dir / src.name).resolve()
    if not dest_target.is_relative_to(dest_dir):
        raise HTTPException(status_code=403, detail="Invalid destination path")
    if dest_target.exists():
        raise HTTPException(status_code=409, detail=f"'{src.name}' already exists in destination")

    old_rel = src.relative_to(src_root).as_posix()
    new_rel = dest_target.relative_to(dest_root).as_posix()

    try:
        shutil.move(str(src), str(dest_target))
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Move failed: {exc}")

    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                "UPDATE media SET drive = ?, rel_path = ? WHERE drive = ? AND rel_path = ?",
                (payload.dest_drive, new_rel, payload.source_drive, old_rel),
            )
            conn.commit()
        finally:
            conn.close()

    return {"status": "moved", "name": src.name}


@router.post("/api/rename")
async def rename_item(payload: RenameRequest):
    """Rename a file or folder within the same directory."""
    new_name = payload.new_name.strip()
    if (
        not new_name
        or new_name in {".", ".."}
        or "/" in new_name
        or "\\" in new_name
        or "\x00" in new_name
    ):
        raise HTTPException(status_code=400, detail="Invalid name")

    root, src = resolve_safe_path(payload.drive, payload.path)
    if src == root:
        raise HTTPException(status_code=403, detail="Cannot rename drive root")
    if not src.exists():
        raise HTTPException(status_code=404, detail="Item not found")

    dest = (src.parent / new_name).resolve()
    if not dest.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Access denied")
    if dest.exists():
        raise HTTPException(status_code=409, detail=f"'{new_name}' already exists")

    old_rel = src.relative_to(root).as_posix()
    new_rel = dest.relative_to(root).as_posix()

    try:
        src.rename(dest)
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Rename failed: {exc}")

    with _db_lock:
        conn = get_db()
        try:
            if dest.is_dir():
                rows = conn.execute(
                    "SELECT id, rel_path FROM media WHERE drive = ? AND rel_path LIKE ?",
                    (payload.drive, f"{old_rel}/%"),
                ).fetchall()
                for r in rows:
                    updated_rel = new_rel + r["rel_path"][len(old_rel) :]
                    conn.execute("UPDATE media SET rel_path = ? WHERE id = ?", (updated_rel, r["id"]))
            else:
                conn.execute(
                    "UPDATE media SET rel_path = ?, filename = ? WHERE drive = ? AND rel_path = ?",
                    (new_rel, new_name, payload.drive, old_rel),
                )
            conn.commit()
        finally:
            conn.close()

    return {"status": "renamed", "name": new_name, "relative_path": new_rel}


@router.get("/api/properties")
async def get_properties(drive: str = Query(...), path: str = Query(...)):
    """Return metadata/properties for a file or folder."""
    root, target = resolve_safe_path(drive, path)
    if not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")

    stat = target.stat()
    is_dir = target.is_dir()
    rel = "" if target == root else target.relative_to(root).as_posix()
    created_at = datetime.fromtimestamp(stat.st_ctime).strftime("%Y-%m-%d %H:%M:%S")
    modified_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")

    props = {
        "drive": drive,
        "name": target.name,
        "relative_path": rel,
        "type": "folder" if is_dir else classify_file(target),
        "size": stat.st_size,
        "created_at": created_at,
        "modified_at": modified_at,
    }

    if is_dir:
        item_count = 0
        total_size = 0
        for dirpath, dirnames, filenames in os.walk(target, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            item_count += len(dirnames) + len(filenames)
            for fn in filenames:
                try:
                    total_size += (Path(dirpath) / fn).stat().st_size
                except OSError:
                    pass
        props["item_count"] = item_count
        props["size"] = total_size
    else:
        with _db_lock:
            conn = get_db()
            try:
                row = conn.execute(
                    "SELECT width, height, hash FROM media WHERE drive = ? AND rel_path = ?",
                    (drive, rel),
                ).fetchone()
                if row:
                    props["width"] = row["width"]
                    props["height"] = row["height"]
                    props["hash"] = row["hash"]
            finally:
                conn.close()

    return props
