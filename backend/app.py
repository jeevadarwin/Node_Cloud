import threading
import time

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

from backend.core.auth import SERVER_API_TOKEN, api_token_auth_middleware
from backend.core.config import INDEX_HTML, SECRET_PATH, WEB_BUILD_DIR
from backend.core.database import ensure_drive_roots, init_db
from backend.routers import (
    books,
    documents,
    downloader,
    files,
    music,
    photos,
    storage,
    videos,
)
from backend.services.scanner import (
    backup_music_stats_and_db,
    restore_music_stats_from_backup,
    scan_all_drives,
    scan_all_music,
    scan_all_videos,
)

init_db()
ensure_drive_roots()

app = FastAPI(title="Home Server")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)
app.middleware("http")(api_token_auth_middleware)

if SERVER_API_TOKEN:
    print(f"[AUTH] API token loaded from {SECRET_PATH}. Configure this token in the web UI or mobile app.")
else:
    print("[WARN] SERVER_API_TOKEN is empty; API routes are unprotected!")

app.include_router(storage.router)
app.include_router(files.router)
app.include_router(photos.router)
app.include_router(videos.router)
app.include_router(music.router)
app.include_router(downloader.router)
app.include_router(books.router)
app.include_router(documents.router)


@app.on_event("startup")
def _start_background_scan() -> None:
    def _music_boot() -> None:
        restore_music_stats_from_backup()
        scan_all_music()
        restore_music_stats_from_backup()
        backup_music_stats_and_db()

    def _periodic_backup() -> None:
        while True:
            time.sleep(300)
            try:
                backup_music_stats_and_db()
            except Exception:
                pass

    threading.Thread(target=scan_all_drives, daemon=True).start()
    threading.Thread(target=_music_boot, daemon=True).start()
    threading.Thread(target=scan_all_videos, daemon=True).start()
    threading.Thread(target=_periodic_backup, daemon=True).start()


@app.get("/", include_in_schema=False)
async def serve_ui():
    web_index = WEB_BUILD_DIR / "index.html"
    target = web_index if web_index.exists() else INDEX_HTML
    if not target.exists():
        raise HTTPException(status_code=404, detail="index.html not found")
    return FileResponse(
        target,
        media_type="text/html",
        headers={"Cache-Control": "no-store, no-cache, must-revalidate"},
    )


if WEB_BUILD_DIR.exists():
    app.mount("/", StaticFiles(directory=str(WEB_BUILD_DIR), html=True), name="flutter_web")
