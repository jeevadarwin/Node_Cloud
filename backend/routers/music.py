import asyncio
import json
import os
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Optional

import mutagen
from fastapi import APIRouter, BackgroundTasks, HTTPException, Query, Request
from fastapi.responses import FileResponse
from PIL import Image, ImageDraw
from pydantic import BaseModel

from backend.core.auth import (
    get_allowed_online_drives,
    get_online_drives,
    get_request_profile_id,
    is_file_available,
    resolve_safe_path,
)
import backend.core.config as cfg_mod
from backend.core.config import COVER_DIR
from backend.core.database import _db_lock, get_db
from backend.services.audit import record_audit
from backend.services.scanner import (
    append_play_journal,
    backup_music_stats_and_db,
    classify_file,
    cleanup_track_ids,
    dedupe_media_library,
    dedupe_music_library,
    find_lyric_file,
    get_backup_dirs,
    scan_all_music,
    track_dedupe_key,
    track_identity_key,
)
from backend.services.trash import move_to_trash

router = APIRouter()

LRC_LINE_RE = re.compile(r"\[(\d+):(\d+(?:\.\d+)?)\](.*)")
LRC_TAG_RE = re.compile(r"\[(\d+):(\d+(?:\.\d+)?)\]")
SRT_BLOCK_RE = re.compile(r"(\d{2}):(\d{2}):(\d{2})[,.](\d{3})\s*-->")


class HeartbeatRequest(BaseModel):
    track_id: int
    seconds_delta: int
    completed: bool = False


class PlaylistCreateRequest(BaseModel):
    name: str
    track_ids: list[int] = []
    drive: Optional[str] = None
    folder: Optional[str] = None


class PlaylistAddRequest(BaseModel):
    track_id: int


class BatchIdsRequest(BaseModel):
    ids: list[int]


class LyricsOffsetRequest(BaseModel):
    offset_ms: int


class PlaybackStateRequest(BaseModel):
    track_id: int
    track_uid: str = ""
    queue_track_ids: list[int] = []
    current_index: int = 0
    position_ms: int = 0
    is_playing: bool = False


@router.get("/api/music")
async def list_music(drive: str = Query(...)):
    """List all audio files across the selected drive."""
    root, _ = resolve_safe_path(drive, "")
    tracks = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for fname in filenames:
            fpath = Path(dirpath) / fname
            if classify_file(fpath) != "audio":
                continue
            try:
                size = fpath.stat().st_size
            except OSError:
                size = 0
            rel = fpath.relative_to(root).as_posix()
            tracks.append({"name": fname, "size": size, "type": "audio", "relative_path": rel})

    tracks.sort(key=lambda x: x["name"].lower())
    return {"drive": drive, "tracks": tracks}


@router.post("/api/music/scan")
async def trigger_music_scan():
    indexed = await asyncio.to_thread(scan_all_music)
    return {"status": "done", "indexed": indexed}


@router.get("/api/music/home")
async def get_music_home(request: Request, range: str = Query("7d", description="7d, 30d, or all")):
    pid = get_request_profile_id(request)
    now = datetime.now()
    today_prefix = now.strftime("%Y-%m-%d")
    week_cutoff = (now - timedelta(days=7)).strftime("%Y-%m-%d %H:%M:%S")
    range_cutoff = None
    if range == "7d":
        range_cutoff = week_cutoff
    elif range == "30d":
        range_cutoff = (now - timedelta(days=30)).strftime("%Y-%m-%d %H:%M:%S")

    with _db_lock:
        conn = get_db()
        try:
            today_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs WHERE profile_id = ? AND played_at LIKE ?",
                (pid, f"{today_prefix}%"),
            ).fetchone()
            week_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs WHERE profile_id = ? AND played_at >= ?",
                (pid, week_cutoff),
            ).fetchone()
            all_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs WHERE profile_id = ?",
                (pid,),
            ).fetchone()

            where_clause = "WHERE p.profile_id = ? AND p.played_at >= ?" if range_cutoff else "WHERE p.profile_id = ?"
            params: tuple = (pid, range_cutoff) if range_cutoff else (pid,)

            on_repeat_rows = conn.execute(
                f"""
                SELECT t.*, COALESCE(SUM(p.completed), 0) AS plays, COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened
                FROM tracks t
                JOIN play_logs p ON p.track_id = t.id
                {where_clause}
                GROUP BY t.id
                ORDER BY plays DESC, seconds_listened DESC
                LIMIT 15
                """,
                params,
            ).fetchall()

            top_artists_rows = conn.execute(
                f"""
                SELECT COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       COALESCE(SUM(p.completed), 0) AS plays
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                {where_clause}
                GROUP BY 1
                ORDER BY seconds_listened DESC
                LIMIT 10
                """,
                params,
            ).fetchall()

            favs = conn.execute(
                """
                SELECT t.*, COALESCE(SUM(p.completed), 0) AS plays, COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened
                FROM tracks t
                LEFT JOIN play_logs p ON p.track_id = t.id AND p.profile_id = ?
                GROUP BY t.id
                ORDER BY plays DESC, seconds_listened DESC
                LIMIT 5
                """,
                (pid,),
            ).fetchall()
            recent = conn.execute(
                """
                SELECT t.*, 0 AS plays, 0 AS seconds_listened
                FROM tracks t
                ORDER BY t.added_at DESC, t.id DESC
                LIMIT 9
                """
            ).fetchall()
            fav_ids = {
                int(r["track_id"])
                for r in conn.execute("SELECT track_id FROM track_favorites WHERE profile_id = ?", (pid,)).fetchall()
            }
        finally:
            conn.close()

    online = get_allowed_online_drives(request)
    quick_picks = []
    seen_ids = set()
    for r in list(favs) + list(recent):
        if r["id"] not in seen_ids and is_file_available(r["drive"], r["rel_path"], online):
            seen_ids.add(r["id"])
            item = dict(r)
            item["is_favorite"] = int(item["id"]) in fav_ids
            quick_picks.append(item)
        if len(quick_picks) >= 9:
            break

    on_repeat = []
    for r in on_repeat_rows:
        if is_file_available(r["drive"], r["rel_path"], online):
            item = dict(r)
            item["is_favorite"] = int(item["id"]) in fav_ids
            on_repeat.append(item)
    top_artists = [dict(r) for r in top_artists_rows]

    return {
        "stats": {
            "today_seconds": today_row["sec"],
            "today_plays": today_row["plays"],
            "week_seconds": week_row["sec"],
            "week_plays": week_row["plays"],
            "all_time_seconds": all_row["sec"],
            "all_time_plays": all_row["plays"],
            "top_artist": top_artists[0] if top_artists else None,
            "top_track": on_repeat[0] if on_repeat else None,
        },
        "on_repeat": on_repeat,
        "top_artists": top_artists,
        "quick_picks": quick_picks,
    }


