import hashlib
import json
import os
import re
import sqlite3
from datetime import datetime
from pathlib import Path
from typing import Optional

import mutagen

from backend.core.config import (
    AUDIO_EXTS,
    CHUNK_SIZE,
    COVER_DIR,
    DATA_DIR,
    DB_PATH,
    DRIVES,
    IMAGE_EXTS,
    SKIP_SCAN_DIRS,
    THUMB_DIR,
    VIDEO_EXTS,
    VIDEO_THUMB_DIR,
    find_ffmpeg,
)
from backend.core.database import _db_lock, get_db
from backend.services.thumbnails import (
    cache_track_cover,
    extract_audio_cover_bytes,
    extract_exif_and_thumb,
    generate_gallery_video_thumb,
    generate_video_thumb,
    probe_video,
)

_YTDLP_TEMP_RE = re.compile(r"(\.f\d{2,4}\.[^.]+|\.temp\.[^.]+|\.part-frag\d*)$", re.IGNORECASE)


def classify_file(path: Path) -> str:
    ext = path.suffix.lower()
    if ext in AUDIO_EXTS:
        return "audio"
    if ext in VIDEO_EXTS:
        return "video"
    if ext in IMAGE_EXTS:
        return "image"
    return "other"


def compute_sha256(file_path: Path) -> str:
    h = hashlib.sha256()
    with open(file_path, "rb") as f:
        while True:
            chunk = f.read(CHUNK_SIZE)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_in_music_folder(file_path: Path, root: Optional[Path] = None) -> bool:
    if root is not None:
        try:
            parts = file_path.relative_to(root).parts
            return len(parts) > 1 and parts[0].lower() == "music"
        except ValueError:
            return False
    return any(p.lower() == "music" for p in file_path.parts)


def find_lyric_file(file_path: Path) -> Optional[Path]:
    lrc = file_path.with_suffix(".lrc")
    if lrc.exists():
        return lrc
    srt = file_path.with_suffix(".srt")
    if srt.exists():
        return srt
    for cand in sorted(file_path.parent.glob(f"{file_path.stem}*.srt")):
        return cand
    return None


def is_ytdlp_temp_file(fname: str) -> bool:
    low = fname.lower()
    if low.endswith((".part", ".ytdl")):
        return True
    return bool(_YTDLP_TEMP_RE.search(fname))


def track_dedupe_key(title: str, artist: str, duration: float, rel_path: str) -> tuple[str, str, int]:
    t = (title or "").strip().lower()
    if not t:
        t = re.sub(r"^\d+\s*-\s*", "", Path(rel_path).stem).strip().lower()
    a = (artist or "").strip().lower()
    d = int(round(duration or 0)) // 5
    return (t, a, d)


def track_identity_key(title: str, artist: str, rel_path: str = "") -> str:
    t = (title or "").strip().lower()
    if not t and rel_path:
        t = re.sub(r"^\d+\s*-\s*", "", Path(rel_path).stem).strip().lower()
    a = (artist or "").strip().lower()
    return f"{t}||{a}"


def relink_play_logs_conn(conn: sqlite3.Connection) -> int:
    """Ensure play_logs rows with track_key point to the active track_id in tracks."""
    tracks_rows = conn.execute("SELECT id, title, artist, rel_path FROM tracks ORDER BY id ASC").fetchall()
    key_to_id: dict[str, int] = {}
    for tr in tracks_rows:
        k = track_identity_key(tr["title"], tr["artist"], tr["rel_path"])
        if k not in key_to_id:
            key_to_id[k] = tr["id"]
    relinked = 0
    orphans = conn.execute(
        """
        SELECT DISTINCT p.track_key, p.track_id
        FROM play_logs p
        LEFT JOIN tracks t ON t.id = p.track_id
        WHERE p.track_key != '' AND (t.id IS NULL OR t.id != p.track_id)
        """
    ).fetchall()
    for o in orphans:
        new_id = key_to_id.get(o["track_key"])
        if new_id and new_id != o["track_id"]:
            cur = conn.execute(
                "UPDATE play_logs SET track_id = ? WHERE track_key = ? AND track_id = ?",
                (new_id, o["track_key"], o["track_id"]),
            )
            relinked += cur.rowcount
    missing = conn.execute(
        """
        SELECT DISTINCT p.track_key
        FROM play_logs p
        WHERE p.track_key != '' AND p.track_id NOT IN (SELECT id FROM tracks)
        """
    ).fetchall()
    for m in missing:
        new_id = key_to_id.get(m["track_key"])
        if new_id:
            cur = conn.execute(
                "UPDATE play_logs SET track_id = ? WHERE track_key = ? AND track_id NOT IN (SELECT id FROM tracks)",
                (new_id, m["track_key"]),
            )
            relinked += cur.rowcount
    return relinked


