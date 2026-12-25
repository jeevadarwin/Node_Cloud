import json
import os
import shutil
from pathlib import Path
from typing import Optional

BASE_DIR = Path(__file__).resolve().parents[2]
DATA_DIR = BASE_DIR / "data"
DATA_DIR.mkdir(parents=True, exist_ok=True)

CONFIG_PATH = DATA_DIR / "config.json"
SECRET_PATH = DATA_DIR / "server_secret.json"
DB_PATH = DATA_DIR / "media.db"
THUMB_DIR = DATA_DIR / ".thumbnails"
THUMB_DIR.mkdir(parents=True, exist_ok=True)
COVER_DIR = DATA_DIR / ".covers"
COVER_DIR.mkdir(parents=True, exist_ok=True)
VIDEO_THUMB_DIR = DATA_DIR / "thumbnails"
VIDEO_THUMB_DIR.mkdir(parents=True, exist_ok=True)
BOOK_COVER_DIR = DATA_DIR / ".covers_books"
BOOK_COVER_DIR.mkdir(parents=True, exist_ok=True)
SERVER_LOG_PATH = DATA_DIR / "server.log"

INDEX_HTML = BASE_DIR / "index.html"
WEB_BUILD_DIR = BASE_DIR / "mobile_app" / "build" / "web"

CHUNK_SIZE = 1024 * 1024  # 1 MB streaming chunks
THUMB_MAX_SIZE = (400, 400)

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".bmp", ".gif"}
VIDEO_EXTS = {".mp4", ".mkv", ".webm", ".mov", ".avi", ".m4v"}
AUDIO_EXTS = {".mp3", ".flac", ".wav", ".m4a", ".ogg", ".aac", ".opus"}

AUDIO_MIME_TYPES = {
    ".mp3": "audio/mpeg",
    ".wav": "audio/wav",
    ".flac": "audio/flac",
    ".m4a": "audio/mp4",
    ".mp4": "audio/mp4",
    ".ogg": "audio/ogg",
    ".aac": "audio/aac",
    ".opus": "audio/opus",
    ".webm": "audio/webm",
}


def _load_server_config() -> tuple[str, int, dict[str, str], set[str]]:
    default_storage = str(DATA_DIR / "storage")
    default_drives = {"Storage_Main": default_storage}
    default_skip = {
        "$recycle.bin", "system volume information", "windows",
        "program files", "program files (x86)", "node_modules", "build",
    }
    host = os.environ.get("SERVER_HOST", "0.0.0.0").strip() or "0.0.0.0"
    port = int(os.environ.get("SERVER_PORT", "8000"))
    drives = default_drives
    skip_dirs = default_skip

    cfg_path = CONFIG_PATH if CONFIG_PATH.exists() else (BASE_DIR / "config.json")
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            if isinstance(cfg.get("host"), str) and cfg["host"].strip():
                host = cfg["host"].strip()
            if cfg.get("port") is not None:
                port = int(cfg["port"])
            if isinstance(cfg.get("drives"), dict) and cfg["drives"]:
                drives = {str(k): str(v) for k, v in cfg["drives"].items()}
            if isinstance(cfg.get("skip_scan_dirs"), list):
                skip_dirs = {str(d).strip().lower() for d in cfg["skip_scan_dirs"] if str(d).strip()}
        except Exception as exc:
            print(f"[WARN] Failed to load {cfg_path}: {exc}")
    return host, port, drives, skip_dirs


SERVER_HOST, SERVER_PORT, DRIVES, SKIP_SCAN_DIRS = _load_server_config()

_FFMPEG_CACHE: Optional[str] = None


def find_ffmpeg() -> Optional[str]:
    global _FFMPEG_CACHE
    if _FFMPEG_CACHE and Path(_FFMPEG_CACHE).exists():
        return _FFMPEG_CACHE
    found = shutil.which("ffmpeg")
    if found:
        _FFMPEG_CACHE = found
        return found
    candidates = [
        Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft" / "WinGet" / "Packages",
        Path("C:/ffmpeg"),
    ]
    for base in candidates:
        if base.exists():
            for p in base.rglob("ffmpeg.exe"):
                _FFMPEG_CACHE = str(p)
                return _FFMPEG_CACHE
    return None
