import errno
import mimetypes
import os
import shutil
import sqlite3
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, BackgroundTasks, File, Form, Header, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel

from backend.core.auth import (
    get_request_profile,
    resolve_safe_path,
)
import backend.core.config as cfg_mod
from backend.core.config import AUDIO_MIME_TYPES, CACHE_SUBDIR_NAMES, CHUNK_SIZE, VIDEO_THUMB_DIR
from backend.core.database import _db_lock, get_db, sql_path_prefix_clause
from backend.services.audit import record_audit
from backend.services.scanner import (
    classify_file,
    cleanup_track_ids,
    find_lyric_file,
    index_audio_file,
    index_media_file,
    scan_all_videos,
)
from backend.services.search_index import (
    remove_path_from_index,
    rename_path_in_index,
    upsert_document_index,
    upsert_folder_index,
)
from backend.services.streaming import should_transcode_audio_saver, stream_audio_saver, stream_file_range
from backend.services.trash import move_to_trash
from backend.services.uploads import (
    HashMismatchError,
    InsufficientStorageError,
    UploadConflictError,
    check_available_upload_space,
    save_upload_atomically,
)

router = APIRouter()


def _parse_conflict_options(request: Request, overwrite_form: bool, conflict_mode_form: str) -> tuple[bool, str]:
    q_over = (request.query_params.get("overwrite") or "").strip().lower()
    overwrite = overwrite_form or q_over in {"1", "true", "yes"}
    q_mode = (request.query_params.get("conflict_mode") or conflict_mode_form or "fail").strip().lower()
    if q_mode == "overwrite":
        overwrite = True
    return overwrite, q_mode


def _unique_rename_path(dest: Path) -> Path:
    stem = dest.stem
    suffix = dest.suffix
    idx = 1
    while True:
        cand = dest.parent / f"{stem} ({idx}){suffix}"
        if not cand.exists():
            return cand
        idx += 1


def _rewrite_rel_prefix(value: str, old_rel: str, new_rel: str) -> str:
    if value == old_rel:
        return new_rel
    prefix = f"{old_rel}/"
    if value.startswith(prefix):
        return new_rel + value[len(old_rel):]
    return value


