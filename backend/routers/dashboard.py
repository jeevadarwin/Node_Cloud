import threading
import time
from collections import deque
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, HTTPException, Query, Request

import backend.core.config as cfg_mod
from backend.core.auth import (
    get_allowed_online_drives,
    get_online_drives,
    get_request_profile,
    get_server_identity,
    is_file_available,
)
from backend.core.config import DRIVES, SKIP_SCAN_DIRS
from backend.core.database import _db_lock, get_db
from backend.core.tls import get_cert_info
from backend.services.search_index import execute_global_search
from backend.services.storage_history import (
    compute_category_breakdown,
    compute_deduped_storage_summary,
)

router = APIRouter()

_HEALTH_RATE_LOCK = threading.Lock()
_HEALTH_RATE_BUCKETS: dict[str, deque[float]] = {}
_HEALTH_RATE_LIMIT = 60
_HEALTH_RATE_WINDOW = 60.0


@router.get("/api/health")
async def api_health(request: Request):
    """Minimal unauthenticated identity probe for EndpointManager reachability checks."""
    client_ip = request.client.host if request.client else "unknown"
    now_m = time.monotonic()
    with _HEALTH_RATE_LOCK:
        q = _HEALTH_RATE_BUCKETS.setdefault(client_ip, deque())
        while q and (now_m - q[0]) > _HEALTH_RATE_WINDOW:
            q.popleft()
        if len(q) >= _HEALTH_RATE_LIMIT:
            raise HTTPException(status_code=429, detail="Rate limit exceeded")
        q.append(now_m)

    ident = get_server_identity()
    cert_info = get_cert_info() if cfg_mod.TLS_ENABLED else None
    return {
        "ok": True,
        "server_id": ident["server_id"],
        "tls_fingerprint": cert_info["cert_sha256"] if cert_info else None,
        "auth_modes": ["token", "ecdsa_pop", "mtls"],
        "version": cfg_mod.SERVER_VERSION,
    }


