import base64
import ctypes
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import subprocess
import sys
import threading
import time
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Optional
from urllib.parse import urlsplit

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse

import backend.core.config as cfg_mod
from backend.core.config import BASE_DIR, DATA_DIR, DRIVES, SECRET_PATH
from backend.core.database import _db_lock, get_db

_SECRET_LOCK_CACHE: Optional[dict[str, str]] = None
_RAW_SECRETS_IN_MEM: set[str] = set()

VALID_ROLES = {"admin", "read_only", "upload_only"}
TOKEN_RENEW_WINDOW_DAYS = 14
PREVIOUS_TOKEN_GRACE_SECONDS = 60

_QUERY_SECRET_RE = re.compile(r"([?&](?:token|sig|api_token|access_token)=)([^&\s\"']+)", re.IGNORECASE)
_HEADER_SECRET_RE = re.compile(
    r"(?i)\b(x-api-key|authorization|x-auth-signature)(\s*[:=]\s*(?:bearer\s+)?)([^\r\n,;\"'\s]+)"
)
_TAILCAT_ADDRESS_RE = re.compile(r"\btc[A-Za-z0-9_-]{20,}\b")

SIGNED_TS_SKEW_SECONDS = 90
_NONCE_TTL_SECONDS = 180.0
_NONCE_MAX_ENTRIES = 10000
_NONCE_LOCK = threading.Lock()
_NONCE_CACHE: dict[tuple[int, str], float] = {}

_READ_ONLY_ALLOWED_POST = {
    "/api/auth/sign",
    "/api/auth/renew",
    "/api/auth/register-key",
    "/api/auth/client-cert",
    "/api/music/heartbeat",
    "/api/music/playback-state",
}
_READ_ONLY_PROGRESS_RE = re.compile(r"^/api/(?:videos|books)/\d+/(?:progress|reading-session)$")
_ADMIN_ONLY_GET_PREFIXES = ("/api/devices", "/api/audit", "/api/admin")

_ADMIN_CSRF_TOKEN: str = secrets.token_urlsafe(32)


def get_admin_csrf_token() -> str:
    """Return the per-process CSRF token required for localhost admin mutations."""
    return _ADMIN_CSRF_TOKEN

_NO_STORE_EXACT = {"/api/storage", "/api/dashboard", "/api/search", "/api/download", "/api/files", "/api/audit", "/api/devices"}
_NO_STORE_PREFIXES = ("/api/docs/", "/api/docs", "/api/admin/", "/api/admin", "/api/auth/")
_BOOK_RAW_RE = re.compile(r"^/api/books/\d+/raw$")
_PRIVATE_MEDIA_RE = re.compile(
    r"^/api/(?:photos/\d+/(?:thumb|full)|videos/\d+/(?:thumbnail|preview-sprite|stream|subtitle)|music/cover/\d+|books/\d+/(?:cover|page(?:/\d+/thumb)?)|stream)$"
)
_SIGNED_STREAMING_MULTIPART_PATHS = {
    "/api/photos/upload",
    "/api/upload",
    "/api/books/upload",
}


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _utc_iso(dt: Optional[datetime] = None) -> str:
    return (dt or _utc_now()).strftime("%Y-%m-%dT%H:%M:%SZ")