def _sync_moved_paths_in_db(
    conn: sqlite3.Connection,
    src_drive: str,
    old_rel: str,
    dst_drive: str,
    new_rel: str,
    dst_root: Path,
    is_dir: bool,
    is_rename: bool = False,
) -> None:
    new_name = Path(new_rel).name
    new_stem = Path(new_rel).stem
    old_stem = Path(old_rel).stem

    if is_dir:
        rel_clause, rel_params = sql_path_prefix_clause("rel_path", old_rel)
        book_clause, book_params = sql_path_prefix_clause("file_path", old_rel)

        # 1. media
        m_rows = conn.execute(
            f"SELECT id, rel_path FROM media WHERE drive = ? AND {rel_clause}",
            (src_drive, *rel_params),
        ).fetchall()
        for r in m_rows:
            updated_rel = _rewrite_rel_prefix(r["rel_path"], old_rel, new_rel)
            conn.execute(
                "UPDATE media SET drive = ?, rel_path = ? WHERE id = ?",
                (dst_drive, updated_rel, r["id"]),
            )

        # 2. tracks (keep id intact so playlist_tracks and play_logs remain valid)
        t_rows = conn.execute(
            f"SELECT id, rel_path, lrc_path FROM tracks WHERE drive = ? AND {rel_clause}",
            (src_drive, *rel_params),
        ).fetchall()
        for r in t_rows:
            updated_rel = _rewrite_rel_prefix(r["rel_path"], old_rel, new_rel)
            updated_lrc = _rewrite_rel_prefix(r["lrc_path"] or "", old_rel, new_rel) if (r["lrc_path"] or "") else ""
            conn.execute(
                "UPDATE tracks SET drive = ?, rel_path = ?, lrc_path = ? WHERE id = ?",
                (dst_drive, updated_rel, updated_lrc, r["id"]),
            )

        # 3. videos
        v_rows = conn.execute(
            f"SELECT id, rel_path FROM videos WHERE drive = ? AND {rel_clause}",
            (src_drive, *rel_params),
        ).fetchall()
        for r in v_rows:
            updated_rel = _rewrite_rel_prefix(r["rel_path"], old_rel, new_rel)
            updated_fp = str((dst_root / updated_rel).resolve())
            parts = updated_rel.split("/")
            folder_cat = parts[0] if len(parts) > 1 else "Root"
            conn.execute(
                "UPDATE videos SET drive = ?, rel_path = ?, file_path = ?, folder_category = ? WHERE id = ?",
                (dst_drive, updated_rel, updated_fp, folder_cat, r["id"]),
            )

        # 4. books
        b_rows = conn.execute(
            f"SELECT id, file_path FROM books WHERE drive = ? AND {book_clause}",
            (src_drive, *book_params),
        ).fetchall()
        for r in b_rows:
            updated_bp = _rewrite_rel_prefix(r["file_path"], old_rel, new_rel)
            conn.execute(
                "UPDATE books SET drive = ?, file_path = ? WHERE id = ?",
                (dst_drive, updated_bp, r["id"]),
            )
    else:
        # 1. media
        conn.execute(
            "UPDATE media SET drive = ?, rel_path = ?, filename = ? WHERE drive = ? AND rel_path = ?",
            (dst_drive, new_rel, new_name, src_drive, old_rel),
        )

        # 2. tracks
        t_rows = conn.execute(
            "SELECT id, title, lrc_path FROM tracks WHERE drive = ? AND rel_path = ?",
            (src_drive, old_rel),
        ).fetchall()
        dest_file = (dst_root / new_rel).resolve()
        lrc_cand = find_lyric_file(dest_file) if dest_file.exists() else None
        for r in t_rows:
            new_lrc = lrc_cand.relative_to(dst_root).as_posix() if lrc_cand else (r["lrc_path"] or "")
            new_title = new_stem if (is_rename and (r["title"] == old_stem)) else r["title"]
            conn.execute(
                "UPDATE tracks SET drive = ?, rel_path = ?, filename = ?, title = ?, lrc_path = ? WHERE id = ?",
                (dst_drive, new_rel, new_name, new_title, new_lrc, r["id"]),
            )

        # 3. videos
        updated_fp = str(dest_file)
        parts = new_rel.split("/")
        folder_cat = parts[0] if len(parts) > 1 else "Root"
        if is_rename:
            conn.execute(
                "UPDATE videos SET drive = ?, rel_path = ?, file_path = ?, folder_category = ?, title = ? WHERE drive = ? AND rel_path = ?",
                (dst_drive, new_rel, updated_fp, folder_cat, new_stem, src_drive, old_rel),
            )
        else:
            conn.execute(
                "UPDATE videos SET drive = ?, rel_path = ?, file_path = ?, folder_category = ? WHERE drive = ? AND rel_path = ?",
                (dst_drive, new_rel, updated_fp, folder_cat, src_drive, old_rel),
            )

        # 4. books
        conn.execute(
            "UPDATE books SET drive = ?, file_path = ? WHERE drive = ? AND file_path = ?",
            (dst_drive, new_rel, src_drive, old_rel),
        )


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
    request: Request,
    drive: str = Query(...),
    path: str = Query(""),
    page: Optional[int] = Query(None, ge=1),
    limit: int = Query(100, ge=1, le=500),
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
        if entry.name.startswith(".") or entry.name.lower() in SYSTEM_HIDDEN_NAMES or entry.name.lower() in CACHE_SUBDIR_NAMES:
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
    all_items = folders + files
    total_count = len(all_items)
    if page is not None:
        start = (page - 1) * limit
        items = all_items[start : start + limit]
        has_more = (start + len(items)) < total_count
    else:
        items = all_items
        has_more = False
    return {
        "drive": drive,
        "path": current_rel,
        "items": items,
        "total_count": total_count,
        "has_more": has_more,
        "page": page,
        "limit": limit,
    }