def _collect_recently_added(online: dict, limit: int = 12, profile: Optional[dict] = None) -> list[dict]:
    per_cat = max(6, min(limit, 60))
    pid = int(profile["id"]) if profile else 1
    media_params: list = [pid, per_cat]

    with _db_lock:
        conn = get_db()
        try:
            recent_media = conn.execute(
                """
                SELECT m.id, m.filename AS title, m.media_type AS kind, m.drive, m.rel_path,
                       COALESCE(NULLIF(m.indexed_at, ''), m.taken_at) AS date_time, m.taken_at
                FROM media m
                LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                WHERE COALESCE(mus.is_archived, 0) = 0
                ORDER BY COALESCE(NULLIF(m.indexed_at, ''), m.taken_at) DESC, m.id DESC
                LIMIT ?
                """,
                tuple(media_params),
            ).fetchall()
            recent_tracks = conn.execute(
                """
                SELECT id, title, artist AS subtitle, 'music' AS kind, drive, rel_path, added_at AS date_time
                FROM tracks
                ORDER BY added_at DESC, id DESC
                LIMIT ?
                """,
                (per_cat,),
            ).fetchall()
            recent_videos = conn.execute(
                """
                SELECT id, title, folder_category AS subtitle, 'video' AS kind, drive, rel_path, added_at AS date_time
                FROM videos
                ORDER BY added_at DESC, id DESC
                LIMIT ?
                """,
                (per_cat,),
            ).fetchall()
            all_video_rows = conn.execute("SELECT id, drive, rel_path FROM videos").fetchall()
            recent_books = conn.execute(
                """
                SELECT id, title, author AS subtitle, 'book' AS kind, drive, file_path AS rel_path, added_at AS date_time
                FROM books
                ORDER BY id DESC
                LIMIT ?
                """,
                (per_cat,),
            ).fetchall()
        finally:
            conn.close()

    def _norm_key(drv: str, rel: str) -> tuple[str, str]:
        return (drv, (rel or "").replace("\\", "/").strip("/").lower())

    videos_by_path: dict[tuple[str, str], int] = {
        _norm_key(vr["drive"], vr["rel_path"]): int(vr["id"])
        for vr in all_video_rows
    }

    dedup_map: dict[tuple[str, str], dict] = {}

    for r in recent_media:
        if not is_file_available(r["drive"], r["rel_path"], online):
            continue
        d = dict(r)
        d["subtitle"] = d.get("drive") or ""
        d["source"] = "gallery"
        d["media_id"] = int(r["id"])
        nk = _norm_key(r["drive"], r["rel_path"])
        matched_vid = videos_by_path.get(nk) if r["kind"] == "video" else None
        d["video_id"] = matched_vid
        if r["kind"] == "video" and matched_vid is not None:
            d["thumbnail_url"] = f"/api/videos/{matched_vid}/thumbnail"
        else:
            d["thumbnail_url"] = f"/api/photos/{r['id']}/thumb"
        dedup_map[nk] = d

    for r in recent_tracks:
        if is_file_available(r["drive"], r["rel_path"], online):
            d = dict(r)
            d["source"] = "music"
            d["media_id"] = None
            d["video_id"] = None
            d["thumbnail_url"] = f"/api/music/cover/{r['id']}"
            dedup_map[_norm_key(r["drive"], r["rel_path"])] = d

    for r in recent_videos:
        if is_file_available(r["drive"], r["rel_path"], online):
            nk = _norm_key(r["drive"], r["rel_path"])
            if nk in dedup_map:
                existing = dedup_map[nk]
                existing["video_id"] = int(r["id"])
                existing["thumbnail_url"] = f"/api/videos/{r['id']}/thumbnail"
                if (r["date_time"] or "") > (existing.get("date_time") or ""):
                    existing["date_time"] = r["date_time"]
            else:
                d = dict(r)
                d["source"] = "videos"
                d["media_id"] = None
                d["video_id"] = int(r["id"])
                d["thumbnail_url"] = f"/api/videos/{r['id']}/thumbnail"
                dedup_map[nk] = d

    for r in recent_books:
        if is_file_available(r["drive"], r["rel_path"], online):
            d = dict(r)
            d["source"] = "books"
            d["media_id"] = None
            d["video_id"] = None
            d["thumbnail_url"] = f"/api/books/{r['id']}/cover"
            dedup_map[_norm_key(r["drive"], r["rel_path"])] = d

    recently_added = list(dedup_map.values())
    recently_added.sort(key=lambda x: x.get("date_time") or "", reverse=True)
    return recently_added[:limit]


@router.get("/api/dashboard/recent")
async def get_dashboard_recent(request: Request, limit: int = Query(60, ge=1, le=200)):
    prof = get_request_profile(request)
    online = get_allowed_online_drives(request)
    return {"items": _collect_recently_added(online, limit=limit, profile=prof)}


