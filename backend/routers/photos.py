import hashlib
import mimetypes
import os
import shutil
import threading
from datetime import datetime, timedelta
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, BackgroundTasks, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from PIL import Image, ImageDraw
from pydantic import BaseModel

from backend.core.auth import (
    DriveOfflineError,
    get_allowed_online_drives,
    get_online_drives,
    get_request_profile,
    get_request_profile_id,
    is_file_available,
    resolve_safe_path,
)
import backend.core.config as cfg_mod
from backend.core.config import CHUNK_SIZE, IMAGE_EXTS, THUMB_DIR, VIDEO_EXTS


def _active_thumb_dir() -> Path:
    if THUMB_DIR != cfg_mod.THUMB_DIR:
        return THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()


def _find_thumb_file(filename: str) -> Path:
    active = _active_thumb_dir() / filename
    if active.exists():
        return active
    fb = THUMB_DIR / filename
    if fb.exists():
        return fb
    return active
from backend.core.database import _db_lock, get_db
from backend.services.audit import record_audit
from backend.services.scanner import index_media_file, scan_all_drives
from backend.services.similar_photos import find_similar_photo_groups
from backend.services.thumbnails import extract_exif_and_thumb, extract_rich_exif, generate_gallery_video_thumb
from backend.services.trash import move_to_trash
from backend.services.uploads import (
    UploadConflictError,
    commit_staged_file,
    find_existing_media_by_hash,
    stream_to_staging_tmp,
)

router = APIRouter()


class PhotoDeleteBatchRequest(BaseModel):
    ids: List[int]


class PhotoToggleRequest(BaseModel):
    value: Optional[bool] = None


class AlbumCreateRequest(BaseModel):
    name: str
    media_ids: List[int] = []


class AlbumItemsRequest(BaseModel):
    media_ids: List[int]


def _query_filtered_media(
    drive: Optional[str],
    online: dict[str, str],
    *,
    profile: Optional[dict] = None,
    favorite: Optional[bool] = None,
    archived: Optional[bool] = None,
    album_id: Optional[int] = None,
):
    pid = int(profile["id"]) if profile else 1
    where = []
    params: list = [pid]
    join_sql = "LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?"

    if drive and drive != "ALL":
        if drive not in online:
            return []
        where.append("m.drive = ?")
        params.append(drive)
    else:
        placeholders = ",".join("?" for _ in online)
        where.append(f"m.drive IN ({placeholders})")
        params.extend(online.keys())

    arch_expr = "COALESCE(mus.is_archived, m.is_archived, 0)" if pid == 1 else "COALESCE(mus.is_archived, 0)"
    fav_expr = "COALESCE(mus.is_favorite, m.is_favorite, 0)" if pid == 1 else "COALESCE(mus.is_favorite, 0)"

    if archived is True:
        where.append(f"{arch_expr} = 1")
    elif archived is False or archived is None:
        where.append(f"{arch_expr} = 0")

    if favorite is True:
        where.append(f"{fav_expr} = 1")

    if album_id is not None:
        join_sql += " JOIN photo_album_items ai ON ai.media_id = m.id"
        where.append("ai.album_id = ?")
        params.append(album_id)

    sql = f"""
        SELECT m.*,
               {fav_expr} AS is_favorite,
               {arch_expr} AS is_archived
        FROM media m
        {join_sql}
        WHERE {' AND '.join(where)}
        ORDER BY m.taken_at DESC, m.id DESC
    """
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(sql, tuple(params)).fetchall()
        finally:
            conn.close()
    return [r for r in rows if is_file_available(r["drive"], r["rel_path"], online)]