def get_backup_dirs() -> list[Path]:
    dirs: list[Path] = [DATA_DIR / ".nodecloud_backup"]
    for _dname, raw_path in DRIVES.items():
        root = Path(raw_path)
        if root.exists():
            dirs.append(root / ".nodecloud_backup")
    return dirs


def append_play_journal(entry: dict) -> None:
    line = json.dumps(entry, ensure_ascii=False) + "\n"
    for bdir in get_backup_dirs():
        try:
            bdir.mkdir(parents=True, exist_ok=True)
            jpath = bdir / "play_journal.jsonl"
            with open(jpath, "a", encoding="utf-8") as f:
                f.write(line)
                f.flush()
        except Exception:
            pass


def backup_music_stats_and_db() -> dict:
    """Persist top music, listening time, playlists, and SQLite DB snapshot to data/ + connected HDDs."""
    with _db_lock:
        conn = get_db()
        try:
            all_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs"
            ).fetchone()
            daily_rows = conn.execute(
                """
                SELECT SUBSTR(played_at, 1, 10) AS day,
                       COALESCE(SUM(seconds_listened),0) AS sec,
                       COALESCE(SUM(completed),0) AS plays
                FROM play_logs
                GROUP BY SUBSTR(played_at, 1, 10)
                ORDER BY day DESC
                """
            ).fetchall()
            top_tracks_rows = conn.execute(
                """
                SELECT COALESCE(NULLIF(p.track_key, ''), LOWER(TRIM(COALESCE(t.title, ''))) || '||' || LOWER(TRIM(COALESCE(t.artist, '')))) AS track_key,
                       COALESCE(NULLIF(p.title, ''), t.title, 'Unknown') AS title,
                       COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(t.album, 'Unknown Album') AS album,
                       COALESCE(t.drive, '') AS drive,
                       COALESCE(t.rel_path, '') AS rel_path,
                       COALESCE(SUM(p.completed), 0) AS plays,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       MAX(p.played_at) AS last_played_at
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                GROUP BY track_key
                ORDER BY seconds_listened DESC, plays DESC
                LIMIT 200
                """
            ).fetchall()
            top_artists_rows = conn.execute(
                """
                SELECT COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       COALESCE(SUM(p.completed), 0) AS plays
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                GROUP BY 1
                ORDER BY seconds_listened DESC
                LIMIT 50
                """
            ).fetchall()
            pl_rows = conn.execute("SELECT id, name, created_at FROM playlists ORDER BY id ASC").fetchall()
            playlists_out = []
            for pl in pl_rows:
                tr_list = conn.execute(
                    """
                    SELECT t.drive, t.rel_path, t.title, t.artist
                    FROM playlist_tracks pt JOIN tracks t ON t.id = pt.track_id
                    WHERE pt.playlist_id = ?
                    ORDER BY pt.position ASC, pt.id ASC
                    """,
                    (pl["id"],),
                ).fetchall()
                playlists_out.append({
                    "name": pl["name"],
                    "created_at": pl["created_at"],
                    "tracks": [dict(x) for x in tr_list],
                })
        finally:
            conn.close()

    snapshot = {
        "updated_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "all_time_seconds": all_row["sec"],
        "all_time_plays": all_row["plays"],
        "daily_totals": [dict(r) for r in daily_rows],
        "top_tracks": [dict(r) for r in top_tracks_rows],
        "top_artists": [dict(r) for r in top_artists_rows],
        "playlists": playlists_out,
    }
    payload_str = json.dumps(snapshot, ensure_ascii=False, indent=2)

    written_dirs: list[str] = []
    for bdir in get_backup_dirs():
        try:
            bdir.mkdir(parents=True, exist_ok=True)
            tmp_json = bdir / "music_stats_backup.json.tmp"
            final_json = bdir / "music_stats_backup.json"
            tmp_json.write_text(payload_str, encoding="utf-8")
            os.replace(str(tmp_json), str(final_json))

            tmp_db = bdir / "media_backup.db.tmp"
            final_db = bdir / "media_backup.db"
            with _db_lock:
                src_conn = sqlite3.connect(DB_PATH, check_same_thread=False)
                dst_conn = sqlite3.connect(tmp_db)
                try:
                    src_conn.backup(dst_conn)
                finally:
                    dst_conn.close()
                    src_conn.close()
            os.replace(str(tmp_db), str(final_db))
            written_dirs.append(str(bdir))
        except Exception as exc:
            print(f"[WARN] Backup failed in {bdir}: {exc}")

    return {"backed_up_to": written_dirs, "all_time_seconds": all_row["sec"], "all_time_plays": all_row["plays"]}