def _collapse_hash_duplicates(
    tracks: list[dict],
    include_duplicates: bool = False,
    primary_drive: Optional[str] = None,
) -> list[dict]:
    """Collapse identical-hash copies across online drives unless include_duplicates=True."""
    by_hash: dict[str, list[dict]] = {}
    for t in tracks:
        fh = (t.get("file_hash") or "").strip()
        if fh:
            by_hash.setdefault(fh, []).append(t)

    # Pick the best representative copy for each duplicate hash group
    best_id_for_hash: dict[str, int] = {}
    for fh, group in by_hash.items():
        if len(group) == 1:
            best_id_for_hash[fh] = int(group[0]["id"])
        else:
            best = max(
                group,
                key=lambda x: (
                    int(x.get("plays") or 0),
                    float(x.get("seconds_listened") or 0.0),
                    1 if (primary_drive and x.get("drive") == primary_drive) else 0,
                    -int(x["id"]),
                ),
            )
            best_id_for_hash[fh] = int(best["id"])

    out: list[dict] = []
    for t in tracks:
        fh = (t.get("file_hash") or "").strip()
        copies = len(by_hash[fh]) if fh and fh in by_hash else 1
        if not include_duplicates and fh and int(t["id"]) != best_id_for_hash[fh]:
            continue
        td = dict(t)
        td["duplicate_copies_count"] = copies
        out.append(td)
    return out