@router.get("/api/photos")
async def get_photos(
    request: Request,
    drive: Optional[str] = Query(None, description="Optional drive filter"),
    favorite: Optional[bool] = Query(None),
    archived: Optional[bool] = Query(None),
    album_id: Optional[int] = Query(None),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    prof = get_request_profile(request)
    online = get_allowed_online_drives(request)
    if not online:
        return {"total": 0, "groups": [], "items": []}

    available_rows = _query_filtered_media(
        drive, online, profile=prof, favorite=favorite, archived=archived, album_id=album_id
    )
    total = len(available_rows)
    paged = available_rows[offset : offset + limit]

    groups_map: dict[str, list[dict]] = {}
    flat_items: list[dict] = []
    for r in paged:
        item = dict(r)
        date_key = item["taken_at"][:10]
        groups_map.setdefault(date_key, []).append(item)
        flat_items.append(item)

    groups = [{"date": d, "items": items} for d, items in groups_map.items()]
    return {"total": total, "groups": groups, "items": flat_items}


@router.get("/api/photos/timeline-index")
async def get_photos_timeline_index(
    request: Request,
    drive: Optional[str] = Query(None),
    favorite: Optional[bool] = Query(None),
    archived: Optional[bool] = Query(None),
    album_id: Optional[int] = Query(None),
):
    """Return lightweight year/month buckets with start_offset for online drives."""
    prof = get_request_profile(request)
    online = get_allowed_online_drives(request)
    if not online:
        return {"total": 0, "buckets": []}

    available_rows = _query_filtered_media(
        drive, online, profile=prof, favorite=favorite, archived=archived, album_id=album_id
    )

    buckets: list[dict] = []
    idx_map: dict[tuple[int, int], int] = {}
    offset = 0
    for r in available_rows:
        taken = str(r["taken_at"] or "")
        try:
            yr = int(taken[:4])
            mo = int(taken[5:7])
        except (ValueError, IndexError):
            yr, mo = 1970, 1
        key = (yr, mo)
        if key not in idx_map:
            idx_map[key] = len(buckets)
            buckets.append({"year": yr, "month": mo, "count": 1, "start_offset": offset})
        else:
            buckets[idx_map[key]]["count"] += 1
        offset += 1

    return {"total": offset, "buckets": buckets}


@router.get("/api/photos/memories")
async def get_photo_memories(request: Request):
    """Return prior-year non-archived online photos within +-3 days of today's month-day."""
    prof = get_request_profile(request)
    pid = prof["id"]
    online = get_allowed_online_drives(request)
    if not online:
        return {"memories": []}

    today = datetime.now().date()
    target_md = {(today + timedelta(days=d)).strftime("%m-%d") for d in range(-3, 4)}

    placeholders = ",".join("?" for _ in online)
    params: list = [pid, *online.keys()]
    arch_expr = "COALESCE(mus.is_archived, m.is_archived, 0)" if pid == 1 else "COALESCE(mus.is_archived, 0)"
    fav_expr = "COALESCE(mus.is_favorite, m.is_favorite, 0)" if pid == 1 else "COALESCE(mus.is_favorite, 0)"
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                f"""
                SELECT m.*, {fav_expr} AS is_favorite, {arch_expr} AS is_archived
                FROM media m
                LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                WHERE m.media_type = 'image'
                  AND {arch_expr} = 0
                  AND m.drive IN ({placeholders})
                ORDER BY m.taken_at DESC, m.id DESC
                """,
                tuple(params),
            ).fetchall()
        finally:
            conn.close()

    by_years_ago: dict[int, list[dict]] = {}
    for r in rows:
        if not is_file_available(r["drive"], r["rel_path"], online):
            continue
        taken = str(r["taken_at"] or "")
        if len(taken) < 10:
            continue
        try:
            taken_date = datetime.strptime(taken[:10], "%Y-%m-%d").date()
        except ValueError:
            continue
        delta_days = (today - taken_date).days
        if delta_days < 30:
            continue
        if taken[5:10] in target_md:
            ago = max(1, round(delta_days / 365.2425))
            by_years_ago.setdefault(ago, []).append(dict(r))

    memories = []
    for ago in sorted(by_years_ago.keys()):
        items = by_years_ago[ago]
        memories.append(
            {
                "years_ago": ago,
                "label": f"{ago} year ago" if ago == 1 else f"{ago} years ago",
                "items": items[:20],
            }
        )
    return {"memories": memories}


