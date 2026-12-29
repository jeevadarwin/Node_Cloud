import json
import math
import os
import shutil
import sqlite3
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional

from fastapi import HTTPException
from fastapi.responses import JSONResponse

import backend.core.config as cfg_mod
from backend.core.config import BOOK_COVER_DIR, COVER_DIR, DRIVES, VIDEO_THUMB_DIR
from backend.core.database import _db_lock, get_db, sql_path_prefix_clause
from backend.services.scanner import (
    classify_file,
    index_audio_file,
    index_media_file,
    index_single_video,
    is_in_music_folder,
)
from books import BOOK_EXTS, index_book_file

TRASH_FOLDER_NAME = ".nodecloud_trash"
TRASH_RETENTION_DAYS = 30


def _dir_size_bytes(target: Path) -> int:
    if target.is_file():
        try:
            return target.stat().st_size
        except OSError:
            return 0
    total = 0
    for dp, _, fns in os.walk(target, followlinks=False):
        for fn in fns:
            try:
                total += (Path(dp) / fn).stat().st_size
            except OSError:
                pass
    return total


def _capture_metadata_snapshot(
    conn: sqlite3.Connection,
    drive: str,
    rel_path: str,
    is_dir: bool,
) -> dict:
    """Capture full library rows + playlist/chapter links before deleting active records."""
    if is_dir:
        rel_clause, rel_params = sql_path_prefix_clause("rel_path", rel_path)
        book_clause, book_params = sql_path_prefix_clause("file_path", rel_path)
        media_rows = [
            dict(r)
            for r in conn.execute(
                f"SELECT * FROM media WHERE drive = ? AND {rel_clause}",
                (drive, *rel_params),
            ).fetchall()
        ]
        track_rows = [
            dict(r)
            for r in conn.execute(
                f"SELECT * FROM tracks WHERE drive = ? AND {rel_clause}",
                (drive, *rel_params),
            ).fetchall()
        ]
        video_rows = [
            dict(r)
            for r in conn.execute(
                f"SELECT * FROM videos WHERE drive = ? AND {rel_clause}",
                (drive, *rel_params),
            ).fetchall()
        ]
        book_rows = [
            dict(r)
            for r in conn.execute(
                f"SELECT * FROM books WHERE drive = ? AND {book_clause}",
                (drive, *book_params),
            ).fetchall()
        ]
    else:
        media_rows = [
            dict(r)
            for r in conn.execute(
                "SELECT * FROM media WHERE drive = ? AND rel_path = ?",
                (drive, rel_path),
            ).fetchall()
        ]
        track_rows = [
            dict(r)
            for r in conn.execute(
                "SELECT * FROM tracks WHERE drive = ? AND rel_path = ?",
                (drive, rel_path),
            ).fetchall()
        ]
        video_rows = [
            dict(r)
            for r in conn.execute(
                "SELECT * FROM videos WHERE drive = ? AND rel_path = ?",
                (drive, rel_path),
            ).fetchall()
        ]
        book_rows = [
            dict(r)
            for r in conn.execute(
                "SELECT * FROM books WHERE drive = ? AND file_path = ?",
                (drive, rel_path),
            ).fetchall()
        ]

    playlist_tracks: list[dict] = []
    if track_rows:
        t_ids = [int(t["id"]) for t in track_rows]
        placeholders = ",".join("?" for _ in t_ids)
        playlist_tracks = [
            dict(r)
            for r in conn.execute(
                f"SELECT playlist_id, track_id, position FROM playlist_tracks WHERE track_id IN ({placeholders})",
                tuple(t_ids),
            ).fetchall()
        ]

    book_chapters: list[dict] = []
    if book_rows:
        b_ids = [int(b["id"]) for b in book_rows]
        placeholders = ",".join("?" for _ in b_ids)
        book_chapters = [
            dict(r)
            for r in conn.execute(
                f"SELECT * FROM book_chapters WHERE book_id IN ({placeholders}) ORDER BY chapter_index ASC",
                tuple(b_ids),
            ).fetchall()
        ]

    photo_album_items: list[dict] = []
    if media_rows:
        m_ids = [int(m["id"]) for m in media_rows]
        placeholders = ",".join("?" for _ in m_ids)
        photo_album_items = [
            dict(r)
            for r in conn.execute(
                f"SELECT album_id, media_id, added_at FROM photo_album_items WHERE media_id IN ({placeholders})",
                tuple(m_ids),
            ).fetchall()
        ]

    return {
        "is_dir": is_dir,
        "original_rel_path": rel_path,
        "media": media_rows,
        "photo_album_items": photo_album_items,
        "tracks": track_rows,
        "playlist_tracks": playlist_tracks,
        "videos": video_rows,
        "books": book_rows,
        "book_chapters": book_chapters,
    }


