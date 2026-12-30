import base64
import json
import logging
import os
import re
import threading
import time
from typing import Optional

import httpx
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

import backend.core.config as cfg_mod
from backend.core.auth import (
    SecretRedactingFilter,
    get_github_gist_token,
    get_server_identity,
    get_sync_key,
    has_github_gist_token,
    redact_secret_text,
)

GIST_FILENAME = "nodecloud_route.json"
_GIST_RAW_COMMIT_RE = re.compile(
    r"^(https://gist\.githubusercontent\.com/[^/]+/[^/]+/raw)/[^/]+/([^/?#]+)$"
)
_SYNC_LOCK = threading.Lock()
_LAST_SYNC_ERROR = ""


def _get_sync_logger() -> logging.Logger:
    logger = logging.getLogger("nodecloud.sync")
    if not any(isinstance(f, SecretRedactingFilter) for f in logger.filters):
        logger.addFilter(SecretRedactingFilter())
    return logger


def _b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii")


def _b64url_decode(raw: str) -> bytes:
    clean = (raw or "").strip()
    pad = (-len(clean)) % 4
    if pad:
        clean += "=" * pad
    return base64.urlsafe_b64decode(clean.encode("ascii"))


def encrypt_sync_payload(payload: dict, sync_key_b64: str) -> dict:
    """Encrypt route payload dict with AES-256-GCM using a 32-byte base64url sync_key."""
    key = _b64url_decode(sync_key_b64)
    if len(key) != 32:
        raise ValueError("sync_key must decode to exactly 32 bytes")
    iv = os.urandom(12)
    plaintext = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    ct = AESGCM(key).encrypt(iv, plaintext, None)
    return {
        "v": 1,
        "iv": _b64url_encode(iv),
        "ct": _b64url_encode(ct),
    }


def decrypt_sync_payload(envelope: dict, sync_key_b64: str) -> dict:
    """Decrypt and authenticate an AES-256-GCM route sync envelope."""
    if not isinstance(envelope, dict) or envelope.get("v") != 1:
        raise ValueError("Unsupported sync envelope version")
    key = _b64url_decode(sync_key_b64)
    if len(key) != 32:
        raise ValueError("sync_key must decode to exactly 32 bytes")
    iv = _b64url_decode(str(envelope.get("iv") or ""))
    ct = _b64url_decode(str(envelope.get("ct") or ""))
    if len(iv) != 12 or len(ct) < 17:
        raise ValueError("Invalid AES-GCM envelope parameters")
    try:
        plaintext = AESGCM(key).decrypt(iv, ct, None)
        decoded = json.loads(plaintext.decode("utf-8"))
    except Exception as exc:
        raise ValueError(f"Sync payload decryption failed: {exc}") from exc
    if not isinstance(decoded, dict):
        raise ValueError("Decrypted sync payload must be a JSON object")
    return decoded


def normalize_gist_raw_url(raw_url: str) -> str:
    """Strip commit revision hash from GitHub Gist raw_url so fetches always read latest."""
    clean = (raw_url or "").strip()
    m = _GIST_RAW_COMMIT_RE.match(clean)
    if m:
        return f"{m.group(1)}/{m.group(2)}"
    return clean


def _build_encrypted_envelope(remote_url: str, server_id: Optional[str] = None) -> str:
    ident = get_server_identity()
    payload = {
        "remote_url": (remote_url or "").strip().rstrip("/"),
        "server_id": (server_id or ident["server_id"]).strip(),
        "updated_at": int(time.time()),
    }
    env = encrypt_sync_payload(payload, get_sync_key())
    return json.dumps(env, separators=(",", ":"))