@router.get("/api/photos/map")
async def get_photos_map(request: Request):
    """Return all non-archived online photos with valid GPS coordinates."""
    prof = get_request_profile(request)
    pid = prof["id"]
    online = get_allowed_online_drives(request)
    if not online:
        return {"items": []}

    placeholders = ",".join("?" for _ in online)
    params: list = [pid, *online.keys()]
    arch_expr = "COALESCE(mus.is_archived, m.is_archived, 0)" if pid == 1 else "COALESCE(mus.is_archived, 0)"
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                f"""
                SELECT m.id, m.drive, m.rel_path, m.filename, m.taken_at, m.latitude, m.longitude
                FROM media m
                LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                WHERE {arch_expr} = 0
                  AND m.latitude IS NOT NULL
                  AND m.longitude IS NOT NULL
                  AND m.drive IN ({placeholders})
                ORDER BY m.taken_at DESC, m.id DESC
                """,
                tuple(params),
            ).fetchall()
        finally:
            conn.close()

    items = []
    for r in rows:
        if not is_file_available(r["drive"], r["rel_path"], online):
            continue
        items.append(
            {
                "id": r["id"],
                "lat": float(r["latitude"]),
                "lon": float(r["longitude"]),
                "taken_at": r["taken_at"],
                "filename": r["filename"],
                "thumb_url": f"/api/photos/{r['id']}/thumb",
            }
        )
    return {"items": items}


@router.get("/api/photos/similar")
async def get_similar_photos(request: Request, max_distance: int = Query(6, ge=1, le=16)):
    prof = get_request_profile(request)
    online = get_allowed_online_drives(request)
    groups = find_similar_photo_groups(max_distance=max_distance, profile=prof, online=online)
    return {"groups": groups}


@router.get("/api/photos/albums")
async def list_photo_albums(request: Request):
    prof = get_request_profile(request)
    pid = prof["id"]
    online = get_allowed_online_drives(request)
    arch_expr = "COALESCE(mus.is_archived, m.is_archived, 0)" if pid == 1 else "COALESCE(mus.is_archived, 0)"
    with _db_lock:
        conn = get_db()
        try:
            albums = conn.execute("SELECT * FROM photo_albums ORDER BY id DESC").fetchall()
            out = []
            for a in albums:
                items = conn.execute(
                    f"""
                    SELECT m.id, m.drive, m.rel_path
                    FROM photo_album_items ai
                    JOIN media m ON m.id = ai.media_id
                    LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                    WHERE ai.album_id = ? AND {arch_expr} = 0
                    ORDER BY ai.id DESC
                    """,
                    (pid, a["id"]),
                ).fetchall()
                avail = [r for r in items if is_file_available(r["drive"], r["rel_path"], online)]
                cover_id = a["cover_media_id"]
                if cover_id is None and avail:
                    cover_id = avail[0]["id"]
                out.append(
                    {
                        "id": a["id"],
                        "name": a["name"],
                        "cover_media_id": cover_id,
                        "count": len(avail),
                        "created_at": a["created_at"],
                    }
                )
        finally:
            conn.close()
    return {"albums": out}


@router.post("/api/photos/albums")
async def create_photo_album(payload: AlbumCreateRequest, request: Request):
    pid = get_request_profile_id(request)
    name = payload.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Album name is required")
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    cover_id = payload.media_ids[0] if payload.media_ids else None
    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute(
                "INSERT INTO photo_albums (profile_id, name, cover_media_id, created_at) VALUES (?, ?, ?, ?)",
                (pid, name, cover_id, now_str),
            )
            alb_id = cur.lastrowid
            for mid in payload.media_ids:
                conn.execute(
                    "INSERT OR IGNORE INTO photo_album_items (album_id, media_id, added_at) VALUES (?, ?, ?)",
                    (alb_id, mid, now_str),
                )
            conn.commit()
        finally:
            conn.close()
    record_audit("album_created", target=f"album:{alb_id}", details=name, request=request)
    return {"id": alb_id, "name": name, "cover_media_id": cover_id}