def _remove_active_db_records(conn: sqlite3.Connection, drive: str, rel_path: str, is_dir: bool) -> None:
    """Remove active library rows during soft-trash while preserving cached thumbs/covers for restore."""
    if is_dir:
        rel_clause, rel_params = sql_path_prefix_clause("rel_path", rel_path)
        book_clause, book_params = sql_path_prefix_clause("file_path", rel_path)
        m_rows = conn.execute(
            f"SELECT id FROM media WHERE drive = ? AND {rel_clause}",
            (drive, *rel_params),
        ).fetchall()
        for mr in m_rows:
            conn.execute("DELETE FROM photo_album_items WHERE media_id = ?", (mr["id"],))
            conn.execute("UPDATE photo_albums SET cover_media_id = NULL WHERE cover_media_id = ?", (mr["id"],))
        conn.execute(
            f"DELETE FROM media WHERE drive = ? AND {rel_clause}",
            (drive, *rel_params),
        )
        t_rows = conn.execute(
            f"SELECT id FROM tracks WHERE drive = ? AND {rel_clause}",
            (drive, *rel_params),
        ).fetchall()
        for tr in t_rows:
            conn.execute("DELETE FROM playlist_tracks WHERE track_id = ?", (tr["id"],))
            conn.execute("DELETE FROM tracks WHERE id = ?", (tr["id"],))

        conn.execute(
            f"DELETE FROM videos WHERE drive = ? AND {rel_clause}",
            (drive, *rel_params),
        )
        b_rows = conn.execute(
            f"SELECT id FROM books WHERE drive = ? AND {book_clause}",
            (drive, *book_params),
        ).fetchall()
        for br in b_rows:
            conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (br["id"],))
            conn.execute("DELETE FROM books WHERE id = ?", (br["id"],))
    else:
        m_rows = conn.execute(
            "SELECT id FROM media WHERE drive = ? AND rel_path = ?",
            (drive, rel_path),
        ).fetchall()
        for mr in m_rows:
            conn.execute("DELETE FROM photo_album_items WHERE media_id = ?", (mr["id"],))
            conn.execute("UPDATE photo_albums SET cover_media_id = NULL WHERE cover_media_id = ?", (mr["id"],))
        conn.execute("DELETE FROM media WHERE drive = ? AND rel_path = ?", (drive, rel_path))
        t_rows = conn.execute(
            "SELECT id FROM tracks WHERE drive = ? AND rel_path = ?",
            (drive, rel_path),
        ).fetchall()
        for tr in t_rows:
            conn.execute("DELETE FROM playlist_tracks WHERE track_id = ?", (tr["id"],))
            conn.execute("DELETE FROM tracks WHERE id = ?", (tr["id"],))

        conn.execute("DELETE FROM videos WHERE drive = ? AND rel_path = ?", (drive, rel_path))
        b_rows = conn.execute(
            "SELECT id FROM books WHERE drive = ? AND file_path = ?",
            (drive, rel_path),
        ).fetchall()
        for br in b_rows:
            conn.execute("DELETE FROM book_chapters WHERE book_id = ?", (br["id"],))
            conn.execute("DELETE FROM books WHERE id = ?", (br["id"],))


def _resolve_trash_file(root: Path, trash_path: str) -> Path:
    tp = Path(trash_path)
    if tp.is_absolute():
        return tp.resolve()
    return (root / tp).resolve()


def _try_delete_physical_trash_file(drive: str, trash_path: str) -> tuple[str, Optional[str]]:
    """
    Attempt physical deletion of a trashed file/folder BEFORE any DB row removal.
    Returns ('deleted', None), ('offline', None), or ('failed', error_str).
    """
    raw_root = DRIVES.get(drive)
    if not raw_root:
        return "offline", None
    root = Path(raw_root)
    if not root.exists():
        return "offline", None
    tp = _resolve_trash_file(root.resolve(), trash_path)
    if not tp.exists():
        return "deleted", None
    try:
        if tp.is_dir():
            shutil.rmtree(tp)
        else:
            tp.unlink()
    except OSError as exc:
        return "failed", str(exc)
    return "deleted", None