@router.post("/api/mkdir")
async def create_folder(payload: MkdirRequest, request: Request):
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

    rel_created = new_dir.relative_to(root).as_posix()
    upsert_folder_index(payload.drive, rel_created)
    return {"status": "created", "relative_path": rel_created}


@router.post("/api/upload")
async def upload_files(
    request: Request,
    background_tasks: BackgroundTasks,
    drive: str = Form(...),
    path: str = Form(""),
    overwrite: bool = Form(False),
    conflict_mode: str = Form("fail"),
    sha256: str = Form(""),
    total_bytes: Optional[int] = Form(None),
    x_file_sha256: Optional[str] = Header(None, alias="X-File-SHA256"),
    files: List[UploadFile] = File(...),
):
    prof = get_request_profile(request)
    root, target_dir = resolve_safe_path(drive, path)
    if not target_dir.exists() or not target_dir.is_dir():
        raise HTTPException(status_code=404, detail="Target directory not found")

    eff_overwrite, eff_conflict = _parse_conflict_options(request, overwrite, conflict_mode)
    expected_sha = (x_file_sha256 or sha256 or "").strip().lower()
    req_bytes = total_bytes if total_bytes is not None else int(request.headers.get("content-length") or 0)
    try:
        check_available_upload_space(drive, root, max(0, req_bytes))
    except InsufficientStorageError as ise:
        for rem in files:
            await rem.close()
        return JSONResponse(
            status_code=507,
            content={
                "error": "insufficient_storage",
                "drive": ise.drive,
                "required_bytes": ise.required_bytes,
                "available_bytes": ise.available_bytes,
                "detail": str(ise),
            },
        )

    saved = []
    skipped = []
    for idx, upload in enumerate(files):
        if not upload.filename:
            continue
        safe_name = Path(upload.filename).name
        if not safe_name or safe_name in {".", ".."}:
            await upload.close()
            continue

        try:
            res = await save_upload_atomically(
                upload,
                target_dir,
                root,
                drive,
                safe_name=safe_name,
                conflict_mode=eff_conflict,
                overwrite=eff_overwrite,
                compute_sha256=True,
                expected_sha256=expected_sha if len(files) == 1 else "",
            )
            if res.get("skipped"):
                skipped.append({"filename": safe_name, "existing": res.get("existing")})
                continue
        except HashMismatchError as hme:
            for rem in files[idx + 1:]:
                await rem.close()
            return JSONResponse(
                status_code=422,
                content={
                    "error": "hash_mismatch",
                    "expected": hme.expected,
                    "actual": hme.actual,
                    "detail": str(hme),
                },
            )
        except UploadConflictError as ce:
            for rem in files[idx + 1:]:
                await rem.close()
            return JSONResponse(
                status_code=409,
                content={
                    "error": "file_exists",
                    "path": ce.rel_path,
                    "existing_size": ce.existing_size,
                    "detail": f"File already exists: {ce.filename}",
                },
            )
        except OSError as exc:
            for rem in files[idx + 1:]:
                await rem.close()
            if exc.errno == errno.ENOSPC:
                return JSONResponse(
                    status_code=507,
                    content={
                        "error": "insufficient_storage",
                        "drive": drive,
                        "required_bytes": req_bytes,
                        "available_bytes": 0,
                        "detail": "Disk full during upload",
                    },
                )
            raise HTTPException(status_code=500, detail=f"Upload failed: {exc}")
        except PermissionError:
            raise HTTPException(status_code=403, detail="Invalid filename")

        dest_path = res["path"]
        bytes_written = res["size"]

        if classify_file(dest_path) in ("image", "video"):
            index_media_file(drive, root, dest_path, owner_profile_id=prof["id"])
            if classify_file(dest_path) == "video":
                background_tasks.add_task(scan_all_videos)
        elif classify_file(dest_path) == "audio":
            index_audio_file(drive, root, dest_path)
        else:
            upsert_document_index(drive, root, dest_path)

        saved.append({
            "name": dest_path.name,
            "size": bytes_written,
            "sha256": res.get("sha256", ""),
            "verified": res.get("verified", False),
        })

    if saved:
        record_audit(
            "file_uploaded",
            target=f"{drive}/{path}",
            details=f"count={len(saved)} ({', '.join(s['name'] for s in saved[:3])})",
            request=request,
        )
    return {"status": "uploaded", "files": saved, "skipped": skipped, "skipped_count": len(skipped)}