@router.delete("/api/photos/albums/{album_id}")
async def delete_photo_album(album_id: int, request: Request):
    with _db_lock:
        conn = get_db()
        try:
            alb = conn.execute("SELECT id FROM photo_albums WHERE id = ?", (album_id,)).fetchone()
            if not alb:
                raise HTTPException(status_code=404, detail="Album not found")
            conn.execute("DELETE FROM photo_album_items WHERE album_id = ?", (album_id,))
            cur = conn.execute("DELETE FROM photo_albums WHERE id = ?", (album_id,))
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Album not found")
        finally:
            conn.close()
    record_audit("album_deleted", target=f"album:{album_id}", request=request)
    return {"status": "deleted", "id": album_id}


@router.post("/api/photos/albums/{album_id}/items")
async def add_items_to_album(album_id: int, payload: AlbumItemsRequest, request: Request):
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            alb = conn.execute("SELECT * FROM photo_albums WHERE id = ?", (album_id,)).fetchone()
            if not alb:
                raise HTTPException(status_code=404, detail="Album not found")
            added = 0
            for mid in payload.media_ids:
                cur = conn.execute(
                    "INSERT OR IGNORE INTO photo_album_items (album_id, media_id, added_at) VALUES (?, ?, ?)",
                    (album_id, mid, now_str),
                )
                added += cur.rowcount
            if alb["cover_media_id"] is None and payload.media_ids:
                conn.execute(
                    "UPDATE photo_albums SET cover_media_id = ? WHERE id = ?",
                    (payload.media_ids[0], album_id),
                )
            conn.commit()
        finally:
            conn.close()
    return {"status": "ok", "album_id": album_id, "added": added}


@router.delete("/api/photos/albums/{album_id}/items/{media_id}")
async def remove_item_from_album(album_id: int, media_id: int, request: Request):
    with _db_lock:
        conn = get_db()
        try:
            alb = conn.execute("SELECT id FROM photo_albums WHERE id = ?", (album_id,)).fetchone()
            if not alb:
                raise HTTPException(status_code=404, detail="Album not found")
            conn.execute(
                "DELETE FROM photo_album_items WHERE album_id = ? AND media_id = ?",
                (album_id, media_id),
            )
            conn.execute(
                "UPDATE photo_albums SET cover_media_id = NULL WHERE id = ? AND cover_media_id = ?",
                (album_id, media_id),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "removed", "album_id": album_id, "media_id": media_id}


@router.post("/api/photos/{photo_id}/favorite")
async def toggle_photo_favorite(photo_id: int, request: Request, payload: Optional[PhotoToggleRequest] = None):
    prof = get_request_profile(request)
    pid = prof["id"]
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Media not found")
            st = conn.execute(
                "SELECT is_favorite FROM media_user_state WHERE profile_id = ? AND media_id = ?",
                (pid, photo_id),
            ).fetchone()
            cur_fav = int(st["is_favorite"]) if st else 0
            new_val = (1 if payload.value else 0) if (payload and payload.value is not None) else (0 if cur_fav else 1)
            conn.execute(
                """
                INSERT INTO media_user_state (profile_id, media_id, is_favorite, is_archived, updated_at)
                VALUES (?, ?, ?, 0, ?)
                ON CONFLICT(profile_id, media_id) DO UPDATE SET
                    is_favorite = excluded.is_favorite,
                    updated_at = excluded.updated_at
                """,
                (pid, photo_id, new_val, now_str),
            )
            if pid == 1:
                conn.execute("UPDATE media SET is_favorite = ? WHERE id = ?", (new_val, photo_id))
            conn.commit()
        finally:
            conn.close()
    record_audit("photo_favorite", target=f"photo:{photo_id}", details=f"favorite={bool(new_val)}", request=request)
    return {"id": photo_id, "is_favorite": bool(new_val)}