def _cleanup_cached_assets_from_snapshot(meta_raw: Optional[str]) -> None:
    if not meta_raw:
        return
    try:
        snap = json.loads(meta_raw)
    except Exception:
        return
    cdir = COVER_DIR if COVER_DIR != cfg_mod.COVER_DIR else cfg_mod.get_cache_covers_dir()
    vdir = VIDEO_THUMB_DIR if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR else cfg_mod.get_cache_thumbnails_dir()
    bdir = BOOK_COVER_DIR if BOOK_COVER_DIR != cfg_mod.BOOK_COVER_DIR else cfg_mod.get_cache_books_dir()
    for tr in snap.get("tracks") or []:
        tid = tr.get("id")
        if tid is not None:
            (cdir / f"{tid}.webp").unlink(missing_ok=True)
            (COVER_DIR / f"{tid}.webp").unlink(missing_ok=True)
    for vr in snap.get("videos") or []:
        vid = vr.get("id")
        if vid is not None:
            (vdir / f"{vid}.jpg").unlink(missing_ok=True)
            (VIDEO_THUMB_DIR / f"{vid}.jpg").unlink(missing_ok=True)
    for br in snap.get("books") or []:
        bid = br.get("id")
        if bid is not None:
            (bdir / f"{bid}.webp").unlink(missing_ok=True)
            (BOOK_COVER_DIR / f"{bid}.webp").unlink(missing_ok=True)


def _days_remaining(expires_at: str) -> int:
    try:
        exp = datetime.strptime(expires_at[:19], "%Y-%m-%d %H:%M:%S")
        delta_sec = (exp - datetime.now()).total_seconds()
        return max(0, math.ceil(delta_sec / 86400.0))
    except Exception:
        return 0


def move_to_trash(
    drive: str,
    target: Path,
    root: Path,
    item_type: Optional[str] = None,
    profile_id: int = 1,
) -> dict:
    """Atomically move a file or folder into <drive_root>/.nodecloud_trash with a lossless metadata snapshot."""
    target = target.resolve()
    root = root.resolve()
    if target == root:
        raise HTTPException(status_code=403, detail="Cannot trash drive root")
    if not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")
    if not target.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Access denied")

    rel_path = target.relative_to(root).as_posix()
    if rel_path == TRASH_FOLDER_NAME or rel_path.startswith(f"{TRASH_FOLDER_NAME}/"):
        raise HTTPException(status_code=400, detail="Item is already inside the Recycle Bin")

    is_dir = target.is_dir()
    resolved_type = item_type or ("folder" if is_dir else classify_file(target))
    size_bytes = _dir_size_bytes(target)

    trash_dir = (root / TRASH_FOLDER_NAME).resolve()
    trash_dir.mkdir(parents=True, exist_ok=True)
    trash_name = f"{uuid.uuid4().hex}_{target.name}"
    trash_dest = (trash_dir / trash_name).resolve()
    trash_rel = f"{TRASH_FOLDER_NAME}/{trash_name}"

    now = datetime.now()
    deleted_at = now.strftime("%Y-%m-%d %H:%M:%S")
    expires_at = (now + timedelta(days=TRASH_RETENTION_DAYS)).strftime("%Y-%m-%d %H:%M:%S")

    try:
        shutil.move(str(target), str(trash_dest))
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to move item to Recycle Bin: {exc}")

    try:
        with _db_lock:
            conn = get_db()
            try:
                snapshot = _capture_metadata_snapshot(conn, drive, rel_path, is_dir=is_dir)
                metadata_json = json.dumps(snapshot, ensure_ascii=False)
                _remove_active_db_records(conn, drive, rel_path, is_dir=is_dir)
                cur = conn.execute(
                    """
                    INSERT INTO trash_items (profile_id, original_drive, original_rel_path, trash_path, item_type, size_bytes, deleted_at, expires_at, status, metadata_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?)
                    """,
                    (int(profile_id or 1), drive, rel_path, trash_rel, resolved_type, size_bytes, deleted_at, expires_at, metadata_json),
                )
                trash_id = cur.lastrowid
                conn.commit()
            finally:
                conn.close()
    except Exception as exc:
        # Roll back disk move if DB transaction failed
        try:
            shutil.move(str(trash_dest), str(target))
        except OSError:
            pass
        raise HTTPException(status_code=500, detail=f"Recycle Bin database error: {exc}")

    return {
        "id": trash_id,
        "original_drive": drive,
        "original_rel_path": rel_path,
        "trash_path": trash_rel,
        "item_type": resolved_type,
        "size_bytes": size_bytes,
        "deleted_at": deleted_at,
        "expires_at": expires_at,
        "days_remaining": TRASH_RETENTION_DAYS,
    }


