import asyncio
import shutil
import threading
import time
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, HTTPException, Query, Request
from pydantic import BaseModel

from backend.core.auth import (
    create_signed_params,
    get_request_profile,
    get_request_profile_id,
    get_server_identity,
    get_sync_key,
    is_auth_enabled,
    list_authorized_devices,
    renew_device_token,
    revoke_device_token,
)
import backend.core.config as cfg_mod
from backend.core.config import DRIVES
from backend.core.database import _db_lock, get_db
from backend.services.audit import list_audit_logs, record_audit
from backend.services.health import get_storage_health, list_backup_history, record_backup_run
from backend.services.storage_history import compute_deduped_storage_summary, get_storage_history
from backend.services.trash import process_pending_purges

router = APIRouter()
_LAST_PENDING_PURGE_TS = 0.0


class SignUrlRequest(BaseModel):
    path: str
    ttl_seconds: int = 1800


@router.get("/api/ping")
async def api_ping():
    return {
        "ok": True,
        "auth_required": is_auth_enabled(),
        **get_server_identity(),
    }


@router.post("/api/auth/sign")
async def sign_media_url(payload: SignUrlRequest):
    return create_signed_params(payload.path, payload.ttl_seconds)


@router.get("/api/auth/me")
async def auth_me(request: Request):
    ctx = getattr(request.state, "auth", None) or {}
    prof = getattr(request.state, "profile", None) or {}
    sync_cfg = cfg_mod.get_url_sync_config()
    return {
        "device_id": ctx.get("device_id"),
        "device_name": ctx.get("device_name") or "Unknown",
        "role": ctx.get("role") or "admin",
        "expires_at": ctx.get("expires_at"),
        "profile_id": prof.get("id", 1),
        "profile_name": prof.get("name", "Owner"),
        "profile_slug": prof.get("slug", "owner"),
        "avatar_color": prof.get("avatar_color", "#4F46E5"),
        "is_owner": bool(prof.get("is_owner", 1)),
        "active_remote_url": cfg_mod.REMOTE_URL,
        "sync_pointer_url": sync_cfg.get("sync_pointer_url", ""),
        "sync_key": get_sync_key(),
        **get_server_identity(),
    }


@router.post("/api/auth/renew")
async def auth_renew(request: Request):
    ctx = getattr(request.state, "auth", None) or {}
    device_id = ctx.get("device_id")
    if device_id is None:
        raise HTTPException(status_code=400, detail="Only per-device tokens support /api/auth/renew")
    res = renew_device_token(int(device_id))
    record_audit(
        "token_renewed",
        target=f"device:{device_id}",
        details=f"expires_at={res['expires_at']}",
        request=request,
    )
    return res


@router.get("/api/devices")
async def list_devices_api():
    return {"devices": list_authorized_devices()}


@router.post("/api/devices/{device_id}/revoke")
async def revoke_device_api(device_id: int, request: Request):
    ok = revoke_device_token(device_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Device not found")
    record_audit("device_revoked", target=f"device:{device_id}", request=request)
    return {"status": "revoked", "id": device_id}


@router.get("/api/audit")
async def get_audit_logs_api(
    limit: int = Query(100, ge=1, le=500),
    action: str = Query(""),
):
    return {"items": list_audit_logs(limit=limit, action=action)}


@router.get("/api/storage")
async def get_storage():
    global _LAST_PENDING_PURGE_TS
    now_m = time.monotonic()
    if now_m - _LAST_PENDING_PURGE_TS >= 30.0:
        _LAST_PENDING_PURGE_TS = now_m
        threading.Thread(target=process_pending_purges, daemon=True).start()

    summary = compute_deduped_storage_summary()
    return {
        "drives": summary["drives"],
        "physical_volumes": summary["physical_volumes"],
        "online_volumes_count": summary["online_volumes_count"],
        "online_drives_count": summary["online_drives_count"],
        "total_drives_count": summary["total_drives_count"],
        "total_bytes": summary["total_bytes"],
        "used_bytes": summary["used_bytes"],
        "free_bytes": summary["free_bytes"],
    }


@router.get("/api/storage/history")
async def storage_history_endpoint(range: str = Query("7d")):
    return get_storage_history(range)


@router.get("/api/storage/health")
async def storage_health(refresh: bool = Query(False)):
    return await asyncio.to_thread(get_storage_health, refresh)


class SyncRunRecordRequest(BaseModel):
    started_at: Optional[str] = None
    completed_at: Optional[str] = None
    files_scanned: int = 0
    files_uploaded: int = 0
    files_skipped: int = 0
    files_failed: int = 0
    verified_bytes: int = 0
    status: str = "success"
    error_message: Optional[str] = None


@router.post("/api/backups/sync-runs")
async def post_backup_sync_run(payload: SyncRunRecordRequest, request: Request):
    ctx = getattr(request.state, "auth", None) or {}
    pid = get_request_profile_id(request)
    dev_id = ctx.get("device_id")
    st = payload.status if payload.status in {"running", "success", "partial", "failed"} else "success"
    run_id = record_backup_run(
        "phone_sync",
        st,
        device_id=dev_id,
        profile_id=pid,
        started_at=payload.started_at,
        completed_at=payload.completed_at,
        files_scanned=payload.files_scanned,
        files_uploaded=payload.files_uploaded,
        files_skipped=payload.files_skipped,
        files_failed=payload.files_failed,
        verified_bytes=payload.verified_bytes,
        error_message=payload.error_message,
    )
    return {"id": run_id, "status": st}


@router.get("/api/backups/history")
async def get_backup_history(request: Request, limit: int = Query(25, ge=1, le=200)):
    prof = get_request_profile(request)
    items = list_backup_history(
        limit=limit,
        profile_id=prof["id"],
        is_owner=bool(prof.get("is_owner", 1)),
    )
    return {"items": items}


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

    items.sort(key=lambda x: x["date_time"], reverse=True)
    return {"items": items[:150]}