@router.post("/api/photos/{photo_id}/archive")
async def toggle_photo_archive(photo_id: int, request: Request, payload: Optional[PhotoToggleRequest] = None):
    prof = get_request_profile(request)
    pid = prof["id"]
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Media not found")
            st = conn.execute(
                "SELECT is_archived FROM media_user_state WHERE profile_id = ? AND media_id = ?",
                (pid, photo_id),
            ).fetchone()
            cur_arch = int(st["is_archived"]) if st else 0
            new_val = (1 if payload.value else 0) if (payload and payload.value is not None) else (0 if cur_arch else 1)
            conn.execute(
                """
                INSERT INTO media_user_state (profile_id, media_id, is_favorite, is_archived, updated_at)
                VALUES (?, ?, 0, ?, ?)
                ON CONFLICT(profile_id, media_id) DO UPDATE SET
                    is_archived = excluded.is_archived,
                    updated_at = excluded.updated_at
                """,
                (pid, photo_id, new_val, now_str),
            )
            if pid == 1:
                conn.execute("UPDATE media SET is_archived = ? WHERE id = ?", (new_val, photo_id))
            conn.commit()
        finally:
            conn.close()
    record_audit("photo_archive", target=f"photo:{photo_id}", details=f"archived={bool(new_val)}", request=request)
    return {"id": photo_id, "is_archived": bool(new_val)}


@router.get("/api/photos/{photo_id}/details")
async def get_photo_details(photo_id: int, request: Request):
    import json as _json

    prof = get_request_profile(request)
    pid = prof["id"]
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                """
                SELECT m.*, COALESCE(mus.is_favorite, 0) AS is_favorite, COALESCE(mus.is_archived, 0) AS is_archived
                FROM media m
                LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                WHERE m.id = ?
                """,
                (pid, photo_id),
            ).fetchone()
        finally:
            conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="Media not found")

    item = dict(row)
    exif_data: dict = {}
    if item.get("exif_json"):
        try:
            exif_data = _json.loads(item["exif_json"])
        except Exception:
            exif_data = {}

    if (not exif_data or not item.get("width")) and item.get("media_type") == "image":
        try:
            _, target = resolve_safe_path(item["drive"], item["rel_path"])
            if target.exists():
                probed = extract_rich_exif(target)
                exif_data = {
                    "camera_make": probed["camera_make"],
                    "camera_model": probed["camera_model"],
                    "lens": probed["lens"],
                    "iso": probed["iso"],
                    "aperture": probed["aperture"],
                    "shutter_speed": probed["shutter_speed"],
                    "focal_length": probed["focal_length"],
                }
                w = probed["width"] or item.get("width") or 0
                h = probed["height"] or item.get("height") or 0
                lat = item.get("latitude") if item.get("latitude") is not None else probed.get("lat")
                lon = item.get("longitude") if item.get("longitude") is not None else probed.get("lon")
                item["width"] = w
                item["height"] = h
                item["latitude"] = lat
                item["longitude"] = lon
                with _db_lock:
                    conn = get_db()
                    try:
                        conn.execute(
                            """
                            UPDATE media
                            SET width = ?, height = ?, camera_model = ?, exif_json = ?,
                                latitude = COALESCE(latitude, ?), longitude = COALESCE(longitude, ?)
                            WHERE id = ?
                            """,
                            (w, h, probed["camera_model"], _json.dumps(exif_data), lat, lon, photo_id),
                        )
                        conn.commit()
                    finally:
                        conn.close()
        except DriveOfflineError:
            pass

    thumb_path = _find_thumb_file(f"{item.get('hash', '')}.webp")
    thumb_bytes = thumb_path.stat().st_size if thumb_path.exists() else 0

    return {
        "id": item["id"],
        "filename": item["filename"],
        "media_type": item["media_type"],
        "drive": item["drive"],
        "rel_path": item["rel_path"],
        "taken_at": item["taken_at"],
        "width": item.get("width") or 0,
        "height": item.get("height") or 0,
        "size_bytes": item.get("file_size") or 0,
        "sha256": item.get("hash") or "",
        "lat": item.get("latitude"),
        "lon": item.get("longitude"),
        "is_favorite": bool(item.get("is_favorite")),
        "is_archived": bool(item.get("is_archived")),
        "exif": exif_data,
        "thumbnail_cache_bytes": thumb_bytes,
    }