def list_trash_items(profile_id: int = 1, is_owner: bool = True) -> list[dict]:
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT * FROM trash_items WHERE status = 'active' ORDER BY deleted_at DESC, id DESC"
            ).fetchall()
        finally:
            conn.close()

    items = []
    for r in rows:
        d = dict(r)
        d["filename"] = Path(d["original_rel_path"]).name
        d["days_remaining"] = _days_remaining(d["expires_at"])
        items.append(d)
    return items


def _reindex_restored_file(drive: str, root: Path, fpath: Path) -> None:
    if not fpath.is_file():
        return
    rel = fpath.relative_to(root).as_posix()
    ext = fpath.suffix.lower()
    ftype = classify_file(fpath)

    if ext in BOOK_EXTS and rel.lower().startswith("books/"):
        bdir = BOOK_COVER_DIR if BOOK_COVER_DIR != cfg_mod.BOOK_COVER_DIR else cfg_mod.get_cache_books_dir()
        index_book_file(drive, root, fpath, bdir, get_db, _db_lock)

    is_music_mp4 = is_in_music_folder(fpath, root) and ext in {".mp4", ".m4v", ".webm"}
    if ftype == "audio" or is_music_mp4:
        index_audio_file(drive, root, fpath)

    if ftype in ("image", "video") and not is_music_mp4:
        index_media_file(drive, root, fpath)

    if ftype == "video" and rel.lower().startswith("media/"):
        index_single_video(drive, root, fpath)


def _rewrite_restored_rel(path_val: str, orig_rel: str, restored_rel: str) -> str:
    norm = (path_val or "").replace("\\", "/").strip("/")
    if norm == orig_rel:
        return restored_rel
    if norm.startswith(f"{orig_rel}/"):
        return restored_rel + norm[len(orig_rel):]
    return norm