@router.get("/api/dashboard")
async def get_dashboard(request: Request, recent_limit: int = Query(12, ge=1, le=100)):
    prof = get_request_profile(request)
    pid = prof["id"]
    vol_summary = compute_deduped_storage_summary()
    total_bytes = vol_summary["total_bytes"]
    used_bytes = vol_summary["used_bytes"]
    free_bytes = vol_summary["free_bytes"]
    breakdown = compute_category_breakdown(used_bytes)

    with _db_lock:
        conn = get_db()
        try:
            if pid == 1:
                cw_rows = conn.execute(
                    """
                    SELECT v.*,
                           COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) AS resume_position_seconds,
                           COALESCE(vp.completed, v.is_completed, 0) AS is_completed,
                           COALESCE(NULLIF(vp.updated_at, ''), v.last_played_at, '') AS last_played_at
                    FROM videos v
                    LEFT JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = 1
                    WHERE COALESCE(vp.resume_position_seconds, v.resume_position_seconds, 0) > 5
                      AND COALESCE(vp.completed, v.is_completed, 0) = 0
                    ORDER BY last_played_at DESC, v.id DESC
                    LIMIT 10
                    """
                ).fetchall()
                book_cw_rows = conn.execute(
                    """
                    SELECT b.id, b.title, b.author, b.drive, b.file_path, b.chapter_count,
                           COALESCE(s.current_chapter, b.resume_chapter_index, 0) AS resume_chapter_index,
                           COALESCE(s.current_page, 1) AS current_page,
                           COALESCE(s.progress_pct, 0.0) AS progress_pct,
                           COALESCE(NULLIF(s.updated_at, ''), b.last_played_at, '') AS last_played_at
                    FROM books b
                    LEFT JOIN book_reading_state s ON s.book_uid = b.book_uid AND s.profile_id = 1
                    WHERE (
                        COALESCE(s.current_chapter, b.resume_chapter_index, 0) > 0
                        OR COALESCE(s.current_page, 1) > 1
                        OR COALESCE(s.progress_pct, 0.0) > 0
                        OR COALESCE(b.resume_position_seconds, 0) > 0
                    )
                      AND COALESCE(NULLIF(s.updated_at, ''), b.last_played_at, '') != ''
                    ORDER BY last_played_at DESC, b.id DESC
                    LIMIT 6
                    """
                ).fetchall()
            else:
                cw_rows = conn.execute(
                    """
                    SELECT v.*,
                           vp.resume_position_seconds AS resume_position_seconds,
                           vp.completed AS is_completed,
                           vp.updated_at AS last_played_at
                    FROM videos v
                    JOIN video_progress vp ON vp.video_id = v.id AND vp.profile_id = ?
                    WHERE vp.resume_position_seconds > 5 AND vp.completed = 0
                    ORDER BY vp.updated_at DESC, v.id DESC
                    LIMIT 10
                    """,
                    (pid,),
                ).fetchall()
                book_cw_rows = conn.execute(
                    """
                    SELECT b.id, b.title, b.author, b.drive, b.file_path, b.chapter_count,
                           s.current_chapter AS resume_chapter_index,
                           s.current_page, s.progress_pct, s.updated_at AS last_played_at
                    FROM books b
                    JOIN book_reading_state s ON s.book_uid = b.book_uid AND s.profile_id = ?
                    WHERE (s.current_chapter > 0 OR s.current_page > 1 OR s.progress_pct > 0)
                      AND COALESCE(s.updated_at, '') != ''
                    ORDER BY s.updated_at DESC, b.id DESC
                    LIMIT 6
                    """,
                    (pid,),
                ).fetchall()
            last_play_row = conn.execute(
                """
                SELECT pl.track_id, pl.played_at, t.title AS track_title, t.artist, t.drive, t.rel_path,
                       pt.playlist_id, p.name AS playlist_name
                FROM play_logs pl
                JOIN tracks t ON t.id = pl.track_id
                LEFT JOIN playlist_tracks pt ON pt.track_id = t.id
                LEFT JOIN playlists p ON p.id = pt.playlist_id AND p.profile_id = ?
                WHERE pl.profile_id = ?
                ORDER BY pl.played_at DESC, pl.id DESC
                LIMIT 1
                """,
                (pid, pid),
            ).fetchone()
        finally:
            conn.close()

    gb = 1024 ** 3
    used_percent = round((used_bytes / total_bytes) * 100, 1) if total_bytes > 0 else 0.0

    online = get_allowed_online_drives(request)
    cw_avail = [dict(r) for r in cw_rows if is_file_available(r["drive"], r["rel_path"], online)]

    continue_items: list[dict] = []
    for v in cw_avail:
        dur = float(v.get("duration") or 0.0)
        pos = float(v.get("resume_position_seconds") or 0.0)
        pct = round(min(100.0, (pos / dur) * 100.0), 1) if dur > 0 else 0.0
        continue_items.append(
            {
                "type": "video",
                "id": v["id"],
                "title": v["title"],
                "progress_pct": pct,
                "resume_position_seconds": pos,
                "thumbnail_url": f"/api/videos/{v['id']}/thumbnail",
                "last_played_at": v.get("last_played_at") or v.get("added_at") or "",
            }
        )

    for b in book_cw_rows:
        if not is_file_available(b["drive"], b["file_path"], online):
            continue
        pg_cnt = int(b["chapter_count"] or 0)
        last_pg = int(b["resume_chapter_index"] or 0)
        pct = round(min(100.0, (last_pg / max(1, pg_cnt)) * 100.0), 1) if pg_cnt > 0 else 0.0
        continue_items.append(
            {
                "type": "book",
                "id": b["id"],
                "title": b["title"],
                "last_page": last_pg,
                "page_count": pg_cnt,
                "progress_pct": pct,
                "last_played_at": b["last_played_at"] or "",
            }
        )

    if last_play_row and is_file_available(last_play_row["drive"], last_play_row["rel_path"], online):
        if last_play_row["playlist_id"]:
            continue_items.append(
                {
                    "type": "playlist",
                    "id": last_play_row["playlist_id"],
                    "title": last_play_row["playlist_name"] or "Playlist",
                    "subtitle": f"{last_play_row['track_title']} · {last_play_row['artist']}",
                    "cover_track_id": last_play_row["track_id"],
                    "last_played_at": last_play_row["played_at"] or "",
                }
            )
        else:
            continue_items.append(
                {
                    "type": "music",
                    "id": last_play_row["track_id"],
                    "title": last_play_row["track_title"],
                    "subtitle": last_play_row["artist"] or "",
                    "cover_track_id": last_play_row["track_id"],
                    "last_played_at": last_play_row["played_at"] or "",
                }
            )

    continue_items.sort(key=lambda x: x.get("last_played_at") or "", reverse=True)
    recently_added = _collect_recently_added(online, limit=recent_limit, profile=prof)

    return {
        "storage_summary": {
            "total_bytes": total_bytes,
            "used_bytes": used_bytes,
            "free_bytes": free_bytes,
            "total_gb": round(total_bytes / gb, 2),
            "used_gb": round(used_bytes / gb, 2),
            "free_gb": round(free_bytes / gb, 2),
            "used_percent": used_percent,
            "online_volumes_count": vol_summary["online_volumes_count"],
            "online_drives": vol_summary["online_drives_count"],
            "online_drives_count": vol_summary["online_drives_count"],
            "total_drives": vol_summary["total_drives_count"],
            "total_drives_count": vol_summary["total_drives_count"],
            "physical_volumes": vol_summary["physical_volumes"],
            "drives": vol_summary["drives"],
            "breakdown": breakdown,
        },
        "continue_watching": cw_avail,
        "continue_items": continue_items[:12],
        "recently_added": recently_added,
    }


