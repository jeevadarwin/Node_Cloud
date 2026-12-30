import json
import mimetypes
import re
import subprocess
from datetime import datetime
from io import BytesIO
from pathlib import Path
from typing import Optional

import qrcode
import qrcode.image.svg
from fastapi import APIRouter, BackgroundTasks, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse, Response, StreamingResponse
from pydantic import BaseModel

from backend.core.auth import (
    create_signed_params,
    get_allowed_online_drives,
    get_online_drives,
    get_request_profile_id,
    is_file_available,
    resolve_safe_path,
)


def _sign_url(path: str, ttl_seconds: int = 3600) -> str:
    params = create_signed_params(path, ttl_seconds=ttl_seconds)
    return f"{params['path']}?{params['query']}"


import backend.core.config as cfg_mod
from backend.core.config import SUBS_CACHE_DIR, VIDEO_THUMB_DIR, find_ffmpeg


def _active_vthumb_dir() -> Path:
    if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR:
        return VIDEO_THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()


def _active_subs_dir() -> Path:
    if SUBS_CACHE_DIR != cfg_mod.SUBS_CACHE_DIR:
        return SUBS_CACHE_DIR
    return cfg_mod.get_cache_subs_dir()
from backend.core.database import _db_lock, get_db
from backend.services.audit import record_audit
from backend.services.dlna import cast_control, cast_play, discover_dlna_devices
from backend.services.scanner import parse_series_episode, scan_all_videos
from backend.services.scanner import classify_file, index_single_video
from backend.services.thumbnails import probe_video_streams
from backend.services.streaming import stream_file_range
from backend.services.transcoder import TranscodeBusyError, transcode_manager
from backend.services.trash import move_to_trash
from backend.services.video_previews import get_or_start_sprite_meta, sprite_paths

router = APIRouter()

SRT_TIME_RE = re.compile(r"(\d{2}:\d{2}:\d{2}),(\d{3})")


class VideoProgressRequest(BaseModel):
    position_seconds: float
    duration_seconds: Optional[float] = None
    completed: bool = False


class TranscodeStartRequest(BaseModel):
    quality: str = "720p"
    start_sec: float = 0.0


class CastPlayRequest(BaseModel):
    video_id: int
    control_url: str
    title: Optional[str] = None


class CastControlRequest(BaseModel):
    control_url: str
    command: str
    seek_seconds: float = 0.0


class ExistingVideoRequest(BaseModel):
    drive: str
    path: str


@router.post("/api/videos/scan")
async def trigger_video_scan(background_tasks: BackgroundTasks):
    background_tasks.add_task(scan_all_videos)
    return {"status": "scanning", "ffmpeg_available": bool(find_ffmpeg())}


@router.post("/api/videos/add-existing")
async def add_existing_video(payload: ExistingVideoRequest):
    """Add a video already on a configured drive to the Media library index."""
    from backend.core.auth import resolve_safe_path

    root, target = resolve_safe_path(payload.drive, payload.path)
    if not target.is_file():
        raise HTTPException(status_code=400, detail="Select a video file")
    if classify_file(target) != "video":
        raise HTTPException(status_code=400, detail="Selected file is not a supported video")
    video_id = index_single_video(payload.drive, root, target)
    if video_id is None:
        raise HTTPException(status_code=422, detail="Could not add this video to Media")
    return {"status": "added", "id": video_id, "drive": payload.drive,
            "path": target.relative_to(root).as_posix()}


def _annotate_video_availability(item: dict, online: dict[str, Path]) -> dict:
    if "vp_resume_position_seconds" in item:
        item["resume_position_seconds"] = item.pop("vp_resume_position_seconds")
    if "vp_is_completed" in item:
        item["is_completed"] = item.pop("vp_is_completed")
    if "vp_last_played_at" in item:
        item["last_played_at"] = item.pop("vp_last_played_at")
    drv = item.get("drive") or ""
    rel = item.get("rel_path") or ""
    if drv not in online:
        item["available"] = False
        item["unavailable_reason"] = "drive_offline"
    elif not is_file_available(drv, rel, online):
        item["available"] = False
        item["unavailable_reason"] = "file_missing"
    else:
        item["available"] = True
        item["unavailable_reason"] = None
    return item


