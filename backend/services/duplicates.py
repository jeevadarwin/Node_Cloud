import os
import re
import unicodedata
from datetime import datetime
from pathlib import Path
from typing import Optional

from backend.core.config import CACHE_SUBDIR_NAMES, DRIVES, SKIP_SCAN_DIRS
from backend.core.database import _db_lock, get_db
from backend.services.scanner import (
    cleanup_track_ids,
    compute_sha256,
    is_ytdlp_temp_file,
    normalize_rel_path,
)
from backend.services.trash import move_to_trash


def _lookup_titles() -> dict[tuple[str, str], str]:
    """Load known titles from tracks, videos, and books keyed by (drive, rel_path)."""
    titles: dict[tuple[str, str], str] = {}
    with _db_lock:
        conn = get_db()
        try:
            for r in conn.execute("SELECT drive, rel_path, title FROM tracks").fetchall():
                if r["title"]:
                    titles[(r["drive"], r["rel_path"])] = r["title"]
            for r in conn.execute("SELECT drive, rel_path, title FROM videos").fetchall():
                if r["title"]:
                    titles[(r["drive"], r["rel_path"])] = r["title"]
            for r in conn.execute("SELECT drive, file_path, title FROM books").fetchall():
                if r["title"]:
                    titles[(r["drive"], r["file_path"])] = r["title"]
        finally:
            conn.close()
    return titles


def scan_exact_hash_duplicates(drive: Optional[str] = None) -> dict:
    """
    Scan files on one or all configured drives for exact-byte duplicates.
    Groups candidates by file size first, computing SHA-256 only for size collisions.
    """
    if drive and drive in DRIVES:
        target_drives = {drive: DRIVES[drive]}
    elif drive:
        return {"groups": [], "total_groups": 0, "total_duplicate_files": 0}
    else:
        target_drives = DRIVES

    skip_dirs = SKIP_SCAN_DIRS | CACHE_SUBDIR_NAMES | {".nodecloud_trash", ".nodecloud_backup"}
    by_size: dict[int, list[tuple[str, Path, Path, float]]] = {}

    for drv, raw_path in target_drives.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()
        for dp, dns, fns in os.walk(root, followlinks=False):
            dns[:] = [d for d in dns if not d.startswith(".") and d.lower() not in skip_dirs]
            for fn in fns:
                if fn.startswith(".") or is_ytdlp_temp_file(fn):
                    continue
                fpath = Path(dp) / fn
                try:
                    st = fpath.stat()
                except OSError:
                    continue
                if st.st_size <= 0:
                    continue
                by_size.setdefault(st.st_size, []).append((drv, root, fpath, st.st_mtime))

    known_titles = _lookup_titles()
    groups = []
    total_dup_files = 0

    for sz, candidates in by_size.items():
        if len(candidates) < 2:
            continue
        by_hash: dict[str, list[dict]] = {}
        for drv, root, fpath, mtime in candidates:
            try:
                sha = compute_sha256(fpath)
            except OSError:
                continue
            rel = fpath.relative_to(root).as_posix()
            title = known_titles.get((drv, rel)) or fpath.stem
            by_hash.setdefault(sha, []).append(
                {
                    "drive": drv,
                    "rel_path": rel,
                    "title": title,
                    "modified_at": datetime.fromtimestamp(mtime).strftime("%Y-%m-%d %H:%M:%S"),
                }
            )
        for sha, files in by_hash.items():
            if len(files) >= 2:
                files.sort(key=lambda f: (f["drive"], f["rel_path"]))
                groups.append(
                    {
                        "hash": sha,
                        "size_bytes": sz,
                        "files": files,
                    }
                )
                total_dup_files += len(files) - 1

    groups.sort(key=lambda g: g["size_bytes"] * (len(g["files"]) - 1), reverse=True)
    return {
        "groups": groups,
        "total_groups": len(groups),
        "total_duplicate_files": total_dup_files,
    }