@router.get("/api/download")
async def download_file(request: Request, drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_safe_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found")

    return FileResponse(path=target, filename=target.name, content_disposition_type="attachment")


@router.api_route("/api/stream", methods=["GET", "HEAD"])
async def stream_file(
    request: Request,
    drive: str = Query(...),
    path: str = Query(...),
    quality: str = Query("original"),
    bitrate: str = Query("128k"),
    codec: str = Query("mp3"),
):
    _, target = resolve_safe_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found")

    if (
        request.method.upper() == "GET"
        and quality.strip().lower() == "saver"
        and classify_file(target) == "audio"
        and not (request.headers.get("range") or "").strip()
    ):
        file_size = target.stat().st_size
        if should_transcode_audio_saver(target, file_size):
            transcoded = stream_audio_saver(target, bitrate=bitrate, codec=codec)
            if transcoded is not None:
                return transcoded

    ext = target.suffix.lower()
    media_type = AUDIO_MIME_TYPES.get(ext) or mimetypes.guess_type(target.name)[0] or "application/octet-stream"
    return await stream_file_range(request, target, media_type)


@router.delete("/api/files")
async def delete_item(
    request: Request,
    drive: str = Query(...),
    path: str = Query(...),
    permanent: bool = Query(False),
):
    prof = get_request_profile(request)
    root, target = resolve_safe_path(drive, path)
    if target == root:
        raise HTTPException(status_code=403, detail="Cannot delete drive root")
    if not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")

    if not permanent:
        is_dir = target.is_dir()
        rel = target.relative_to(root).as_posix()
        rec = move_to_trash(drive, target, root, profile_id=prof["id"])
        remove_path_from_index(drive, rel, is_dir=is_dir)
        record_audit("item_trashed", target=f"{drive}/{path}", details=f"trash_id={rec['id']}", request=request)
        return {"status": "trashed", "path": path, "trash_id": rec["id"], "trash": rec}

    rel = target.relative_to(root).as_posix()
    is_dir = target.is_dir()
    try:
        if target.is_dir():
            shutil.rmtree(target)
            rel_clause, rel_params = sql_path_prefix_clause("rel_path", rel)
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        f"DELETE FROM media WHERE drive = ? AND {rel_clause}",
                        (drive, *rel_params),
                    )
                    track_rows = conn.execute(
                        f"SELECT id FROM tracks WHERE drive = ? AND {rel_clause}",
                        (drive, *rel_params),
                    ).fetchall()
                    cleanup_track_ids(conn, [r["id"] for r in track_rows])
                    vid_rows = conn.execute(
                        f"SELECT id FROM videos WHERE drive = ? AND {rel_clause}",
                        (drive, *rel_params),
                    ).fetchall()
                    for vr in vid_rows:
                        conn.execute("DELETE FROM videos WHERE id = ?", (vr["id"],))
                        vdir = VIDEO_THUMB_DIR if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR else cfg_mod.get_cache_thumbnails_dir()
                        (vdir / f"{vr['id']}.jpg").unlink(missing_ok=True)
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
                        vdir = VIDEO_THUMB_DIR if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR else cfg_mod.get_cache_thumbnails_dir()
                        (vdir / f"{vr['id']}.jpg").unlink(missing_ok=True)
                        (VIDEO_THUMB_DIR / f"{vr['id']}.jpg").unlink(missing_ok=True)
                    conn.commit()
                finally:
                    conn.close()
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Delete failed: {exc}")

    remove_path_from_index(drive, rel, is_dir=is_dir)
    return {"status": "deleted", "path": path}