@router.get("/api/videos")
async def list_videos(
    request: Request,
    category: str = Query("", description="Filter by folder_category"),
    q: str = Query("", description="Search title"),
    drive: str = Query("", description="Optional drive filter"),
    include_offline: bool = Query(False, description="Include offline-drive videos"),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            if pid == 1:
                all_rows = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) AS vp_resume_position_seconds,
                           COALESCE(vp.completed, v.is_completed, 0) AS vp_is_completed,
                           COALESCE(NULLIF(vp.updated_at, ''), v.last_played_at, '') AS vp_last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = 1
                    ORDER BY v.added_at DESC, v.id DESC
                    """
                ).fetchall()
                cw_rows = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) AS vp_resume_position_seconds,
                           COALESCE(vp.completed, v.is_completed, 0) AS vp_is_completed,
                           COALESCE(NULLIF(vp.updated_at, ''), v.last_played_at, '') AS vp_last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = 1
                    WHERE COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) > 5
                      AND COALESCE(vp.completed, v.is_completed, 0) = 0
                    ORDER BY vp_last_played_at DESC
                    LIMIT 12
                    """
                ).fetchall()
            else:
                all_rows = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, 0) AS vp_resume_position_seconds,
                           COALESCE(vp.completed, 0) AS vp_is_completed,
                           COALESCE(vp.updated_at, '') AS vp_last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                    ORDER BY v.added_at DESC, v.id DESC
                    """,
                    (pid,),
                ).fetchall()
                cw_rows = conn.execute(
                    """
                    SELECT v.*,
                           vp.resume_position_seconds AS vp_resume_position_seconds,
                           vp.completed AS vp_is_completed,
                           vp.updated_at AS vp_last_played_at
                    FROM videos v
                    JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                    WHERE vp.resume_position_seconds > 5 AND vp.completed = 0
                    ORDER BY vp.updated_at DESC
                    LIMIT 12
                    """,
                    (pid,),
                ).fetchall()
        finally:
            conn.close()

    online = get_allowed_online_drives(request)
    all_items = [_annotate_video_availability(dict(r), online) for r in all_rows]
    if not include_offline:
        all_items = [it for it in all_items if it["available"]]
    categories = sorted({it["folder_category"] for it in all_items})

    filtered = all_items
    if drive:
        filtered = [it for it in filtered if it["drive"] == drive]
    if category:
        filtered = [it for it in filtered if it["folder_category"] == category]
    ql = q.strip().lower()
    if ql:
        filtered = [it for it in filtered if ql in it["title"].lower() or ql in it["rel_path"].lower()]

    cw_avail = [_annotate_video_availability(dict(r), online) for r in cw_rows if is_file_available(r["drive"], r["rel_path"], online)]
    total = len(filtered)
    return {
        "total": total,
        "ffmpeg_available": bool(find_ffmpeg()),
        "categories": categories,
        "continue_watching": cw_avail,
        "items": filtered[offset : offset + limit],
    }


@router.get("/api/videos/series")
async def list_video_series(
    request: Request,
    include_offline: bool = Query(False),
    q: str = Query(""),
):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT v.*,
                       COALESCE(vp.resume_position_seconds, 0) AS resume_position_seconds,
                       COALESCE(vp.completed, 0) AS is_completed,
                       COALESCE(vp.updated_at, '') AS last_played_at
                FROM videos v
                LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                ORDER BY v.title COLLATE NOCASE ASC
                """,
                (pid,),
            ).fetchall()
            updates: list[tuple] = []
            parsed_rows: list[dict] = []
            for r in rows:
                d = dict(r)
                if not (d.get("series_name") or "").strip():
                    s_name, s_num, e_num, e_title = parse_series_episode(d["rel_path"])
                    if s_name:
                        d["series_name"] = s_name
                        d["season_number"] = s_num
                        d["episode_number"] = e_num
                        d["episode_title"] = e_title
                        updates.append((s_name, s_num, e_num, e_title, d["id"]))
                parsed_rows.append(d)
            if updates:
                conn.executemany(
                    "UPDATE videos SET series_name=?, season_number=?, episode_number=?, episode_title=? WHERE id=?",
                    updates,
                )
                conn.commit()
        finally:
            conn.close()

    online = get_allowed_online_drives(request)
    ql = q.strip().lower()
    series_map: dict[str, dict] = {}
    for item in parsed_rows:
        sname = (item.get("series_name") or "").strip()
        if not sname:
            continue
        _annotate_video_availability(item, online)
        if not include_offline and not item["available"]:
            continue
        if ql and ql not in sname.lower() and ql not in (item.get("title") or "").lower():
            continue
        key = sname.lower()
        if key not in series_map:
            series_map[key] = {
                "series_name": sname,
                "poster_video_id": item["id"],
                "episode_count": 0,
                "available_count": 0,
                "seasons_map": {},
            }
        entry = series_map[key]
        entry["episode_count"] += 1
        if item["available"]:
            entry["available_count"] += 1
        s_num = item.get("season_number") if item.get("season_number") is not None else 1
        entry["seasons_map"].setdefault(s_num, []).append(item)

    result = []
    for entry in sorted(series_map.values(), key=lambda x: x["series_name"].lower()):
        seasons = []
        for s_num in sorted(entry["seasons_map"].keys()):
            eps = sorted(
                entry["seasons_map"][s_num],
                key=lambda e: (e.get("episode_number") if e.get("episode_number") is not None else 999999, e.get("title", "").lower()),
            )
            seasons.append({"season_number": s_num, "episodes": eps})
        result.append({
            "series_name": entry["series_name"],
            "season_count": len(seasons),
            "episode_count": entry["episode_count"],
            "available_count": entry["available_count"],
            "poster_video_id": entry["poster_video_id"],
            "seasons": seasons,
        })
    return {"series": result}


