import asyncio
import os
import re
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional

import mutagen
from fastapi import APIRouter, BackgroundTasks, HTTPException, Query
from fastapi.responses import FileResponse
from PIL import Image, ImageDraw
from pydantic import BaseModel

from backend.core.auth import resolve_safe_path
from backend.core.config import COVER_DIR
from backend.core.database import _db_lock, get_db
from backend.services.scanner import (
    append_play_journal,
    backup_music_stats_and_db,
    classify_file,
    dedupe_media_library,
    dedupe_music_library,
    get_backup_dirs,
    scan_all_music,
    track_dedupe_key,
    track_identity_key,
)

router = APIRouter()

LRC_LINE_RE = re.compile(r"\[(\d+):(\d+(?:\.\d+)?)\](.*)")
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
async def get_music_home(range: str = Query("7d", description="7d, 30d, or all")):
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
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs WHERE played_at LIKE ?",
                (f"{today_prefix}%",),
            ).fetchone()
            week_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs WHERE played_at >= ?",
                (week_cutoff,),
            ).fetchone()
            all_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs"
            ).fetchone()

            where_clause = "WHERE p.played_at >= ?" if range_cutoff else ""
            params = (range_cutoff,) if range_cutoff else ()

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
                LEFT JOIN play_logs p ON p.track_id = t.id
                GROUP BY t.id
                ORDER BY plays DESC, seconds_listened DESC
                LIMIT 5
                """
            ).fetchall()
            recent = conn.execute(
                """
                SELECT t.*, 0 AS plays, 0 AS seconds_listened
                FROM tracks t
                ORDER BY t.added_at DESC, t.id DESC
                LIMIT 9
                """
            ).fetchall()
        finally:
            conn.close()

    quick_picks = []
    seen_ids = set()
    for r in list(favs) + list(recent):
        if r["id"] not in seen_ids:
            seen_ids.add(r["id"])
            quick_picks.append(dict(r))
        if len(quick_picks) >= 9:
            break

    on_repeat = [dict(r) for r in on_repeat_rows]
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


@router.get("/api/music/library")
async def get_music_library(
    q: str = Query(""),
    limit: int = Query(60, ge=1, le=500),
    offset: int = Query(0, ge=0),
):
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT t.*, COALESCE(SUM(p.completed), 0) AS plays, COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened
                FROM tracks t
                LEFT JOIN play_logs p ON p.track_id = t.id
                GROUP BY t.id
                ORDER BY t.title COLLATE NOCASE ASC
                """
            ).fetchall()
        finally:
            conn.close()

    ql = q.strip().lower()
    tracks = [dict(r) for r in rows]
    if ql:
        tracks = [
            t
            for t in tracks
            if ql in t["title"].lower() or ql in t["artist"].lower() or ql in t["album"].lower()
        ]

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
    cover_path = COVER_DIR / f"{track_id}.webp"
    if cover_path.exists():
        return FileResponse(cover_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})

    fallback_path = COVER_DIR / "_fallback.webp"
    if not fallback_path.exists():
        img = Image.new("RGB", (300, 300), (24, 24, 27))
        draw = ImageDraw.Draw(img)
        draw.ellipse((95, 95, 205, 205), outline=(161, 161, 170), width=6)
        draw.ellipse((136, 136, 164, 164), fill=(161, 161, 170))
        img.save(fallback_path, format="WEBP", quality=85)
    return FileResponse(fallback_path, media_type="image/webp", headers={"Cache-Control": "public, max-age=604800"})