@router.get("/api/music/library")
async def get_music_library(
    request: Request,
    q: str = Query(""),
    album: Optional[str] = Query(None),
    artist: Optional[str] = Query(None),
    genre: Optional[str] = Query(None),
    include_duplicates: bool = Query(False),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT t.*, COALESCE(SUM(p.completed), 0) AS plays, COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened
                FROM tracks t
                LEFT JOIN play_logs p ON p.track_id = t.id AND p.profile_id = ?
                GROUP BY t.id
                ORDER BY t.title COLLATE NOCASE ASC
                """,
                (pid,),
            ).fetchall()
            fav_ids = {
                int(r["track_id"])
                for r in conn.execute("SELECT track_id FROM track_favorites WHERE profile_id = ?", (pid,)).fetchall()
            }
        finally:
            conn.close()

    online = get_allowed_online_drives(request)
    ql = q.strip().lower()
    tracks = []
    for r in rows:
        if is_file_available(r["drive"], r["rel_path"], online):
            td = dict(r)
            td["is_favorite"] = int(td["id"]) in fav_ids
            tracks.append(td)
    if album is not None:
        al = album.strip().lower()
        tracks = [t for t in tracks if (t.get("album") or "").strip().lower() == al]
    if artist is not None:
        ar = artist.strip().lower()
        tracks = [t for t in tracks if (t.get("artist") or "").strip().lower() == ar]
    if genre is not None:
        gn = genre.strip().lower()
        tracks = [t for t in tracks if ((t.get("genre") or "").strip() or "Unknown Genre").lower() == gn]
    if ql:
        tracks = [
            t
            for t in tracks
            if ql in t["title"].lower() or ql in t["artist"].lower() or ql in t["album"].lower()
        ]

    tracks = _collapse_hash_duplicates(
        tracks,
        include_duplicates=include_duplicates,
        primary_drive=next(iter(online.keys()), None),
    )

    total = len(tracks)
    paged_tracks = tracks[offset : offset + limit]

    albums_map: dict[tuple[str, str], dict] = {}
    artists_map: dict[str, dict] = {}
    for t in paged_tracks:
        akey = (t["album"], t["artist"])
        if akey not in albums_map:
            albums_map[akey] = {"album": t["album"], "artist": t["artist"], "cover_track_id": t["id"], "count": 0}
        albums_map[akey]["count"] += 1

        art = t["artist"]
        if art not in artists_map:
            artists_map[art] = {"artist": art, "count": 0, "seconds_listened": 0}
        artists_map[art]["count"] += 1
        artists_map[art]["seconds_listened"] += t["seconds_listened"]

    return {
        "total": total,
        "tracks": paged_tracks,
        "albums": list(albums_map.values()),
        "artists": sorted(artists_map.values(), key=lambda x: x["artist"].lower()),
    }


@router.get("/api/music/cover/{track_id}")
async def get_music_cover(track_id: int):
    active_cdir = COVER_DIR if COVER_DIR != cfg_mod.COVER_DIR else cfg_mod.get_cache_covers_dir()
    cover_path = active_cdir / f"{track_id}.webp"
    if not cover_path.exists():
        cover_path = COVER_DIR / f"{track_id}.webp"
    if cover_path.exists():
        return FileResponse(
            cover_path,
            media_type="image/webp",
            headers={"Cache-Control": "public, max-age=86400, must-revalidate"},
        )

    active_cdir.mkdir(parents=True, exist_ok=True)
    fallback_path = active_cdir / "_fallback.webp"
    if not fallback_path.exists():
        img = Image.new("RGB", (300, 300), (24, 24, 27))
        draw = ImageDraw.Draw(img)
        draw.ellipse((95, 95, 205, 205), outline=(161, 161, 170), width=6)
        draw.ellipse((136, 136, 164, 164), fill=(161, 161, 170))
        img.save(fallback_path, format="WEBP", quality=85)
    return FileResponse(fallback_path, media_type="image/webp", headers={"Cache-Control": "no-cache"})


def _parse_lrc_text(text: str) -> tuple[bool, list[dict], str]:
    lines: list[dict] = []
    plain_parts: list[str] = []
    for raw_line in text.splitlines():
        s = raw_line.strip()
        if not s:
            continue
        tags = list(LRC_TAG_RE.finditer(s))
        if tags:
            lyric_text = LRC_TAG_RE.sub("", s).strip()
            if lyric_text:
                plain_parts.append(lyric_text)
                for m in tags:
                    mins = int(m.group(1))
                    secs = float(m.group(2))
                    time_ms = int(round((mins * 60 + secs) * 1000))
                    lines.append({"time_ms": time_ms, "time": round(time_ms / 1000.0, 3), "text": lyric_text})
        elif not (s.startswith("[") and s.endswith("]")):
            plain_parts.append(s)

    if lines:
        lines.sort(key=lambda x: x["time_ms"])
        return True, lines, "\n".join(plain_parts)
    if plain_parts:
        return (
            False,
            [{"time_ms": 0, "time": 0.0, "text": ln} for ln in plain_parts],
            "\n".join(plain_parts),
        )
    return False, [], ""


@router.get("/api/music/lyrics/{track_id}")
async def get_music_lyrics(track_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT drive, rel_path, lrc_path, COALESCE(lyrics_offset_ms, 0) AS lyrics_offset_ms FROM tracks WHERE id = ?",
                (track_id,),
            ).fetchone()
        finally:
            conn.close()

    if not row:
        return {"has_synced": False, "lines": [], "plain_text": "", "offset_ms": 0}

    offset_ms = int(row["lyrics_offset_ms"] or 0)
    lrc_file: Optional[Path] = None
    if row["lrc_path"]:
        try:
            _, cand = resolve_safe_path(row["drive"], row["lrc_path"])
            if cand.exists():
                lrc_file = cand
        except Exception:
            lrc_file = None

    if lrc_file is None:
        try:
            _, apath = resolve_safe_path(row["drive"], row["rel_path"])
            if apath.exists():
                lrc_file = find_lyric_file(apath)
        except Exception:
            lrc_file = None

    if lrc_file and lrc_file.exists():
        try:
            text = lrc_file.read_text(encoding="utf-8", errors="ignore")
            if lrc_file.suffix.lower() == ".srt":
                lines = []
                plain_parts = []
                cur_time_ms = None
                buf: list[str] = []
                for raw_line in text.splitlines():
                    s = raw_line.strip()
                    m = SRT_BLOCK_RE.match(s)
                    if m:
                        if cur_time_ms is not None and buf:
                            txt = " ".join(buf)
                            lines.append({"time_ms": cur_time_ms, "time": round(cur_time_ms / 1000.0, 3), "text": txt})
                            plain_parts.append(txt)
                        h, mn, sc, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
                        cur_time_ms = (h * 3600 + mn * 60 + sc) * 1000 + ms
                        buf = []
                    elif s == "" and cur_time_ms is not None:
                        if buf:
                            txt = " ".join(buf)
                            lines.append({"time_ms": cur_time_ms, "time": round(cur_time_ms / 1000.0, 3), "text": txt})
                            plain_parts.append(txt)
                        cur_time_ms = None
                        buf = []
                    elif cur_time_ms is not None and not s.isdigit():
                        buf.append(s)
                if cur_time_ms is not None and buf:
                    txt = " ".join(buf)
                    lines.append({"time_ms": cur_time_ms, "time": round(cur_time_ms / 1000.0, 3), "text": txt})
                    plain_parts.append(txt)
                lines.sort(key=lambda x: x["time_ms"])
                return {
                    "has_synced": bool(lines),
                    "lines": lines,
                    "plain_text": "\n".join(plain_parts),
                    "offset_ms": offset_ms,
                }
            has_synced, lines, plain_text = _parse_lrc_text(text)
            if lines:
                return {
                    "has_synced": has_synced,
                    "lines": lines,
                    "plain_text": plain_text,
                    "offset_ms": offset_ms,
                }
        except OSError:
            pass

    # Fallback: embedded SYLT / USLT / ©lyr / LYRICS tags via mutagen
    try:
        _, apath = resolve_safe_path(row["drive"], row["rel_path"])
        mf = mutagen.File(apath)
        if mf and mf.tags:
            for k in mf.tags.keys():
                if str(k).startswith("SYLT"):
                    frame = mf.tags[k]
                    sylt_items = getattr(frame, "text", None) or []
                    lines = []
                    plain_parts = []
                    for item in sylt_items:
                        if isinstance(item, (list, tuple)) and len(item) >= 2:
                            txt = str(item[0]).strip()
                            tms = int(item[1])
                            if txt:
                                lines.append({"time_ms": tms, "time": round(tms / 1000.0, 3), "text": txt})
                                plain_parts.append(txt)
                    if lines:
                        lines.sort(key=lambda x: x["time_ms"])
                        return {
                            "has_synced": True,
                            "lines": lines,
                            "plain_text": "\n".join(plain_parts),
                            "offset_ms": offset_ms,
                        }
            raw_lyr = ""
            if "\xa9lyr" in mf.tags and mf.tags["\xa9lyr"]:
                raw_lyr = str(mf.tags["\xa9lyr"][0])
            else:
                for k in mf.tags.keys():
                    ks = str(k)
                    if ks.startswith("USLT") or ks.upper() == "LYRICS":
                        val = mf.tags[k]
                        raw_lyr = str(val[0] if isinstance(val, (list, tuple)) and val else val)
                        break
            if raw_lyr.strip():
                has_synced, lines, plain_text = _parse_lrc_text(raw_lyr)
                return {
                    "has_synced": has_synced,
                    "lines": lines,
                    "plain_text": plain_text,
                    "offset_ms": offset_ms,
                }
    except Exception:
        pass

    return {"has_synced": False, "lines": [], "plain_text": "", "offset_ms": offset_ms}


@router.post("/api/music/lyrics/{track_id}/offset")
async def set_music_lyrics_offset(track_id: int, payload: LyricsOffsetRequest):
    clamped = max(-10000, min(10000, int(payload.offset_ms)))
    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute(
                "UPDATE tracks SET lyrics_offset_ms = ? WHERE id = ?",
                (clamped, track_id),
            )
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Track not found")
        finally:
            conn.close()
    return {"status": "ok", "track_id": track_id, "offset_ms": clamped}


@router.post("/api/music/heartbeat")
async def record_music_heartbeat(payload: HeartbeatRequest, background_tasks: BackgroundTasks, request: Request):
    if payload.seconds_delta < 0 or payload.seconds_delta > 120:
        raise HTTPException(status_code=400, detail="Invalid seconds_delta")

    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    tkey = ""
    ttitle = ""
    tartist = ""
    tdrive = ""
    trel = ""
    with _db_lock:
        conn = get_db()
        try:
            tr = conn.execute("SELECT title, artist, drive, rel_path FROM tracks WHERE id = ?", (payload.track_id,)).fetchone()
            if tr:
                ttitle = tr["title"] or ""
                tartist = tr["artist"] or ""
                tdrive = tr["drive"] or ""
                trel = tr["rel_path"] or ""
                tkey = track_identity_key(ttitle, tartist, trel)
            conn.execute(
                "INSERT INTO play_logs (profile_id, track_id, seconds_listened, completed, played_at, track_key, title, artist) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, payload.track_id, payload.seconds_delta, 1 if payload.completed else 0, now_str, tkey, ttitle, tartist),
            )
            conn.commit()
        finally:
            conn.close()

    append_play_journal({
        "ts": now_str,
        "track_id": payload.track_id,
        "track_key": tkey,
        "title": ttitle,
        "artist": tartist,
        "drive": tdrive,
        "rel_path": trel,
        "sec": payload.seconds_delta,
        "completed": bool(payload.completed),
    })
    if payload.completed:
        background_tasks.add_task(backup_music_stats_and_db)
    return {"status": "recorded"}


@router.get("/api/music/backup/status")
async def get_music_backup_status():
    dirs = get_backup_dirs()
    details = []
    for d in dirs:
        j = d / "play_journal.jsonl"
        s = d / "music_stats_backup.json"
        db_b = d / "media_backup.db"
        details.append({
            "path": str(d),
            "journal_exists": j.exists(),
            "journal_bytes": j.stat().st_size if j.exists() else 0,
            "stats_snapshot_exists": s.exists(),
            "db_backup_exists": db_b.exists(),
        })
    return {"backup_locations": details}


@router.post("/api/music/backup/run")
async def run_music_backup():
    res = await asyncio.to_thread(backup_music_stats_and_db)
    return res


@router.get("/api/music/stats/{track_id}")
async def get_track_stats(track_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT COALESCE(SUM(completed), 0) AS plays, COALESCE(SUM(seconds_listened), 0) AS seconds_listened FROM play_logs WHERE profile_id = ? AND track_id = ?",
                (pid, track_id),
            ).fetchone()
        finally:
            conn.close()
    return {"track_id": track_id, "plays": row["plays"], "seconds_listened": row["seconds_listened"]}


class TrackFavoriteRequest(BaseModel):
    favorite: Optional[bool] = None


@router.post("/api/music/tracks/{track_id}/favorite")
async def toggle_track_favorite(track_id: int, request: Request, payload: Optional[TrackFavoriteRequest] = None):
    pid = get_request_profile_id(request)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            tr = conn.execute("SELECT id FROM tracks WHERE id = ?", (track_id,)).fetchone()
            if not tr:
                raise HTTPException(status_code=404, detail="Track not found")
            existing = conn.execute(
                "SELECT 1 FROM track_favorites WHERE profile_id = ? AND track_id = ?",
                (pid, track_id),
            ).fetchone()
            want_fav = (not bool(existing)) if (payload is None or payload.favorite is None) else bool(payload.favorite)
            if want_fav:
                conn.execute(
                    "INSERT OR IGNORE INTO track_favorites (profile_id, track_id, created_at) VALUES (?, ?, ?)",
                    (pid, track_id, now_str),
                )
            else:
                conn.execute(
                    "DELETE FROM track_favorites WHERE profile_id = ? AND track_id = ?",
                    (pid, track_id),
                )
            conn.commit()
        finally:
            conn.close()
    return {"track_id": track_id, "is_favorite": want_fav}


@router.get("/api/music/favorites")
async def list_favorite_tracks(request: Request):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT t.*, tf.created_at AS favorited_at
                FROM track_favorites tf
                JOIN tracks t ON t.id = tf.track_id
                WHERE tf.profile_id = ?
                ORDER BY tf.created_at DESC, t.title COLLATE NOCASE ASC
                """,
                (pid,),
            ).fetchall()
        finally:
            conn.close()
    out = []
    for r in rows:
        if is_file_available(r["drive"], r["rel_path"], online):
            td = dict(r)
            td["is_favorite"] = True
            out.append(td)
    return {"tracks": out, "total": len(out)}