def _parse_dt_utc(raw: Optional[str]) -> Optional[datetime]:
    val = (raw or "").strip()
    if not val:
        return None
    for fmt in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(val[:20], fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            continue
    try:
        dt = datetime.fromisoformat(val.replace("Z", "+00:00"))
        return dt if dt.tzinfo is not None else dt.replace(tzinfo=timezone.utc)
    except Exception:
        return None


def redact_secret_text(text: str) -> str:
    if not text:
        return text
    out = _QUERY_SECRET_RE.sub(r"\1[REDACTED]", text)
    out = _HEADER_SECRET_RE.sub(r"\1\2[REDACTED]", out)
    out = _TAILCAT_ADDRESS_RE.sub("[REDACTED]", out)
    for secret_val in list(_RAW_SECRETS_IN_MEM):
        if secret_val and len(secret_val) >= 8 and secret_val in out:
            out = out.replace(secret_val, "[REDACTED]")
    return out


class SecretRedactingFilter(logging.Filter):
    """Logging filter that scrubs query tokens, signatures, and auth headers."""

    def filter(self, record: logging.LogRecord) -> bool:
        try:
            rendered = record.getMessage()
            redacted = redact_secret_text(rendered)
            if redacted != rendered:
                record.msg = redacted
                record.args = None
        except Exception:
            if isinstance(record.msg, str):
                record.msg = redact_secret_text(record.msg)
        return True


def install_log_redaction() -> None:
    flt = SecretRedactingFilter()
    for name in ("", "uvicorn", "uvicorn.access", "uvicorn.error", "fastapi"):
        logger = logging.getLogger(name)
        if not any(isinstance(f, SecretRedactingFilter) for f in logger.filters):
            logger.addFilter(flt)
        for h in logger.handlers:
            if not any(isinstance(f, SecretRedactingFilter) for f in h.filters):
                h.addFilter(flt)


def _hash_token(raw_token: str) -> str:
    return hashlib.sha256(raw_token.encode("utf-8")).hexdigest()


def is_auth_enabled() -> bool:
    return os.environ.get("SERVER_DISABLE_AUTH", "").strip() != "1"


_DPAPI_PREFIX = "dpapi:"
_PROTECTED_SECRET_FIELDS = (
    "signing_secret", "sync_key", "cloudflared_token", "github_gist_token",
    "tailcat_private_key", "tailcat_preshared_key", "tailcat_address",
    "tailcat_region_id",
)


class _DataBlob(ctypes.Structure):
    _fields_ = [("cbData", ctypes.c_uint32), ("pbData", ctypes.POINTER(ctypes.c_ubyte))]


def _dpapi_protect(plaintext: str) -> str:
    """Protect a secret string using Windows DPAPI when available."""
    if not plaintext or sys.platform != "win32" or os.environ.get("SERVER_DISABLE_DPAPI") == "1":
        return plaintext
    if plaintext.startswith(_DPAPI_PREFIX):
        return plaintext
    try:
        raw = plaintext.encode("utf-8")
        buf = (ctypes.c_ubyte * len(raw)).from_buffer_copy(raw)
        in_blob = _DataBlob(len(raw), buf)
        out_blob = _DataBlob()
        crypt32 = ctypes.windll.crypt32
        kernel32 = ctypes.windll.kernel32
        if not crypt32.CryptProtectData(ctypes.byref(in_blob), None, None, None, None, 0x01, ctypes.byref(out_blob)):
            return plaintext
        try:
            enc = ctypes.string_at(out_blob.pbData, out_blob.cbData)
            return _DPAPI_PREFIX + base64.b64encode(enc).decode("ascii")
        finally:
            kernel32.LocalFree(out_blob.pbData)
    except Exception:
        return plaintext


def _dpapi_unprotect(stored: str) -> str:
    """Decrypt a DPAPI-protected secret string; falls back to raw value if unprefixed."""
    if not stored or not stored.startswith(_DPAPI_PREFIX):
        return stored
    if sys.platform != "win32":
        return ""
    try:
        enc = base64.b64decode(stored[len(_DPAPI_PREFIX):].encode("ascii"))
        buf = (ctypes.c_ubyte * len(enc)).from_buffer_copy(enc)
        in_blob = _DataBlob(len(enc), buf)
        out_blob = _DataBlob()
        crypt32 = ctypes.windll.crypt32
        kernel32 = ctypes.windll.kernel32
        if not crypt32.CryptUnprotectData(ctypes.byref(in_blob), None, None, None, None, 0x01, ctypes.byref(out_blob)):
            return ""
        try:
            return ctypes.string_at(out_blob.pbData, out_blob.cbData).decode("utf-8")
        finally:
            kernel32.LocalFree(out_blob.pbData)
    except Exception:
        return ""


def _restrict_secret_file_permissions(path: Path) -> None:
    """Enforce owner-only permissions on the secret store file."""
    try:
        if os.name == "nt":
            user = os.environ.get("USERDOMAIN", "")
            acct = f"{user}\\{os.environ.get('USERNAME', '')}" if user and os.environ.get("USERNAME") else os.environ.get("USERNAME", "")
            if acct:
                subprocess.run(
                    ["icacls", str(path), "/inheritance:r", "/grant:r", f"{acct}:(R,W)"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                    timeout=5,
                )
        else:
            os.chmod(path, 0o600)
    except Exception:
        pass


def _write_secret_store(store: dict) -> None:
    """Persist secret store with DPAPI-protected fields (on Windows) and owner-only ACLs."""
    disk_store = dict(store)
    for field in _PROTECTED_SECRET_FIELDS:
        val = str(disk_store.get(field) or "")
        if val:
            disk_store[field] = _dpapi_protect(val)
    SECRET_PATH.parent.mkdir(parents=True, exist_ok=True)
    SECRET_PATH.write_text(json.dumps(disk_store, indent=2), encoding="utf-8")
    _restrict_secret_file_permissions(SECRET_PATH)


def _load_or_upgrade_secret_store() -> dict[str, str]:
    global _SECRET_LOCK_CACHE
    now_str = _utc_iso()
    target_path = SECRET_PATH

    existing_data: dict = {}
    for candidate in (SECRET_PATH, DATA_DIR / "server_secret.json", BASE_DIR / "server_secret.json"):
        if candidate.exists():
            try:
                existing_data = json.loads(candidate.read_text(encoding="utf-8"))
                if isinstance(existing_data, dict):
                    break
            except Exception:
                existing_data = {}

    signing_secret = _dpapi_unprotect(str(existing_data.get("signing_secret") or "").strip())
    primary_hash = str(existing_data.get("primary_token_hash") or "").strip()
    legacy_plain = str(existing_data.get("api_token") or "").strip()
    server_id = str(existing_data.get("server_id") or "").strip()
    server_name = str(existing_data.get("server_name") or "").strip() or "Node Cloud"
    cloudflared_token = _dpapi_unprotect(str(existing_data.get("cloudflared_token") or "").strip())
    sync_key = _dpapi_unprotect(str(existing_data.get("sync_key") or "").strip())
    github_gist_token = _dpapi_unprotect(str(existing_data.get("github_gist_token") or "").strip())
    tailcat_private_key = _dpapi_unprotect(str(existing_data.get("tailcat_private_key") or "").strip())
    tailcat_preshared_key = _dpapi_unprotect(str(existing_data.get("tailcat_preshared_key") or "").strip())
    tailcat_address = _dpapi_unprotect(str(existing_data.get("tailcat_address") or "").strip())
    tailcat_region_id = _dpapi_unprotect(str(existing_data.get("tailcat_region_id") or "").strip())
    version = int(existing_data.get("version") or 1)

    dirty = False
    if legacy_plain:
        _RAW_SECRETS_IN_MEM.add(legacy_plain)
        primary_hash = _hash_token(secrets.token_urlsafe(32))
        signing_secret = secrets.token_urlsafe(32)
        version = 2
        dirty = True
        print(f"[AUTH] Rotated legacy exposed token and upgraded {target_path} to hashed v2 secret store.")

    if not signing_secret:
        signing_secret = secrets.token_urlsafe(32)
        dirty = True

    if not primary_hash:
        primary_hash = _hash_token(secrets.token_urlsafe(32))
        dirty = True

    if not server_id:
        server_id = str(uuid.uuid4())
        dirty = True

    if not sync_key:
        sync_key = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii")
        dirty = True

    if not existing_data.get("server_name"):
        dirty = True

    if version < 2:
        version = 2
        dirty = True

    store = {
        "version": version,
        "server_id": server_id,
        "server_name": server_name,
        "primary_token_hash": primary_hash,
        "signing_secret": signing_secret,
        "sync_key": sync_key,
        "rotated_at": str(existing_data.get("rotated_at") or now_str) if not dirty else now_str,
    }
    if cloudflared_token:
        store["cloudflared_token"] = cloudflared_token
        _RAW_SECRETS_IN_MEM.add(cloudflared_token)
    if github_gist_token:
        store["github_gist_token"] = github_gist_token
        _RAW_SECRETS_IN_MEM.add(github_gist_token)
    if tailcat_private_key:
        store["tailcat_private_key"] = tailcat_private_key
        _RAW_SECRETS_IN_MEM.add(tailcat_private_key)
    if tailcat_preshared_key:
        store["tailcat_preshared_key"] = tailcat_preshared_key
        _RAW_SECRETS_IN_MEM.add(tailcat_preshared_key)
    if tailcat_address:
        store["tailcat_address"] = tailcat_address
        _RAW_SECRETS_IN_MEM.add(tailcat_address)
    if tailcat_region_id:
        try:
            rid = int(tailcat_region_id)
            if rid > 0:
                store["tailcat_region_id"] = str(rid)
        except (TypeError, ValueError):
            pass
    if dirty or not target_path.exists():
        _write_secret_store(store)

    _RAW_SECRETS_IN_MEM.add(signing_secret)
    _RAW_SECRETS_IN_MEM.add(sync_key)
    env_tok = os.environ.get("SERVER_API_TOKEN", "").strip()
    if env_tok:
        _RAW_SECRETS_IN_MEM.add(env_tok)

    _SECRET_LOCK_CACHE = store
    return store


_load_or_upgrade_secret_store()


def get_server_identity() -> dict[str, str]:
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    return {
        "server_id": store["server_id"],
        "server_name": store.get("server_name") or "Node Cloud",
    }


def get_signing_secret() -> str:
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    return store["signing_secret"]


def get_cloudflared_token() -> str:
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    return str(store.get("cloudflared_token") or "").strip()


def has_cloudflared_token() -> bool:
    return bool(get_cloudflared_token())


def get_sync_key() -> str:
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    val = str(store.get("sync_key") or "").strip()
    if not val:
        store = _load_or_upgrade_secret_store()
        val = str(store.get("sync_key") or "").strip()
    return val


def get_github_gist_token() -> str:
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    return str(store.get("github_gist_token") or "").strip()


def has_github_gist_token() -> bool:
    return bool(get_github_gist_token())


def set_github_gist_token(token: Optional[str]) -> bool:
    """Persist or clear optional GitHub Gist PAT inside server_secret.json."""
    global _SECRET_LOCK_CACHE
    store = dict(_SECRET_LOCK_CACHE or _load_or_upgrade_secret_store())
    clean = (token or "").strip()
    if clean:
        store["github_gist_token"] = clean
        _RAW_SECRETS_IN_MEM.add(clean)
    else:
        store.pop("github_gist_token", None)
    _write_secret_store(store)
    _SECRET_LOCK_CACHE = store
    return bool(clean)


def set_cloudflared_token(token: Optional[str]) -> bool:
    """Persist or clear optional cloudflared named tunnel token in server_secret.json."""
    global _SECRET_LOCK_CACHE
    store = dict(_SECRET_LOCK_CACHE or _load_or_upgrade_secret_store())
    clean = (token or "").strip()
    if clean:
        store["cloudflared_token"] = clean
        _RAW_SECRETS_IN_MEM.add(clean)
    else:
        store.pop("cloudflared_token", None)
    _write_secret_store(store)
    _SECRET_LOCK_CACHE = store
    return bool(clean)


def get_tailcat_identity() -> tuple[str, str, str]:
    """Return the protected Tailcat private key, PSK, and address for internal use."""
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    return (
        str(store.get("tailcat_private_key") or ""),
        str(store.get("tailcat_preshared_key") or ""),
        str(store.get("tailcat_address") or ""),
    )


def get_tailcat_region_id() -> int:
    """Return the pinned Tailcat bootstrap DERP RegionID (0 if not yet pinned)."""
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    raw = str(store.get("tailcat_region_id") or "").strip()
    try:
        rid = int(raw)
        return rid if rid > 0 else 0
    except (TypeError, ValueError):
        return 0


def set_tailcat_identity(
    private_key: str,
    preshared_key: str,
    address: str = "",
    region_id: Optional[int] = None,
) -> None:
    """Persist Tailcat identity/address/region_id in DPAPI protected, owner-only secret storage."""
    global _SECRET_LOCK_CACHE
    private = str(private_key or "").strip()
    psk = str(preshared_key or "").strip()
    clean_address = str(address or "").strip()
    if bool(private) != bool(psk):
        raise ValueError("Tailcat identity must include both keys")
    if clean_address and not re.fullmatch(r"tc[A-Za-z0-9_-]{20,}", clean_address):
        raise ValueError("Invalid Tailcat address")
    if region_id is not None:
        try:
            parsed_region = int(region_id)
        except (TypeError, ValueError) as exc:
            raise ValueError("Invalid Tailcat region_id") from exc
        if parsed_region < 0:
            raise ValueError("Invalid Tailcat region_id")
    else:
        parsed_region = None
    store = dict(_SECRET_LOCK_CACHE or _load_or_upgrade_secret_store())
    if private:
        store["tailcat_private_key"] = private
        store["tailcat_preshared_key"] = psk
        _RAW_SECRETS_IN_MEM.update((private, psk))
        if parsed_region is not None:
            if parsed_region > 0:
                store["tailcat_region_id"] = str(parsed_region)
            else:
                store.pop("tailcat_region_id", None)
    else:
        store.pop("tailcat_private_key", None)
        store.pop("tailcat_preshared_key", None)
        store.pop("tailcat_region_id", None)
    if clean_address:
        store["tailcat_address"] = clean_address
        _RAW_SECRETS_IN_MEM.add(clean_address)
    else:
        store.pop("tailcat_address", None)
    _write_secret_store(store)
    _SECRET_LOCK_CACHE = store


def get_tailcat_address() -> str:
    return get_tailcat_identity()[2]


def _verify_token_with_context(
    raw_token: str,
    client_ip: str = "",
    user_agent: str = "",
) -> tuple[str, Optional[dict]]:
    """Verify primary or per-device token. Returns ('ok'|'expired'|'invalid', auth_ctx)."""
    if not raw_token:
        return "invalid", None
    env_tok = os.environ.get("SERVER_API_TOKEN", "").strip()
    if env_tok and secrets.compare_digest(raw_token, env_tok):
        return "ok", {
            "device_id": None,
            "device_name": "Env Token",
            "role": "admin",
            "expires_at": None,
            "renew_recommended": False,
            "auth_kind": "primary",
        }

    tok_hash = _hash_token(raw_token)
    store = _SECRET_LOCK_CACHE or _load_or_upgrade_secret_store()
    primary_hash = store.get("primary_token_hash", "")
    if primary_hash and secrets.compare_digest(tok_hash, primary_hash):
        return "ok", {
            "device_id": None,
            "device_name": "Primary Token",
            "role": "admin",
            "expires_at": None,
            "renew_recommended": False,
            "auth_kind": "primary",
        }

    now_dt = _utc_now()
    now_str = _utc_iso(now_dt)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                """
                SELECT id, device_name, role, expires_at, revoked, token_hash,
                       previous_token_hash, previous_token_expires_at,
                       COALESCE(profile_id, 1) AS profile_id,
                       COALESCE(require_signature, 0) AS require_signature,
                       COALESCE(public_key_pem, '') AS public_key_pem
                FROM authorized_devices
                WHERE token_hash = ?
                   OR (previous_token_hash = ? AND previous_token_expires_at != '')
                """,
                (tok_hash, tok_hash),
            ).fetchone()
            if not row:
                return "invalid", None
            if int(row["revoked"] or 0) != 0:
                return "revoked", None

            matched_prev = (
                bool(row["previous_token_hash"])
                and secrets.compare_digest(tok_hash, row["previous_token_hash"])
                and not secrets.compare_digest(tok_hash, row["token_hash"])
            )
            if matched_prev:
                prev_exp = _parse_dt_utc(row["previous_token_expires_at"])
                if prev_exp is None or prev_exp <= now_dt:
                    return "invalid", None

            exp_dt = _parse_dt_utc(row["expires_at"])
            if exp_dt is not None and exp_dt <= now_dt:
                return "expired", None

            renew_recommended = False
            if exp_dt is not None and (exp_dt - now_dt) <= timedelta(days=TOKEN_RENEW_WINDOW_DAYS):
                renew_recommended = True

            conn.execute(
                """
                UPDATE authorized_devices
                SET last_seen_at = ?, last_ip = ?, last_user_agent = ?
                WHERE id = ?
                """,
                (now_str, (client_ip or "")[:64], (user_agent or "")[:200], row["id"]),
            )
            conn.commit()
            role = (row["role"] or "admin").strip().lower()
            if role not in VALID_ROLES:
                role = "admin"
            return "ok", {
                "device_id": int(row["id"]),
                "device_name": row["device_name"],
                "role": role,
                "profile_id": int(row["profile_id"] or 1),
                "expires_at": row["expires_at"],
                "renew_recommended": renew_recommended,
                "require_signature": int(row["require_signature"] or 0),
                "has_public_key": bool(row["public_key_pem"]),
                "auth_kind": "device",
            }
        finally:
            conn.close()


def _verify_device_or_primary_token(raw_token: str) -> bool:
    status, _ = _verify_token_with_context(raw_token)
    return status == "ok"


def create_signed_params(path: str, ttl_seconds: int = 1800) -> dict:
    clean_path = "/" + path.lstrip("/")
    ttl = max(30, min(86400, int(ttl_seconds)))
    exp = int(time.time()) + ttl
    secret = get_signing_secret().encode("utf-8")
    msg = f"{clean_path}:{exp}".encode("utf-8")
    sig = hmac.new(secret, msg, hashlib.sha256).hexdigest()
    return {"path": clean_path, "exp": exp, "sig": sig, "query": f"exp={exp}&sig={sig}"}


def _verify_signed_url_status(path: str, exp_raw: str, sig: str) -> str:
    if not exp_raw or not sig:
        return "signature_invalid"
    try:
        exp = int(exp_raw)
    except ValueError:
        return "signature_invalid"
    if exp < int(time.time()):
        return "signature_expired"
    secret = get_signing_secret().encode("utf-8")
    msg = f"{path}:{exp}".encode("utf-8")
    expected = hmac.new(secret, msg, hashlib.sha256).hexdigest()
    return "ok" if secrets.compare_digest(expected, sig.strip().lower()) else "signature_invalid"


def verify_signed_url(path: str, exp_raw: str, sig: str) -> bool:
    return _verify_signed_url_status(path, exp_raw, sig) == "ok"


def mint_device_token(
    device_name: str,
    role: str = "admin",
    expires_days: Optional[int] = 90,
    profile_id: int = 1,
) -> tuple[dict, str]:
    clean_name = (device_name or "Paired Device").strip() or "Paired Device"
    clean_role = (role or "admin").strip().lower()
    if clean_role not in VALID_ROLES:
        raise ValueError(f"Invalid role '{role}'. Expected one of {sorted(VALID_ROLES)}")

    raw_token = secrets.token_urlsafe(32)
    _RAW_SECRETS_IN_MEM.add(raw_token)
    tok_hash = _hash_token(raw_token)
    now_dt = _utc_now()
    now_str = _utc_iso(now_dt)
    expires_at: Optional[str] = None
    if expires_days is not None and int(expires_days) > 0:
        expires_at = _utc_iso(now_dt + timedelta(days=int(expires_days)))
    pid = max(1, int(profile_id or 1))

    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute(
                """
                INSERT INTO authorized_devices (device_name, token_hash, role, profile_id, created_at, expires_at, last_seen_at, revoked)
                VALUES (?, ?, ?, ?, ?, ?, '', 0)
                """,
                (clean_name, tok_hash, clean_role, pid, now_str, expires_at),
            )
            dev_id = cur.lastrowid
            conn.commit()
            row = conn.execute(
                "SELECT id, device_name, role, profile_id, created_at, expires_at, last_seen_at, last_ip, revoked FROM authorized_devices WHERE id = ?",
                (dev_id,),
            ).fetchone()
            return dict(row), raw_token
        finally:
            conn.close()


def renew_device_token(device_id: int, expires_days: int = 90) -> dict:
    """Mint a new device token while keeping the previous token hash valid for 60 seconds."""
    raw_token = secrets.token_urlsafe(32)
    _RAW_SECRETS_IN_MEM.add(raw_token)
    new_hash = _hash_token(raw_token)
    now_dt = _utc_now()
    new_expires_at = _utc_iso(now_dt + timedelta(days=max(1, int(expires_days))))
    grace_until = _utc_iso(now_dt + timedelta(seconds=PREVIOUS_TOKEN_GRACE_SECONDS))

    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT id, token_hash, revoked FROM authorized_devices WHERE id = ?",
                (device_id,),
            ).fetchone()
            if not row or int(row["revoked"] or 0) != 0:
                raise HTTPException(status_code=401, detail="Device not active")
            conn.execute(
                """
                UPDATE authorized_devices
                SET previous_token_hash = ?,
                    previous_token_expires_at = ?,
                    token_hash = ?,
                    expires_at = ?
                WHERE id = ?
                """,
                (row["token_hash"], grace_until, new_hash, new_expires_at, device_id),
            )
            conn.commit()
        finally:
            conn.close()

    return {"token": raw_token, "expires_at": new_expires_at}