@router.get("/api/videos/{video_id}")
async def get_video_detail(video_id: int, request: Request):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    with _db_lock:
        conn = get_db()
        try:
            if pid == 1:
                row = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) AS vp_resume_position_seconds,
                           COALESCE(vp.completed, v.is_completed, 0) AS vp_is_completed,
                           COALESCE(NULLIF(vp.updated_at, ''), v.last_played_at, '') AS vp_last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = 1
                    WHERE v.id = ?
                    """,
                    (video_id,),
                ).fetchone()
            else:
                row = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, 0) AS vp_resume_position_seconds,
                           COALESCE(vp.completed, 0) AS vp_is_completed,
                           COALESCE(vp.updated_at, '') AS vp_last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                    WHERE v.id = ?
                    """,
                    (pid, video_id),
                ).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Video not found")
            item = _annotate_video_availability(dict(row), online)
            if not is_file_available(item["drive"], item["rel_path"], online):
                raise HTTPException(status_code=404, detail="Video not available in storage")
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
    item["episodes"] = [dict(r) for r in ep_rows if is_file_available(r["drive"], r["rel_path"], online)]
    return item


@router.post("/api/videos/{video_id}/progress")
async def save_video_progress(video_id: int, payload: VideoProgressRequest, request: Request):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    pos = max(0.0, payload.position_seconds)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT duration FROM videos WHERE id = ?", (video_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Video not found")
            dur = payload.duration_seconds if (payload.duration_seconds and payload.duration_seconds > 0) else row["duration"]
            done = 1 if (payload.completed or (dur > 0 and pos >= dur * 0.9)) else 0
            conn.execute(
                """
                INSERT INTO video_progress (profile_id, video_id, resume_position_seconds, completed, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(profile_id, video_id) DO UPDATE SET
                    resume_position_seconds = excluded.resume_position_seconds,
                    completed = excluded.completed,
                    updated_at = excluded.updated_at
                """,
                (pid, video_id, pos, done, now_str),
            )
            if pid == 1:
                conn.execute(
                    """
                    UPDATE videos
                    SET resume_position_seconds = ?,
                        duration = CASE WHEN ? > 0 THEN ? ELSE duration END,
                        is_completed = ?,
                        last_played_at = ?
                    WHERE id = ?
                    """,
                    (pos, dur, dur, done, now_str, video_id),
                )
            elif dur and dur > 0 and (not row["duration"] or row["duration"] <= 0):
                conn.execute("UPDATE videos SET duration = ? WHERE id = ?", (dur, video_id))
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

    tpath = Path(row["thumbnail_path"]) if row["thumbnail_path"] else (_active_vthumb_dir() / f"{video_id}.jpg")
    if not (tpath.exists() and tpath.is_file()):
        cand = _active_vthumb_dir() / f"{video_id}.jpg"
        tpath = cand if cand.exists() else (VIDEO_THUMB_DIR / f"{video_id}.jpg")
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