@router.get("/api/playlists")
@router.get("/api/music/playlists")
async def list_playlists(request: Request):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    with _db_lock:
        conn = get_db()
        try:
            pls = conn.execute("SELECT * FROM playlists WHERE profile_id = ? ORDER BY id DESC", (pid,)).fetchall()
            fav_ids = {
                int(r["track_id"])
                for r in conn.execute("SELECT track_id FROM track_favorites WHERE profile_id = ?", (pid,)).fetchall()
            }
            result = []
            for p in pls:
                rows = conn.execute(
                    """
                    SELECT pt.track_id AS pt_track_id, pt.track_uid AS pt_track_uid,
                           pt.file_hash AS pt_file_hash, pt.fallback_title, pt.fallback_artist,
                           t.*
                    FROM playlist_tracks pt
                    LEFT JOIN tracks t ON t.id = pt.track_id
                    WHERE pt.playlist_id = ?
                    ORDER BY pt.position ASC, pt.id ASC
                    """,
                    (p["id"],),
                ).fetchall()
                tracks_out = []
                for r in rows:
                    if r["id"] is None:
                        tracks_out.append(
                            {
                                "id": r["pt_track_id"],
                                "track_uid": r["pt_track_uid"] or "",
                                "title": r["fallback_title"] or "Missing Track",
                                "artist": r["fallback_artist"] or "Unknown Artist",
                                "album": "",
                                "drive": "",
                                "rel_path": "",
                                "duration": 0,
                                "available": False,
                                "unavailable_reason": "file_missing",
                                "is_favorite": False,
                            }
                        )
                    else:
                        td = dict(r)
                        for k in ("pt_track_id", "pt_track_uid", "pt_file_hash", "fallback_title", "fallback_artist"):
                            td.pop(k, None)
                        if td["drive"] not in online:
                            td["available"] = False
                            td["unavailable_reason"] = "drive_offline"
                        elif not is_file_available(td["drive"], td["rel_path"], online):
                            td["available"] = False
                            td["unavailable_reason"] = "file_missing"
                        else:
                            td["available"] = True
                            td["unavailable_reason"] = None
                        td["is_favorite"] = int(td["id"]) in fav_ids
                        tracks_out.append(td)
                d = dict(p)
                d["tracks"] = tracks_out
                d["track_count"] = len(tracks_out)
                result.append(d)
        finally:
            conn.close()
    return {"playlists": result}