def find_surviving_hash_copy(
    expected_sha: str,
    expected_size: int,
    exclude_resolved: set[Path],
    candidate_survivor: Optional[tuple[Path, Path]] = None,
) -> bool:
    """
    Confirm at least one intact file outside `exclude_resolved` has the exact same SHA-256 hash.
    """
    if candidate_survivor is not None:
        _, surv_path = candidate_survivor
        try:
            surv_resolved = surv_path.resolve()
            if surv_resolved not in exclude_resolved and surv_resolved.is_file():
                if surv_resolved.stat().st_size == expected_size and compute_sha256(surv_resolved) == expected_sha:
                    return True
        except OSError:
            pass

    skip_dirs = SKIP_SCAN_DIRS | {".nodecloud_trash", ".nodecloud_backup", ".nodecloud_uploads"}
    for _drv, raw_path in DRIVES.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        root = root.resolve()
        for dp, dns, fns in os.walk(root, followlinks=False):
            dns[:] = [d for d in dns if not d.startswith(".") and d.lower() not in skip_dirs]
            for fn in fns:
                if fn.startswith(".") or is_ytdlp_temp_file(fn):
                    continue
                fpath = Path(dp) / fn
                try:
                    resolved = fpath.resolve()
                    if resolved in exclude_resolved or not resolved.is_file():
                        continue
                    if resolved.stat().st_size != expected_size:
                        continue
                    if compute_sha256(resolved) == expected_sha:
                        return True
                except OSError:
                    continue
    return False


_EDITION_RE = re.compile(
    r"\b(live|remix|acoustic|instrumental|karaoke|cover|sped\s+up|slowed|reverb|nightcore|demo|unplugged|orchestral|radio\s+edit)\b",
    re.IGNORECASE,
)


def _norm_meta(val: str) -> str:
    s = unicodedata.normalize("NFKC", val or "").strip().lower()
    s = re.sub(r"^\d+\s*[-._)]\s*", "", s)
    s = re.sub(r"[^\w\s]", " ", s, flags=re.UNICODE)
    return re.sub(r"\s+", " ", s).strip()


def _edition_signature(title: str, rel_path: str) -> tuple[str, ...]:
    combined = f"{title or ''} {Path(rel_path or '').stem}"
    found = {m.group(1).lower().replace("  ", " ") for m in _EDITION_RE.finditer(combined)}
    return tuple(sorted(found))