def _restore_snapshot_in_tx(
    conn: sqlite3.Connection,
    snap: dict,
    drive: str,
    root: Path,
    orig_rel: str,
    restored_rel: str,
) -> bool:
    """Re-insert saved library metadata rows atomically inside conn's transaction."""
    any_restored = False

    # 1. Media (photos & gallery videos)
    media_id_map: dict[int, int] = {}
    for m in snap.get("media") or []:
        new_rel = _rewrite_restored_rel(m.get("rel_path", ""), orig_rel, restored_rel)
        new_fname = Path(new_rel).name
        orig_id = m.get("id")
        id_free = orig_id is not None and conn.execute("SELECT 1 FROM media WHERE id = ?", (orig_id,)).fetchone() is None
        if id_free:
            conn.execute(
                """
                INSERT INTO media (id, drive, rel_path, filename, media_type, taken_at, width, height, file_size, hash, latitude, longitude, is_favorite, is_archived, camera_model, exif_json, dhash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    orig_id, drive, new_rel, new_fname,
                    m.get("media_type", "image"), m.get("taken_at", ""),
                    m.get("width", 0), m.get("height", 0), m.get("file_size", 0),
                    m.get("hash", ""), m.get("latitude"), m.get("longitude"),
                    m.get("is_favorite", 0), m.get("is_archived", 0),
                    m.get("camera_model", ""), m.get("exif_json", ""), m.get("dhash", ""),
                ),
            )
            media_id_map[int(orig_id)] = int(orig_id)
        else:
            cur = conn.execute(
                """
                INSERT OR REPLACE INTO media (drive, rel_path, filename, media_type, taken_at, width, height, file_size, hash, latitude, longitude, is_favorite, is_archived, camera_model, exif_json, dhash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    drive, new_rel, new_fname,
                    m.get("media_type", "image"), m.get("taken_at", ""),
                    m.get("width", 0), m.get("height", 0), m.get("file_size", 0),
                    m.get("hash", ""), m.get("latitude"), m.get("longitude"),
                    m.get("is_favorite", 0), m.get("is_archived", 0),
                    m.get("camera_model", ""), m.get("exif_json", ""), m.get("dhash", ""),
                ),
            )
            if orig_id is not None and cur.lastrowid:
                media_id_map[int(orig_id)] = int(cur.lastrowid)
        any_restored = True

    for ai in snap.get("photo_album_items") or []:
        old_mid = ai.get("media_id")
        new_mid = media_id_map.get(int(old_mid)) if old_mid is not None else None
        alb_id = ai.get("album_id")
        if new_mid is None or alb_id is None:
            continue
        if conn.execute("SELECT 1 FROM photo_albums WHERE id = ?", (alb_id,)).fetchone():
            conn.execute(
                "INSERT OR IGNORE INTO photo_album_items (album_id, media_id, added_at) VALUES (?, ?, ?)",
                (alb_id, new_mid, ai.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S"))),
            )

    # 2. Music tracks + playlist memberships
    track_id_map: dict[int, int] = {}
    track_uid_map: dict[str, int] = {}
    track_hash_map: dict[str, int] = {}
    for t in snap.get("tracks") or []:
        new_rel = _rewrite_restored_rel(t.get("rel_path", ""), orig_rel, restored_rel)
        new_fname = Path(new_rel).name
        orig_id = t.get("id")
        t_uid = t.get("track_uid") or ""
        t_hash = t.get("file_hash") or ""
        id_free = orig_id is not None and conn.execute("SELECT 1 FROM tracks WHERE id = ?", (orig_id,)).fetchone() is None
        if id_free:
            conn.execute(
                """
                INSERT INTO tracks (id, drive, rel_path, filename, title, artist, album, duration, file_size, has_cover, lrc_path, added_at, track_uid, file_hash, genre, album_artist, year, track_number, replay_gain_db, lyrics_offset_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    orig_id, drive, new_rel, new_fname,
                    t.get("title", Path(new_fname).stem),
                    t.get("artist", "Unknown Artist"),
                    t.get("album", "Unknown Album"),
                    t.get("duration", 0), t.get("file_size", 0),
                    t.get("has_cover", 0), t.get("lrc_path", ""),
                    t.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                    t_uid, t_hash, t.get("genre", ""), t.get("album_artist", ""),
                    t.get("year"), t.get("track_number"), t.get("replay_gain_db"),
                    t.get("lyrics_offset_ms", 0),
                ),
            )
            new_tid_val = int(orig_id)
        else:
            cur = conn.execute(
                """
                INSERT OR REPLACE INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, has_cover, lrc_path, added_at, track_uid, file_hash, genre, album_artist, year, track_number, replay_gain_db, lyrics_offset_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    drive, new_rel, new_fname,
                    t.get("title", Path(new_fname).stem),
                    t.get("artist", "Unknown Artist"),
                    t.get("album", "Unknown Album"),
                    t.get("duration", 0), t.get("file_size", 0),
                    t.get("has_cover", 0), t.get("lrc_path", ""),
                    t.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                    t_uid, t_hash, t.get("genre", ""), t.get("album_artist", ""),
                    t.get("year"), t.get("track_number"), t.get("replay_gain_db"),
                    t.get("lyrics_offset_ms", 0),
                ),
            )
            new_tid_val = int(cur.lastrowid) if cur.lastrowid else 0
        if orig_id is not None and new_tid_val:
            track_id_map[int(orig_id)] = new_tid_val
        if t_uid and new_tid_val:
            track_uid_map[t_uid] = new_tid_val
        if t_hash and new_tid_val:
            track_hash_map[t_hash] = new_tid_val
        any_restored = True

    for pt in snap.get("playlist_tracks") or []:
        pl_id = pt.get("playlist_id")
        old_tid = pt.get("track_id")
        if pl_id is None:
            continue
        new_tid = (
            (track_id_map.get(int(old_tid)) if old_tid is not None else None)
            or (track_uid_map.get(pt.get("track_uid") or ""))
            or (track_hash_map.get(pt.get("file_hash") or ""))
        )
        if not new_tid:
            continue
        pl_exists = conn.execute("SELECT 1 FROM playlists WHERE id = ?", (pl_id,)).fetchone()
        if not pl_exists:
            continue
        dup = conn.execute(
            "SELECT 1 FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
            (pl_id, new_tid),
        ).fetchone()
        if not dup:
            conn.execute(
                """
                INSERT INTO playlist_tracks (playlist_id, track_id, position, track_uid, file_hash, fallback_title, fallback_artist)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    pl_id, new_tid, pt.get("position", 0),
                    pt.get("track_uid", ""), pt.get("file_hash", ""),
                    pt.get("fallback_title", ""), pt.get("fallback_artist", ""),
                ),
            )

    # 3. Videos (Media)
    for v in snap.get("videos") or []:
        new_rel = _rewrite_restored_rel(v.get("rel_path", ""), orig_rel, restored_rel)
        new_abs = str((root / new_rel).resolve())
        orig_id = v.get("id")
        id_free = orig_id is not None and conn.execute("SELECT 1 FROM videos WHERE id = ?", (orig_id,)).fetchone() is None
        title = Path(new_rel).stem if new_rel != orig_rel else v.get("title", Path(new_rel).stem)
        if id_free:
            conn.execute(
                """
                INSERT INTO videos (id, drive, rel_path, title, file_path, folder_category, size_bytes, duration, resolution, codec, thumbnail_path, added_at, last_played_at, resume_position_seconds, is_completed, watch_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    orig_id, drive, new_rel, title, new_abs,
                    v.get("folder_category", "Media"), v.get("size_bytes", 0),
                    v.get("duration", 0), v.get("resolution", ""), v.get("codec", ""),
                    v.get("thumbnail_path", ""),
                    v.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                    v.get("last_played_at", ""), v.get("resume_position_seconds", 0),
                    v.get("is_completed", 0), v.get("watch_count", 0),
                ),
            )
        else:
            conn.execute(
                """
                INSERT OR REPLACE INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, duration, resolution, codec, thumbnail_path, added_at, last_played_at, resume_position_seconds, is_completed, watch_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    drive, new_rel, title, new_abs,
                    v.get("folder_category", "Media"), v.get("size_bytes", 0),
                    v.get("duration", 0), v.get("resolution", ""), v.get("codec", ""),
                    v.get("thumbnail_path", ""),
                    v.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                    v.get("last_played_at", ""), v.get("resume_position_seconds", 0),
                    v.get("is_completed", 0), v.get("watch_count", 0),
                ),
            )
        any_restored = True

    # 4. Books + chapters/reading progress
    book_id_map: dict[int, int] = {}
    for b in snap.get("books") or []:
        new_rel = _rewrite_restored_rel(b.get("file_path", ""), orig_rel, restored_rel)
        orig_id = b.get("id")
        id_free = orig_id is not None and conn.execute("SELECT 1 FROM books WHERE id = ?", (orig_id,)).fetchone() is None
        if id_free:
            conn.execute(
                """
                INSERT INTO books (id, title, author, drive, file_path, format, cover_path, chapter_count, audiobook_path, audiobook_status, voice, speed, duration_seconds, resume_position_seconds, resume_chapter_index, last_played_at, book_uid, file_hash, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    orig_id, b.get("title", Path(new_rel).stem), b.get("author", "Unknown"),
                    drive, new_rel, b.get("format", "pdf"), b.get("cover_path", ""),
                    b.get("chapter_count", 0), b.get("audiobook_path", ""),
                    b.get("audiobook_status", "none"), b.get("voice", "af_heart"),
                    b.get("speed", 1.0), b.get("duration_seconds", 0),
                    b.get("resume_position_seconds", 0), b.get("resume_chapter_index", 0),
                    b.get("last_played_at", ""),
                    b.get("book_uid", ""), b.get("file_hash", ""),
                    b.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                ),
            )
            book_id_map[int(orig_id)] = int(orig_id)
        else:
            cur = conn.execute(
                """
                INSERT OR REPLACE INTO books (title, author, drive, file_path, format, cover_path, chapter_count, audiobook_path, audiobook_status, voice, speed, duration_seconds, resume_position_seconds, resume_chapter_index, last_played_at, book_uid, file_hash, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    b.get("title", Path(new_rel).stem), b.get("author", "Unknown"),
                    drive, new_rel, b.get("format", "pdf"), b.get("cover_path", ""),
                    b.get("chapter_count", 0), b.get("audiobook_path", ""),
                    b.get("audiobook_status", "none"), b.get("voice", "af_heart"),
                    b.get("speed", 1.0), b.get("duration_seconds", 0),
                    b.get("resume_position_seconds", 0), b.get("resume_chapter_index", 0),
                    b.get("last_played_at", ""),
                    b.get("book_uid", ""), b.get("file_hash", ""),
                    b.get("added_at", datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                ),
            )
            if orig_id is not None and cur.lastrowid:
                book_id_map[int(orig_id)] = int(cur.lastrowid)
        any_restored = True

    for ch in snap.get("book_chapters") or []:
        old_bid = ch.get("book_id")
        if old_bid is None:
            continue
        new_bid = book_id_map.get(int(old_bid))
        if not new_bid:
            continue
        conn.execute(
            """
            INSERT OR IGNORE INTO book_chapters (book_id, chapter_index, title, audio_path, start_seconds, duration_seconds, status)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                new_bid, ch.get("chapter_index", 0), ch.get("title", ""),
                ch.get("audio_path", ""), ch.get("start_seconds", 0),
                ch.get("duration_seconds", 0), ch.get("status", "pending"),
            ),
        )

    return any_restored


