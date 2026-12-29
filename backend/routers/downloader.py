import asyncio
from datetime import datetime
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from backend.core.auth import get_request_profile_id, resolve_safe_path
from backend.core.config import DRIVES
from backend.core.database import _db_lock, get_db
from backend.services.scanner import prune_missing_media_db, scan_all_music, scan_all_videos
from backend.services.uploads import InsufficientStorageError
from backend.services.ytdlp_worker import DownloadManager, cleanup_broken_downloads, get_downloader_status

router = APIRouter()


class DownloadStartRequest(BaseModel):
    url: str
    drive: str
    mode: str = "mixed"
    download_subs: bool = True
    subfolder: str = ""
    ignore_archive: bool = False


def _on_download_complete(job: Optional[dict] = None) -> None:
    if job and job.get("playlist_id") is not None:
        scan_all_videos()
        return
    scan_all_music()
    scan_all_videos()
    if not job or job.get("mode") == "video_only":
        return
    drive_name = job.get("drive", "")
    out_folder = Path(job.get("output_folder", ""))
    if not drive_name or drive_name not in DRIVES or not out_folder.exists():
        return
    root = Path(DRIVES[drive_name]).resolve()
    try:
        rel_base = out_folder.relative_to(root).as_posix()
    except ValueError:
        return

    for sub in out_folder.iterdir():
        if not sub.is_dir() or sub.name.startswith("."):
            continue
        sub_rel = f"{rel_base}/{sub.name}"
        with _db_lock:
            conn = get_db()
            try:
                trows = conn.execute(
                    "SELECT id FROM tracks WHERE drive = ? AND rel_path LIKE ? ORDER BY rel_path ASC",
                    (drive_name, f"{sub_rel}/%"),
                ).fetchall()
                if not trows:
                    continue
                existing = conn.execute(
                    "SELECT id FROM playlists WHERE LOWER(TRIM(name)) = LOWER(TRIM(?))",
                    (sub.name,),
                ).fetchone()
                if existing:
                    pl_id = existing["id"]
                    existing_tids = {
                        r["track_id"]
                        for r in conn.execute("SELECT track_id FROM playlist_tracks WHERE playlist_id = ?", (pl_id,)).fetchall()
                    }
                    pos_row = conn.execute(
                        "SELECT COALESCE(MAX(position), -1) + 1 AS next_pos FROM playlist_tracks WHERE playlist_id = ?",
                        (pl_id,),
                    ).fetchone()
                    next_pos = pos_row["next_pos"]
                else:
                    cur = conn.execute(
                        "INSERT INTO playlists (name, created_at) VALUES (?, ?)",
                        (sub.name, datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                    )
                    pl_id = cur.lastrowid
                    existing_tids = set()
                    next_pos = 0
                for tr in trows:
                    if tr["id"] not in existing_tids:
                        conn.execute(
                            "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, ?)",
                            (pl_id, tr["id"], next_pos),
                        )
                        existing_tids.add(tr["id"])
                        next_pos += 1
                conn.commit()
            finally:
                conn.close()


download_manager = DownloadManager(on_complete=_on_download_complete)


@router.get("/api/downloader/status")
async def downloader_status():
    return get_downloader_status(DRIVES)


@router.post("/api/downloader/start")
async def downloader_start(payload: DownloadStartRequest, request: Request):
    root, _ = resolve_safe_path(payload.drive, "")
    pid = get_request_profile_id(request)
    try:
        job_id = download_manager.start_job(
            url=payload.url,
            drive_name=payload.drive,
            drive_root=root,
            mode=payload.mode,
            download_subs=payload.download_subs,
            subfolder=payload.subfolder,
            ignore_archive=payload.ignore_archive,
            profile_id=pid,
        )
    except InsufficientStorageError as exc:
        return JSONResponse(
            status_code=507,
            content={
                "error": "insufficient_storage",
                "drive": exc.drive,
                "required_bytes": exc.required_bytes,
                "available_bytes": exc.available_bytes,
            },
        )
    except RuntimeError as exc:
        raise HTTPException(status_code=503, detail=str(exc))
    return {"job_id": job_id}


@router.post("/api/downloader/retry/{job_id}")
async def downloader_retry(job_id: str, request: Request):
    orig = download_manager.get_job(job_id)
    if not orig:
        raise HTTPException(status_code=404, detail="Job not found")
    drive = orig["drive"]
    root, _ = resolve_safe_path(drive, "")
    sub = ""
    try:
        out_p = Path(orig.get("output_folder") or "")
        if out_p.exists() and out_p.resolve().is_relative_to(root):
            rel_s = out_p.resolve().relative_to(root).as_posix()
            default_dir = "Videos" if orig["mode"] == "video_only" else "Music"
            if rel_s != default_dir and rel_s != ".":
                sub = rel_s
    except Exception:
        sub = ""
    pid = get_request_profile_id(request)
    try:
        new_id = download_manager.start_job(
            url=orig["url"],
            drive_name=drive,
            drive_root=root,
            mode=orig["mode"],
            download_subs=bool(orig.get("download_subs", True)),
            subfolder=sub,
            ignore_archive=False,
            profile_id=pid,
        )
    except InsufficientStorageError as exc:
        return JSONResponse(
            status_code=507,
            content={
                "error": "insufficient_storage",
                "drive": exc.drive,
                "required_bytes": exc.required_bytes,
                "available_bytes": exc.available_bytes,
            },
        )
    except RuntimeError as exc:
        raise HTTPException(status_code=503, detail=str(exc))
    return {"job_id": new_id}


@router.get("/api/downloader/jobs")
async def downloader_jobs():
    return {"jobs": download_manager.list_jobs()}


@router.post("/api/downloader/cancel/{job_id}")
async def downloader_cancel(job_id: str):
    if not download_manager.cancel_job(job_id):
        raise HTTPException(status_code=404, detail="Job not found")
    return {"status": "cancelled", "job_id": job_id}


@router.post("/api/downloader/cleanup")
async def downloader_cleanup(dry_run: bool = Query(True)):
    res = await asyncio.to_thread(cleanup_broken_downloads, DRIVES, dry_run)
    if not dry_run:
        pruned = await asyncio.to_thread(prune_missing_media_db)
        res["pruned_db"] = pruned
        await asyncio.to_thread(scan_all_music)
        await asyncio.to_thread(scan_all_videos)
    return res