@router.post("/api/photos/scan")
async def trigger_photo_scan(background_tasks: BackgroundTasks):
    background_tasks.add_task(scan_all_drives)
    return {"status": "scanning"}


@router.post("/api/photos/check_existing")
async def check_existing_photos(payload: dict, request: Request):
    """
    Check candidate items against media on currently online drives.
    Supports {client_id, filename, size_bytes, sha256} as well as legacy {path, filename, size}.
    """
    items = payload.get("items") or []
    online = get_allowed_online_drives(request)
    if not online:
        missing = [it.get("client_id") or it.get("path") for it in items if (it.get("client_id") or it.get("path"))]
        return {"existing_hashes": [], "missing_client_ids": missing, "new_paths": [it.get("path") for it in items if it.get("path")]}

    placeholders = ",".join("?" for _ in online)
    params: list = list(online.keys())
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                f"SELECT drive, rel_path, filename, file_size, hash FROM media WHERE drive IN ({placeholders})",
                tuple(params),
            ).fetchall()
        finally:
            conn.close()

    online_hashes: set[str] = set()
    unhashed_by_size: dict[int, list[str]] = {}
    all_by_size: dict[int, list[str]] = {}
    for r in rows:
        if not is_file_available(r["drive"], r["rel_path"], online):
            continue
        h = (r["hash"] or "").strip().lower()
        sz = int(r["file_size"] or 0)
        fn = (r["filename"] or "").lower()
        all_by_size.setdefault(sz, []).append(fn)
        if h:
            online_hashes.add(h)
        else:
            unhashed_by_size.setdefault(sz, []).append(fn)

    existing_hashes: list[str] = []
    missing_client_ids: list[str] = []
    new_paths: list[str] = []

    for it in items:
        fname = (it.get("filename") or "").lower()
        fsize = int(it.get("size_bytes") if it.get("size_bytes") is not None else (it.get("size") or 0))
        sha = (it.get("sha256") or "").strip().lower()
        cid = it.get("client_id") or it.get("path") or ""
        path = it.get("path")

        if sha and sha in online_hashes:
            existing_hashes.append(sha)
            continue

        # Fallback to (filename, size_bytes) only for older unhashed rows (or legacy requests without sha)
        lookup = all_by_size if not sha else unhashed_by_size
        matches = lookup.get(fsize, [])
        if fname and any(m == fname or m.endswith(f"_{fname}") for m in matches):
            continue

        if cid:
            missing_client_ids.append(cid)
        if path:
            new_paths.append(path)

    return {
        "existing_hashes": existing_hashes,
        "missing_client_ids": missing_client_ids,
        "new_paths": new_paths,
    }


