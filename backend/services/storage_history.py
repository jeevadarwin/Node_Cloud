import json
import shutil
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Optional

import backend.core.config as cfg_mod
from backend.core.config import get_drive_tier, get_fastest_online_drive, get_volume_id
from backend.core.database import _db_lock, get_db

_SNAPSHOT_INTERVAL_HOURS = 6
_RETENTION_DAYS = 90


def compute_deduped_storage_summary() -> dict:
    """Inspect all configured drives and deduplicate capacity totals by physical volume_id."""
    gb = 1024 ** 3
    drives_out: list[dict] = []
    seen_volumes: dict[str, dict] = {}
    online_drives_count = 0
    fastest_info = get_fastest_online_drive()
    cache_drive_key = fastest_info[0] if fastest_info else None

    for name, raw_path in cfg_mod.DRIVES.items():
        root = Path(raw_path)
        tier = get_drive_tier(name)
        is_cache_drv = (cache_drive_key == name)
        try:
            root.mkdir(parents=True, exist_ok=True)
            usage = shutil.disk_usage(root)
            vol_id = get_volume_id(root)
            total_b = int(usage.total)
            used_b = int(usage.used)
            free_b = int(usage.free)
            used_pct = round((used_b / total_b) * 100, 1) if total_b > 0 else 0.0
            online_drives_count += 1

            drives_out.append(
                {
                    "drive": name,
                    "path": str(root),
                    "volume_id": vol_id,
                    "speed_tier": tier,
                    "is_cache_drive": is_cache_drv,
                    "available": True,
                    "total_bytes": total_b,
                    "used_bytes": used_b,
                    "free_bytes": free_b,
                    "total_gb": round(total_b / gb, 2),
                    "used_gb": round(used_b / gb, 2),
                    "free_gb": round(free_b / gb, 2),
                    "used_percent": used_pct,
                }
            )
            if vol_id not in seen_volumes:
                seen_volumes[vol_id] = {
                    "volume_id": vol_id,
                    "total_bytes": total_b,
                    "used_bytes": used_b,
                    "free_bytes": free_b,
                    "drives": [name],
                }
            else:
                seen_volumes[vol_id]["drives"].append(name)
        except OSError as exc:
            drives_out.append(
                {
                    "drive": name,
                    "path": raw_path,
                    "volume_id": "",
                    "speed_tier": tier,
                    "is_cache_drive": False,
                    "available": False,
                    "total_bytes": 0,
                    "used_bytes": 0,
                    "free_bytes": 0,
                    "total_gb": 0.0,
                    "used_gb": 0.0,
                    "free_gb": 0.0,
                    "used_percent": 0.0,
                    "error": str(exc),
                }
            )

    physical_volumes = list(seen_volumes.values())
    total_bytes = sum(v["total_bytes"] for v in physical_volumes)
    used_bytes = sum(v["used_bytes"] for v in physical_volumes)
    free_bytes = sum(v["free_bytes"] for v in physical_volumes)

    return {
        "drives": drives_out,
        "physical_volumes": physical_volumes,
        "online_volumes_count": len(physical_volumes),
        "online_drives_count": online_drives_count,
        "total_drives_count": len(cfg_mod.DRIVES),
        "total_bytes": total_bytes,
        "used_bytes": used_bytes,
        "free_bytes": free_bytes,
    }