def _compute_device_status(row: dict, now_dt: datetime) -> str:
    if int(row.get("revoked") or 0) != 0:
        return "Revoked"
    exp_dt = _parse_dt_utc(row.get("expires_at"))
    if exp_dt is not None and exp_dt <= now_dt:
        return "Expired"
    last_dt = _parse_dt_utc(row.get("last_seen_at"))
    if last_dt is not None and (now_dt - last_dt) <= timedelta(minutes=5):
        return "Active"
    return "Idle"


def list_authorized_devices() -> list[dict]:
    now_dt = _utc_now()
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                """
                SELECT d.id, d.device_name, d.role, COALESCE(d.profile_id, 1) AS profile_id,
                       COALESCE(p.name, 'Owner') AS profile_name,
                       d.created_at, d.expires_at, d.last_seen_at, d.last_ip, d.last_user_agent, d.revoked,
                       COALESCE(d.key_fingerprint, '') AS key_fingerprint,
                       COALESCE(d.require_signature, 0) AS require_signature,
                       COALESCE(d.public_key_pem, '') AS public_key_pem,
                       COALESCE(d.client_cert_serial, '') AS client_cert_serial
                FROM authorized_devices d
                LEFT JOIN profiles p ON p.id = d.profile_id
                ORDER BY d.id DESC
                """
            ).fetchall()
            out = []
            for r in rows:
                d = dict(r)
                d["role"] = (d.get("role") or "admin").strip().lower()
                d["status"] = _compute_device_status(d, now_dt)
                d["has_hardware_key"] = bool(d.pop("public_key_pem", ""))
                d["require_signature"] = bool(d.get("require_signature"))
                out.append(d)
            return out
        finally:
            conn.close()