def restore_music_stats_from_backup() -> dict:
    """Restore any play_logs entries from data/HDD play_journal.jsonl that are missing from media.db."""
    entries: list[dict] = []
    for bdir in get_backup_dirs():
        jpath = bdir / "play_journal.jsonl"
        if not jpath.exists():
            continue
        try:
            with open(jpath, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        entries.append(json.loads(line))
                    except Exception:
                        continue
        except Exception:
            continue

    if not entries:
        with _db_lock:
            conn = get_db()
            try:
                relinked = relink_play_logs_conn(conn)
                conn.commit()
            finally:
                conn.close()
        return {"restored": 0, "relinked": relinked}

    restored = 0
    with _db_lock:
        conn = get_db()
        try:
            existing_sigs = {
                (r["played_at"], r["track_key"] or "", r["seconds_listened"], r["completed"])
                for r in conn.execute("SELECT played_at, track_key, seconds_listened, completed FROM play_logs").fetchall()
            }
            for e in entries:
                ts = str(e.get("ts") or "")
                tkey = str(e.get("track_key") or "")
                sec = int(e.get("sec") or 0)
                comp = 1 if e.get("completed") else 0
                if not ts or (ts, tkey, sec, comp) in existing_sigs:
                    continue
                conn.execute(
                    "INSERT INTO play_logs (track_id, seconds_listened, completed, played_at, track_key, title, artist) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (int(e.get("track_id") or 0), sec, comp, ts, tkey, str(e.get("title") or ""), str(e.get("artist") or "")),
                )
                existing_sigs.add((ts, tkey, sec, comp))
                restored += 1
            relinked = relink_play_logs_conn(conn)
            conn.commit()
        finally:
            conn.close()
    return {"restored": restored, "relinked": relinked}


def index_media_file(
    drive: str, root: Path, file_path: Path, precomputed_hash: Optional[str] = None
) -> Optional[dict]:
    """Index a single image or video file into SQLite and generate thumbnail if image."""
    if is_in_music_folder(file_path, root):
        return None
    ftype = classify_file(file_path)
    if ftype not in ("image", "video"):
        return None

    rel_path = file_path.relative_to(root).as_posix()
    try:
        stat = file_path.stat()
    except OSError:
        return None

    file_size = stat.st_size
    file_hash = precomputed_hash or compute_sha256(file_path)

    if ftype == "image":
        taken_at, width, height, lat, lon = extract_exif_and_thumb(file_path, file_hash)
    else:
        taken_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
        width, height, lat, lon = 0, 0, None, None
        generate_gallery_video_thumb(file_path, file_hash)

    with _db_lock:
        conn = get_db()
        try:
            if file_hash:
                dup_row = conn.execute(
                    "SELECT id, drive, rel_path FROM media WHERE hash = ? AND (drive != ? OR rel_path != ?)",
                    (file_hash, drive, rel_path),
                ).fetchone()
                if dup_row:
                    dup_root = DRIVES.get(dup_row["drive"])
                    if dup_root and (Path(dup_root) / dup_row["rel_path"]).exists():
                        return None
            conn.execute(
                """
                INSERT INTO media (drive, rel_path, filename, media_type, taken_at, width, height, file_size, hash, latitude, longitude)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    filename=excluded.filename,
                    media_type=excluded.media_type,
                    taken_at=excluded.taken_at,
                    width=excluded.width,
                    height=excluded.height,
                    file_size=excluded.file_size,
                    hash=excluded.hash,
                    latitude=excluded.latitude,
                    longitude=excluded.longitude
                """,
                (drive, rel_path, file_path.name, ftype, taken_at, width, height, file_size, file_hash, lat, lon),
            )
            conn.commit()
            row = conn.execute(
                "SELECT * FROM media WHERE drive = ? AND rel_path = ?",
                (drive, rel_path),
            ).fetchone()
            return dict(row) if row else None
        finally:
            conn.close()


def scan_all_drives() -> int:
    """Walk all configured drives, index new/changed media, and prune deleted entries."""
    indexed_count = 0
    for drive, raw_path in DRIVES.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()

        seen_paths: set[str] = set()
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d.lower() not in SKIP_SCAN_DIRS]
            for fname in filenames:
                if fname.startswith(".") or is_ytdlp_temp_file(fname):
                    continue
                fpath = Path(dirpath) / fname
                ftype = classify_file(fpath)
                if ftype not in ("image", "video"):
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)

                with _db_lock:
                    conn = get_db()
                    try:
                        existing = conn.execute(
                            "SELECT id, file_size, hash FROM media WHERE drive = ? AND rel_path = ?",
                            (drive, rel),
                        ).fetchone()
                    finally:
                        conn.close()

                try:
                    fsize = fpath.stat().st_size
                except OSError:
                    continue

                if existing and existing["file_size"] == fsize:
                    if ftype == "image" and not (THUMB_DIR / f"{existing['hash']}.webp").exists():
                        extract_exif_and_thumb(fpath, existing["hash"])
                    continue

                if index_media_file(drive, root, fpath):
                    indexed_count += 1

        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path, hash FROM media WHERE drive = ?", (drive,)).fetchall()
                for r in rows:
                    if r["rel_path"] not in seen_paths:
                        conn.execute("DELETE FROM media WHERE id = ?", (r["id"],))
                conn.commit()
            finally:
                conn.close()

    return indexed_count