def compute_category_breakdown(used_bytes: int, drive_names: Optional[list[str]] = None) -> dict:
    # Scope indexed files to the selected physical volume when requested.
    if drive_names is not None and not drive_names:
        return dict.fromkeys(("photos", "videos", "music", "books"), 0) | {"other": used_bytes}
    clause = " AND drive IN (" + ",".join("?" for _ in drive_names) + ")" if drive_names is not None else ""
    params = tuple(drive_names or [])
    with _db_lock:
        conn = get_db()
        try:
            photos_bytes = int(conn.execute("SELECT COALESCE(SUM(file_size), 0) FROM media WHERE media_type = 'image'" + clause, params).fetchone()[0])
            gallery_vid_bytes = int(conn.execute("SELECT COALESCE(SUM(file_size), 0) FROM media WHERE media_type = 'video'" + clause, params).fetchone()[0])
            videos_table_bytes = int(conn.execute("SELECT COALESCE(SUM(size_bytes), 0) FROM videos WHERE 1=1" + clause, params).fetchone()[0])
            music_bytes = int(conn.execute("SELECT COALESCE(SUM(file_size), 0) FROM tracks WHERE 1=1" + clause, params).fetchone()[0])
            book_rows = conn.execute("SELECT drive, file_path FROM books WHERE 1=1" + clause, params).fetchall()
        finally:
            conn.close()
    books_bytes = 0
    for br in book_rows:
        raw_root = cfg_mod.DRIVES.get(br["drive"])
        if not raw_root:
            continue
        fp = Path(raw_root) / br["file_path"]
        try:
            if fp.exists() and fp.is_file():
                books_bytes += fp.stat().st_size
        except OSError:
            pass

    videos_bytes = videos_table_bytes + gallery_vid_bytes
    known_bytes = photos_bytes + videos_bytes + music_bytes + books_bytes
    other_bytes = max(0, used_bytes - known_bytes) if used_bytes > 0 else 0
    return {
        "photos": photos_bytes,
        "videos": videos_bytes,
        "music": music_bytes,
        "books": books_bytes,
        "other": other_bytes,
    }


def record_storage_snapshot(force: bool = False) -> Optional[dict]:
    """Record a deduplicated storage snapshot at most once every 6 hours (unless force=True)."""
    now = datetime.now(timezone.utc)
    now_str = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    cutoff_prune = (now - timedelta(days=_RETENTION_DAYS)).strftime("%Y-%m-%dT%H:%M:%SZ")

    if not force:
        with _db_lock:
            conn = get_db()
            try:
                row = conn.execute("SELECT MAX(recorded_at) AS latest FROM storage_history").fetchone()
                latest_raw = row["latest"] if row else None
            finally:
                conn.close()
        if latest_raw:
            try:
                latest_dt = datetime.strptime(latest_raw[:20], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
                if (now - latest_dt) < timedelta(hours=_SNAPSHOT_INTERVAL_HOURS):
                    return None
            except ValueError:
                pass

    vol_summary = compute_deduped_storage_summary()
    breakdown = compute_category_breakdown(vol_summary["used_bytes"])
    volumes_json = json.dumps(vol_summary["physical_volumes"])

    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO storage_history (
                    recorded_at, total_bytes, used_bytes, free_bytes,
                    photos_bytes, videos_bytes, music_bytes, books_bytes, other_bytes, volumes_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    now_str,
                    vol_summary["total_bytes"],
                    vol_summary["used_bytes"],
                    vol_summary["free_bytes"],
                    breakdown["photos"],
                    breakdown["videos"],
                    breakdown["music"],
                    breakdown["books"],
                    breakdown["other"],
                    volumes_json,
                ),
            )
            conn.execute("DELETE FROM storage_history WHERE recorded_at < ?", (cutoff_prune,))
            conn.commit()
        finally:
            conn.close()

    return {
        "recorded_at": now_str,
        "total_bytes": vol_summary["total_bytes"],
        "used_bytes": vol_summary["used_bytes"],
        "free_bytes": vol_summary["free_bytes"],
    }


def get_storage_history(range_str: str = "7d") -> dict:
    clean_range = "30d" if str(range_str).strip().lower() == "30d" else "7d"
    days = 30 if clean_range == "30d" else 7
    cutoff = (datetime.now(timezone.utc) - timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")

    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT recorded_at, total_bytes, used_bytes, free_bytes
                FROM storage_history
                WHERE recorded_at >= ?
                ORDER BY recorded_at ASC, id ASC
                """,
                (cutoff,),
            ).fetchall()
        finally:
            conn.close()

    points = [dict(r) for r in rows]
    delta_bytes = (points[-1]["used_bytes"] - points[0]["used_bytes"]) if len(points) >= 2 else 0
    return {
        "range": clean_range,
        "points": points,
        "delta_bytes": delta_bytes,
    }