@router.get("/api/photos/{photo_id}/thumb")
async def get_photo_thumb(photo_id: int, request: Request):
    prof = get_request_profile(request)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Media not found")

    if row["media_type"] == "video":
        fname = f"{row['hash']}.webp"
        thumb_path = _find_thumb_file(fname)
        if not thumb_path.exists() or thumb_path.stat().st_size < 2500:
            _, orig_path = resolve_safe_path(row["drive"], row["rel_path"])
            generate_gallery_video_thumb(orig_path, row["hash"])
            thumb_path = _find_thumb_file(fname)
        if not thumb_path.exists():
            poster = Image.new("RGB", (400, 400), (30, 41, 59))
            draw = ImageDraw.Draw(poster)
            draw.rounded_rectangle((24, 24, 376, 376), radius=28, outline=(100, 116, 139), width=4)
            draw.ellipse((145, 145, 255, 255), fill=(56, 189, 248))
            draw.polygon([(185, 170), (185, 230), (235, 200)], fill=(15, 23, 42))
            tdir = _active_thumb_dir()
            tdir.mkdir(parents=True, exist_ok=True)
            return_tmp = tdir / f"{row['hash']}_poster.webp"
            poster.save(return_tmp, format="WEBP", quality=85)
            return FileResponse(return_tmp, media_type="image/webp", headers={"Cache-Control": "public, max-age=300"})
        return FileResponse(thumb_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})

    fname = f"{row['hash']}.webp"
    thumb_path = _find_thumb_file(fname)
    if not thumb_path.exists():
        try:
            _, orig_path = resolve_safe_path(row["drive"], row["rel_path"])
            if orig_path.exists():
                extract_exif_and_thumb(orig_path, row["hash"])
                thumb_path = _find_thumb_file(fname)
        except DriveOfflineError:
            pass

    if not thumb_path.exists():
        raise HTTPException(status_code=404, detail="Thumbnail unavailable")

    return FileResponse(
        thumb_path,
        media_type="image/webp",
        headers={"Cache-Control": "public, max-age=604800"},
    )


@router.get("/api/photos/{photo_id}/full")
async def get_photo_full(photo_id: int, request: Request):
    prof = get_request_profile(request)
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


def _delete_photo_by_id(photo_id: int, permanent: bool = False, profile: Optional[dict] = None) -> Optional[dict]:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM media WHERE id = ?", (photo_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        return None

    pid = int(profile["id"]) if profile else 1
    drive = row["drive"]
    rel_path = row["rel_path"]
    file_hash = row["hash"]
    root, target = resolve_safe_path(drive, rel_path)

    if not permanent:
        if target.exists() and target.is_file():
            # Move physical file to .nodecloud_trash (and snapshot metadata) FIRST.
            rec = move_to_trash(drive, target, root, item_type=row["media_type"], profile_id=pid)
            return {"id": photo_id, "trash_id": rec["id"], "trash": rec}
        # Only clean orphaned DB row if drive is online and file is already absent.
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("DELETE FROM media WHERE id = ?", (photo_id,))
                remaining = conn.execute("SELECT COUNT(*) FROM media WHERE hash = ?", (file_hash,)).fetchone()[0]
                conn.commit()
            finally:
                conn.close()
        if remaining == 0:
            (_active_thumb_dir() / f"{file_hash}.webp").unlink(missing_ok=True)
            (THUMB_DIR / f"{file_hash}.webp").unlink(missing_ok=True)
        return {"id": photo_id, "trash_id": None}

    # Permanent delete: unlink physical file FIRST before removing DB record or thumbnail.
    try:
        if target.exists() and target.is_file():
            target.unlink()
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to delete media file: {exc}")

    with _db_lock:
        conn = get_db()
        try:
            conn.execute("DELETE FROM media WHERE id = ?", (photo_id,))
            remaining = conn.execute("SELECT COUNT(*) FROM media WHERE hash = ?", (file_hash,)).fetchone()[0]
            conn.commit()
        finally:
            conn.close()

    if remaining == 0:
        (THUMB_DIR / f"{file_hash}.webp").unlink(missing_ok=True)
    return {"id": photo_id, "trash_id": None}


@router.delete("/api/photos/{photo_id}")
async def delete_photo(photo_id: int, request: Request, permanent: bool = Query(False)):
    """Move a single indexed photo/video to Recycle Bin (or delete permanently)."""
    prof = get_request_profile(request)
    res = _delete_photo_by_id(photo_id, permanent=permanent, profile=prof)
    if res is None:
        raise HTTPException(status_code=404, detail="Media not found")
    out = {"status": "deleted" if permanent else "trashed", "id": photo_id}
    if res.get("trash_id") is not None:
        out["trash_id"] = res["trash_id"]
        out["trash"] = res["trash"]
        record_audit("item_trashed", target=f"photo:{photo_id}", details=f"trash_id={res['trash_id']}", request=request)
    return out


