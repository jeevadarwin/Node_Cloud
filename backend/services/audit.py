from datetime import datetime, timedelta, timezone
from typing import Optional

from fastapi import Request

from backend.core.auth import redact_secret_text
from backend.core.database import _db_lock, get_db


def _utc_iso_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def record_audit(
    action: str,
    target: str = "",
    details: str = "",
    status: str = "ok",
    request: Optional[Request] = None,
    actor_device_id: Optional[int] = None,
    actor_name: str = "",
    actor_ip: str = "",
) -> None:
    """Write a redacted audit log entry into SQLite audit_logs."""
    if request is not None:
        auth_ctx = getattr(request.state, "auth", None) or {}
        if actor_device_id is None:
            actor_device_id = auth_ctx.get("device_id")
        if not actor_name:
            actor_name = str(auth_ctx.get("device_name") or "")
        if not actor_ip and request.client:
            actor_ip = str(request.client.host or "")

    if not actor_name:
        actor_name = "Localhost Admin" if actor_ip in {"127.0.0.1", "::1"} else "System"

    safe_target = redact_secret_text(str(target or ""))[:300]
    safe_details = redact_secret_text(str(details or ""))[:500]
    now_iso = _utc_iso_now()

    try:
        with _db_lock:
            conn = get_db()
            try:
                conn.execute(
                    """
                    INSERT INTO audit_logs (created_at, actor_device_id, actor_name, actor_ip, action, target, details, status)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        now_iso,
                        actor_device_id,
                        actor_name[:120],
                        actor_ip[:64],
                        str(action)[:80],
                        safe_target,
                        safe_details,
                        str(status)[:32],
                    ),
                )
                conn.commit()
            finally:
                conn.close()
    except Exception:
        pass


def list_audit_logs(limit: int = 100, action: str = "") -> list[dict]:
    lim = max(1, min(500, int(limit)))
    act = (action or "").strip()
    with _db_lock:
        conn = get_db()
        try:
            if act:
                rows = conn.execute(
                    "SELECT * FROM audit_logs WHERE action = ? ORDER BY id DESC LIMIT ?",
                    (act, lim),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM audit_logs ORDER BY id DESC LIMIT ?",
                    (lim,),
                ).fetchall()
            return [dict(r) for r in rows]
        finally:
            conn.close()


def trim_audit_logs(retention_days: int = 90, max_rows: int = 10000) -> int:
    cutoff = (datetime.now(timezone.utc) - timedelta(days=retention_days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    removed = 0
    try:
        with _db_lock:
            conn = get_db()
            try:
                cur1 = conn.execute("DELETE FROM audit_logs WHERE created_at < ?", (cutoff,))
                removed += cur1.rowcount
                cur2 = conn.execute(
                    """
                    DELETE FROM audit_logs
                    WHERE id NOT IN (
                        SELECT id FROM audit_logs ORDER BY id DESC LIMIT ?
                    )
                    """,
                    (max_rows,),
                )
                removed += cur2.rowcount
                conn.commit()
            finally:
                conn.close()
    except Exception:
        pass
    return removed
