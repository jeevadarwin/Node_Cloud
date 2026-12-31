import asyncio
import base64
import json
import re
import socket
import subprocess
import sys
import threading
from datetime import datetime
from io import BytesIO
from typing import Dict, List, Optional

import qrcode
import qrcode.image.svg
from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import HTMLResponse
from pydantic import BaseModel

import backend.core.config as cfg_mod
from backend.core.auth import (
    get_admin_csrf_token,
    get_profile_by_id,
    get_server_identity,
    get_sync_key,
    is_localhost_request,
    list_authorized_devices,
    mint_device_token,
    revoke_device_token,
    rotate_all_tokens,
)
from backend.core.config import (
    BASE_DIR,
    CONFIG_PATH,
    DRIVE_TIERS,
    DRIVES,
    SERVER_PORT,
    get_cache_books_dir,
    set_drive_tier,
    set_network_mode,
    set_network_security_config,
    set_tls_enabled,
    set_tunnel_config,
    sync_drive_tiers_in_place,
)
from backend.core.database import _db_lock, ensure_drive_roots, get_db
from backend.core.tls import ensure_local_ca, ensure_tls_certificate, get_cert_info, issue_device_client_cert
from backend.services import health as health_svc
from backend.services.audit import list_audit_logs, record_audit
from backend.services.health import get_storage_health
from backend.services.scanner import scan_all_drives, scan_all_music, scan_all_videos
from backend.services.trash import process_pending_purges
from backend.services.tunnel import tunnel_manager
from backend.services.url_sync import configure_github_gist_sync, get_url_sync_status
from books import scan_books_drives

router = APIRouter()
ADMIN_HTML = BASE_DIR / "backend" / "templates" / "admin.html"


def _require_localhost(request: Request) -> None:
    if not is_localhost_request(request):
        raise HTTPException(status_code=403, detail="Forbidden: localhost only")


def _detect_local_ipv4s() -> list[str]:
    ips: list[str] = []
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
            ip = info[4][0]
            if ip and not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except OSError:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith("127.") and ip not in ips:
            if ip in ips:
                ips.remove(ip)
            ips.insert(0, ip)
    except OSError:
        pass
    if not ips:
        ips.append("127.0.0.1")
    return ips


def _build_qr_svg(payload_text: str) -> str:
    img = qrcode.make(
        payload_text,
        image_factory=qrcode.image.svg.SvgPathImage,
        border=2,
        box_size=8,
    )
    buf = BytesIO()
    img.save(buf)
    return buf.getvalue().decode("utf-8")


class DrivesUpdateRequest(BaseModel):
    drives: Dict[str, str]
    drive_tiers: Optional[Dict[str, str]] = None


class DriveTierUpdateRequest(BaseModel):
    speed_tier: str


class PairDeviceRequest(BaseModel):
    device_name: str = "My Phone"
    host_ip: str = ""
    role: str = "admin"
    expires_days: Optional[int] = None
    profile_id: Optional[int] = None
    create_profile: bool = False
    new_profile_name: Optional[str] = None


class ProfileCreateRequest(BaseModel):
    name: str
    avatar_color: str = "#4F46E5"


class ProfileUpdateRequest(BaseModel):
    name: Optional[str] = None
    avatar_color: Optional[str] = None


class DeviceProfileAssignRequest(BaseModel):
    profile_id: int


def _slugify_profile(name: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "_", (name or "").strip().lower()).strip("_")
    return s or "user"