def revoke_device_token(device_id: int) -> bool:
    with _db_lock:
        conn = get_db()
        try:
            cur = conn.execute("UPDATE authorized_devices SET revoked = 1 WHERE id = ?", (device_id,))
            conn.commit()
            return cur.rowcount > 0
        finally:
            conn.close()


def rotate_all_tokens() -> dict:
    global _SECRET_LOCK_CACHE
    now_str = _utc_iso()
    ident = get_server_identity()
    new_primary_hash = _hash_token(secrets.token_urlsafe(32))
    new_signing_secret = secrets.token_urlsafe(32)
    _RAW_SECRETS_IN_MEM.add(new_signing_secret)
    store = {
        "version": 2,
        "server_id": ident["server_id"],
        "server_name": ident["server_name"],
        "primary_token_hash": new_primary_hash,
        "signing_secret": new_signing_secret,
        "sync_key": get_sync_key(),
        "rotated_at": now_str,
    }
    cf_tok = get_cloudflared_token()
    if cf_tok:
        store["cloudflared_token"] = cf_tok
    gh_tok = get_github_gist_token()
    if gh_tok:
        store["github_gist_token"] = gh_tok
    _write_secret_store(store)
    _SECRET_LOCK_CACHE = store

    with _db_lock:
        conn = get_db()
        try:
            conn.execute("UPDATE authorized_devices SET revoked = 1")
            conn.commit()
        finally:
            conn.close()

    return {"status": "rotated", "rotated_at": now_str}


