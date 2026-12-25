import json
import os
import secrets
from pathlib import Path

from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse

from backend.core.config import BASE_DIR, DRIVES, SECRET_PATH


def _load_or_create_api_token() -> str:
    if os.environ.get("SERVER_DISABLE_AUTH", "").strip() == "1":
        print("[AUTH] Auth disabled via SERVER_DISABLE_AUTH=1 (Trusted LAN Only)")
        return ""
    env_tok = os.environ.get("SERVER_API_TOKEN", "").strip()
    if env_tok:
        print("[AUTH] Loaded SERVER_API_TOKEN from environment variable")
        return env_tok

    for candidate in (SECRET_PATH, BASE_DIR / "server_secret.json"):
        if candidate.exists():
            try:
                data = json.loads(candidate.read_text(encoding="utf-8"))
                tok = str(data.get("api_token") or "").strip()
                if tok:
                    print(f"[AUTH] Loaded SERVER_API_TOKEN from {candidate}")
                    return tok
            except Exception:
                pass

    tok = secrets.token_urlsafe(32)
    SECRET_PATH.parent.mkdir(parents=True, exist_ok=True)
    SECRET_PATH.write_text(json.dumps({"api_token": tok}, indent=2), encoding="utf-8")
    print(f"[AUTH] Generated new 32-byte URL-safe API token at {SECRET_PATH}")
    return tok


SERVER_API_TOKEN: str = _load_or_create_api_token()


async def api_token_auth_middleware(request: Request, call_next):
    if request.method == "OPTIONS":
        return await call_next(request)
    path = request.url.path
    if not path.startswith("/api/") or path == "/api/ping":
        return await call_next(request)
    if SERVER_API_TOKEN:
        provided = (request.headers.get("x-api-key") or "").strip()
        if not provided:
            auth_hdr = (request.headers.get("authorization") or "").strip()
            if auth_hdr.lower().startswith("bearer "):
                provided = auth_hdr[7:].strip()
        if not provided:
            provided = (request.query_params.get("token") or "").strip()
        if not provided or not secrets.compare_digest(provided, SERVER_API_TOKEN):
            return JSONResponse(
                status_code=401,
                content={"detail": "Unauthorized: invalid or missing API token"},
            )
    return await call_next(request)


def resolve_safe_path(drive: str, rel_path: str = "") -> tuple[Path, Path]:
    """Resolve a relative path within a configured drive root, blocking traversal."""
    if drive not in DRIVES:
        raise HTTPException(status_code=404, detail=f"Unknown drive: {drive}")

    root = Path(DRIVES[drive]).resolve()
    if not root.exists():
        raise HTTPException(status_code=503, detail=f"Drive '{drive}' is unavailable")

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
