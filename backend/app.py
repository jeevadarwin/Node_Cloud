import threading
import time

from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles

from backend.core.auth import DriveOfflineError, api_token_auth_middleware, install_log_redaction, is_auth_enabled
from backend.core.config import (
    SECRET_PATH,
    TUNNEL_CONFIG,
    WEB_BUILD_DIR,
    ensure_default_drive_tiers_persisted,
    get_cors_allowed_origins,
)
from backend.core.database import ensure_drive_roots, init_db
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

init_db()
ensure_drive_roots()
install_log_redaction()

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

app.middleware("http")(api_token_auth_middleware)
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
    if TUNNEL_CONFIG.get("auto_start") and TUNNEL_CONFIG.get("provider") in {"cloudflared", "rathole"}:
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