_SUB_LANG_MAP = {
    "en": "English",
    "eng": "English",
    "ta": "Tamil",
    "tam": "Tamil",
    "ja": "Japanese",
    "jpn": "Japanese",
    "hi": "Hindi",
    "hin": "Hindi",
    "es": "Spanish",
    "spa": "Spanish",
    "fr": "French",
    "fra": "French",
    "de": "German",
    "deu": "German",
    "ko": "Korean",
    "kor": "Korean",
    "zh": "Chinese",
    "zho": "Chinese",
}


def _normalize_sub_lang(raw: str) -> str:
    clean = (raw or "").strip().lower()
    if not clean:
        return "Default"
    return _SUB_LANG_MAP.get(clean, clean.title())


def _scan_sidecar_subtitles(video_path: Path) -> list[dict]:
    subs: list[dict] = []
    stem = video_path.stem
    try:
        for f in sorted(video_path.parent.iterdir(), key=lambda p: p.name.lower()):
            if not f.is_file() or f.suffix.lower() not in {".srt", ".vtt", ".ass"}:
                continue
            if f.stem == stem or f.stem.startswith(f"{stem}.") or f.stem.startswith(f"{stem}_") or f.stem.startswith(f"{stem}-"):
                raw_lang = f.stem[len(stem):].strip("._- ")
                lang_label = _normalize_sub_lang(raw_lang)
                subs.append({
                    "id": f"side:{f.name}",
                    "source": "sidecar",
                    "filename": f.name,
                    "format": f.suffix.lstrip(".").lower(),
                    "language": lang_label,
                    "title": lang_label,
                })
    except OSError:
        pass
    return subs


@router.get("/api/videos/{video_id}/subtitles")
async def list_video_subtitles(video_id: int):
    online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path, subtitle_tracks_json FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")
    if not is_file_available(row["drive"], row["rel_path"], online):
        return {"subtitles": []}

    _, video_path = resolve_safe_path(row["drive"], row["rel_path"])
    tracks = _scan_sidecar_subtitles(video_path)

    subs_raw = row["subtitle_tracks_json"] or "[]"
    try:
        emb = json.loads(subs_raw)
    except Exception:
        emb = []
    for st in emb:
        idx = st.get("index", 0)
        lang = _normalize_sub_lang(str(st.get("language") or ""))
        title = (st.get("title") or "").strip() or lang
        tracks.append({
            "id": f"emb:{idx}",
            "source": "embedded",
            "index": idx,
            "codec": st.get("codec", ""),
            "language": lang,
            "title": title,
        })
    return {"subtitles": tracks}


def _convert_srt_to_vtt(raw: str) -> str:
    body = SRT_TIME_RE.sub(r"\1.\2", raw.lstrip("\ufeff"))
    return "WEBVTT\n\n" + body