def _list_profiles_with_counts() -> list[dict]:
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT p.*,
                       (SELECT COUNT(*) FROM authorized_devices d
                        WHERE COALESCE(d.profile_id, 1) = p.id AND COALESCE(d.revoked, 0) = 0) AS device_count
                FROM profiles p
                ORDER BY p.is_owner DESC, p.id ASC
                """
            ).fetchall()
        finally:
            conn.close()
    out = []
    for r in rows:
        out.append(
            {
                "id": int(r["id"]),
                "name": str(r["name"]),
                "slug": str(r["slug"]),
                "avatar_color": str(r["avatar_color"] or "#4F46E5"),
                "is_owner": bool(r["is_owner"]),
                "created_at": r["created_at"],
                "device_count": int(r["device_count"] or 0),
            }
        )
    return out


def _create_profile_in_db(
    name: str,
    avatar_color: str = "#4F46E5",
) -> dict:
    clean_name = (name or "").strip()
    if not clean_name:
        raise HTTPException(status_code=400, detail="Profile name is required")
    color = (avatar_color or "#4F46E5").strip() or "#4F46E5"
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    base_slug = _slugify_profile(clean_name)

    with _db_lock:
        conn = get_db()
        try:
            slug = base_slug
            suffix = 2
            while conn.execute("SELECT 1 FROM profiles WHERE slug = ?", (slug,)).fetchone():
                slug = f"{base_slug}_{suffix}"
                suffix += 1
            cur = conn.execute(
                """
                INSERT INTO profiles (name, slug, avatar_color, is_owner, photo_scope, allowed_drives_json, created_at)
                VALUES (?, ?, ?, 0, 'all', NULL, ?)
                """,
                (clean_name, slug, color, now_str),
            )
            pid = cur.lastrowid
            conn.commit()
        finally:
            conn.close()
    return get_profile_by_id(pid)


class NetworkModeRequest(BaseModel):
    network_mode: str


class TlsModeRequest(BaseModel):
    tls_enabled: bool


class RemoteSecurityConfigRequest(BaseModel):
    remote_url: Optional[str] = None
    strict_signed_auth: Optional[bool] = None
    mtls_enabled: Optional[bool] = None


class TunnelConfigRequest(BaseModel):
    provider: Optional[str] = None
    binary_path: Optional[str] = None
    auto_start: Optional[bool] = None
    rathole_config_path: Optional[str] = None
    cloudflared_token: Optional[str] = None


class OnlineToggleRequest(BaseModel):
    enabled: bool


class TailcatRotateRequest(BaseModel):
    confirm: bool = False


class OnlineSyncConfigRequest(BaseModel):
    github_token: Optional[str] = None
    clear: bool = False


@router.get("/admin", include_in_schema=False, dependencies=[Depends(_require_localhost)])
async def serve_admin_ui():
    if not ADMIN_HTML.exists():
        raise HTTPException(status_code=404, detail="admin.html not found")
    html = ADMIN_HTML.read_text(encoding="utf-8")
    csrf_meta = f'<meta name="admin-csrf-token" content="{get_admin_csrf_token()}">'
    if '<meta name="admin-csrf-token"' not in html:
        html = html.replace("</head>", f"{csrf_meta}\n</head>", 1)
    return HTMLResponse(
        content=html,
        headers={"Cache-Control": "no-store"},
    )


@router.get("/api/admin/overview", dependencies=[Depends(_require_localhost)])
async def admin_overview():
    health_data = await asyncio.to_thread(get_storage_health, False)
    ident = get_server_identity()
    return {
        "port": SERVER_PORT,
        "host": cfg_mod.SERVER_HOST,
        "network_mode": cfg_mod.NETWORK_MODE,
        "tls_enabled": cfg_mod.TLS_ENABLED,
        "live_tls_enabled": cfg_mod.get_live_tls_enabled(),
        "tls_restart_required": cfg_mod.TLS_ENABLED != cfg_mod.get_live_tls_enabled(),
        "remote_url": cfg_mod.REMOTE_URL,
        "strict_signed_auth": cfg_mod.STRICT_SIGNED_AUTH,
        "mtls_enabled": cfg_mod.MTLS_ENABLED,
        "tunnel": tunnel_manager.get_status(),
        "url_sync": get_url_sync_status(),
        "cert_info": get_cert_info(),
        "server_id": ident["server_id"],
        "server_name": ident["server_name"],
        "ips": _detect_local_ipv4s(),
        "drives": health_data["drives"],
        "backup_status": health_data["backup_status"],
        "devices": list_authorized_devices(),
        "profiles": _list_profiles_with_counts(),
        "audit_logs": list_audit_logs(limit=50),
    }


@router.get("/api/admin/audit", dependencies=[Depends(_require_localhost)])
async def admin_audit_logs(
    limit: int = Query(100, ge=1, le=500),
    action: str = Query(""),
):
    return {"items": list_audit_logs(limit=limit, action=action)}


@router.post("/api/admin/network-mode", dependencies=[Depends(_require_localhost)])
async def admin_set_network_mode(payload: NetworkModeRequest, request: Request):
    try:
        res = set_network_mode(payload.network_mode, cfg_path=CONFIG_PATH)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    record_audit(
        "network_mode_changed",
        target=res["network_mode"],
        details=f"host={res['host']}",
        request=request,
    )
    return {
        "status": "saved",
        "network_mode": res["network_mode"],
        "host": res["host"],
        "restart_required": True,
    }


@router.patch("/api/admin/network", dependencies=[Depends(_require_localhost)])
async def admin_update_remote_network(payload: RemoteSecurityConfigRequest, request: Request):
    previous_remote_url = cfg_mod.REMOTE_URL
    try:
        res = set_network_security_config(
            remote_url=payload.remote_url,
            strict_signed_auth=payload.strict_signed_auth,
            mtls_enabled=payload.mtls_enabled,
            cfg_path=CONFIG_PATH,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    if res["mtls_enabled"]:
        ensure_local_ca()

    # Keep already-paired phones in sync when the owner changes the stable URL.
    if res["remote_url"] and res["remote_url"] != previous_remote_url:
        from backend.services.url_sync import push_remote_url_to_sync

        threading.Thread(
            target=push_remote_url_to_sync,
            args=(res["remote_url"],),
            kwargs={"server_id": get_server_identity()["server_id"]},
            daemon=True,
        ).start()

    record_audit(
        "network_security_changed",
        target=res["remote_url"] or "local_only",
        details=f"strict={res['strict_signed_auth']} mtls={res['mtls_enabled']}",
        request=request,
    )
    return {"status": "saved", **res}


@router.get("/api/admin/tunnel/status", dependencies=[Depends(_require_localhost)])
async def admin_tunnel_status():
    return tunnel_manager.get_status()


@router.post("/api/admin/tunnel/config", dependencies=[Depends(_require_localhost)])
async def admin_tunnel_config(payload: TunnelConfigRequest, request: Request):
    effective_provider = payload.provider or cfg_mod.get_tunnel_config().get(
        "provider", "none"
    )
    if effective_provider not in {"none", "tailcat"}:
        raise HTTPException(status_code=400, detail="Only Tailcat and LAN connections are supported")
    if payload.cloudflared_token is not None:
        raise HTTPException(status_code=400, detail="Cloudflare tunnel settings are no longer supported")
    try:
        cfg = set_tunnel_config(
            provider=payload.provider,
            binary_path=payload.binary_path,
            auto_start=payload.auto_start,
            rathole_config_path=payload.rathole_config_path,
            cfg_path=CONFIG_PATH,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    record_audit(
        "tunnel_config_changed",
        target=cfg["provider"],
        details=f"auto_start={cfg['auto_start']}",
        request=request,
    )
    return tunnel_manager.get_status()


@router.post("/api/admin/tunnel/start", dependencies=[Depends(_require_localhost)])
async def admin_tunnel_start(request: Request):
    if cfg_mod.get_tunnel_config().get("provider") != "tailcat":
        raise HTTPException(status_code=400, detail="Enable Tailcat Online Access first")
    st = await asyncio.to_thread(tunnel_manager.start)
    if not st["running"]:
        record_audit(
            "tunnel_start_failed",
            target=st["provider"],
            details=st.get("last_error") or "start_failed",
            request=request,
        )
        raise HTTPException(status_code=400, detail=st.get("last_error") or "Failed to start tunnel")
    record_audit("tunnel_started", target=st["provider"], request=request)
    return st


@router.post("/api/admin/tunnel/stop", dependencies=[Depends(_require_localhost)])
async def admin_tunnel_stop(request: Request):
    st = await asyncio.to_thread(tunnel_manager.stop)
    record_audit("tunnel_stopped", target=st["provider"], request=request)
    return st


@router.post("/api/admin/online/toggle", dependencies=[Depends(_require_localhost)])
async def admin_online_toggle(payload: OnlineToggleRequest, request: Request):
    if payload.enabled:
        # Online Access is backed exclusively by Tailcat. Migrating the saved
        # provider here also prevents an old Cloudflare/Rathole setting from
        # being relaunched by the admin switch.
        provider = "tailcat"
        set_tunnel_config(
            provider=provider,
            binary_path="",
            rathole_config_path="",
            auto_start=True,
            cfg_path=CONFIG_PATH,
        )
        st = await asyncio.to_thread(tunnel_manager.start)
        if not st.get("running") and st.get("status") not in {"starting", "installing"}:
            detail = st.get("last_error") or "Tailcat could not start"
            record_audit("online_access_start_failed", target="tailcat", details=detail, request=request)
            raise HTTPException(status_code=400, detail=detail)
        record_audit(
            "online_access_enabled",
            target=provider,
            details=f"status={st.get('status')}",
            request=request,
        )
        return st

    set_tunnel_config(auto_start=False, cfg_path=CONFIG_PATH)
    st = await asyncio.to_thread(tunnel_manager.stop)
    record_audit("online_access_disabled", target=st.get("provider", "none"), request=request)
    return st


@router.post("/api/admin/tunnel/tailcat/rotate", dependencies=[Depends(_require_localhost)])
async def admin_rotate_tailcat_identity(payload: TailcatRotateRequest, request: Request):
    if not payload.confirm:
        raise HTTPException(status_code=400, detail="Confirm Tailcat identity rotation first")
    st = await asyncio.to_thread(tunnel_manager.rotate_tailcat_identity)
    record_audit("tailcat_identity_rotated", target="tailcat", request=request)
    return st


@router.post("/api/admin/online/sync", dependencies=[Depends(_require_localhost)])
async def admin_online_sync(payload: OnlineSyncConfigRequest, request: Request):
    try:
        res = await asyncio.to_thread(
            configure_github_gist_sync,
            payload.github_token,
            clear=payload.clear,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=str(exc))

    record_audit(
        "online_sync_configured",
        target="github_gist" if res.get("enabled") else "cleared",
        request=request,
    )
    return res


@router.post("/api/admin/tls", dependencies=[Depends(_require_localhost)])
async def admin_set_tls(payload: TlsModeRequest, request: Request):
    res = set_tls_enabled(payload.tls_enabled, cfg_path=CONFIG_PATH)
    cert_info = ensure_tls_certificate() if res["tls_enabled"] else get_cert_info()
    record_audit(
        "tls_mode_changed",
        target="https" if res["tls_enabled"] else "http",
        details=f"sha256={cert_info['cert_sha256'][:16]}... mtls={res['mtls_enabled']}" if cert_info else f"mtls={res['mtls_enabled']}",
        request=request,
    )
    return {
        "status": "saved",
        "tls_enabled": res["tls_enabled"],
        "mtls_enabled": res["mtls_enabled"],
        "live_tls_enabled": cfg_mod.get_live_tls_enabled(),
        "cert_info": cert_info,
        "restart_required": True,
    }


@router.post("/api/admin/tls/regenerate", dependencies=[Depends(_require_localhost)])
async def admin_regenerate_tls(request: Request):
    cert_info = ensure_tls_certificate(force_regenerate=True)
    record_audit(
        "tls_cert_regenerated",
        target="server.crt",
        details=f"sha256={cert_info['cert_sha256'][:16]}...",
        request=request,
    )
    return {"status": "regenerated", "cert_info": cert_info, "restart_required": True}


def _pick_folder_tk() -> str:
    code = (
        "import tkinter as tk; from tkinter import filedialog; "
        "r = tk.Tk(); r.withdraw(); r.attributes('-topmost', True); "
        "p = filedialog.askdirectory(title='Select Drive or Media Folder'); "
        "print(p or '')"
    )
    proc = subprocess.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
        timeout=120,
    )
    return (proc.stdout or "").strip()


@router.post("/api/admin/browse-folder", dependencies=[Depends(_require_localhost)])
async def admin_browse_folder():
    selected = await asyncio.to_thread(_pick_folder_tk)
    return {"path": selected}


@router.get("/api/admin/drives", dependencies=[Depends(_require_localhost)])
async def admin_list_drives():
    health_data = await asyncio.to_thread(get_storage_health, True)
    return {"drives": health_data["drives"]}


@router.patch("/api/admin/drives/{drive_key}/tier", dependencies=[Depends(_require_localhost)])
async def admin_update_drive_tier(drive_key: str, payload: DriveTierUpdateRequest, request: Request):
    try:
        tiers = set_drive_tier(drive_key, payload.speed_tier, cfg_path=CONFIG_PATH)
    except KeyError:
        raise HTTPException(status_code=404, detail=f"Drive '{drive_key}' not found")
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    health_svc._HEALTH_CACHE["ts"] = 0.0
    health_data = await asyncio.to_thread(get_storage_health, True)
    record_audit(
        "drive_tier_changed",
        target=f"drive:{drive_key}",
        details=f"speed_tier={tiers.get(drive_key, payload.speed_tier)}",
        request=request,
    )
    return {"status": "saved", "drive": drive_key, "drive_tiers": tiers, "drives": health_data["drives"]}


@router.post("/api/admin/drives", dependencies=[Depends(_require_localhost)])
async def admin_save_drives(payload: DrivesUpdateRequest):
    cleaned = {
        str(k).strip(): str(v).strip()
        for k, v in payload.drives.items()
        if str(k).strip() and str(v).strip()
    }
    if not cleaned:
        raise HTTPException(status_code=400, detail="At least one drive must be configured")

    cfg: dict = {}
    if CONFIG_PATH.exists():
        try:
            cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}

    # Mutate DRIVES in-place so all importing modules see live changes immediately
    DRIVES.clear()
    DRIVES.update(cleaned)
    raw_tiers = payload.drive_tiers if payload.drive_tiers is not None else cfg.get("drive_tiers")
    synced_tiers = sync_drive_tiers_in_place(raw_tiers if isinstance(raw_tiers, dict) else None)

    cfg["drives"] = cleaned
    cfg["drive_tiers"] = synced_tiers
    CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")

    health_svc._HEALTH_CACHE["ts"] = 0.0
    ensure_drive_roots()

    def _rescan_all() -> None:
        from backend.core.config import find_ffmpeg
        scan_all_drives()
        scan_all_music()
        scan_all_videos()
        scan_books_drives(DRIVES, get_cache_books_dir(), get_db, _db_lock, find_ffmpeg)
        process_pending_purges()

    threading.Thread(target=_rescan_all, daemon=True).start()
    return {"status": "saved", "drives": cleaned, "drive_tiers": dict(DRIVE_TIERS)}


@router.get("/api/admin/profiles", dependencies=[Depends(_require_localhost)])
async def admin_list_profiles():
    return {"profiles": _list_profiles_with_counts()}


@router.post("/api/admin/profiles", dependencies=[Depends(_require_localhost)])
async def admin_create_profile(payload: ProfileCreateRequest, request: Request):
    prof = _create_profile_in_db(
        name=payload.name,
        avatar_color=payload.avatar_color,
    )
    record_audit("profile_created", target=f"profile:{prof['id']}", details=prof["name"], request=request)
    return {"profile": prof}


@router.patch("/api/admin/profiles/{profile_id}", dependencies=[Depends(_require_localhost)])
async def admin_update_profile(profile_id: int, payload: ProfileUpdateRequest, request: Request):
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM profiles WHERE id = ?", (profile_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Profile not found")
            new_name = payload.name.strip() if (payload.name is not None and payload.name.strip()) else row["name"]
            new_color = payload.avatar_color.strip() if payload.avatar_color else row["avatar_color"]
            conn.execute(
                "UPDATE profiles SET name = ?, avatar_color = ?, photo_scope = 'all', allowed_drives_json = NULL WHERE id = ?",
                (new_name, new_color, profile_id),
            )
            conn.commit()
        finally:
            conn.close()
    prof = get_profile_by_id(profile_id)
    record_audit("profile_updated", target=f"profile:{profile_id}", details=prof["name"], request=request)
    return {"profile": prof}


@router.delete("/api/admin/profiles/{profile_id}", dependencies=[Depends(_require_localhost)])
async def admin_delete_profile(
    profile_id: int,
    request: Request,
    revoke_devices: bool = Query(False),
):
    if profile_id == 1:
        raise HTTPException(status_code=400, detail="Cannot delete Owner profile")
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM profiles WHERE id = ?", (profile_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Profile not found")
            if revoke_devices:
                conn.execute("UPDATE authorized_devices SET revoked = 1, profile_id = 1 WHERE profile_id = ?", (profile_id,))
            else:
                conn.execute("UPDATE authorized_devices SET profile_id = 1 WHERE profile_id = ?", (profile_id,))
            conn.execute("DELETE FROM profiles WHERE id = ?", (profile_id,))
            conn.commit()
        finally:
            conn.close()
    record_audit("profile_deleted", target=f"profile:{profile_id}", request=request)
    return {"status": "deleted", "id": profile_id}


@router.post("/api/admin/devices/{device_id}/profile", dependencies=[Depends(_require_localhost)])
async def admin_assign_device_profile(device_id: int, payload: DeviceProfileAssignRequest, request: Request):
    with _db_lock:
        conn = get_db()
        try:
            dev = conn.execute("SELECT id FROM authorized_devices WHERE id = ?", (device_id,)).fetchone()
            if not dev:
                raise HTTPException(status_code=404, detail="Device not found")
            prof = conn.execute("SELECT id, name FROM profiles WHERE id = ?", (payload.profile_id,)).fetchone()
            if not prof:
                raise HTTPException(status_code=404, detail="Profile not found")
            conn.execute("UPDATE authorized_devices SET profile_id = ? WHERE id = ?", (payload.profile_id, device_id))
            conn.commit()
        finally:
            conn.close()
    record_audit("device_profile_assigned", target=f"device:{device_id}", details=f"profile_id={payload.profile_id}", request=request)
    return {"status": "ok", "device_id": device_id, "profile_id": payload.profile_id, "profile_name": prof["name"]}


def encode_pairing_token(payload: dict) -> str:
    """Encode pairing metadata into a compact URL-safe `NC1.` token."""
    compact: dict = {
        "v": 1,
        "s": str(payload.get("server_id") or ""),
        "t": str(payload.get("token") or ""),
        "l": str(payload.get("local_url") or payload.get("url") or ""),
        "d": str(payload.get("device") or "Device"),
        "o": str(payload.get("role") or "admin"),
        "i": str(payload.get("profile_id") or ""),
        "n": str(payload.get("profile_name") or ""),
    }
    try:
        device_id = int(payload.get("device_id") or 0)
    except (TypeError, ValueError):
        device_id = 0
    if device_id > 0:
        compact["di"] = device_id
    remote = str(payload.get("remote_url") or "").strip()
    if remote:
        compact["r"] = remote
    tailcat_address = str(payload.get("tc") or payload.get("tailcat_address") or "").strip()
    if tailcat_address.startswith("tc"):
        compact["tc"] = tailcat_address
    sync_ptr = str(payload.get("sync_pointer_url") or "").strip()
    if sync_ptr:
        compact["p"] = sync_ptr
    sync_key = str(payload.get("sync_key") or "").strip()
    if sync_key:
        compact["k"] = sync_key
    tls_fp = str(payload.get("tls_fingerprint") or payload.get("cert_sha256") or "").strip()
    if tls_fp:
        compact["f"] = tls_fp
        local_val = str(compact.get("l") or "").strip()
        if local_val.lower().startswith("http://"):
            compact["l"] = "https://" + local_val[7:]
    raw = json.dumps(compact, separators=(",", ":")).encode("utf-8")
    b64 = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    return f"NC1.{b64}"


@router.post("/api/admin/devices/pair", dependencies=[Depends(_require_localhost)])
async def admin_pair_device(payload: PairDeviceRequest, request: Request):
    ips = _detect_local_ipv4s()
    host_ip = (payload.host_ip or "").strip() or ips[0]

    target_profile: dict
    if payload.create_profile:
        prof_name = (payload.new_profile_name or "").strip() or payload.device_name or "Guest"
        target_profile = _create_profile_in_db(name=prof_name)
    elif payload.profile_id is not None:
        with _db_lock:
            conn = get_db()
            try:
                prow = conn.execute("SELECT id FROM profiles WHERE id = ?", (payload.profile_id,)).fetchone()
            finally:
                conn.close()
        if not prow:
            raise HTTPException(status_code=404, detail="Profile not found")
        target_profile = get_profile_by_id(payload.profile_id)
    else:
        target_profile = get_profile_by_id(1)

    try:
        device_rec, raw_token = mint_device_token(
            payload.device_name,
            role=payload.role,
            expires_days=payload.expires_days,
            profile_id=target_profile["id"],
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    ident = get_server_identity()
    # Always match the live main listener's TLS state rather than the incoming
    # admin request scheme (the loopback admin port uses HTTP even when the
    # network-facing main listener is running Local HTTPS).
    live_tls = cfg_mod.get_live_tls_enabled()
    scheme = "https" if live_tls else "http"
    local_url = f"{scheme}://{host_ip}:{SERVER_PORT}"
    cert_info = ensure_tls_certificate() if live_tls else None
    tls_fp = cert_info["cert_sha256"] if cert_info else None
    payload_obj: dict = {
        "server_id": ident["server_id"],
        "device_id": int(device_rec["id"]),
        "local_url": local_url,
        "url": local_url,
        "tls_fingerprint": tls_fp,
        "token": raw_token,
        "device": device_rec["device_name"],
        "role": device_rec["role"],
        "profile_id": target_profile["id"],
        "profile_name": target_profile["name"],
        "sync_key": get_sync_key(),
    }
    tailcat_address = tunnel_manager.pairing_tailcat_address()
    if cfg_mod.REMOTE_URL:
        payload_obj["remote_url"] = cfg_mod.REMOTE_URL
    sync_ptr = cfg_mod.get_url_sync_config().get("sync_pointer_url", "")
    if sync_ptr:
        payload_obj["sync_pointer_url"] = sync_ptr
    if tls_fp:
        payload_obj["cert_sha256"] = tls_fp
    qr_payload = json.dumps(payload_obj, separators=(",", ":"))
    pairing_token = encode_pairing_token({**payload_obj, "tc": tailcat_address})
    svg = _build_qr_svg(pairing_token)
    record_audit(
        "device_paired",
        target=f"device:{device_rec['id']}",
        details=f"name={device_rec['device_name']} role={device_rec['role']}",
        request=request,
    )
    return {
        "device": device_rec,
        "token": raw_token,
        "pairing_token": pairing_token,
        "qr_payload": qr_payload,
        "qr_svg": svg,
    }


@router.post("/api/admin/devices/{device_id}/client-cert", dependencies=[Depends(_require_localhost)])
async def admin_issue_device_client_cert(device_id: int, request: Request):
    with _db_lock:
        conn = get_db()
        try:
            dev = conn.execute(
                "SELECT id, device_name, revoked FROM authorized_devices WHERE id = ?",
                (device_id,),
            ).fetchone()
        finally:
            conn.close()
    if not dev or int(dev["revoked"] or 0) != 0:
        raise HTTPException(status_code=404, detail="Active device not found")
    cert_bundle = issue_device_client_cert(int(dev["id"]), str(dev["device_name"]))
    record_audit("device_client_cert_issued", target=f"device:{device_id}", details=f"serial={cert_bundle['serial']}", request=request)
    return cert_bundle


@router.post("/api/admin/devices/{device_id}/revoke", dependencies=[Depends(_require_localhost)])
async def admin_revoke_device(device_id: int, request: Request):
    ok = revoke_device_token(device_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Device not found")
    record_audit("device_revoked", target=f"device:{device_id}", request=request)
    return {"status": "revoked", "id": device_id}


@router.delete("/api/admin/devices/revoked", dependencies=[Depends(_require_localhost)])
async def admin_clear_revoked_devices(request: Request):
    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute("DELETE FROM authorized_devices WHERE COALESCE(revoked, 0) != 0")
            deleted = int(cur.rowcount or 0)
            conn.commit()
        finally:
            conn.close()
    record_audit("revoked_devices_cleared", target="authorized_devices", details=f"deleted={deleted}", request=request)
    return {"status": "cleared", "deleted": deleted}


@router.post("/api/admin/tokens/rotate", dependencies=[Depends(_require_localhost)])
async def admin_rotate_all_tokens(request: Request):
    res = rotate_all_tokens()
    record_audit("tokens_rotated", target="all_devices", request=request)
    return res
