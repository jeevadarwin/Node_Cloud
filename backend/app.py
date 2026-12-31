import asyncio
import gzip
import logging
import threading
import time

from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles
from starlette.datastructures import MutableHeaders

from backend.core.auth import DriveOfflineError, api_token_auth_middleware, install_log_redaction, is_auth_enabled
from backend.core.config import (
    SECRET_PATH,
    TUNNEL_CONFIG,
    WEB_BUILD_DIR,
    ensure_default_drive_tiers_persisted,
    get_cors_allowed_origins,
    set_tunnel_config,
)
from backend.core.database import _db_lock, ensure_drive_roots, get_db, init_db
from books import init_books_db
from backend.routers import (
    admin,
    auth as auth_router,
    books,
    dashboard,
    documents,
    downloader,
    duplicates,
    files,
    music,
    photos,
    storage,
    trash,
    uploads,
    videos,
)
from backend.services.audit import trim_audit_logs
from backend.services.health import record_backup_run
from backend.services.storage_history import record_storage_snapshot
from backend.services.scanner import (
    backup_music_stats_and_db,
    deduplicate_same_file_track_rows,
    purge_music_thumbnails_from_media,
    restore_music_stats_from_backup,
    scan_all_drives,
    scan_all_music,
    scan_all_videos,
)
from backend.services.search_index import rebuild_search_index
from backend.services.transcoder import transcode_manager
from backend.services.trash import process_pending_purges, purge_expired_trash
from backend.services.tunnel import tunnel_manager
from backend.services.uploads import purge_expired_upload_sessions, purge_stale_upload_temps

_DB_READY_EVENT = threading.Event()


def ensure_database_ready() -> None:
    """Ensure all database tables and migrations finish before background workers start."""
    init_db()
    init_books_db(get_db, _db_lock)
    ensure_drive_roots()
    _DB_READY_EVENT.set()


class _BenignSocketNoiseFilter(logging.Filter):
    _NOISY_PATTERNS = (
        "winerror 64",
        "winerror 995",
        "winerror 10053",
        "winerror 10054",
        "specified network name is no longer available",
        "connectionreseterror",
    )

    def filter(self, record: logging.LogRecord) -> bool:
        try:
            msg = str(record.getMessage() or "").lower()
            if any(p in msg for p in self._NOISY_PATTERNS):
                return False
            if record.exc_info and record.exc_info[1] is not None:
                exc = record.exc_info[1]
                if isinstance(exc, (ConnectionResetError, ConnectionAbortedError, BrokenPipeError)):
                    return False
                if getattr(exc, "winerror", None) in {64, 995, 10053, 10054}:
                    return False
        except Exception:
            pass
        return True


def install_windows_disconnect_noise_filter(loop: object = None) -> None:
    """Suppress benign Windows client disconnect/reset noise on asyncio loops and loggers."""
    alog = logging.getLogger("asyncio")
    if not any(isinstance(f, _BenignSocketNoiseFilter) for f in alog.filters):
        alog.addFilter(_BenignSocketNoiseFilter())

    if loop is None:
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            loop = None
    if loop is None or getattr(loop, "_nodecloud_disconnect_guard", False):
        return

    prev_handler = loop.get_exception_handler()

    def _safe_handler(target_loop, context):
        exc = context.get("exception")
        if exc is not None:
            if isinstance(exc, (ConnectionResetError, ConnectionAbortedError, BrokenPipeError)):
                return
            if getattr(exc, "winerror", None) in {64, 995, 10053, 10054}:
                return
        msg = str(context.get("message") or "").lower()
        if any(p in msg for p in _BenignSocketNoiseFilter._NOISY_PATTERNS):
            return
        if prev_handler is not None:
            prev_handler(target_loop, context)
        else:
            target_loop.default_exception_handler(context)

    loop.set_exception_handler(_safe_handler)
    setattr(loop, "_nodecloud_disconnect_guard", True)


ensure_database_ready()
install_log_redaction()
install_windows_disconnect_noise_filter()

app = FastAPI(title="Home Server")


@app.exception_handler(DriveOfflineError)
async def _handle_drive_offline(_request: Request, exc: DriveOfflineError):
    return JSONResponse(
        status_code=503,
        content={
            "error": "drive_offline",
            "drive": exc.drive,
            "detail": f"Drive '{exc.drive}' is unavailable",
        },
    )