@router.get("/api/videos/{video_id}/subtitle")
async def get_video_subtitle(video_id: int, track: Optional[str] = Query(None)):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    _, video_path = resolve_safe_path(row["drive"], row["rel_path"])

    if track:
        t_str = track.strip()
        if t_str.startswith("side:") or (not t_str.startswith("emb:") and not t_str.isdigit()):
            fname = t_str[5:] if t_str.startswith("side:") else t_str
            cand = (video_path.parent / fname).resolve()
            if not cand.is_relative_to(video_path.parent.resolve()) or not cand.exists() or not cand.is_file():
                raise HTTPException(status_code=404, detail="Subtitle track not found")
            ext = cand.suffix.lower()
            if ext == ".vtt":
                return FileResponse(cand, media_type="text/vtt")
            if ext == ".srt":
                return Response(content=_convert_srt_to_vtt(cand.read_text(encoding="utf-8", errors="ignore")), media_type="text/vtt")
            ffmpeg_bin = find_ffmpeg()
            if ext == ".ass" and ffmpeg_bin:
                sdir = _active_subs_dir()
                sdir.mkdir(parents=True, exist_ok=True)
                out_vtt = sdir / f"{video_id}_{cand.stem}.vtt"
                if not out_vtt.exists():
                    subprocess.run([ffmpeg_bin, "-y", "-i", str(cand), str(out_vtt)], capture_output=True, timeout=15)
                if out_vtt.exists():
                    return FileResponse(out_vtt, media_type="text/vtt")
            raise HTTPException(status_code=404, detail="Unsupported subtitle format")

        idx_str = t_str[4:] if t_str.startswith("emb:") else t_str
        if idx_str.isdigit():
            idx = int(idx_str)
            ffmpeg_bin = find_ffmpeg()
            if not ffmpeg_bin:
                raise HTTPException(status_code=503, detail="FFmpeg required to extract embedded subtitles")
            sdir = _active_subs_dir()
            sdir.mkdir(parents=True, exist_ok=True)
            out_vtt = sdir / f"{video_id}_emb_{idx}.vtt"
            if not out_vtt.exists():
                proc = subprocess.run(
                    [ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", "-i", str(video_path), "-map", f"0:s:{idx}", "-f", "webvtt", str(out_vtt)],
                    capture_output=True,
                    timeout=30,
                )
                if proc.returncode != 0 or not out_vtt.exists():
                    out_vtt.unlink(missing_ok=True)
                    raise HTTPException(status_code=404, detail="Embedded subtitle stream not found")
            return FileResponse(out_vtt, media_type="text/vtt")

    vtt_path = video_path.with_suffix(".vtt")
    if vtt_path.exists():
        return FileResponse(vtt_path, media_type="text/vtt")

    srt_path = video_path.with_suffix(".srt")
    if srt_path.exists():
        return Response(content=_convert_srt_to_vtt(srt_path.read_text(encoding="utf-8", errors="ignore")), media_type="text/vtt")

    sidecars = _scan_sidecar_subtitles(video_path)
    for sc in sidecars:
        cand = video_path.parent / sc["filename"]
        if sc["format"] == "vtt":
            return FileResponse(cand, media_type="text/vtt")
        if sc["format"] == "srt":
            return Response(content=_convert_srt_to_vtt(cand.read_text(encoding="utf-8", errors="ignore")), media_type="text/vtt")

    raise HTTPException(status_code=404, detail="No subtitle found")


@router.api_route("/api/videos/{video_id}/stream", methods=["GET", "HEAD"])
async def stream_video(request: Request, video_id: int, transcode: int = Query(0)):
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
    return await stream_file_range(request, target, media_type)


@router.delete("/api/videos/{video_id}")
async def delete_video(video_id: int, request: Request, permanent: bool = Query(False)):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    root, target = resolve_safe_path(row["drive"], row["rel_path"])
    if not permanent and target.exists():
        rec = move_to_trash(row["drive"], target, root, item_type="video")
        record_audit("item_trashed", target=f"{row['drive']}/{row['rel_path']}", details=f"trash_id={rec['id']}", request=request)
        return {"status": "trashed", "id": video_id, "trash_id": rec["id"], "trash": rec}

    if permanent and target.exists() and target.is_file():
        target.unlink(missing_ok=True)
    with _db_lock:
        conn = get_db()
        try:
            conn.execute("DELETE FROM videos WHERE id = ?", (video_id,))
            conn.commit()
        finally:
            conn.close()
    (_active_vthumb_dir() / f"{video_id}.jpg").unlink(missing_ok=True)
    (VIDEO_THUMB_DIR / f"{video_id}.jpg").unlink(missing_ok=True)
    return {"status": "deleted", "id": video_id}


def _parse_height(resolution: str) -> int:
    if "x" in (resolution or ""):
        try:
            return int(resolution.lower().split("x")[-1])
        except ValueError:
            pass
    return 0


@router.get("/api/videos/{video_id}/playback-info")
async def get_video_playback_info(
    video_id: int,
    request: Request,
    client: str = Query("mobile", description="mobile | web"),
):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                """
                SELECT v.*,
                       COALESCE(vp.resume_position_seconds, 0) AS resume_position_seconds,
                       COALESCE(vp.completed, 0) AS is_completed,
                       COALESCE(vp.updated_at, '') AS last_played_at
                FROM videos v
                LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                WHERE v.id = ?
                """,
                (pid, video_id),
            ).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")

    item = _annotate_video_availability(dict(row), online)
    if not item["available"]:
        return {
            "video_id": video_id,
            "available": False,
            "unavailable_reason": item["unavailable_reason"],
            "direct_play_supported": False,
            "transcode_recommended": False,
            "reason": f"Drive {item['drive']} is offline"
            if item["unavailable_reason"] == "drive_offline"
            else "Video file is missing from storage",
            "available_qualities": ["original"],
            "embedded_subtitles": [],
            "sidecar_subtitles": [],
        }

    _, target = resolve_safe_path(item["drive"], item["rel_path"])
    container = (item.get("container") or target.suffix.lstrip(".")).lower()
    codec_raw = (item.get("codec") or "").lower()
    vcodec = codec_raw.split("/")[0].strip() if codec_raw else ""
    acodec = (item.get("audio_codec") or (codec_raw.split("/")[1].strip() if "/" in codec_raw else "")).lower()
    subs_raw = item.get("subtitle_tracks_json") or "[]"

    if (not vcodec or not acodec) and find_ffmpeg():
        probed = probe_video_streams(target)
        vcodec = (probed["video_codec"] or vcodec).lower()
        acodec = (probed["audio_codec"] or acodec).lower()
        container = (probed["container"] or container).lower()
        subs_raw = json.dumps(probed["subtitles"])
        combined_codec = "/".join(p for p in (vcodec, acodec) if p)
        with _db_lock:
            conn = get_db()
            try:
                conn.execute(
                    """
                    UPDATE videos
                    SET resolution = CASE WHEN ? != '' THEN ? ELSE resolution END,
                        codec = CASE WHEN ? != '' THEN ? ELSE codec END,
                        audio_codec = CASE WHEN ? != '' THEN ? ELSE audio_codec END,
                        container = CASE WHEN ? != '' THEN ? ELSE container END,
                        subtitle_tracks_json = CASE WHEN ? != '[]' THEN ? ELSE subtitle_tracks_json END
                    WHERE id = ?
                    """,
                    (
                        probed["resolution"], probed["resolution"],
                        combined_codec, combined_codec,
                        acodec, acodec,
                        container, container,
                        subs_raw, subs_raw,
                        video_id,
                    ),
                )
                conn.commit()
            finally:
                conn.close()

    try:
        embedded_subs = json.loads(subs_raw)
    except Exception:
        embedded_subs = []

    sidecar_subs: list[dict] = []
    stem = target.stem
    try:
        for f in target.parent.iterdir():
            if f.is_file() and f.suffix.lower() in {".srt", ".vtt", ".ass"} and f.stem.startswith(stem):
                lang_part = f.stem[len(stem):].strip("._- ") or "und"
                sidecar_subs.append({
                    "filename": f.name,
                    "format": f.suffix.lstrip(".").lower(),
                    "language": lang_part,
                })
    except OSError:
        pass

    c_mode = client.strip().lower()
    if c_mode == "web":
        bad_parts = []
        if container not in {"mp4", "m4v", "webm"}:
            bad_parts.append(container.upper() or "Container")
        if vcodec and vcodec not in {"h264", "avc", "avc1", "vp8", "vp9"}:
            bad_parts.append(vcodec.upper())
        if acodec and acodec not in {"aac", "mp3", "opus", "vorbis", "flac"}:
            bad_parts.append(acodec.upper())
        if bad_parts:
            direct_ok = False
            transcode_rec = True
            reason = f"{'/'.join(bad_parts)} requires transcoding in browser"
        else:
            direct_ok = True
            transcode_rec = False
            reason = "Direct play supported in browser"
    else:
        direct_ok = True
        transcode_rec = False
        reason = "Direct play supported in native player"

    src_h = _parse_height(item.get("resolution") or "")
    qualities = ["original", "auto"]
    if src_h <= 0:
        qualities += ["1080p", "720p", "480p"]
    else:
        for q, h in [("1080p", 1080), ("720p", 720), ("480p", 480)]:
            if src_h >= h or q == "480p":
                qualities.append(q)

    return {
        "video_id": video_id,
        "available": True,
        "unavailable_reason": None,
        "container": container,
        "video_codec": vcodec,
        "audio_codec": acodec,
        "resolution": item.get("resolution") or "",
        "direct_play_supported": direct_ok,
        "transcode_recommended": transcode_rec,
        "reason": reason,
        "available_qualities": qualities,
        "embedded_subtitles": embedded_subs,
        "sidecar_subtitles": sidecar_subs,
        "ffmpeg_available": bool(find_ffmpeg()),
    }