def scan_similar_music_duplicates(drive: Optional[str] = None) -> dict:
    """Group online tracks sharing normalized (title, artist), edition, and duration within +-5s.

    Excludes distinct editions (Live, Remix, Acoustic, Instrumental, etc.) and groups
    where all tracks have the exact same SHA-256 (already handled by Exact Files).
    """
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT t.id, t.drive, t.rel_path, t.filename, t.title, t.artist, t.album,
                       t.duration, t.file_size, t.file_hash,
                       COALESCE(SUM(p.completed), 0) AS plays
                FROM tracks t
                LEFT JOIN play_logs p ON p.track_id = t.id
                GROUP BY t.id
                ORDER BY t.title COLLATE NOCASE ASC, t.id ASC
                """
            ).fetchall()
        finally:
            conn.close()

    buckets: dict[tuple[str, str, tuple[str, ...]], list[dict]] = {}
    for r in rows:
        drv = r["drive"]
        if drive and drv != drive:
            continue
        raw_root = DRIVES.get(drv)
        if not raw_root:
            continue
        fp = Path(raw_root) / normalize_rel_path(r["rel_path"])
        if not fp.is_file():
            continue

        title = (r["title"] or "").strip() or Path(r["filename"] or r["rel_path"]).stem
        artist = (r["artist"] or "").strip() or "Unknown Artist"
        nt = _norm_meta(title)
        na = _norm_meta(artist)
        if not nt:
            continue
        ed = _edition_signature(title, r["rel_path"])
        td = dict(r)
        td["_path"] = fp
        buckets.setdefault((nt, na, ed), []).append(td)

    groups: list[dict] = []
    total_extra = 0
    for (nt, na, _ed), items in buckets.items():
        if len(items) < 2:
            continue
        # Cluster within +-5s duration
        used = [False] * len(items)
        for i in range(len(items)):
            if used[i]:
                continue
            used[i] = True
            cluster = [items[i]]
            d_base = float(items[i].get("duration") or 0.0)
            for j in range(i + 1, len(items)):
                if used[j]:
                    continue
                d_cand = float(items[j].get("duration") or 0.0)
                if d_base > 0 and d_cand > 0 and abs(d_base - d_cand) > 5.0:
                    continue
                used[j] = True
                cluster.append(items[j])

            if len(cluster) < 2:
                continue

            # Exclude groups where every file is byte-identical (exact SHA-256 duplicates)
            shas: set[str] = set()
            for c in cluster:
                try:
                    shas.add(compute_sha256(c["_path"]))
                except OSError:
                    shas.add(f"err_{c['id']}")
            if len(shas) <= 1:
                continue

            # Sort: highest plays, largest file_size, oldest id first
            cluster.sort(
                key=lambda x: (
                    -int(x.get("plays") or 0),
                    -int(x.get("file_size") or 0),
                    int(x["id"]),
                )
            )
            clean_tracks = []
            for c in cluster:
                clean_tracks.append(
                    {
                        "id": int(c["id"]),
                        "drive": c["drive"],
                        "rel_path": c["rel_path"],
                        "filename": c["filename"],
                        "title": c["title"],
                        "artist": c["artist"],
                        "album": c["album"],
                        "duration": float(c.get("duration") or 0.0),
                        "file_size": int(c.get("file_size") or 0),
                        "plays": int(c.get("plays") or 0),
                    }
                )
            groups.append(
                {
                    "group_key": f"{nt}||{na}",
                    "title": clean_tracks[0]["title"],
                    "artist": clean_tracks[0]["artist"],
                    "tracks": clean_tracks,
                }
            )
            total_extra += len(clean_tracks) - 1

    return {
        "groups": groups,
        "total_groups": len(groups),
        "total_extra_tracks": total_extra,
    }


def resolve_similar_music_duplicates(
    keep_track_id: int,
    trash_track_ids: list[int],
    profile_id: int = 1,
) -> dict:
    """Move selected extra song copies to Recycle Bin and merge DB stats onto keep_track_id."""
    trash_ids = [int(x) for x in trash_track_ids if int(x) != int(keep_track_id)]
    if not trash_ids:
        return {"status": "trashed", "keep_track_id": keep_track_id, "trashed_count": 0, "trashed_track_ids": []}

    with _db_lock:
        conn = get_db()
        try:
            keep_row = conn.execute(
                "SELECT id, drive, rel_path FROM tracks WHERE id = ?",
                (keep_track_id,),
            ).fetchone()
            if not keep_row:
                raise ValueError(f"keep_track_id {keep_track_id} not found")
            k_raw = DRIVES.get(keep_row["drive"])
            if not k_raw or not (Path(k_raw) / normalize_rel_path(keep_row["rel_path"])).is_file():
                raise ValueError("Kept track file is not available on an online drive")

            targets = []
            for tid in trash_ids:
                row = conn.execute(
                    "SELECT id, drive, rel_path FROM tracks WHERE id = ?",
                    (tid,),
                ).fetchone()
                if not row:
                    continue
                t_raw = DRIVES.get(row["drive"])
                if not t_raw:
                    raise ValueError(f"Drive {row['drive']} is offline")
                root = Path(t_raw).resolve()
                fp = (root / normalize_rel_path(row["rel_path"])).resolve()
                if not fp.is_file():
                    raise ValueError(f"Track file missing: {row['drive']}/{row['rel_path']}")
                targets.append((int(row["id"]), row["drive"], root, fp))
        finally:
            conn.close()

    trashed_ids: list[int] = []
    for tid, drv, root, fp in targets:
        # Reassign user history, playlists, and favorites to keep_track_id BEFORE move_to_trash
        # (since move_to_trash cleans up playlist_tracks/track_favorites for the trashed track_id)
        with _db_lock:
            conn = get_db()
            try:
                conn.execute("UPDATE play_logs SET track_id = ? WHERE track_id = ?", (keep_track_id, tid))
                pl_rows = conn.execute(
                    "SELECT id, playlist_id FROM playlist_tracks WHERE track_id = ?",
                    (tid,),
                ).fetchall()
                for plr in pl_rows:
                    exists = conn.execute(
                        "SELECT 1 FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                        (plr["playlist_id"], keep_track_id),
                    ).fetchone()
                    if exists:
                        conn.execute("DELETE FROM playlist_tracks WHERE id = ?", (plr["id"],))
                    else:
                        conn.execute(
                            "UPDATE playlist_tracks SET track_id = ? WHERE id = ?",
                            (keep_track_id, plr["id"]),
                        )
                conn.execute(
                    """
                    INSERT OR IGNORE INTO track_favorites (profile_id, track_id, created_at)
                    SELECT profile_id, ?, created_at FROM track_favorites WHERE track_id = ?
                    """,
                    (keep_track_id, tid),
                )
                conn.execute("DELETE FROM track_favorites WHERE track_id = ?", (tid,))
                conn.execute("UPDATE playback_sessions SET track_id = ? WHERE track_id = ?", (keep_track_id, tid))
                conn.commit()
            finally:
                conn.close()
        move_to_trash(drv, fp, root, item_type="music", profile_id=profile_id)
        with _db_lock:
            conn = get_db()
            try:
                cleanup_track_ids(conn, [tid])
                conn.commit()
            finally:
                conn.close()
        trashed_ids.append(tid)

    return {
        "status": "trashed",
        "keep_track_id": keep_track_id,
        "trashed_count": len(trashed_ids),
        "trashed_track_ids": trashed_ids,
    }