@router.post("/api/music/playback-state")
async def save_playback_state(payload: PlaybackStateRequest, request: Request):
    pid = get_request_profile_id(request)
    ctx = getattr(request.state, "auth", None) or {}
    dev_id = ctx.get("device_id")
    dev_name = (ctx.get("device_name") or "Device").strip()
    now_str = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    q_json = json.dumps(payload.queue_track_ids[:500])

    with _db_lock:
        conn = get_db()
        try:
            existing = None
            if dev_id is not None:
                existing = conn.execute(
                    "SELECT id FROM playback_sessions WHERE profile_id = ? AND device_id = ?",
                    (pid, dev_id),
                ).fetchone()
            if existing:
                conn.execute(
                    """
                    UPDATE playback_sessions
                    SET device_name=?, track_id=?, track_uid=?, queue_track_ids_json=?,
                        current_index=?, position_ms=?, is_playing=?, updated_at=?
                    WHERE id=?
                    """,
                    (
                        dev_name, payload.track_id, payload.track_uid, q_json,
                        payload.current_index, max(0, payload.position_ms),
                        1 if payload.is_playing else 0, now_str, existing["id"],
                    ),
                )
            else:
                conn.execute(
                    """
                    INSERT INTO playback_sessions (profile_id, device_id, device_name, track_id, track_uid, queue_track_ids_json, current_index, position_ms, is_playing, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        pid,
                        dev_name if dev_id is None else dev_id,
                        dev_name, payload.track_id, payload.track_uid, q_json,
                        payload.current_index, max(0, payload.position_ms),
                        1 if payload.is_playing else 0, now_str,
                    ),
                )
            conn.commit()
        finally:
            conn.close()
    return {"status": "saved", "updated_at": now_str}


@router.get("/api/music/playback-state")
async def get_playback_state(request: Request):
    pid = get_request_profile_id(request)
    ctx = getattr(request.state, "auth", None) or {}
    cur_dev_id = ctx.get("device_id")

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT * FROM playback_sessions WHERE profile_id = ? ORDER BY updated_at DESC, id DESC LIMIT 1",
                (pid,),
            ).fetchone()
            if not row:
                return {"session": None}
            track = conn.execute("SELECT * FROM tracks WHERE id = ?", (row["track_id"],)).fetchone()
            q_ids = []
            try:
                q_ids = json.loads(row["queue_track_ids_json"] or "[]")
            except Exception:
                q_ids = []
            queue_tracks = []
            if q_ids:
                placeholders = ",".join("?" for _ in q_ids)
                t_map = {
                    t["id"]: dict(t)
                    for t in conn.execute(f"SELECT * FROM tracks WHERE id IN ({placeholders})", tuple(q_ids)).fetchall()
                }
                queue_tracks = [t_map[tid] for tid in q_ids if tid in t_map]
        finally:
            conn.close()

    return {
        "session": {
            "device_id": row["device_id"],
            "device_name": row["device_name"],
            "track_id": row["track_id"],
            "track_uid": row["track_uid"],
            "queue_track_ids": q_ids,
            "queue_tracks": queue_tracks,
            "current_index": row["current_index"],
            "position_ms": row["position_ms"],
            "is_playing": bool(row["is_playing"]),
            "updated_at": row["updated_at"],
            "track": dict(track) if track else None,
            "is_other_device": (cur_dev_id is not None and row["device_id"] != cur_dev_id),
        }
    }


@router.get("/api/music/folders")
async def list_music_folders():
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT id, drive, rel_path FROM tracks ORDER BY rel_path ASC").fetchall()
        finally:
            conn.close()
    folders: dict[tuple[str, str], dict] = {}
    for r in rows:
        rel = r["rel_path"]
        parent = rel.rsplit("/", 1)[0] if "/" in rel else ""
        key = (r["drive"], parent)
        if key not in folders:
            folders[key] = {"drive": r["drive"], "folder": parent, "label": parent or "(Drive Root)", "count": 0}
        folders[key]["count"] += 1
    return {"folders": list(folders.values())}


@router.post("/api/playlists")
async def create_playlist(payload: PlaylistCreateRequest, request: Request):
    pid = get_request_profile_id(request)
    name = payload.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Playlist name required")
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            track_ids = list(payload.track_ids)
            if payload.folder is not None:
                folder_clean = payload.folder.strip("/")
                if payload.drive:
                    q_rows = conn.execute(
                        "SELECT id, rel_path FROM tracks WHERE drive = ? ORDER BY rel_path ASC",
                        (payload.drive,),
                    ).fetchall()
                else:
                    q_rows = conn.execute("SELECT id, rel_path FROM tracks ORDER BY rel_path ASC").fetchall()
                for qr in q_rows:
                    rel = qr["rel_path"]
                    parent = rel.rsplit("/", 1)[0] if "/" in rel else ""
                    if parent == folder_clean or (folder_clean and rel.startswith(f"{folder_clean}/")):
                        if qr["id"] not in track_ids:
                            track_ids.append(qr["id"])
            existing_pl = conn.execute(
                "SELECT id FROM playlists WHERE profile_id = ? AND LOWER(TRIM(name)) = LOWER(TRIM(?))",
                (pid, name),
            ).fetchone()
            if existing_pl:
                pl_id = existing_pl["id"]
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
                cur = conn.execute("INSERT INTO playlists (profile_id, name, created_at) VALUES (?, ?, ?)", (pid, name, now_str))
                pl_id = cur.lastrowid
                existing_tids = set()
                next_pos = 0

            added = 0
            for tid in track_ids:
                if tid not in existing_tids:
                    tr_info = conn.execute(
                        "SELECT track_uid, file_hash, title, artist FROM tracks WHERE id = ?",
                        (tid,),
                    ).fetchone()
                    conn.execute(
                        """
                        INSERT INTO playlist_tracks (playlist_id, track_id, position, track_uid, file_hash, fallback_title, fallback_artist)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pl_id,
                            tid,
                            next_pos,
                            tr_info["track_uid"] if tr_info else "",
                            tr_info["file_hash"] if tr_info else "",
                            tr_info["title"] if tr_info else "",
                            tr_info["artist"] if tr_info else "",
                        ),
                    )
                    existing_tids.add(tid)
                    next_pos += 1
                    added += 1
            conn.commit()
            total_count = conn.execute(
                "SELECT COUNT(*) FROM playlist_tracks WHERE playlist_id = ?",
                (pl_id,),
            ).fetchone()[0]
        finally:
            conn.close()
    return {"id": pl_id, "name": name, "track_count": total_count, "added": added}


