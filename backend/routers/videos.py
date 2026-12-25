import mimetypes
import re
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, BackgroundTasks, HTTPException, Query
from fastapi.responses import FileResponse, Response, StreamingResponse
from pydantic import BaseModel

from backend.core.auth import resolve_safe_path
from backend.core.config import VIDEO_THUMB_DIR, find_ffmpeg
from backend.core.database import _db_lock, get_db
from backend.services.scanner import scan_all_videos

router = APIRouter()

SRT_TIME_RE = re.compile(r"(\d{2}:\d{2}:\d{2}),(\d{3})")


class VideoProgressRequest(BaseModel):
    position_seconds: float
    duration_seconds: Optional[float] = None
    completed: bool = False


@router.post("/api/videos/scan")
async def trigger_video_scan(background_tasks: BackgroundTasks):
    background_tasks.add_task(scan_all_videos)
    return {"status": "scanning", "ffmpeg_available": bool(find_ffmpeg())}


@router.get("/api/videos")
async def list_videos(
    category: str = Query("", description="Filter by folder_category"),
    q: str = Query("", description="Search title"),
    drive: str = Query("", description="Optional drive filter"),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    with _db_lock:
        conn = get_db()
        try:
            all_rows = conn.execute("SELECT * FROM videos ORDER BY added_at DESC, id DESC").fetchall()
            cw_rows = conn.execute(
                """
                SELECT * FROM videos
                WHERE resume_position_seconds > 5 AND is_completed = 0
                ORDER BY last_played_at DESC
                LIMIT 12
                """
            ).fetchall()
        finally:
            conn.close()

    all_items = [dict(r) for r in all_rows]
    categories = sorted({it["folder_category"] for it in all_items})

    filtered = all_items
    if drive:
        filtered = [it for it in filtered if it["drive"] == drive]
    if category:
        filtered = [it for it in filtered if it["folder_category"] == category]
    ql = q.strip().lower()
    if ql:
        filtered = [it for it in filtered if ql in it["title"].lower() or ql in it["rel_path"].lower()]

    total = len(filtered)
    return {
        "total": total,
        "ffmpeg_available": bool(find_ffmpeg()),
        "categories": categories,
        "continue_watching": [dict(r) for r in cw_rows],
        "items": filtered[offset : offset + limit],
    }


@router.get("/api/videos/{video_id}")
async def get_video_detail(video_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM videos WHERE id = ?", (video_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Video not found")
            item = dict(row)
            parent_dir = str(Path(item["rel_path"]).parent).replace("\\", "/")
            if parent_dir == ".":
                ep_rows = conn.execute(
                    "SELECT * FROM videos WHERE drive = ? AND rel_path NOT LIKE '%/%' ORDER BY title COLLATE NOCASE ASC",
                    (item["drive"],),
                ).fetchall()
            else:
                ep_rows = conn.execute(
                    "SELECT * FROM videos WHERE drive = ? AND rel_path LIKE ? ORDER BY title COLLATE NOCASE ASC",
                    (item["drive"], f"{parent_dir}/%"),
                ).fetchall()
        finally:
            conn.close()

    item["ffmpeg_available"] = bool(find_ffmpeg())
    item["episodes"] = [dict(r) for r in ep_rows]
    return item


@router.post("/api/videos/{video_id}/progress")
async def save_video_progress(video_id: int, payload: VideoProgressRequest):
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT duration, is_completed FROM videos WHERE id = ?", (video_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Video not found")
            dur = payload.duration_seconds if (payload.duration_seconds and payload.duration_seconds > 0) else row["duration"]
            done = 1 if (payload.completed or (dur > 0 and payload.position_seconds >= dur * 0.9)) else 0
            inc = 1 if (done == 1 and row["is_completed"] == 0) else 0
            conn.execute(
                """
                UPDATE videos
                SET resume_position_seconds = ?,
                    duration = CASE WHEN ? > 0 THEN ? ELSE duration END,
                    is_completed = CASE WHEN ? = 1 THEN 1 ELSE 0 END,
                    watch_count = watch_count + ?,
                    last_played_at = ?
                WHERE id = ?
                """,
                (max(0.0, payload.position_seconds), dur, dur, done, inc, now_str, video_id),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "saved"}


@router.get("/api/videos/{video_id}/thumbnail")
async def get_video_thumbnail(video_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT title, thumbnail_path FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    tpath = Path(row["thumbnail_path"]) if row["thumbnail_path"] else (VIDEO_THUMB_DIR / f"{video_id}.jpg")
    if tpath.exists() and tpath.is_file():
        return FileResponse(tpath, media_type="image/jpeg", headers={"Cache-Control": "public, max-age=604800"})

    svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" width="480" height="270" viewBox="0 0 480 270">'
        '<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">'
        '<stop offset="0%" stop-color="#1c1c21"/><stop offset="100%" stop-color="#09090b"/></linearGradient></defs>'
        '<rect width="480" height="270" fill="url(#g)"/>'
        '<circle cx="240" cy="135" r="32" fill="rgba(255,255,255,0.12)"/>'
        '<polygon points="230,118 230,152 260,135" fill="#ffffff"/>'
        "</svg>"
    )
    return Response(content=svg, media_type="image/svg+xml")


@router.get("/api/videos/{video_id}/subtitle")
async def get_video_subtitle(video_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    _, video_path = resolve_safe_path(row["drive"], row["rel_path"])
    vtt_path = video_path.with_suffix(".vtt")
    if vtt_path.exists():
        return FileResponse(vtt_path, media_type="text/vtt")

    srt_path = video_path.with_suffix(".srt")
    if srt_path.exists():
        raw = srt_path.read_text(encoding="utf-8", errors="ignore")
        converted = "WEBVTT\n\n" + SRT_TIME_RE.sub(r"\1.\2", raw)
        return Response(content=converted, media_type="text/vtt")

    raise HTTPException(status_code=404, detail="No subtitle found")


@router.get("/api/videos/{video_id}/stream")
async def stream_video(video_id: int, transcode: int = Query(0)):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    _, target = resolve_safe_path(row["drive"], row["rel_path"])
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="Video file not found on disk")

    if transcode == 1:
        ffmpeg_bin = find_ffmpeg()
        if not ffmpeg_bin:
            raise HTTPException(
                status_code=503,
                detail="FFmpeg is not installed on the server. Install via: winget install Gyan.FFmpeg",
            )
        proc = subprocess.Popen(
            [
                ffmpeg_bin,
                "-i", str(target),
                "-c:v", "copy",
                "-c:a", "aac",
                "-b:a", "160k",
                "-movflags", "frag_keyframe+empty_moov",
                "-f", "mp4",
                "pipe:1",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )

        def iter_stream():
            try:
                while True:
                    chunk = proc.stdout.read(65536)
                    if not chunk:
                        break
                    yield chunk
            finally:
                if proc.poll() is None:
                    proc.kill()

        return StreamingResponse(iter_stream(), media_type="video/mp4")

    media_type = mimetypes.guess_type(target.name)[0] or "video/mp4"
    return FileResponse(target, media_type=media_type)