def restore_trash_item(trash_id: int, profile_id: int = 1, is_owner: bool = True) -> dict:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM trash_items WHERE id = ?", (trash_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Trash item not found")

    drive = row["original_drive"]
    raw_root = DRIVES.get(drive)
    if not raw_root:
        raise HTTPException(status_code=503, detail=f"Drive '{drive}' is not configured")
    root = Path(raw_root).resolve()
    if not root.exists():
        raise HTTPException(status_code=503, detail=f"Drive '{drive}' is unavailable")

    trash_file = _resolve_trash_file(root, row["trash_path"])
    if not trash_file.exists():
        raise HTTPException(status_code=404, detail="Trashed file missing on disk")

    orig_rel = row["original_rel_path"].replace("\\", "/").strip("/")
    dest = (root / orig_rel).resolve()
    if dest != root and not dest.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Invalid restore path")

    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        stem = dest.stem
        suffix = "" if trash_file.is_dir() else dest.suffix
        counter = 1
        while True:
            tag = "_restored" if counter == 1 else f"_restored_{counter}"
            candidate = (dest.parent / f"{stem}{tag}{suffix}").resolve()
            if not candidate.exists():
                dest = candidate
                break
            counter += 1

    try:
        shutil.move(str(trash_file), str(dest))
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Restore failed: {exc}")

    restored_rel = dest.relative_to(root).as_posix()

    snap: Optional[dict] = None
    meta_raw = row["metadata_json"] if "metadata_json" in row.keys() else None
    if meta_raw:
        try:
            snap = json.loads(meta_raw)
        except Exception:
            snap = None

    restored_from_snapshot = False
    try:
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("DELETE FROM trash_items WHERE id = ?", (trash_id,))
                if snap:
                    restored_from_snapshot = _restore_snapshot_in_tx(
                        conn, snap, drive, root, orig_rel, restored_rel
                    )
                conn.commit()
            finally:
                conn.close()
    except Exception as exc:
        # Roll back disk move if DB restore failed
        try:
            shutil.move(str(dest), str(trash_file))
        except OSError:
            pass
        raise HTTPException(status_code=500, detail=f"Restore database error: {exc}")

    if not restored_from_snapshot:
        if dest.is_dir():
            for dp, dns, fns in os.walk(dest, followlinks=False):
                dns[:] = [d for d in dns if not d.startswith(".")]
                for fn in fns:
                    if fn.startswith("."):
                        continue
                    _reindex_restored_file(drive, root, Path(dp) / fn)
        else:
            _reindex_restored_file(drive, root, dest)

    try:
        from backend.services.search_index import upsert_document_index, upsert_folder_index
        if dest.is_dir():
            upsert_folder_index(drive, restored_rel)
        else:
            upsert_document_index(drive, root, dest)
    except Exception:
        pass

    return {
        "status": "restored",
        "id": trash_id,
        "drive": drive,
        "restored_path": restored_rel,
        "item_type": row["item_type"],
    }