@router.post("/api/music/dedupe")
async def api_dedupe_music():
    res_m = await asyncio.to_thread(dedupe_music_library, False)
    res_p = await asyncio.to_thread(dedupe_media_library, False)
    return {"music": res_m, "media": res_p}


@router.delete("/api/music/{track_id}")
async def delete_music_track(track_id: int, request: Request, permanent: bool = Query(False)):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, rel_path FROM tracks WHERE id = ?", (track_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Track not found")

    root, target = resolve_safe_path(row["drive"], row["rel_path"])
    if not permanent and target.exists():
        rec = move_to_trash(row["drive"], target, root, item_type="audio", profile_id=get_request_profile_id(request))
        record_audit("item_trashed", target=f"{row['drive']}/{row['rel_path']}", details=f"trash_id={rec['id']}", request=request)
        return {"status": "trashed", "id": track_id, "trash_id": rec["id"], "trash": rec}

    if permanent and target.exists() and target.is_file():
        target.unlink(missing_ok=True)
    with _db_lock:
        conn = get_db()
        try:
            cleanup_track_ids(conn, [track_id])
            conn.commit()
        finally:
            conn.close()
    return {"status": "deleted", "id": track_id}


@router.post("/api/playlists/{playlist_id}/add")
async def add_to_playlist(playlist_id: int, payload: PlaylistAddRequest, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            exists = conn.execute("SELECT id FROM playlists WHERE id = ? AND profile_id = ?", (playlist_id, pid)).fetchone()
            if not exists:
                raise HTTPException(status_code=404, detail="Playlist not found")
            target_tr = conn.execute("SELECT * FROM tracks WHERE id = ?", (payload.track_id,)).fetchone()
            if not target_tr:
                raise HTTPException(status_code=404, detail="Track not found")
            dup = conn.execute(
                "SELECT id FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                (playlist_id, payload.track_id),
            ).fetchone()
            if dup:
                return {"status": "exists"}
            tkey = track_dedupe_key(target_tr["title"], target_tr["artist"], target_tr["duration"], target_tr["rel_path"])
            existing_rows = conn.execute(
                """
                SELECT t.title, t.artist, t.duration, t.rel_path
                FROM playlist_tracks pt JOIN tracks t ON t.id = pt.track_id
                WHERE pt.playlist_id = ?
                """,
                (playlist_id,),
            ).fetchall()
            for er in existing_rows:
                if track_dedupe_key(er["title"], er["artist"], er["duration"], er["rel_path"]) == tkey:
                    return {"status": "exists"}
            pos_row = conn.execute(
                "SELECT COALESCE(MAX(position), -1) + 1 AS next_pos FROM playlist_tracks WHERE playlist_id = ?",
                (playlist_id,),
            ).fetchone()
            conn.execute(
                """
                INSERT INTO playlist_tracks (playlist_id, track_id, position, track_uid, file_hash, fallback_title, fallback_artist)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    playlist_id,
                    payload.track_id,
                    pos_row["next_pos"],
                    target_tr["track_uid"] or "",
                    target_tr["file_hash"] or "",
                    target_tr["title"] or "",
                    target_tr["artist"] or "",
                ),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "added"}


@router.delete("/api/playlists/{playlist_id}")
async def delete_playlist(playlist_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            exists = conn.execute("SELECT id FROM playlists WHERE id = ? AND profile_id = ?", (playlist_id, pid)).fetchone()
            if not exists:
                raise HTTPException(status_code=404, detail="Playlist not found")
            conn.execute("DELETE FROM playlist_tracks WHERE playlist_id = ?", (playlist_id,))
            cur = conn.execute("DELETE FROM playlists WHERE id = ? AND profile_id = ?", (playlist_id, pid))
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Playlist not found")
        finally:
            conn.close()
    return {"status": "deleted", "id": playlist_id}


@router.post("/api/playlists/delete")
async def delete_playlists_batch(payload: BatchIdsRequest, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            deleted = 0
            for pl_id in payload.ids:
                exists = conn.execute("SELECT id FROM playlists WHERE id = ? AND profile_id = ?", (pl_id, pid)).fetchone()
                if not exists:
                    continue
                conn.execute("DELETE FROM playlist_tracks WHERE playlist_id = ?", (pl_id,))
                cur = conn.execute("DELETE FROM playlists WHERE id = ? AND profile_id = ?", (pl_id, pid))
                deleted += cur.rowcount
            conn.commit()
        finally:
            conn.close()
    return {"status": "deleted", "deleted_count": deleted}


@router.delete("/api/playlists/{playlist_id}/tracks/{track_id}")
async def remove_from_playlist(playlist_id: int, track_id: int, request: Request):
    pid = get_request_profile_id(request)
    with _db_lock:
        conn = get_db()
        try:
            exists = conn.execute("SELECT id FROM playlists WHERE id = ? AND profile_id = ?", (playlist_id, pid)).fetchone()
            if not exists:
                raise HTTPException(status_code=404, detail="Playlist not found")
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                (playlist_id, track_id),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "removed"}


def _online_tracks_with_stats(pid: int = 1, online: Optional[dict[str, Path]] = None) -> list[dict]:
    if online is None:
        online = get_online_drives()
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT t.*,
                       COALESCE(SUM(p.completed), 0) AS plays,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       MAX(p.played_at) AS last_played_at
                FROM tracks t
                LEFT JOIN play_logs p ON p.track_id = t.id AND p.profile_id = ?
                GROUP BY t.id
                """,
                (pid,),
            ).fetchall()
        finally:
            conn.close()
    return [dict(r) for r in rows if is_file_available(r["drive"], r["rel_path"], online)]


@router.get("/api/music/albums")
async def get_music_albums(request: Request):
    tracks = _online_tracks_with_stats(get_request_profile_id(request), get_allowed_online_drives(request))
    albums: dict[str, dict] = {}
    for t in tracks:
        alb = (t.get("album") or "").strip() or "Unknown Album"
        key = alb.lower()
        if key not in albums:
            albums[key] = {
                "album": alb,
                "album_artist": (t.get("album_artist") or "").strip() or (t.get("artist") or "Unknown Artist"),
                "year": t.get("year"),
                "track_count": 0,
                "total_duration": 0.0,
                "cover_track_id": t["id"],
            }
        entry = albums[key]
        entry["track_count"] += 1
        entry["total_duration"] = round(entry["total_duration"] + float(t.get("duration") or 0.0), 2)
        if not entry["year"] and t.get("year"):
            entry["year"] = t.get("year")
    res = sorted(albums.values(), key=lambda x: x["album"].lower())
    return {"albums": res}


@router.get("/api/music/artists")
async def get_music_artists(request: Request):
    tracks = _online_tracks_with_stats(get_request_profile_id(request), get_allowed_online_drives(request))
    artists: dict[str, dict] = {}
    artist_albums: dict[str, set[str]] = {}
    for t in tracks:
        art = (t.get("artist") or "").strip() or "Unknown Artist"
        key = art.lower()
        if key not in artists:
            artists[key] = {
                "artist": art,
                "track_count": 0,
                "album_count": 0,
                "cover_track_id": t["id"],
            }
            artist_albums[key] = set()
        artists[key]["track_count"] += 1
        alb = ((t.get("album") or "").strip() or "Unknown Album").lower()
        artist_albums[key].add(alb)
    for key, entry in artists.items():
        entry["album_count"] = len(artist_albums[key])
    res = sorted(artists.values(), key=lambda x: x["artist"].lower())
    return {"artists": res}


@router.get("/api/music/genres")
async def get_music_genres(request: Request):
    tracks = _online_tracks_with_stats(get_request_profile_id(request), get_allowed_online_drives(request))
    genres: dict[str, dict] = {}
    for t in tracks:
        gen = (t.get("genre") or "").strip() or "Unknown Genre"
        key = gen.lower()
        if key not in genres:
            genres[key] = {
                "genre": gen,
                "track_count": 0,
                "cover_track_id": t["id"],
            }
        genres[key]["track_count"] += 1
    res = sorted(genres.values(), key=lambda x: x["genre"].lower())
    return {"genres": res}


_SMART_PLAYLIST_DEFS = [
    ("most_played", "Most Played", "Top 50 tracks by all-time play count"),
    ("heavy_rotation", "Heavy Rotation", "Top 30 tracks played in the last 30 days"),
    ("recently_added", "Recently Added", "Latest 50 indexed tracks"),
    ("forgotten_favorites", "Forgotten Favorites", "Played 3+ times, not played in the last 30 days"),
    ("never_played", "Never Played", "Library tracks with 0 plays"),
]


def _build_smart_playlist_tracks(slug: str, pid: int = 1, online: Optional[dict[str, Path]] = None) -> list[dict]:
    tracks = _online_tracks_with_stats(pid, online)
    cutoff_30d = (datetime.now() - timedelta(days=30)).strftime("%Y-%m-%d %H:%M:%S")
    if slug == "most_played":
        filtered = [t for t in tracks if int(t.get("plays") or 0) > 0]
        filtered.sort(key=lambda t: (int(t.get("plays") or 0), int(t.get("seconds_listened") or 0)), reverse=True)
        return filtered[:50]
    if slug == "heavy_rotation":
        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute(
                    """
                    SELECT track_id, COALESCE(SUM(completed), 0) AS recent_plays, COALESCE(SUM(seconds_listened), 0) AS recent_sec
                    FROM play_logs
                    WHERE profile_id = ? AND played_at >= ?
                    GROUP BY track_id
                    ORDER BY recent_plays DESC, recent_sec DESC
                    """,
                    (pid, cutoff_30d),
                ).fetchall()
            finally:
                conn.close()
        by_id = {t["id"]: t for t in tracks}
        out = []
        for r in rows:
            tr = by_id.get(r["track_id"])
            if tr and (int(r["recent_plays"] or 0) > 0 or int(r["recent_sec"] or 0) > 0):
                item = dict(tr)
                item["recent_plays"] = int(r["recent_plays"] or 0)
                out.append(item)
            if len(out) >= 30:
                break
        return out
    if slug == "recently_added":
        tracks.sort(key=lambda t: (str(t.get("added_at") or ""), int(t.get("id") or 0)), reverse=True)
        return tracks[:50]
    if slug == "forgotten_favorites":
        filtered = [
            t
            for t in tracks
            if int(t.get("plays") or 0) >= 3 and (t.get("last_played_at") or "") < cutoff_30d
        ]
        filtered.sort(key=lambda t: (int(t.get("plays") or 0), str(t.get("last_played_at") or "")), reverse=True)
        return filtered[:50]
    if slug == "never_played":
        filtered = [t for t in tracks if int(t.get("plays") or 0) == 0]
        filtered.sort(key=lambda t: str(t.get("title") or "").lower())
        return filtered
    raise HTTPException(status_code=404, detail="Smart playlist not found")


@router.get("/api/music/smart-playlists")
async def get_smart_playlists(request: Request):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    out = []
    for slug, name, desc in _SMART_PLAYLIST_DEFS:
        tr = _build_smart_playlist_tracks(slug, pid, online)
        out.append(
            {
                "slug": slug,
                "name": name,
                "description": desc,
                "track_count": len(tr),
                "cover_track_id": tr[0]["id"] if tr else None,
            }
        )
    return {"smart_playlists": out}


@router.get("/api/music/smart-playlists/{slug}")
async def get_smart_playlist_detail(slug: str, request: Request):
    pid = get_request_profile_id(request)
    online = get_allowed_online_drives(request)
    meta = next(((s, n, d) for s, n, d in _SMART_PLAYLIST_DEFS if s == slug), None)
    if not meta:
        raise HTTPException(status_code=404, detail="Smart playlist not found")
    tr = _build_smart_playlist_tracks(slug, pid, online)
    return {
        "slug": meta[0],
        "name": meta[1],
        "description": meta[2],
        "tracks": tr,
    }


@router.get("/api/music/reports")
async def get_music_reports(
    request: Request,
    period: str = Query("monthly"),
    year: Optional[int] = Query(None),
    month: Optional[int] = Query(None),
):
    pid = get_request_profile_id(request)
    now = datetime.now()
    y = year if year is not None else now.year
    m = month if month is not None else now.month
    if period not in {"monthly", "yearly"}:
        raise HTTPException(status_code=400, detail="period must be monthly or yearly")
    if m < 1 or m > 12:
        raise HTTPException(status_code=400, detail="month must be 1..12")

    prefix = f"{y:04d}-{m:02d}" if period == "monthly" else f"{y:04d}"

    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT p.track_id, p.played_at, p.seconds_listened, p.completed,
                       COALESCE(NULLIF(p.title, ''), t.title, 'Unknown Track') AS title,
                       COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(NULLIF(t.genre, ''), 'Unknown Genre') AS genre,
                       t.album AS album
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                WHERE p.profile_id = ? AND p.played_at LIKE ?
                """,
                (pid, f"{prefix}%"),
            ).fetchall()
        finally:
            conn.close()

    total_plays = 0
    total_listen_seconds = 0
    unique_tracks: set[int] = set()
    unique_artists: set[str] = set()
    active_days: set[str] = set()
    hour_sec: dict[int, int] = {}

    tracks_agg: dict[int, dict] = {}
    artists_agg: dict[str, dict] = {}
    genres_agg: dict[str, dict] = {}
    bucket_agg: dict[str, dict] = {}

    for r in rows:
        sec = int(r["seconds_listened"] or 0)
        comp = int(r["completed"] or 0)
        total_plays += comp
        total_listen_seconds += sec

        tid = int(r["track_id"] or 0)
        art = str(r["artist"] or "Unknown Artist")
        gen = str(r["genre"] or "Unknown Genre")
        played_at = str(r["played_at"] or "")

        if tid > 0:
            unique_tracks.add(tid)
            if tid not in tracks_agg:
                tracks_agg[tid] = {
                    "track_id": tid,
                    "title": r["title"],
                    "artist": art,
                    "album": r["album"] or "",
                    "plays": 0,
                    "seconds_listened": 0,
                }
            tracks_agg[tid]["plays"] += comp
            tracks_agg[tid]["seconds_listened"] += sec

        if art:
            unique_artists.add(art)
            if art not in artists_agg:
                artists_agg[art] = {"artist": art, "plays": 0, "seconds_listened": 0}
            artists_agg[art]["plays"] += comp
            artists_agg[art]["seconds_listened"] += sec

        if gen not in genres_agg:
            genres_agg[gen] = {"genre": gen, "plays": 0, "seconds_listened": 0}
        genres_agg[gen]["plays"] += comp
        genres_agg[gen]["seconds_listened"] += sec

        if len(played_at) >= 10:
            day_str = played_at[:10]
            active_days.add(day_str)
            bucket_key = day_str if period == "monthly" else played_at[:7]
            if bucket_key not in bucket_agg:
                bucket_agg[bucket_key] = {"label": bucket_key, "plays": 0, "seconds_listened": 0}
            bucket_agg[bucket_key]["plays"] += comp
            bucket_agg[bucket_key]["seconds_listened"] += sec
        if len(played_at) >= 13:
            try:
                hr = int(played_at[11:13])
                hour_sec[hr] = hour_sec.get(hr, 0) + (sec if sec > 0 else comp)
            except ValueError:
                pass

    peak_hour = max(hour_sec.items(), key=lambda kv: kv[1])[0] if hour_sec else None
    top_tracks = sorted(tracks_agg.values(), key=lambda x: (x["plays"], x["seconds_listened"]), reverse=True)[:10]
    top_artists = sorted(artists_agg.values(), key=lambda x: (x["seconds_listened"], x["plays"]), reverse=True)[:10]
    top_genres = sorted(genres_agg.values(), key=lambda x: (x["seconds_listened"], x["plays"]), reverse=True)[:8]
    breakdown = sorted(bucket_agg.values(), key=lambda x: x["label"])

    resp = {
        "period": period,
        "year": y,
        "month": m if period == "monthly" else None,
        "total_plays": total_plays,
        "total_listen_seconds": total_listen_seconds,
        "unique_tracks": len(unique_tracks),
        "unique_artists": len(unique_artists),
        "active_days": len(active_days),
        "peak_hour": peak_hour,
        "top_tracks": top_tracks,
        "top_artists": top_artists,
        "top_genres": top_genres,
    }
    if period == "monthly":
        resp["daily_breakdown"] = breakdown
    else:
        resp["monthly_breakdown"] = breakdown
    return resp