class _SelectiveGZipMiddleware:
    """Compress eligible JSON/text API responses while leaving binary and media streams untouched."""

    _EXCLUDED_EXACT = {"/api/stream", "/api/download"}
    _EXCLUDED_SUFFIXES = ("/thumb", "/full", "/raw", "/thumbnail", "/preview-sprite", "/stream")

    def __init__(self, app, minimum_size: int = 512) -> None:
        self.app = app
        self.minimum_size = minimum_size

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        path = scope.get("path") or ""
        if (
            path in self._EXCLUDED_EXACT
            or path.startswith("/api/music/cover/")
            or path.endswith(self._EXCLUDED_SUFFIXES)
        ):
            await self.app(scope, receive, send)
            return

        accept_encoding = ""
        for k, v in scope.get("headers") or ():
            if k.lower() == b"accept-encoding":
                accept_encoding = v.decode("latin1").lower()
                break
        if "gzip" not in accept_encoding:
            await self.app(scope, receive, send)
            return

        start_message = None
        body_chunks: list[bytes] = []
        passthrough = False

        async def send_wrapper(message) -> None:
            nonlocal start_message, passthrough
            if passthrough:
                await send(message)
                return

            if message["type"] == "http.response.start":
                status = int(message.get("status", 200))
                headers = MutableHeaders(scope=message)
                ct = (headers.get("content-type") or "").lower()
                ce = (headers.get("content-encoding") or "").strip()
                is_compressible = (
                    status == 200
                    and not ce
                    and (ct.startswith("application/json") or ct.startswith("text/"))
                    and not ct.startswith("text/event-stream")
                )
                if not is_compressible:
                    passthrough = True
                    await send(message)
                    return
                start_message = message
                return

            if message["type"] == "http.response.body":
                chunk = message.get("body", b"")
                more = bool(message.get("more_body", False))
                if chunk:
                    body_chunks.append(chunk)
                buffered_len = sum(len(c) for c in body_chunks)
                if more and start_message is not None and buffered_len <= 10 * 1024 * 1024:
                    return
                if more and start_message is not None:
                    # Exceeded 10 MB buffer cap: stream remaining body uncompressed.
                    passthrough = True
                    await send(start_message)
                    start_message = None
                    if body_chunks:
                        await send({"type": "http.response.body", "body": b"".join(body_chunks), "more_body": True})
                        body_chunks.clear()
                    return

                if not more and start_message is not None:
                    raw_body = b"".join(body_chunks)
                    headers = MutableHeaders(scope=start_message)
                    if len(raw_body) >= self.minimum_size:
                        compressed = gzip.compress(raw_body, compresslevel=5)
                        headers["Content-Encoding"] = "gzip"
                        headers["Content-Length"] = str(len(compressed))
                        vary = headers.get("Vary")
                        if vary:
                            if "accept-encoding" not in vary.lower():
                                headers["Vary"] = f"{vary}, Accept-Encoding"
                        else:
                            headers["Vary"] = "Accept-Encoding"
                        out_body = compressed
                    else:
                        out_body = raw_body
                    await send(start_message)
                    await send({"type": "http.response.body", "body": out_body, "more_body": False})
                    return

            await send(message)

        await self.app(scope, receive, send_wrapper)


app.middleware("http")(api_token_auth_middleware)
app.add_middleware(_SelectiveGZipMiddleware, minimum_size=512)
app.add_middleware(
    CORSMiddleware,
    allow_origins=get_cors_allowed_origins(),
    allow_credentials=False,
    allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
    allow_headers=[
        "X-API-Key",
        "Authorization",
        "Range",
        "Content-Type",
        "X-Chunk-Offset",
        "X-File-SHA256",
        "X-Device-Id",
        "X-Auth-Timestamp",
        "X-Auth-Nonce",
        "X-Auth-Signature",
        "X-Auth-Body-SHA256",
        "X-Admin-CSRF",
    ],
)

if is_auth_enabled():
    print(f"[AUTH] Header/HMAC token auth active ({SECRET_PATH}). Pair devices at http://127.0.0.1:8000/admin")
else:
    print("[WARN] Auth disabled via SERVER_DISABLE_AUTH=1 (Trusted LAN Only)!")