@router.post("/api/videos/{video_id}/transcode/start")
async def start_video_transcode(video_id: int, payload: TranscodeStartRequest, request: Request):
    online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path, resolution FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")
    if row["drive"] not in online:
        return JSONResponse(status_code=503, content={"error": "drive_offline", "drive": row["drive"]})

    _, target = resolve_safe_path(row["drive"], row["rel_path"])
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="Video file not found on disk")

    auth_ctx = getattr(request.state, "auth", {}) or {}
    dev_id = auth_ctx.get("device_id")
    device_key = f"dev_{dev_id}" if dev_id is not None else (request.client.host if request.client else "default")
    src_h = _parse_height(row["resolution"] or "")

    try:
        sess = transcode_manager.start_session(
            video_id=video_id,
            source_path=target,
            source_height=src_h,
            quality=payload.quality,
            start_sec=payload.start_sec,
            device_key=device_key,
        )
    except TranscodeBusyError as exc:
        return JSONResponse(
            status_code=429,
            content={
                "error": "transcode_busy",
                "active": exc.active,
                "limit": exc.limit,
                "detail": "Transcoder is currently busy with another stream",
            },
        )
    except RuntimeError as exc:
        raise HTTPException(status_code=503, detail=str(exc))

    playlist_url = f"/api/videos/transcode/{sess.session_id}/{sess.playlist_name}"
    signed_playlist_url = _sign_url(playlist_url, ttl_seconds=3600)
    return {
        "session_id": sess.session_id,
        "quality": sess.quality,
        "playlist_url": playlist_url,
        "signed_playlist_url": signed_playlist_url,
    }