def is_localhost_request(request: Request) -> bool:
    host = request.client.host if request.client else ""
    if host not in {"127.0.0.1", "::1"}:
        return False
    if request.headers.get("x-forwarded-for"):
        return False
    return True


def _is_role_permitted(role: str, method: str, path: str) -> bool:
    m = method.upper()
    if role == "admin":
        return True

    if role == "read_only":
        if any(path.startswith(p) for p in _ADMIN_ONLY_GET_PREFIXES):
            return False
        if m in {"GET", "HEAD"}:
            return True
        if m == "POST" and (
            path in _READ_ONLY_ALLOWED_POST
            or bool(_READ_ONLY_PROGRESS_RE.match(path))
        ):
            return True
        return False

    if role == "upload_only":
        if m == "GET" and path in {"/api/ping", "/api/storage", "/api/auth/me"}:
            return True
        if m == "POST" and path in {
            "/api/auth/renew",
            "/api/auth/register-key",
            "/api/auth/client-cert",
            "/api/upload",
            "/api/photos/upload",
            "/api/photos/check_existing",
            "/api/books/upload",
            "/api/backups/sync-runs",
        }:
            return True
        if path.startswith("/api/uploads/") and m in {"GET", "POST", "PATCH", "DELETE"}:
            return True
        return False

    return False


def _apply_security_and_cache_headers(response, path: str, auth_ctx: Optional[dict]) -> None:
    response.headers["X-Content-Type-Options"] = "nosniff"
    if auth_ctx and auth_ctx.get("renew_recommended"):
        response.headers["X-Token-Renew-Recommended"] = "1"

    is_no_store = (
        path in _NO_STORE_EXACT
        or any(path == p.rstrip("/") or path.startswith(p) for p in _NO_STORE_PREFIXES)
        or bool(_BOOK_RAW_RE.match(path))
    )
    if is_no_store:
        response.headers["Cache-Control"] = "private, no-store"
    elif _PRIVATE_MEDIA_RE.match(path):
        response.headers["Cache-Control"] = "private, max-age=300, must-revalidate"
        response.headers["Vary"] = "X-API-Key"


def _default_owner_profile() -> dict:
    return {
        "id": 1,
        "name": "Owner",
        "slug": "owner",
        "avatar_color": "#4F46E5",
        "is_owner": 1,
    }


def get_profile_by_id(profile_id: Optional[int]) -> dict:
    pid = int(profile_id or 1)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT id, name, slug, avatar_color, is_owner FROM profiles WHERE id = ?",
                (pid,),
            ).fetchone()
            if not row and pid != 1:
                row = conn.execute(
                    "SELECT id, name, slug, avatar_color, is_owner FROM profiles WHERE id = 1"
                ).fetchone()
        except Exception:
            row = None
        finally:
            conn.close()
    if not row:
        return _default_owner_profile()
    return {
        "id": int(row["id"]),
        "name": str(row["name"]),
        "slug": str(row["slug"]),
        "avatar_color": str(row["avatar_color"] or "#4F46E5"),
        "is_owner": int(row["is_owner"] or 0),
    }


def get_request_profile(request: Request) -> dict:
    prof = getattr(request.state, "profile", None)
    if isinstance(prof, dict) and "id" in prof:
        return prof
    return _default_owner_profile()


def get_request_profile_id(request: Request) -> int:
    pid = getattr(request.state, "profile_id", None)
    if pid is not None:
        return int(pid)
    return int(get_request_profile(request)["id"])


def get_allowed_online_drives(request: Request) -> dict[str, Path]:
    return get_online_drives()


def _is_private_lan_ip(request: Request) -> bool:
    if request.headers.get("x-forwarded-for") or request.headers.get("cf-connecting-ip"):
        return False
    host = request.client.host if request.client else ""
    if not host:
        return False
    try:
        ip_obj = ipaddress.ip_address(host)
        return bool(ip_obj.is_loopback or ip_obj.is_private or ip_obj.is_link_local)
    except ValueError:
        return host in {"127.0.0.1", "::1", "localhost"}


def _decode_public_key_pem(public_key_pem: str):
    raw_pem = (public_key_pem or "").strip()
    if not raw_pem:
        raise ValueError("public_key_pem is required")
    try:
        pub = serialization.load_pem_public_key(raw_pem.encode("utf-8"))
    except Exception as exc:
        raise ValueError(f"Invalid PEM public key: {exc}")
    if isinstance(pub, ec.EllipticCurvePublicKey):
        if not isinstance(pub.curve, ec.SECP256R1):
            raise ValueError("Unsupported EC curve; expected SECP256R1 (P-256)")
    elif not isinstance(pub, ed25519.Ed25519PublicKey):
        raise ValueError("Unsupported public key algorithm; expected ECDSA P-256 or Ed25519")
    spki_der = pub.public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    canonical_pem = pub.public_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode("utf-8")
    fingerprint = hashlib.sha256(spki_der).hexdigest().upper()
    return pub, canonical_pem, fingerprint