def push_to_github_gist(
    *,
    github_token: str,
    remote_url: str,
    gist_id: str = "",
    server_id: Optional[str] = None,
    client: Optional[httpx.Client] = None,
) -> dict:
    """Create or PATCH a secret GitHub Gist containing AES-256-GCM encrypted route JSON."""
    tok = (github_token or "").strip()
    if not tok:
        raise ValueError("GitHub Gist token is required")

    content_text = _build_encrypted_envelope(remote_url, server_id=server_id)
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {tok}",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "NodeCloud-Server",
    }
    files_payload = {GIST_FILENAME: {"content": content_text}}

    own_client = client is None
    cli = client or httpx.Client(timeout=12.0)
    try:
        resp = None
        clean_gid = (gist_id or "").strip()
        if clean_gid:
            resp = cli.patch(
                f"https://api.github.com/gists/{clean_gid}",
                headers=headers,
                json={"files": files_payload},
            )
            if resp.status_code == 404:
                clean_gid = ""

        if not clean_gid:
            resp = cli.post(
                "https://api.github.com/gists",
                headers=headers,
                json={
                    "description": "Node Cloud Encrypted Route Sync",
                    "public": False,
                    "files": files_payload,
                },
            )

        if resp is None or resp.status_code >= 300:
            code = resp.status_code if resp is not None else 0
            raise RuntimeError(f"GitHub Gist API returned HTTP {code}")

        data = resp.json()
        new_gid = str(data.get("id") or clean_gid).strip()
        raw_url = str(((data.get("files") or {}).get(GIST_FILENAME) or {}).get("raw_url") or "").strip()
        pointer_url = normalize_gist_raw_url(raw_url)
        if not pointer_url and new_gid:
            owner = str((data.get("owner") or {}).get("login") or "").strip()
            if owner:
                pointer_url = f"https://gist.githubusercontent.com/{owner}/{new_gid}/raw/{GIST_FILENAME}"
        return {
            "gist_id": new_gid,
            "sync_pointer_url": pointer_url,
        }
    finally:
        if own_client:
            cli.close()


def configure_github_gist_sync(
    github_token: Optional[str],
    *,
    clear: bool = False,
    client: Optional[httpx.Client] = None,
) -> dict:
    """Save GitHub PAT in server_secret.json and initialize/update the secret Gist pointer."""
    global _LAST_SYNC_ERROR
    from backend.core.auth import set_github_gist_token

    if clear:
        set_github_gist_token(None)
        cfg_mod.set_url_sync_config(gist_id="", sync_pointer_url="")
        _LAST_SYNC_ERROR = ""
        return get_url_sync_status()

    tok = (github_token or "").strip() or get_github_gist_token()
    if not tok:
        raise ValueError("GitHub Gist Personal Access Token (gist scope) is required")

    with _SYNC_LOCK:
        cur_cfg = cfg_mod.get_url_sync_config()
        res = push_to_github_gist(
            github_token=tok,
            remote_url=cfg_mod.REMOTE_URL,
            gist_id=cur_cfg.get("gist_id", ""),
            client=client,
        )
        set_github_gist_token(tok)
        cfg_mod.set_url_sync_config(
            gist_id=res["gist_id"],
            sync_pointer_url=res["sync_pointer_url"],
        )
        _LAST_SYNC_ERROR = ""
        _get_sync_logger().info("Encrypted route auto-sync pointer updated cleanly")
        return get_url_sync_status()


def push_remote_url_to_sync(
    remote_url: str,
    *,
    server_id: Optional[str] = None,
    client: Optional[httpx.Client] = None,
) -> bool:
    """Encrypt & push active remote URL to configured secret Gist (never logs tokens)."""
    global _LAST_SYNC_ERROR
    tok = get_github_gist_token()
    clean_url = (remote_url or "").strip().rstrip("/")
    if not tok or not clean_url:
        return False

    with _SYNC_LOCK:
        for attempt in range(3):
            try:
                cur_cfg = cfg_mod.get_url_sync_config()
                res = push_to_github_gist(
                    github_token=tok,
                    remote_url=clean_url,
                    gist_id=cur_cfg.get("gist_id", ""),
                    server_id=server_id,
                    client=client,
                )
                if (
                    res["gist_id"] != cur_cfg.get("gist_id")
                    or res["sync_pointer_url"] != cur_cfg.get("sync_pointer_url")
                ):
                    cfg_mod.set_url_sync_config(
                        gist_id=res["gist_id"],
                        sync_pointer_url=res["sync_pointer_url"],
                    )
                _LAST_SYNC_ERROR = ""
                return True
            except Exception as exc:
                _LAST_SYNC_ERROR = redact_secret_text(str(exc))
                if attempt < 2:
                    time.sleep(2 ** attempt)
        _get_sync_logger().warning("Encrypted route auto-sync update failed after retries: %s", _LAST_SYNC_ERROR)
        return False


def get_url_sync_status() -> dict:
    cfg = cfg_mod.get_url_sync_config()
    has_tok = has_github_gist_token()
    ptr = cfg.get("sync_pointer_url", "")
    return {
        "enabled": bool(has_tok and ptr),
        "has_gist_token": has_tok,
        "gist_id": cfg.get("gist_id", ""),
        "sync_pointer_url": ptr,
        "last_error": _LAST_SYNC_ERROR,
    }