@router.get("/api/videos/transcode/{session_id}/{filename}")
async def serve_transcode_file(session_id: str, filename: str, request: Request):
    fpath = transcode_manager.get_session_file(session_id, filename)
    if not fpath:
        raise HTTPException(status_code=404, detail="Transcode segment or playlist not found")

    ext = fpath.suffix.lower()
    if ext == ".m3u8":
        text = fpath.read_text(encoding="utf-8", errors="ignore")
        exp = request.query_params.get("exp")
        sig = request.query_params.get("sig")
        if exp and sig:
            out_lines = []
            for ln in text.splitlines():
                s = ln.strip()
                if s and not s.startswith("#") and not s.startswith("http"):
                    child_path = f"/api/videos/transcode/{session_id}/{s}"
                    out_lines.append(_sign_url(child_path, ttl_seconds=3600))
                else:
                    out_lines.append(ln)
            text = "\n".join(out_lines) + "\n"
        return Response(content=text, media_type="application/vnd.apple.mpegurl")
    if ext == ".ts":
        return FileResponse(fpath, media_type="video/mp2t")
    return FileResponse(fpath)


@router.delete("/api/videos/transcode/{session_id}")
async def stop_video_transcode(session_id: str):
    stopped = transcode_manager.stop_session(session_id)
    return {"status": "stopped" if stopped else "not_found", "session_id": session_id}