app.include_router(admin.router)
app.include_router(auth_router.router)
app.include_router(dashboard.router)
app.include_router(storage.router)
app.include_router(files.router)
app.include_router(photos.router)
app.include_router(videos.router)
app.include_router(music.router)
app.include_router(downloader.router)
app.include_router(books.router)
app.include_router(documents.router)
app.include_router(trash.router)
app.include_router(duplicates.router)
app.include_router(uploads.router)


@app.on_event("startup")
def _start_background_scan() -> None:
    import logging

    # Ensure full schema/migrations finish synchronously and install asyncio disconnect filter.
    ensure_database_ready()
    install_windows_disconnect_noise_filter()

    _backup_logger = logging.getLogger("nodecloud.backup")

    def _run_db_backup() -> None:
        started = time.strftime("%Y-%m-%d %H:%M:%S")
        try:
            res = backup_music_stats_and_db()
            vbytes = 0
            if isinstance(res, dict):
                vbytes = int(res.get("db_bytes") or res.get("bytes") or 0)
            record_backup_run(
                "db_backup",
                "success",
                started_at=started,
                verified_bytes=vbytes,
            )
        except Exception as exc:
            _backup_logger.exception("Scheduled database backup failed")
            try:
                record_backup_run(
                    "db_backup",
                    "failed",
                    started_at=started,
                    error_message=str(exc)[:500],
                )
            except Exception:
                _backup_logger.exception("Failed to persist failed db_backup run")

    def _music_boot() -> None:
        restore_music_stats_from_backup()
        deduplicate_same_file_track_rows()
        scan_all_music()
        restore_music_stats_from_backup()
        _run_db_backup()

    def _periodic_backup() -> None:
        while True:
            time.sleep(300)
            _run_db_backup()

    def _startup_trash_maintenance() -> None:
        purge_expired_trash()
        process_pending_purges()
        trim_audit_logs()
        try:
            record_storage_snapshot(force=False)
        except Exception:
            pass

    def _sequential_startup_worker() -> None:
        # Wait until database migrations are guaranteed complete before any scanner starts.
        _DB_READY_EVENT.wait(timeout=10.0)
        # Yield briefly so Uvicorn accepts /api/ping and /api/dashboard immediately
        time.sleep(2.0)
        for fn in (
            ensure_default_drive_tiers_persisted,
            _startup_trash_maintenance,
            purge_stale_upload_temps,
            purge_expired_upload_sessions,
            purge_music_thumbnails_from_media,
            scan_all_drives,
            _music_boot,
            scan_all_videos,
            rebuild_search_index,
        ):
            try:
                fn()
            except Exception:
                _backup_logger.exception("Startup background task %s failed", getattr(fn, "__name__", fn))

    transcode_manager.purge_all_cache()
    transcode_manager.start_reaper()
    threading.Thread(target=_sequential_startup_worker, daemon=True).start()
    threading.Thread(target=_periodic_backup, daemon=True).start()
    # Online access now has one supported provider. Old configurations could
    # otherwise relaunch Cloudflare on startup and continue showing its error.
    if TUNNEL_CONFIG.get("provider") in {"cloudflared", "rathole", "custom"}:
        set_tunnel_config(provider="tailcat", binary_path="", rathole_config_path="")
    if TUNNEL_CONFIG.get("auto_start") and TUNNEL_CONFIG.get("provider") == "tailcat":
        threading.Thread(target=tunnel_manager.start, daemon=True).start()


@app.on_event("shutdown")
def _shutdown_transcoder() -> None:
    tunnel_manager.stop()
    transcode_manager.shutdown_all()


@app.get("/favicon.ico", include_in_schema=False)
async def favicon():
    return Response(status_code=204)


@app.get("/", include_in_schema=False)
async def serve_ui():
    web_index = WEB_BUILD_DIR / "index.html"
    if not web_index.exists():
        raise HTTPException(
            status_code=404,
            detail="Web UI not built. Run 'flutter build web --release' in mobile_app/.",
        )
    return FileResponse(
        web_index,
        media_type="text/html",
        headers={"Cache-Control": "no-store, no-cache, must-revalidate"},
    )


if WEB_BUILD_DIR.exists():
    app.mount("/", StaticFiles(directory=str(WEB_BUILD_DIR), html=True), name="flutter_web")