@router.get("/api/music/lyrics/{track_id}")
async def get_music_lyrics(track_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT drive, lrc_path FROM tracks WHERE id = ?", (track_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        return {"lines": []}

    if not row["lrc_path"]:
        try:
            tr = None
            with _db_lock:
                conn = get_db()
                tr = conn.execute("SELECT drive, rel_path FROM tracks WHERE id = ?", (track_id,)).fetchone()
                conn.close()
            if tr:
                _, apath = resolve_safe_path(tr["drive"], tr["rel_path"])
                mf = mutagen.File(apath)
                raw_lyr = ""
                if mf and mf.tags:
                    if "\xa9lyr" in mf.tags and mf.tags["\xa9lyr"]:
                        raw_lyr = str(mf.tags["\xa9lyr"][0])
                    else:
                        for k in mf.tags.keys():
                            if str(k).startswith("USLT"):
                                raw_lyr = str(mf.tags[k])
                                break
                if raw_lyr.strip():
                    return {
                        "lines": [
                            {"time": 0.0, "text": ln.strip()}
                            for ln in raw_lyr.splitlines()
                            if ln.strip()
                        ]
                    }
        except Exception:
            pass
        return {"lines": []}

    _, lrc_file = resolve_safe_path(row["drive"], row["lrc_path"])
    if not lrc_file.exists():
        return {"lines": []}

    lines = []
    try:
        text = lrc_file.read_text(encoding="utf-8", errors="ignore")
        if lrc_file.suffix.lower() == ".srt":
            cur_time = None
            buf = []
            for raw_line in text.splitlines():
                s = raw_line.strip()
                m = SRT_BLOCK_RE.match(s)
                if m:
                    if cur_time is not None and buf:
                        lines.append({"time": cur_time, "text": " ".join(buf)})
                    h, mn, sc, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
                    cur_time = round(h * 3600 + mn * 60 + sc + ms / 1000.0, 2)
                    buf = []
                elif s == "" and cur_time is not None:
                    if buf:
                        lines.append({"time": cur_time, "text": " ".join(buf)})
                    cur_time = None
                    buf = []
                elif cur_time is not None and not s.isdigit():
                    buf.append(s)
            if cur_time is not None and buf:
                lines.append({"time": cur_time, "text": " ".join(buf)})
        else:
            for raw_line in text.splitlines():
                m = LRC_LINE_RE.match(raw_line.strip())
                if m:
                    mins = int(m.group(1))
                    secs = float(m.group(2))
                    lyric_text = m.group(3).strip()
                    if lyric_text:
                        lines.append({"time": round(mins * 60 + secs, 2), "text": lyric_text})
        lines.sort(key=lambda x: x["time"])
    except OSError:
        pass
    return {"lines": lines}


@router.post("/api/music/heartbeat")
async def record_music_heartbeat(payload: HeartbeatRequest, background_tasks: BackgroundTasks):
    if payload.seconds_delta < 0 or payload.seconds_delta > 120:
        raise HTTPException(status_code=400, detail="Invalid seconds_delta")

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
                "INSERT INTO play_logs (track_id, seconds_listened, completed, played_at, track_key, title, artist) VALUES (?, ?, ?, ?, ?, ?, ?)",
                (payload.track_id, payload.seconds_delta, 1 if payload.completed else 0, now_str, tkey, ttitle, tartist),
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
async def get_track_stats(track_id: int):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT COALESCE(SUM(completed), 0) AS plays, COALESCE(SUM(seconds_listened), 0) AS seconds_listened FROM play_logs WHERE track_id = ?",
                (track_id,),
            ).fetchone()
        finally:
            conn.close()
    return {"track_id": track_id, "plays": row["plays"], "seconds_listened": row["seconds_listened"]}


@router.get("/api/playlists")
async def list_playlists():
    with _db_lock:
        conn = get_db()
        try:
            pls = conn.execute("SELECT * FROM playlists ORDER BY id DESC").fetchall()
            result = []
            for p in pls:
                tracks = conn.execute(
                    """
                    SELECT t.* FROM tracks t
                    JOIN playlist_tracks pt ON pt.track_id = t.id
                    WHERE pt.playlist_id = ?
                    ORDER BY pt.position ASC, pt.id ASC
                    """,
                    (p["id"],),
                ).fetchall()
                d = dict(p)
                d["tracks"] = [dict(t) for t in tracks]
                d["track_count"] = len(d["tracks"])
                result.append(d)
        finally:
            conn.close()
    return {"playlists": result}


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
async def create_playlist(payload: PlaylistCreateRequest):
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
                "SELECT id FROM playlists WHERE LOWER(TRIM(name)) = LOWER(TRIM(?))",
                (name,),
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
                cur = conn.execute("INSERT INTO playlists (name, created_at) VALUES (?, ?)", (name, now_str))
                pl_id = cur.lastrowid
                existing_tids = set()
                next_pos = 0

            added = 0
            for tid in track_ids:
                if tid not in existing_tids:
                    conn.execute(
                        "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, ?)",
                        (pl_id, tid, next_pos),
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
    res_m = await asyncio.to_thread(dedupe_music_library, True)
    res_p = await asyncio.to_thread(dedupe_media_library, True)
    return {"music": res_m, "media": res_p}


@router.post("/api/playlists/{playlist_id}/add")
async def add_to_playlist(playlist_id: int, payload: PlaylistAddRequest):
    with _db_lock:
        conn = get_db()
        try:
            exists = conn.execute("SELECT id FROM playlists WHERE id = ?", (playlist_id,)).fetchone()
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
                "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, ?)",
                (playlist_id, payload.track_id, pos_row["next_pos"]),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "added"}


@router.delete("/api/playlists/{playlist_id}")
async def delete_playlist(playlist_id: int):
    with _db_lock:
        conn = get_db()
        try:
            conn.execute("DELETE FROM playlist_tracks WHERE playlist_id = ?", (playlist_id,))
            cur = conn.execute("DELETE FROM playlists WHERE id = ?", (playlist_id,))
            conn.commit()
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Playlist not found")
        finally:
            conn.close()
    return {"status": "deleted", "id": playlist_id}


@router.post("/api/playlists/delete")
async def delete_playlists_batch(payload: BatchIdsRequest):
    with _db_lock:
        conn = get_db()
        try:
            deleted = 0
            for pid in payload.ids:
                conn.execute("DELETE FROM playlist_tracks WHERE playlist_id = ?", (pid,))
                cur = conn.execute("DELETE FROM playlists WHERE id = ?", (pid,))
                deleted += cur.rowcount
            conn.commit()
        finally:
            conn.close()
    return {"status": "deleted", "deleted_count": deleted}


@router.delete("/api/playlists/{playlist_id}/tracks/{track_id}")
async def remove_from_playlist(playlist_id: int, track_id: int):
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                (playlist_id, track_id),
            )
            conn.commit()
        finally:
            conn.close()
    return {"status": "removed"}