@router.get("/api/videos/{video_id}/preview-meta")
async def get_video_preview_meta(video_id: int):
    online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path, duration FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")
    if not is_file_available(row["drive"], row["rel_path"], online):
        return {"status": "unavailable", "reason": "drive_offline"}

    _, target = resolve_safe_path(row["drive"], row["rel_path"])
    return get_or_start_sprite_meta(video_id, target, float(row["duration"] or 0.0))


@router.get("/api/videos/{video_id}/preview-sprite")
async def get_video_preview_sprite(video_id: int):
    jpg_path, _ = sprite_paths(video_id)
    if not jpg_path.exists():
        raise HTTPException(status_code=404, detail="Preview sprite not ready")
    return FileResponse(jpg_path, media_type="image/jpeg")


def _base_url_from_request(request: Request) -> str:
    scheme = request.url.scheme or "http"
    host = request.headers.get("host") or request.url.netloc
    return f"{scheme}://{host}"


@router.get("/api/cast/devices")
async def get_cast_devices():
    return {"devices": discover_dlna_devices(timeout_sec=2.0)}


@router.post("/api/cast/play")
async def post_cast_play(payload: CastPlayRequest, request: Request):
    online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path, title FROM videos WHERE id = ?", (payload.video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")
    if not is_file_available(row["drive"], row["rel_path"], online):
        raise HTTPException(status_code=503, detail="Video unavailable (drive offline)")

    signed_rel = _sign_url(f"/api/videos/{payload.video_id}/stream", ttl_seconds=14400)
    full_url = f"{_base_url_from_request(request)}{signed_rel}"
    try:
        cast_play(payload.control_url, full_url, payload.title or row["title"] or "Node Cloud Video")
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"DLNA cast failed: {exc}")
    return {"status": "playing", "video_id": payload.video_id, "signed_url": full_url}


@router.post("/api/cast/control")
async def post_cast_control(payload: CastControlRequest):
    try:
        cast_control(payload.control_url, payload.command, payload.seek_seconds)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"DLNA control failed: {exc}")
    return {"status": "ok", "command": payload.command}


@router.get("/api/videos/{video_id}/cast-link")
async def get_video_cast_link(video_id: int, request: Request):
    online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path, title FROM videos WHERE id = ?", (video_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Video not found")
    if not is_file_available(row["drive"], row["rel_path"], online):
        raise HTTPException(status_code=503, detail="Video unavailable (drive offline)")

    signed_rel = _sign_url(f"/api/videos/{video_id}/stream", ttl_seconds=14400)
    full_url = f"{_base_url_from_request(request)}{signed_rel}"
    img = qrcode.make(
        full_url,
        image_factory=qrcode.image.svg.SvgPathImage,
        border=2,
        box_size=8,
    )
    buf = BytesIO()
    img.save(buf)
    return {
        "video_id": video_id,
        "title": row["title"] or "Video",
        "signed_url": full_url,
        "expires_in_seconds": 14400,
        "qr_svg": buf.getvalue().decode("utf-8"),
    }