@router.post("/api/photos/delete")
async def delete_photos_batch(payload: PhotoDeleteBatchRequest, request: Request, permanent: bool = Query(False)):
    """Batch move indexed photos/videos to Recycle Bin (or delete permanently)."""
    prof = get_request_profile(request)
    deleted = []
    errors = []
    for pid in payload.ids:
        try:
            res = _delete_photo_by_id(pid, permanent=permanent, profile=prof)
            if res is not None:
                deleted.append(pid)
            else:
                errors.append({"id": pid, "error": "Media not found"})
        except DriveOfflineError as exc:
            errors.append({"id": pid, "error": str(exc.detail)})
        except HTTPException as exc:
            errors.append({"id": pid, "error": str(exc.detail)})
        except Exception as exc:
            errors.append({"id": pid, "error": str(exc)})
    if not permanent and deleted:
        record_audit("item_trashed", target=f"photos:{len(deleted)}", request=request)
    return {
        "status": "deleted" if permanent else "trashed",
        "deleted_count": len(deleted),
        "deleted_ids": deleted,
        "errors": errors,
    }


@router.post("/api/photos/upload")
async def upload_photos(
    request: Request,
    drive: str = Form(...),
    overwrite: bool = Form(False),
    conflict_mode: str = Form("fail"),
    sha256: str = Form(""),
    files: List[UploadFile] = File(...),
):
    """Batch upload photos/videos with SHA-256 verification, deduplication, and conflict protection."""
    prof = get_request_profile(request)
    pid = prof["id"]

    root, _ = resolve_safe_path(drive, "")
    photos_dir = root / "Photos"
    photos_dir.mkdir(parents=True, exist_ok=True)

    q_over = (request.query_params.get("overwrite") or "").strip().lower()
    eff_overwrite = overwrite or q_over in {"1", "true", "yes"}
    eff_conflict = (request.query_params.get("conflict_mode") or conflict_mode or "fail").strip().lower()
    if eff_conflict == "overwrite":
        eff_overwrite = True
    expected_sha = (request.headers.get("x-file-sha256") or sha256 or "").strip().lower()

    uploaded = []
    skipped = []

    for idx, upload in enumerate(files):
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

        tmp_path, _, file_hash = await stream_to_staging_tmp(
            upload,
            photos_dir,
            compute_sha256=True,
        )

        if expected_sha and len(files) == 1 and file_hash.lower() != expected_sha:
            tmp_path.unlink(missing_ok=True)
            return JSONResponse(
                status_code=422,
                content={
                    "error": "hash_mismatch",
                    "expected": expected_sha,
                    "actual": file_hash.lower(),
                },
            )

        try:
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

            if not eff_overwrite:
                dup = find_existing_media_by_hash(file_hash)
                if dup:
                    tmp_path.unlink(missing_ok=True)
                    skipped.append({"filename": safe_name, "existing_id": dup["id"]})
                    continue

            final_dest = commit_staged_file(
                tmp_path,
                dest_path,
                root,
                drive,
                conflict_mode=eff_conflict,
                overwrite=eff_overwrite,
            )
        except UploadConflictError as ce:
            tmp_path.unlink(missing_ok=True)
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
        except Exception:
            tmp_path.unlink(missing_ok=True)
            raise

        record = index_media_file(drive, root, final_dest, precomputed_hash=file_hash, owner_profile_id=pid)
        if record:
            record["sha256"] = file_hash
            record["verified"] = True
            uploaded.append(record)

    if uploaded:
        record_audit(
            "file_uploaded",
            target=f"{drive}/Photos",
            details=f"count={len(uploaded)}",
            request=request,
        )
    out = {
        "status": "ok",
        "uploaded_count": len(uploaded),
        "skipped_count": len(skipped),
        "uploaded": uploaded,
        "skipped": skipped,
    }
    if len(uploaded) == 1:
        out["id"] = uploaded[0]["id"]
        out["sha256"] = uploaded[0]["sha256"]
        out["verified"] = True
    return out