@router.get("/api/search")
async def global_search(
    request: Request,
    q: str = Query("", min_length=0),
    category: str = Query("all"),
    page: int = Query(1, ge=1),
    limit: int = Query(20, ge=1, le=100),
    drive: Optional[str] = Query(None),
    type: Optional[str] = Query(None),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    min_size: Optional[int] = Query(None, ge=0),
    max_size: Optional[int] = Query(None, ge=0),
    fuzzy: bool = Query(True),
):
    return execute_global_search(
        q=q,
        category=category,
        page=page,
        limit=limit,
        drive=drive,
        item_type=type,
        date_from=date_from,
        date_to=date_to,
        min_size=min_size,
        max_size=max_size,
        fuzzy=fuzzy,
        profile=get_request_profile(request),
        allowed_online=get_allowed_online_drives(request),
    )


@router.get("/api/search/status")
async def search_index_status():
    from backend.services.search_index import get_search_status

    return get_search_status()

@router.get("/api/storage/volume-breakdown")
async def get_volume_breakdown(request: Request, drive: str = Query(...)):
    from fastapi import HTTPException
    allowed = get_allowed_online_drives(request)
    if drive not in allowed:
        raise HTTPException(status_code=404, detail="Drive unavailable")
    summary = compute_deduped_storage_summary()
    volume = next((v for v in summary["physical_volumes"] if drive in v["drives"]), None)
    if volume is None:
        raise HTTPException(status_code=404, detail="Volume unavailable")
    names = [name for name in volume["drives"] if name in allowed]
    return {"breakdown": compute_category_breakdown(volume["used_bytes"], names)}