def permanent_delete_trash_item(trash_id: int, profile_id: int = 1, is_owner: bool = True):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM trash_items WHERE id = ?", (trash_id,)).fetchone()
        finally:
            conn.close()

    if not row:
        raise HTTPException(status_code=404, detail="Trash item not found")

    outcome, err = _try_delete_physical_trash_file(row["original_drive"], row["trash_path"])
    meta_raw = row["metadata_json"] if "metadata_json" in row.keys() else None

    if outcome == "deleted":
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("DELETE FROM trash_items WHERE id = ?", (trash_id,))
                conn.commit()
            finally:
                conn.close()
        _cleanup_cached_assets_from_snapshot(meta_raw)
        return {"status": "permanently_deleted", "id": trash_id, "failed": []}

    if outcome == "offline":
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("UPDATE trash_items SET status = 'pending_purge' WHERE id = ?", (trash_id,))
                conn.commit()
            finally:
                conn.close()
        return {
            "status": "pending_purge",
            "id": trash_id,
            "deferred_offline_count": 1,
            "failed": [],
        }

    # Physical deletion failed -> keep trash_items row intact and report failure.
    return JSONResponse(
        status_code=500,
        content={
            "status": "failed",
            "id": trash_id,
            "detail": f"Failed to delete physical file: {err}",
            "failed": [
                {
                    "id": trash_id,
                    "drive": row["original_drive"],
                    "trash_path": row["trash_path"],
                    "error": err,
                }
            ],
        },
    )


