import json
import os
import shutil
import subprocess
import time
from datetime import datetime
from pathlib import Path
from typing import Optional

from backend.core.config import DRIVES, get_drive_tier, get_fastest_online_drive
from backend.core.database import _db_lock, get_db
from backend.services.scanner import get_backup_dirs

_HEALTH_CACHE: dict[str, object] = {"ts": 0.0, "data": None}
_HEALTH_TTL_SECONDS = 300.0


def _query_windows_disk_health() -> dict[str, dict]:
    """Query physical disk & storage reliability counters on Windows without raising on USB enclosures."""
    if os.name != "nt":
        return {}
    ps_script = (
        "Get-Partition | Where-Object { $_.DriveLetter } | ForEach-Object { "
        "$dl = [string]$_.DriveLetter; "
        "$disk = Get-Disk -Number $_.DiskNumber -ErrorAction SilentlyContinue; "
        "$pd = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DeviceId -eq [string]$_.DiskNumber } | Select-Object -First 1; "
        "if (-not $pd -and $disk) { $pd = Get-PhysicalDisk -FriendlyName $disk.FriendlyName -ErrorAction SilentlyContinue | Select-Object -First 1 }; "
        "$rc = if ($pd) { $pd | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue } else { $null }; "
        "[PSCustomObject]@{ "
        "drive_letter = $dl; "
        "friendly_name = if ($pd) { [string]$pd.FriendlyName } elseif ($disk) { [string]$disk.FriendlyName } else { '' }; "
        "media_type = if ($pd) { [string]$pd.MediaType } else { 'Unspecified' }; "
        "health_status = if ($pd) { [string]$pd.HealthStatus } elseif ($disk) { [string]$disk.HealthStatus } else { 'Unknown' }; "
        "operational_status = if ($pd) { [string]$pd.OperationalStatus } elseif ($disk) { [string]$disk.OperationalStatus } else { 'Unknown' }; "
        "temperature = if ($rc -and $null -ne $rc.Temperature) { [int]$rc.Temperature } else { $null }; "
        "wear = if ($rc -and $null -ne $rc.Wear) { [int]$rc.Wear } else { $null }; "
        "read_errors = if ($rc -and $null -ne $rc.ReadErrorsUncorrected) { [int]$rc.ReadErrorsUncorrected } else { $null }; "
        "write_errors = if ($rc -and $null -ne $rc.WriteErrorsUncorrected) { [int]$rc.WriteErrorsUncorrected } else { $null }; "
        "power_on_hours = if ($rc -and $null -ne $rc.PowerOnHours) { [int]$rc.PowerOnHours } else { $null } "
        "} } | ConvertTo-Json -Compress"
    )
    try:
        proc = subprocess.run(
            ["powershell", "-NoProfile", "-Command", ps_script],
            capture_output=True,
            text=True,
            timeout=8,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        raw = (proc.stdout or "").strip()
        if proc.returncode != 0 or not raw:
            return {}
        parsed = json.loads(raw)
        items = parsed if isinstance(parsed, list) else [parsed]
        out: dict[str, dict] = {}
        for it in items:
            if not isinstance(it, dict):
                continue
            dl = str(it.get("drive_letter") or "").strip().upper()
            if dl:
                out[dl] = it
        return out
    except Exception:
        return {}


def _capacity_status(used_pct: float) -> str:
    if used_pct >= 92.0:
        return "critical"
    if used_pct >= 80.0:
        return "warning"
    return "ok"


def _normalize_health_status(disk_info: dict, used_pct: float) -> str:
    if used_pct >= 92.0:
        return "Critical"
    raw_h = str(disk_info.get("health_status") or "").strip().lower()
    op_h = str(disk_info.get("operational_status") or "").strip().lower()
    read_err = int(disk_info.get("read_errors") or 0)
    write_err = int(disk_info.get("write_errors") or 0)

    if raw_h in {"unhealthy", "critical", "failed", "failing"} or op_h in {"error", "lost communication", "no contact"}:
        return "Critical"
    if read_err > 0 or write_err > 0 or raw_h in {"warning", "degraded", "stressed"} or op_h == "degraded" or used_pct >= 80.0:
        return "Warning"
    if raw_h == "healthy":
        return "Healthy"
    return "Unknown"


def record_backup_run(
    backup_type: str,
    status: str,
    *,
    device_id: Optional[int] = None,
    profile_id: int = 1,
    started_at: Optional[str] = None,
    completed_at: Optional[str] = None,
    files_scanned: int = 0,
    files_uploaded: int = 0,
    files_skipped: int = 0,
    files_failed: int = 0,
    verified_bytes: int = 0,
    error_message: Optional[str] = None,
) -> int:
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    st_at = started_at or now_str
    comp_at = completed_at if completed_at is not None else (None if status == "running" else now_str)
    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute(
                """
                INSERT INTO backup_runs (
                    backup_type, device_id, profile_id, started_at, completed_at,
                    files_scanned, files_uploaded, files_skipped, files_failed,
                    verified_bytes, status, error_message
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    backup_type,
                    device_id,
                    int(profile_id or 1),
                    st_at,
                    comp_at,
                    int(files_scanned or 0),
                    int(files_uploaded or 0),
                    int(files_skipped or 0),
                    int(files_failed or 0),
                    int(verified_bytes or 0),
                    status,
                    error_message,
                ),
            )
            conn.commit()
            return int(cur.lastrowid)
        finally:
            conn.close()


def list_backup_history(limit: int = 25, profile_id: int = 1, is_owner: bool = True) -> list[dict]:
    lim = max(1, min(200, int(limit)))
    with _db_lock:
        conn = get_db()
        try:
            if is_owner:
                rows = conn.execute(
                    "SELECT * FROM backup_runs ORDER BY id DESC LIMIT ?",
                    (lim,),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM backup_runs WHERE backup_type = 'phone_sync' AND profile_id = ? ORDER BY id DESC LIMIT ?",
                    (int(profile_id), lim),
                ).fetchall()
            return [dict(r) for r in rows]
        finally:
            conn.close()


def _summarize_backup_type(conn, backup_type: str, profile_id: Optional[int] = None) -> dict:
    where = "backup_type = ?"
    params: list = [backup_type]
    if profile_id is not None:
        where += " AND profile_id = ?"
        params.append(int(profile_id))

    last_ok = conn.execute(
        f"SELECT completed_at, started_at FROM backup_runs WHERE {where} AND status IN ('success', 'partial') ORDER BY id DESC LIMIT 1",
        tuple(params),
    ).fetchone()
    latest = conn.execute(
        f"SELECT * FROM backup_runs WHERE {where} ORDER BY id DESC LIMIT 1",
        tuple(params),
    ).fetchone()
    return {
        "last_successful_at": (last_ok["completed_at"] or last_ok["started_at"]) if last_ok else "",
        "last_attempted_at": (latest["completed_at"] or latest["started_at"]) if latest else "",
        "last_status": latest["status"] if latest else "never",
        "last_error": latest["error_message"] if latest else None,
        "files_scanned": int(latest["files_scanned"] or 0) if latest else 0,
        "files_uploaded": int(latest["files_uploaded"] or 0) if latest else 0,
        "files_skipped": int(latest["files_skipped"] or 0) if latest else 0,
        "files_failed": int(latest["files_failed"] or 0) if latest else 0,
        "verified_bytes": int(latest["verified_bytes"] or 0) if latest else 0,
    }


def get_storage_health(force_refresh: bool = False) -> dict:
    now = time.time()
    cached = _HEALTH_CACHE.get("data")
    if not force_refresh and cached is not None and (now - float(_HEALTH_CACHE.get("ts") or 0.0)) < _HEALTH_TTL_SECONDS:
        return cached  # type: ignore[return-value]

    win_disks = _query_windows_disk_health()
    fastest_info = get_fastest_online_drive()
    cache_drive_key = fastest_info[0] if fastest_info else None
    gb = 1024 ** 3
    drives_out = []

    for name, raw_path in DRIVES.items():
        root = Path(raw_path)
        tier = get_drive_tier(name)
        is_cache_drv = (cache_drive_key == name)
        letter = ""
        resolved_str = str(raw_path)
        try:
            resolved_str = str(root.resolve())
        except OSError:
            pass
        if len(resolved_str) >= 2 and resolved_str[1] == ":" and resolved_str[0].isalpha():
            letter = resolved_str[0].upper()

        disk_info = win_disks.get(letter, {})
        has_smart = any(
            disk_info.get(k) is not None
            for k in ("temperature", "wear", "read_errors", "write_errors", "power_on_hours")
        )

        try:
            if not root.exists():
                raise OSError("Drive path does not exist")
            usage = shutil.disk_usage(root)
            used_pct = round((usage.used / usage.total) * 100, 1) if usage.total > 0 else 0.0
            cap_status = _capacity_status(used_pct)
            norm_health = _normalize_health_status(disk_info, used_pct)
            drives_out.append(
                {
                    "drive": name,
                    "path": str(raw_path),
                    "drive_letter": letter,
                    "speed_tier": tier,
                    "is_cache_drive": is_cache_drv,
                    "available": True,
                    "total_gb": round(usage.total / gb, 2),
                    "used_gb": round(usage.used / gb, 2),
                    "free_gb": round(usage.free / gb, 2),
                    "used_percent": used_pct,
                    "capacity_status": cap_status,
                    "friendly_name": disk_info.get("friendly_name", ""),
                    "media_type": disk_info.get("media_type", "Unspecified"),
                    "health_status": norm_health,
                    "operational_status": disk_info.get("operational_status") or "Unknown",
                    "smart_supported": has_smart,
                    "temperature": disk_info.get("temperature"),
                    "wear": disk_info.get("wear"),
                    "read_errors": disk_info.get("read_errors"),
                    "write_errors": disk_info.get("write_errors"),
                    "power_on_hours": disk_info.get("power_on_hours"),
                }
            )
        except OSError:
            drives_out.append(
                {
                    "drive": name,
                    "path": str(raw_path),
                    "drive_letter": letter,
                    "speed_tier": tier,
                    "is_cache_drive": False,
                    "available": False,
                    "total_gb": 0.0,
                    "used_gb": 0.0,
                    "free_gb": 0.0,
                    "used_percent": 0.0,
                    "capacity_status": "offline",
                    "friendly_name": disk_info.get("friendly_name", ""),
                    "media_type": disk_info.get("media_type", "Unspecified"),
                    "health_status": "Offline",
                    "operational_status": "Disconnected",
                    "smart_supported": False,
                    "temperature": None,
                    "wear": None,
                    "read_errors": None,
                    "write_errors": None,
                    "power_on_hours": None,
                }
            )

    with _db_lock:
        conn = get_db()
        try:
            phone_summary = _summarize_backup_type(conn, "phone_sync")
            db_summary = _summarize_backup_type(conn, "db_backup")
            trash_row = conn.execute(
                "SELECT COUNT(*), COALESCE(SUM(size_bytes), 0) FROM trash_items"
            ).fetchone()
            trash_count = int(trash_row[0] or 0)
            trash_bytes = int(trash_row[1] or 0)
        finally:
            conn.close()

    if not db_summary["last_successful_at"]:
        last_db_ts = 0.0
        for bdir in get_backup_dirs():
            for fname in ("media_backup.db", "music_stats_backup.json"):
                fp = bdir / fname
                if fp.exists():
                    try:
                        last_db_ts = max(last_db_ts, fp.stat().st_mtime)
                    except OSError:
                        pass
        if last_db_ts > 0:
            db_summary["last_successful_at"] = datetime.fromtimestamp(last_db_ts).strftime("%Y-%m-%d %H:%M:%S")

    result = {
        "checked_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "cache_ttl_seconds": int(_HEALTH_TTL_SECONDS),
        "drives": drives_out,
        "backup_status": {
            "phone_media_backup": phone_summary,
            "database_backup": db_summary,
            "last_phone_backup_at": phone_summary["last_successful_at"],
            "last_db_backup_at": db_summary["last_successful_at"],
            "trash_item_count": trash_count,
            "trash_bytes": trash_bytes,
        },
    }
    _HEALTH_CACHE["ts"] = now
    _HEALTH_CACHE["data"] = result
    return result
