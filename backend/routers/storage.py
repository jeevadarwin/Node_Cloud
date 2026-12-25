import shutil
from datetime import datetime, timedelta
from pathlib import Path

from fastapi import APIRouter, Query

from backend.core.auth import SERVER_API_TOKEN
from backend.core.config import DRIVES
from backend.core.database import _db_lock, get_db

router = APIRouter()


@router.get("/api/ping")
async def api_ping():
    return {"ok": True, "auth_required": bool(SERVER_API_TOKEN)}


@router.get("/api/storage")
async def get_storage():
    result = []
    gb = 1024 ** 3
    for name, raw_path in DRIVES.items():
        root = Path(raw_path)
        try:
            root.mkdir(parents=True, exist_ok=True)
            usage = shutil.disk_usage(root)
            total_gb = round(usage.total / gb, 2)
            used_gb = round(usage.used / gb, 2)
            free_gb = round(usage.free / gb, 2)
            used_pct = round((usage.used / usage.total) * 100, 1) if usage.total > 0 else 0.0
            result.append(
                {
                    "drive": name,
                    "path": str(root),
                    "available": True,
                    "total_gb": total_gb,
                    "used_gb": used_gb,
                    "free_gb": free_gb,
                    "used_percent": used_pct,
                }
            )
        except OSError as exc:
            result.append(
                {
                    "drive": name,
                    "path": raw_path,
                    "available": False,
                    "total_gb": 0.0,
                    "used_gb": 0.0,
                    "free_gb": 0.0,
                    "used_percent": 0.0,
                    "error": str(exc),
                }
            )
    return {"drives": result}


@router.get("/api/recent")
async def get_recent_30_days(days: int = Query(30, ge=1, le=90)):
    """Return all photos, videos, and tracks added in the last N days, newest first."""
    cutoff = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d %H:%M:%S")
    items = []
    with _db_lock:
        conn = get_db()
        try:
            for r in conn.execute(
                "SELECT id, filename AS name, media_type AS type, taken_at AS date_time, drive, rel_path FROM media WHERE taken_at >= ? ORDER BY taken_at DESC LIMIT 100",
                (cutoff,),
            ).fetchall():
                items.append(dict(r))
            for r in conn.execute(
                "SELECT id, title AS name, 'audio' AS type, added_at AS date_time, drive, rel_path FROM tracks WHERE added_at >= ? ORDER BY added_at DESC LIMIT 100",
                (cutoff,),
            ).fetchall():
                items.append(dict(r))
            for r in conn.execute(
                "SELECT id, title AS name, 'video' AS type, added_at AS date_time, drive, rel_path FROM videos WHERE added_at >= ? ORDER BY added_at DESC LIMIT 100",
                (cutoff,),
            ).fetchall():
                items.append(dict(r))
        finally:
            conn.close()
    items.sort(key=lambda x: x.get("date_time") or "", reverse=True)
    return {"items": items[:100]}