def register_device_public_key(device_id: int, public_key_pem: str) -> dict:
    """Validate and bind an ECDSA P-256 or Ed25519 SPKI public key to a paired device."""
    _, canonical_pem, fingerprint = _decode_public_key_pem(public_key_pem)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                "SELECT id, revoked FROM authorized_devices WHERE id = ?",
                (int(device_id),),
            ).fetchone()
            if not row or int(row["revoked"] or 0) != 0:
                raise HTTPException(status_code=401, detail="Device not active")
            conn.execute(
                """
                UPDATE authorized_devices
                SET public_key_pem = ?, key_fingerprint = ?, require_signature = 1
                WHERE id = ?
                """,
                (canonical_pem, fingerprint, int(device_id)),
            )
            conn.commit()
        finally:
            conn.close()
    return {"ok": True, "key_fingerprint": fingerprint}


def _check_and_record_nonce(device_id: int, nonce: str) -> bool:
    now_m = time.monotonic()
    with _NONCE_LOCK:
        if len(_NONCE_CACHE) >= _NONCE_MAX_ENTRIES or (int(now_m) % 17 == 0):
            expired = [k for k, exp in _NONCE_CACHE.items() if exp <= now_m]
            for k in expired:
                _NONCE_CACHE.pop(k, None)
            if len(_NONCE_CACHE) >= _NONCE_MAX_ENTRIES:
                # Drop oldest inserted keys cleanly
                for k in list(_NONCE_CACHE.keys())[: len(_NONCE_CACHE) // 4]:
                    _NONCE_CACHE.pop(k, None)
        cache_key = (int(device_id), nonce)
        exp_ts = _NONCE_CACHE.get(cache_key)
        if exp_ts is not None and exp_ts > now_m:
            return False
        _NONCE_CACHE[cache_key] = now_m + _NONCE_TTL_SECONDS
        return True


def _verify_ecdsa_or_ed25519_sig(pub, raw_sig: bytes, canonical_msg: bytes) -> bool:
    try:
        if isinstance(pub, ed25519.Ed25519PublicKey):
            pub.verify(raw_sig, canonical_msg)
            return True
        if isinstance(pub, ec.EllipticCurvePublicKey):
            sig_to_verify = raw_sig
            if len(raw_sig) == 64:
                r = int.from_bytes(raw_sig[:32], "big")
                s = int.from_bytes(raw_sig[32:], "big")
                sig_to_verify = encode_dss_signature(r, s)
            pub.verify(sig_to_verify, canonical_msg, ec.ECDSA(hashes.SHA256()))
            return True
    except (InvalidSignature, ValueError):
        return False
    return False


def _verify_signature_for_device(
    device_id: int,
    *,
    method: str,
    path_and_query: str,
    body_bytes: bytes,
    ts_raw: str,
    nonce: str,
    sig_b64: str,
    streaming_multipart_length: Optional[int] = None,
    client_ip: str = "",
    user_agent: str = "",
) -> tuple[str, Optional[dict]]:
    if not ts_raw or not nonce or not sig_b64:
        return "missing_signature", None
    if len(nonce) > 128:
        return "invalid_signature", None
    try:
        ts_val = int(ts_raw)
    except ValueError:
        return "invalid_signature", None
    if abs(int(time.time()) - ts_val) > SIGNED_TS_SKEW_SECONDS:
        return "timestamp_expired", None

    try:
        raw_sig = base64.b64decode(sig_b64.strip(), validate=True)
    except Exception:
        return "invalid_signature", None

    now_dt = _utc_now()
    now_str = _utc_iso(now_dt)
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute(
                """
                SELECT id, device_name, role, expires_at, revoked,
                       COALESCE(profile_id, 1) AS profile_id,
                       COALESCE(public_key_pem, '') AS public_key_pem,
                       COALESCE(require_signature, 0) AS require_signature
                FROM authorized_devices
                WHERE id = ?
                """,
                (int(device_id),),
            ).fetchone()
            if not row:
                return "invalid_device", None
            if int(row["revoked"] or 0) != 0:
                return "revoked_device", None
            exp_dt = _parse_dt_utc(row["expires_at"])
            if exp_dt is not None and exp_dt <= now_dt:
                return "expired_token", None
            pem = (row["public_key_pem"] or "").strip()
            if not pem:
                return "missing_public_key", None
            try:
                pub, _, _ = _decode_public_key_pem(pem)
            except ValueError:
                return "invalid_public_key", None

            if streaming_multipart_length is None:
                body_sha = hashlib.sha256(body_bytes).hexdigest()
                canonical_text = f"{method.upper()}\n{path_and_query}\n{ts_raw}\n{nonce}\n{body_sha}"
            else:
                canonical_text = (
                    f"{method.upper()}\n{path_and_query}\n{ts_raw}\n{nonce}\n"
                    f"{streaming_multipart_length}\nSTREAMING_MULTIPART"
                )
            canonical = canonical_text.encode("utf-8")
            if not _verify_ecdsa_or_ed25519_sig(pub, raw_sig, canonical):
                return "invalid_signature", None

            if not _check_and_record_nonce(int(device_id), nonce):
                return "nonce_replayed", None

            renew_recommended = False
            if exp_dt is not None and (exp_dt - now_dt) <= timedelta(days=TOKEN_RENEW_WINDOW_DAYS):
                renew_recommended = True

            conn.execute(
                """
                UPDATE authorized_devices
                SET last_seen_at = ?, last_ip = ?, last_user_agent = ?
                WHERE id = ?
                """,
                (now_str, (client_ip or "")[:64], (user_agent or "")[:200], row["id"]),
            )
            conn.commit()
            role = (row["role"] or "admin").strip().lower()
            if role not in VALID_ROLES:
                role = "admin"
            return "ok", {
                "device_id": int(row["id"]),
                "device_name": row["device_name"],
                "role": role,
                "profile_id": int(row["profile_id"] or 1),
                "expires_at": row["expires_at"],
                "renew_recommended": renew_recommended,
                "require_signature": int(row["require_signature"] or 0),
                "has_public_key": True,
                "auth_kind": "ecdsa_pop",
            }
        finally:
            conn.close()


_LOCALHOST_HOSTNAMES = {"127.0.0.1", "localhost", "::1", "[::1]", "testserver"}


def _is_valid_localhost_host(request: Request) -> bool:
    raw_host = (request.headers.get("host") or "").strip()
    if not raw_host:
        return True
    try:
        parsed = urlsplit(f"http://{raw_host}")
        hostname = (parsed.hostname or "").lower()
    except ValueError:
        return False
    return hostname in _LOCALHOST_HOSTNAMES


def _is_valid_localhost_origin(request: Request) -> bool:
    origin = (request.headers.get("origin") or "").strip()
    referer = (request.headers.get("referer") or "").strip()
    candidate = origin or referer
    if not candidate:
        return True
    try:
        parsed = urlsplit(candidate)
        return parsed.scheme in {"http", "https"} and (parsed.hostname or "").lower() in _LOCALHOST_HOSTNAMES
    except ValueError:
        return False


async def api_token_auth_middleware(request: Request, call_next):
    if request.method == "OPTIONS":
        return await call_next(request)
    path = request.url.path
    if path == "/admin" or path.startswith("/api/admin"):
        if not is_localhost_request(request) or not _is_valid_localhost_host(request):
            resp = JSONResponse(status_code=403, content={"detail": "Forbidden: localhost only"})
            _apply_security_and_cache_headers(resp, path, None)
            return resp
        if path.startswith("/api/admin") and request.method.upper() in {"POST", "PUT", "PATCH", "DELETE"}:
            if not _is_valid_localhost_origin(request):
                resp = JSONResponse(
                    status_code=403,
                    content={"error": "invalid_origin", "detail": "Forbidden: cross-site admin request rejected"},
                )
                _apply_security_and_cache_headers(resp, path, None)
                return resp
            csrf_hdr = (request.headers.get("x-admin-csrf") or "").strip()
            if not csrf_hdr or not hmac.compare_digest(csrf_hdr, _ADMIN_CSRF_TOKEN):
                resp = JSONResponse(
                    status_code=403,
                    content={"error": "admin_csrf_failed", "detail": "Forbidden: missing or invalid admin CSRF token"},
                )
                _apply_security_and_cache_headers(resp, path, None)
                return resp
        request.state.auth = {
            "device_id": None,
            "device_name": "Localhost Admin",
            "role": "admin",
            "profile_id": 1,
            "expires_at": None,
            "renew_recommended": False,
            "auth_kind": "localhost",
        }
        prof = get_profile_by_id(1)
        request.state.profile_id = prof["id"]
        request.state.profile = prof
        resp = await call_next(request)
        _apply_security_and_cache_headers(resp, path, request.state.auth)
        return resp

    if not path.startswith("/api/") or path in {"/api/ping", "/api/health"}:
        resp = await call_next(request)
        if path.startswith("/api/"):
            _apply_security_and_cache_headers(resp, path, None)
        return resp

    if not is_auth_enabled():
        request.state.auth = {
            "device_id": None,
            "device_name": "Trusted LAN",
            "role": "admin",
            "profile_id": 1,
            "expires_at": None,
            "renew_recommended": False,
            "auth_kind": "disabled",
        }
        prof = get_profile_by_id(1)
        request.state.profile_id = prof["id"]
        request.state.profile = prof
        resp = await call_next(request)
        _apply_security_and_cache_headers(resp, path, request.state.auth)
        return resp

    # Header auth (X-API-Key or Authorization: Bearer) and/or ECDSA PoP headers
    provided = (request.headers.get("x-api-key") or "").strip()
    if not provided:
        auth_hdr = (request.headers.get("authorization") or "").strip()
        if auth_hdr.lower().startswith("bearer "):
            provided = auth_hdr[7:].strip()

    dev_id_hdr = (request.headers.get("x-device-id") or "").strip()
    ts_hdr = (request.headers.get("x-auth-timestamp") or "").strip()
    nonce_hdr = (request.headers.get("x-auth-nonce") or "").strip()
    sig_hdr = (request.headers.get("x-auth-signature") or "").strip()

    client_ip = request.client.host if request.client else ""
    user_agent = request.headers.get("user-agent") or ""
    auth_logger = logging.getLogger("nodecloud.auth")
    auth_ctx: Optional[dict] = None
    fail_reason = "missing_token"

    # Short-lived HMAC signed URL (?exp=<unix_ts>&sig=<hmac>) exempts media URLs from PoP
    exp_raw = (request.query_params.get("exp") or "").strip()
    sig_q_raw = (request.query_params.get("sig") or "").strip()
    if not provided and not sig_hdr and (exp_raw or sig_q_raw):
        sig_status = _verify_signed_url_status(path, exp_raw, sig_q_raw)
        if sig_status == "ok":
            auth_ctx = {
                "device_id": None,
                "device_name": "Signed URL",
                "role": "read_only",
                "expires_at": None,
                "renew_recommended": False,
                "auth_kind": "signed_url",
            }
        else:
            fail_reason = sig_status

    if auth_ctx is None and provided:
        status, ctx = _verify_token_with_context(provided, client_ip=client_ip, user_agent=user_agent)
        if status == "expired":
            auth_logger.warning("401 Unauthorized: reason=expired_token method=%s path=%s client=%s", request.method, path, client_ip)
            resp = JSONResponse(
                status_code=401,
                content={"error": "expired_token", "reason": "expired_token", "detail": "Device token expired"},
            )
            _apply_security_and_cache_headers(resp, path, None)
            return resp
        if status == "revoked":
            fail_reason = "revoked_device"
        elif status == "ok" and ctx is not None:
            dev_id = ctx.get("device_id")
            if dev_id_hdr and dev_id is not None and dev_id_hdr != str(dev_id):
                fail_reason = "device_id_mismatch"
            else:
                bootstrap_key_reg = (path == "/api/auth/register-key") and not ctx.get("has_public_key")
                strict_non_lan = cfg_mod.STRICT_SIGNED_AUTH and not _is_private_lan_ip(request) and not bootstrap_key_reg
                sig_required = bool(ctx.get("require_signature")) or bool(ctx.get("has_public_key")) or strict_non_lan or bool(sig_hdr)
                if sig_required:
                    if dev_id is None:
                        fail_reason = "missing_signature"
                    else:
                        path_q = f"{path}?{request.url.query}" if request.url.query else path
                        streaming_marker = (request.headers.get("x-auth-body-sha256") or "").strip()
                        streaming_length: Optional[int] = None
                        if streaming_marker:
                            content_type = (request.headers.get("content-type") or "").lower()
                            raw_length = (request.headers.get("content-length") or "").strip()
                            if (
                                streaming_marker != "STREAMING_MULTIPART"
                                or request.method.upper() != "POST"
                                or path not in _SIGNED_STREAMING_MULTIPART_PATHS
                                or not content_type.startswith("multipart/form-data")
                                or not raw_length.isdigit()
                            ):
                                fail_reason = "invalid_signature"
                                body_bytes = b""
                            else:
                                streaming_length = int(raw_length)
                                body_bytes = b""
                        elif not ts_hdr or not nonce_hdr or not sig_hdr:
                            # Reject unsigned requests before buffering a potentially huge body.
                            fail_reason = "missing_signature"
                            body_bytes = b""
                        else:
                            body_bytes = await request.body()
                        if fail_reason != "invalid_signature":
                            sig_st, sig_ctx = _verify_signature_for_device(
                                int(dev_id),
                                method=request.method,
                                path_and_query=path_q,
                                body_bytes=body_bytes,
                                ts_raw=ts_hdr,
                                nonce=nonce_hdr,
                                sig_b64=sig_hdr,
                                streaming_multipart_length=streaming_length,
                                client_ip=client_ip,
                                user_agent=user_agent,
                            )
                            if sig_st == "ok":
                                auth_ctx = sig_ctx
                            else:
                                fail_reason = sig_st
                else:
                    auth_ctx = ctx
        else:
            fail_reason = "invalid_token"
    elif auth_ctx is None and (sig_hdr or dev_id_hdr):
        if not dev_id_hdr.isdigit():
            fail_reason = "invalid_device"
        else:
            path_q = f"{path}?{request.url.query}" if request.url.query else path
            streaming_marker = (request.headers.get("x-auth-body-sha256") or "").strip()
            content_type = (request.headers.get("content-type") or "").lower()
            raw_length = (request.headers.get("content-length") or "").strip()
            streaming_length: Optional[int] = None
            if streaming_marker:
                if (
                    streaming_marker != "STREAMING_MULTIPART"
                    or request.method.upper() != "POST"
                    or path not in _SIGNED_STREAMING_MULTIPART_PATHS
                    or not content_type.startswith("multipart/form-data")
                    or not raw_length.isdigit()
                ):
                    fail_reason = "invalid_signature"
                    body_bytes = b""
                else:
                    streaming_length = int(raw_length)
                    body_bytes = b""
            elif not ts_hdr or not nonce_hdr or not sig_hdr:
                fail_reason = "missing_signature"
                body_bytes = b""
            else:
                body_bytes = await request.body()
            if fail_reason != "invalid_signature":
                sig_st, sig_ctx = _verify_signature_for_device(
                    int(dev_id_hdr),
                    method=request.method,
                    path_and_query=path_q,
                    body_bytes=body_bytes,
                    ts_raw=ts_hdr,
                    nonce=nonce_hdr,
                    sig_b64=sig_hdr,
                    streaming_multipart_length=streaming_length,
                    client_ip=client_ip,
                    user_agent=user_agent,
                )
                if sig_st == "ok":
                    auth_ctx = sig_ctx
                else:
                    fail_reason = sig_st

    if auth_ctx is None:
        auth_logger.warning("401 Unauthorized: reason=%s method=%s path=%s client=%s", fail_reason, request.method, path, client_ip)
        resp = JSONResponse(
            status_code=401,
            content={
                "error": fail_reason,
                "reason": fail_reason,
                "detail": f"Unauthorized ({fail_reason}): valid API key header or signed URL required",
            },
        )
        _apply_security_and_cache_headers(resp, path, None)
        return resp

    if not _is_role_permitted(auth_ctx["role"], request.method, path):
        resp = JSONResponse(
            status_code=403,
            content={
                "error": "insufficient_role",
                "role": auth_ctx["role"],
                "detail": f"Role '{auth_ctx['role']}' is not permitted for {request.method} {path}",
            },
        )
        _apply_security_and_cache_headers(resp, path, auth_ctx)
        return resp

    request.state.auth = auth_ctx
    prof = get_profile_by_id(auth_ctx.get("profile_id", 1))
    request.state.profile_id = prof["id"]
    request.state.profile = prof
    resp = await call_next(request)
    _apply_security_and_cache_headers(resp, path, auth_ctx)
    return resp


class DriveOfflineError(Exception):
    def __init__(self, drive: str):
        self.drive = drive
        super().__init__(f"Drive '{drive}' is unavailable")


def get_online_drives() -> dict[str, Path]:
    """Return mapping of currently online/mounted drive names to resolved Paths."""
    online: dict[str, Path] = {}
    for k, raw in DRIVES.items():
        try:
            p = Path(raw)
            if p.exists():
                online[k] = p.resolve()
        except OSError:
            continue
    return online


def is_file_available(
    drive: str,
    rel_path: str,
    online_drives: Optional[dict[str, Path]] = None,
) -> bool:
    """Verify the drive is online and the relative file actually exists on disk."""
    if not drive or not rel_path or "\x00" in rel_path:
        return False
    drives_map = online_drives if online_drives is not None else get_online_drives()
    root = drives_map.get(drive)
    if root is None:
        return False
    cleaned = rel_path.replace("\\", "/").strip("/")
    if not cleaned:
        return False
    try:
        target = (root / cleaned).resolve()
        if target != root and not target.is_relative_to(root):
            return False
        return target.is_file()
    except OSError:
        return False


def resolve_safe_path(drive: str, rel_path: str = "") -> tuple[Path, Path]:
    """Resolve a relative path within a configured drive root, blocking traversal."""
    if drive not in DRIVES:
        raise HTTPException(status_code=404, detail=f"Unknown drive: {drive}")

    root = Path(DRIVES[drive]).resolve()
    if not root.exists():
        raise DriveOfflineError(drive)

    if "\x00" in rel_path:
        raise HTTPException(status_code=400, detail="Invalid path")

    cleaned = rel_path.replace("\\", "/").strip("/")
    target = (root / cleaned).resolve() if cleaned else root

    if target != root and not target.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Access denied: path traversal detected")

    return root, target


def resolve_doc_path(drive: str, rel_path: str = "") -> tuple[Path, Path]:
    """Resolve a path strictly inside <drive>/Documents/."""
    if "\x00" in rel_path:
        raise HTTPException(status_code=400, detail="Invalid document path")
    root, _ = resolve_safe_path(drive, "")
    docs_root = (root / "Documents").resolve()
    docs_root.mkdir(parents=True, exist_ok=True)
    clean = rel_path.replace("\\", "/").strip().lstrip("/")
    target = (docs_root / clean).resolve() if clean else docs_root
    if target != docs_root and not target.is_relative_to(docs_root):
        raise HTTPException(status_code=400, detail="Invalid document path")
    return docs_root, target