def empty_trash(profile_id: int = 1, is_owner: bool = True) -> dict:
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT * FROM trash_items WHERE status = 'active'").fetchall()
        finally:
            conn.close()

    deleted_count = 0
    freed_bytes = 0
    deferred_offline_count = 0
    failed: list[dict] = []

    for r in rows:
        tid = int(r["id"])
        outcome, err = _try_delete_physical_trash_file(r["original_drive"], r["trash_path"])
        meta_raw = r["metadata_json"] if "metadata_json" in r.keys() else None
        if outcome == "deleted":
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("DELETE FROM trash_items WHERE id = ?", (tid,))
                    conn.commit()
                finally:
                    conn.close()
            _cleanup_cached_assets_from_snapshot(meta_raw)
            deleted_count += 1
            freed_bytes += int(r["size_bytes"] or 0)
        elif outcome == "offline":
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE trash_items SET status = 'pending_purge' WHERE id = ?", (tid,))
                    conn.commit()
                finally:
                    conn.close()
            deferred_offline_count += 1
        else:
            failed.append(
                {
                    "id": tid,
                    "drive": r["original_drive"],
                    "trash_path": r["trash_path"],
                    "error": err,
                }
            )

    return {
        "status": "emptied",
        "deleted_count": deleted_count,
        "freed_bytes": freed_bytes,
        "deferred_offline_count": deferred_offline_count,
        "failed": failed,
    }


def process_pending_purges() -> int:
    """Physically delete pending_purge items whose drives are now online, then remove their DB rows."""
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT * FROM trash_items WHERE status = 'pending_purge'").fetchall()
        finally:
            conn.close()

    purged = 0
    for r in rows:
        tid = int(r["id"])
        outcome, _err = _try_delete_physical_trash_file(r["original_drive"], r["trash_path"])
        meta_raw = r["metadata_json"] if "metadata_json" in r.keys() else None
        if outcome == "deleted":
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("DELETE FROM trash_items WHERE id = ?", (tid,))
                    conn.commit()
                finally:
                    conn.close()
            _cleanup_cached_assets_from_snapshot(meta_raw)
            purged += 1
    return purged


def purge_expired_trash() -> int:
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            expired = conn.execute(
                "SELECT * FROM trash_items WHERE expires_at <= ?",
                (now_str,),
            ).fetchall()
        finally:
            conn.close()

    purged = 0
    for r in expired:
        tid = int(r["id"])
        outcome, _err = _try_delete_physical_trash_file(r["original_drive"], r["trash_path"])
        meta_raw = r["metadata_json"] if "metadata_json" in r.keys() else None
        if outcome == "deleted":
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("DELETE FROM trash_items WHERE id = ?", (tid,))
                    conn.commit()
                finally:
                    conn.close()
            _cleanup_cached_assets_from_snapshot(meta_raw)
            purged += 1
        elif outcome == "offline":
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE trash_items SET status = 'pending_purge' WHERE id = ?", (tid,))
                    conn.commit()
                finally:
                    conn.close()
    return purged