@router.post("/api/move")
async def move_item(payload: MoveRequest, request: Request):
    src_root, src = resolve_safe_path(payload.source_drive, payload.source_path)
    if src == src_root:
        raise HTTPException(status_code=403, detail="Cannot move drive root")
    if not src.exists():
        raise HTTPException(status_code=404, detail="Source item not found")

    dest_root, dest_dir = resolve_safe_path(payload.dest_drive, payload.dest_path)
    if not dest_dir.exists() or not dest_dir.is_dir():
        raise HTTPException(status_code=404, detail="Destination folder not found")

    is_dir = src.is_dir()
    if is_dir and (dest_dir == src or src in dest_dir.parents):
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

    try:
        with _db_lock:
            conn = get_db()
            try:
                _sync_moved_paths_in_db(
                    conn,
                    src_drive=payload.source_drive,
                    old_rel=old_rel,
                    dst_drive=payload.dest_drive,
                    new_rel=new_rel,
                    dst_root=dest_root,
                    is_dir=is_dir,
                    is_rename=False,
                )
                conn.commit()
            except Exception:
                conn.rollback()
                raise
            finally:
                conn.close()
    except Exception as exc:
        try:
            shutil.move(str(dest_target), str(src))
        except OSError:
            pass
        raise HTTPException(status_code=500, detail=f"Database sync failed during move: {exc}")

    if payload.source_drive == payload.dest_drive:
        rename_path_in_index(payload.source_drive, old_rel, new_rel, is_dir=is_dir)
    else:
        remove_path_from_index(payload.source_drive, old_rel, is_dir=is_dir)
        if is_dir:
            upsert_folder_index(payload.dest_drive, new_rel)
        else:
            upsert_document_index(payload.dest_drive, dest_root, dest_target)

    record_audit(
        "file_moved",
        target=f"{payload.dest_drive}/{new_rel}",
        details=f"from {payload.source_drive}/{old_rel}",
        request=request,
    )
    return {"status": "moved", "name": src.name, "relative_path": new_rel}


@router.post("/api/rename")
async def rename_item(payload: RenameRequest, request: Request):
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

    is_dir = src.is_dir()
    old_rel = src.relative_to(root).as_posix()
    new_rel = dest.relative_to(root).as_posix()

    try:
        src.rename(dest)
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Rename failed: {exc}")

    try:
        with _db_lock:
            conn = get_db()
            try:
                _sync_moved_paths_in_db(
                    conn,
                    src_drive=payload.drive,
                    old_rel=old_rel,
                    dst_drive=payload.drive,
                    new_rel=new_rel,
                    dst_root=root,
                    is_dir=is_dir,
                    is_rename=True,
                )
                conn.commit()
            except Exception:
                conn.rollback()
                raise
            finally:
                conn.close()
    except Exception as exc:
        try:
            dest.rename(src)
        except OSError:
            pass
        raise HTTPException(status_code=500, detail=f"Database sync failed during rename: {exc}")

    rename_path_in_index(payload.drive, old_rel, new_rel, is_dir=is_dir)
    record_audit(
        "file_renamed",
        target=f"{payload.drive}/{new_rel}",
        details=f"from {old_rel}",
        request=request,
    )
    return {"status": "renamed", "name": new_name, "relative_path": new_rel}


@router.get("/api/properties")
async def get_properties(request: Request, drive: str = Query(...), path: str = Query(...)):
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