def index_audio_file(drive: str, root: Path, file_path: Path) -> Optional[int]:
    """Index a single audio file (or .mp4 inside a Music folder) with mutagen metadata, cover art, and .lrc/.srt detection."""
    is_music_mp4 = is_in_music_folder(file_path, root) and file_path.suffix.lower() in {".mp4", ".m4v", ".webm"}
    if classify_file(file_path) != "audio" and not is_music_mp4:
        return None
    rel_path = file_path.relative_to(root).as_posix()
    try:
        stat = file_path.stat()
    except OSError:
        return None
    if stat.st_size < 1024:
        return None

    title = file_path.stem
    artist = "Unknown Artist"
    album = "Unknown Album"
    duration = 0.0
    cover_bytes = None

    try:
        easy = mutagen.File(file_path, easy=True)
        if easy and easy.tags:
            if easy.tags.get("title"):
                title = str(easy.tags["title"][0]).strip() or title
            if easy.tags.get("artist"):
                artist = str(easy.tags["artist"][0]).strip() or artist
            if easy.tags.get("album"):
                album = str(easy.tags["album"][0]).strip() or album
        full = mutagen.File(file_path)
        if full:
            if getattr(full, "info", None) and getattr(full.info, "length", None):
                duration = float(full.info.length)
            cover_bytes = extract_audio_cover_bytes(full)
    except Exception as exc:
        print(f"[WARN] Mutagen parse failed for {file_path.name}: {exc}")

    lrc_candidate = find_lyric_file(file_path)
    lrc_rel = lrc_candidate.relative_to(root).as_posix() if lrc_candidate else ""
    if artist == "Unknown Artist" and file_path.parent != root:
        artist = file_path.parent.name
    added_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")

    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, has_cover, lrc_path, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    filename=excluded.filename,
                    title=excluded.title,
                    artist=excluded.artist,
                    album=excluded.album,
                    duration=excluded.duration,
                    file_size=excluded.file_size,
                    lrc_path=excluded.lrc_path
                """,
                (drive, rel_path, file_path.name, title, artist, album, duration, stat.st_size, lrc_rel, added_at),
            )
            conn.commit()
            row = conn.execute("SELECT id FROM tracks WHERE drive = ? AND rel_path = ?", (drive, rel_path)).fetchone()
            track_id = row["id"] if row else None
        finally:
            conn.close()

    if track_id is not None and cover_bytes:
        has_cov = cache_track_cover(track_id, cover_bytes)
        if has_cov:
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE tracks SET has_cover = 1 WHERE id = ?", (track_id,))
                    conn.commit()
                finally:
                    conn.close()
    return track_id


def cleanup_track_ids(conn: sqlite3.Connection, track_ids: list[int]) -> None:
    """Remove stale tracks & playlist links while NEVER deleting play_logs history."""
    if not track_ids:
        return
    for tid in track_ids:
        tr = conn.execute("SELECT title, artist, rel_path FROM tracks WHERE id = ?", (tid,)).fetchone()
        if tr:
            tkey = track_identity_key(tr["title"], tr["artist"], tr["rel_path"])
            conn.execute(
                "UPDATE play_logs SET track_key = ?, title = ?, artist = ? WHERE track_id = ? AND (track_key = '' OR track_key IS NULL)",
                (tkey, tr["title"], tr["artist"], tid),
            )
        conn.execute("DELETE FROM tracks WHERE id = ?", (tid,))
        conn.execute("DELETE FROM playlist_tracks WHERE track_id = ?", (tid,))
        (COVER_DIR / f"{tid}.webp").unlink(missing_ok=True)


def dedupe_music_library(delete_files: bool = True) -> dict:
    """Remove duplicate tracks (same normalized title, artist, ~duration) and merge playlists/play_logs."""
    removed_ids: list[int] = []
    deleted_files = 0
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT * FROM tracks ORDER BY id ASC").fetchall()
            kept_by_key: dict[tuple[str, str, int], sqlite3.Row] = {}
            for r in rows:
                raw_root = DRIVES.get(r["drive"])
                fp = (Path(raw_root) / r["rel_path"]) if raw_root else None
                exists = bool(fp and fp.exists())
                if not exists or r["file_size"] < 1024 or (fp and is_ytdlp_temp_file(fp.name)):
                    removed_ids.append(r["id"])
                    if delete_files and fp and fp.exists():
                        try:
                            fp.unlink()
                            deleted_files += 1
                        except OSError:
                            pass
                    continue
                key = track_dedupe_key(r["title"], r["artist"], r["duration"], r["rel_path"])
                if key not in kept_by_key:
                    kept_by_key[key] = r
                    continue
                keep_row = kept_by_key[key]
                keep_id = keep_row["id"]
                dup_id = r["id"]
                conn.execute("UPDATE play_logs SET track_id = ? WHERE track_id = ?", (keep_id, dup_id))
                pl_rows = conn.execute(
                    "SELECT id, playlist_id FROM playlist_tracks WHERE track_id = ?",
                    (dup_id,),
                ).fetchall()
                for pr in pl_rows:
                    has_keep = conn.execute(
                        "SELECT id FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                        (pr["playlist_id"], keep_id),
                    ).fetchone()
                    if has_keep:
                        conn.execute("DELETE FROM playlist_tracks WHERE id = ?", (pr["id"],))
                    else:
                        conn.execute("UPDATE playlist_tracks SET track_id = ? WHERE id = ?", (keep_id, pr["id"]))
                removed_ids.append(dup_id)
                if delete_files and fp and fp.exists():
                    keep_root = DRIVES.get(keep_row["drive"])
                    keep_fp = (Path(keep_root) / keep_row["rel_path"]).resolve() if keep_root else None
                    if keep_fp is None or fp.resolve() != keep_fp:
                        try:
                            fp.unlink()
                            deleted_files += 1
                            for sub_ext in (".srt", ".lrc", ".vtt"):
                                sub = fp.with_suffix(sub_ext)
                                if sub.exists():
                                    sub.unlink(missing_ok=True)
                        except OSError:
                            pass
            cleanup_track_ids(conn, removed_ids)
            conn.commit()
        finally:
            conn.close()
    return {"removed_tracks": len(removed_ids), "deleted_files": deleted_files}


def dedupe_media_library(delete_files: bool = True) -> dict:
    """Remove duplicate photos/videos sharing identical SHA-256 hash."""
    removed_ids: list[int] = []
    deleted_files = 0
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT id, drive, rel_path, hash FROM media WHERE hash IS NOT NULL AND hash != '' ORDER BY id ASC"
            ).fetchall()
            seen_hashes: dict[str, sqlite3.Row] = {}
            for r in rows:
                h = r["hash"]
                raw_root = DRIVES.get(r["drive"])
                fp = (Path(raw_root) / r["rel_path"]) if raw_root else None
                if not fp or not fp.exists():
                    removed_ids.append(r["id"])
                    continue
                if h not in seen_hashes:
                    seen_hashes[h] = r
                    continue
                keep_row = seen_hashes[h]
                keep_root = DRIVES.get(keep_row["drive"])
                keep_fp = (Path(keep_root) / keep_row["rel_path"]).resolve() if keep_root else None
                if delete_files and (keep_fp is None or fp.resolve() != keep_fp):
                    try:
                        fp.unlink()
                        deleted_files += 1
                    except OSError:
                        pass
                removed_ids.append(r["id"])
            for mid in removed_ids:
                conn.execute("DELETE FROM media WHERE id = ?", (mid,))
            conn.commit()
        finally:
            conn.close()
    return {"removed_media": len(removed_ids), "deleted_files": deleted_files}


def scan_all_music() -> int:
    """Scan all configured drives for audio files and update tracks table."""
    count = 0
    music_skip = SKIP_SCAN_DIRS | {"ringtones", "notifications", "alarms"}
    for drive, raw_path in DRIVES.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()
        seen_paths: set[str] = set()

        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d.lower() not in music_skip]
            for fname in filenames:
                if fname.startswith(".") or is_ytdlp_temp_file(fname):
                    continue
                fpath = Path(dirpath) / fname
                if not is_in_music_folder(fpath, root):
                    continue
                is_music_mp4 = fpath.suffix.lower() in {".mp4", ".m4v", ".webm"}
                if classify_file(fpath) != "audio" and not is_music_mp4:
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)

                with _db_lock:
                    conn = get_db()
                    try:
                        existing = conn.execute(
                            "SELECT id, file_size FROM tracks WHERE drive = ? AND rel_path = ?",
                            (drive, rel),
                        ).fetchone()
                    finally:
                        conn.close()

                try:
                    fsize = fpath.stat().st_size
                except OSError:
                    continue

                if existing and existing["file_size"] == fsize:
                    continue
                if index_audio_file(drive, root, fpath):
                    count += 1

        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path FROM tracks WHERE drive = ?", (drive,)).fetchall()
                to_del = [
                    r["id"]
                    for r in rows
                    if r["rel_path"] not in seen_paths and not (root / r["rel_path"]).exists()
                ]
                cleanup_track_ids(conn, to_del)
                conn.commit()
            finally:
                conn.close()

    with _db_lock:
        conn = get_db()
        try:
            active_drives = tuple(DRIVES.keys())
            if active_drives:
                placeholders = ",".join("?" for _ in active_drives)
                stale = conn.execute(f"SELECT id FROM tracks WHERE drive NOT IN ({placeholders})", active_drives).fetchall()
                cleanup_track_ids(conn, [r["id"] for r in stale])
                relink_play_logs_conn(conn)
                conn.commit()
        finally:
            conn.close()
    dedupe_music_library(delete_files=True)
    return count


def scan_all_videos() -> int:
    """Scan only the top-level Media folder on all configured drives for video files."""
    count = 0
    for drive, raw_path in DRIVES.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()
        media_root = root / "Media"
        media_root.mkdir(parents=True, exist_ok=True)
        seen_paths: set[str] = set()

        for dirpath, dirnames, filenames in os.walk(media_root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for fname in filenames:
                if fname.startswith(".") or is_ytdlp_temp_file(fname):
                    continue
                fpath = Path(dirpath) / fname
                if classify_file(fpath) != "video":
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)

                try:
                    stat = fpath.stat()
                except OSError:
                    continue

                with _db_lock:
                    conn = get_db()
                    try:
                        existing = conn.execute(
                            "SELECT id, size_bytes, thumbnail_path FROM videos WHERE drive = ? AND rel_path = ?",
                            (drive, rel),
                        ).fetchone()
                    finally:
                        conn.close()

                if existing and existing["size_bytes"] == stat.st_size:
                    if not existing["thumbnail_path"] and find_ffmpeg():
                        thumb = generate_video_thumb(existing["id"], fpath, 0.0)
                        if thumb:
                            with _db_lock:
                                conn = get_db()
                                conn.execute("UPDATE videos SET thumbnail_path = ? WHERE id = ?", (thumb, existing["id"]))
                                conn.commit()
                                conn.close()
                    continue

                parts = rel.split("/")
                folder_cat = parts[0] if len(parts) > 1 else "Root"
                dur, res, codec = probe_video(fpath)
                added_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")

                with _db_lock:
                    conn = get_db()
                    try:
                        conn.execute(
                            """
                            INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, duration, resolution, codec, added_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            ON CONFLICT(drive, rel_path) DO UPDATE SET
                                title=excluded.title,
                                file_path=excluded.file_path,
                                folder_category=excluded.folder_category,
                                size_bytes=excluded.size_bytes,
                                duration=CASE WHEN excluded.duration > 0 THEN excluded.duration ELSE videos.duration END,
                                resolution=CASE WHEN excluded.resolution != '' THEN excluded.resolution ELSE videos.resolution END,
                                codec=CASE WHEN excluded.codec != '' THEN excluded.codec ELSE videos.codec END
                            """,
                            (drive, rel, fpath.stem, str(fpath), folder_cat, stat.st_size, dur, res, codec, added_at),
                        )
                        conn.commit()
                        row = conn.execute("SELECT id FROM videos WHERE drive = ? AND rel_path = ?", (drive, rel)).fetchone()
                        vid_id = row["id"] if row else None
                    finally:
                        conn.close()

                if vid_id is not None:
                    thumb = generate_video_thumb(vid_id, fpath, dur)
                    if thumb:
                        with _db_lock:
                            conn = get_db()
                            conn.execute("UPDATE videos SET thumbnail_path = ? WHERE id = ?", (thumb, vid_id))
                            conn.commit()
                            conn.close()
                    count += 1

        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path FROM videos WHERE drive = ?", (drive,)).fetchall()
                for r in rows:
                    if r["rel_path"] not in seen_paths:
                        conn.execute("DELETE FROM videos WHERE id = ?", (r["id"],))
                        (VIDEO_THUMB_DIR / f"{r['id']}.jpg").unlink(missing_ok=True)
                conn.commit()
            finally:
                conn.close()

    with _db_lock:
        conn = get_db()
        try:
            active_drives = tuple(DRIVES.keys())
            if active_drives:
                placeholders = ",".join("?" for _ in active_drives)
                stale = conn.execute(f"SELECT id FROM videos WHERE drive NOT IN ({placeholders})", active_drives).fetchall()
                for r in stale:
                    conn.execute("DELETE FROM videos WHERE id = ?", (r["id"],))
                    (VIDEO_THUMB_DIR / f"{r['id']}.jpg").unlink(missing_ok=True)
                conn.commit()
        finally:
            conn.close()
    return count


def prune_missing_media_db() -> dict:
    removed_tracks = 0
    removed_videos = 0
    removed_media = 0
    with _db_lock:
        conn = get_db()
        try:
            for table in ("tracks", "videos", "media"):
                rows = conn.execute(f"SELECT id, drive, rel_path FROM {table}").fetchall()
                bad_ids = []
                for r in rows:
                    raw_root = DRIVES.get(r["drive"])
                    if not raw_root:
                        bad_ids.append(r["id"])
                        continue
                    fp = Path(raw_root) / r["rel_path"]
                    if not fp.exists() or is_ytdlp_temp_file(fp.name):
                        bad_ids.append(r["id"])
                if bad_ids:
                    if table == "tracks":
                        cleanup_track_ids(conn, bad_ids)
                        removed_tracks = len(bad_ids)
                    elif table == "videos":
                        for vid in bad_ids:
                            conn.execute("DELETE FROM videos WHERE id = ?", (vid,))
                            (VIDEO_THUMB_DIR / f"{vid}.jpg").unlink(missing_ok=True)
                        removed_videos = len(bad_ids)
                    else:
                        for mid in bad_ids:
                            conn.execute("DELETE FROM media WHERE id = ?", (mid,))
                        removed_media = len(bad_ids)
            conn.commit()
        finally:
            conn.close()
    return {"tracks": removed_tracks, "videos": removed_videos, "media": removed_media}
