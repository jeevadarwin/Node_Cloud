import ctypes
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Optional
from urllib.parse import urlsplit

BASE_DIR = Path(__file__).resolve().parents[2]
DATA_DIR = BASE_DIR / "data"
USER_DATA_DIR = DATA_DIR / "user"
BIN_DIR = DATA_DIR / "bin"
BACKUPS_DIR = DATA_DIR / "backups"
CACHE_DIR = DATA_DIR / "cache"
LOGS_DIR = DATA_DIR / "logs"

for _d in (DATA_DIR, USER_DATA_DIR, BACKUPS_DIR, CACHE_DIR, LOGS_DIR):
    _d.mkdir(parents=True, exist_ok=True)

CONFIG_PATH = Path(os.environ["SERVER_CONFIG_PATH"]).expanduser() if os.environ.get("SERVER_CONFIG_PATH") else (USER_DATA_DIR / "config.json")
DEFAULT_RATHOLE_CONFIG_PATH = USER_DATA_DIR / "rathole_client.toml"
SECRET_PATH = Path(os.environ["SERVER_SECRET_PATH"]).expanduser() if os.environ.get("SERVER_SECRET_PATH") else (USER_DATA_DIR / "server_secret.json")
DB_PATH = Path(os.environ["SERVER_DB_PATH"]).expanduser() if os.environ.get("SERVER_DB_PATH") else (USER_DATA_DIR / "media.db")
CERTS_DIR = USER_DATA_DIR / "certs"
CERT_PATH = CERTS_DIR / "server.crt"
KEY_PATH = CERTS_DIR / "server.key"
CA_CERT_PATH = CERTS_DIR / "ca.crt"
CA_KEY_PATH = CERTS_DIR / "ca.key"
YTDLP_ARCHIVE_PATH = USER_DATA_DIR / "ytdlp_archive.txt"
SERVER_VERSION = "1.5.0"

THUMB_DIR = CACHE_DIR / "thumbnails"
THUMB_DIR.mkdir(parents=True, exist_ok=True)
VIDEO_THUMB_DIR = THUMB_DIR
SPRITES_DIR = CACHE_DIR / "sprites"
SPRITES_DIR.mkdir(parents=True, exist_ok=True)
COVER_DIR = CACHE_DIR / "covers"
COVER_DIR.mkdir(parents=True, exist_ok=True)
BOOK_COVER_DIR = CACHE_DIR / "covers_books"
BOOK_COVER_DIR.mkdir(parents=True, exist_ok=True)
TRANSCODE_CACHE_DIR = CACHE_DIR / "transcode"
TRANSCODE_CACHE_DIR.mkdir(parents=True, exist_ok=True)
SUBS_CACHE_DIR = TRANSCODE_CACHE_DIR / "subs"
SUBS_CACHE_DIR.mkdir(parents=True, exist_ok=True)
TRAY_ICONS_DIR = CACHE_DIR / "tray_icons"
TRAY_ICONS_DIR.mkdir(parents=True, exist_ok=True)

SERVER_LOG_PATH = LOGS_DIR / "server.log"
TRAY_BOOT_LOG_PATH = LOGS_DIR / "tray_boot.log"


def _merge_dir_if_present(src: Path, dst: Path) -> None:
    if not src.exists() or not src.is_dir() or src.resolve() == dst.resolve():
        return
    dst.mkdir(parents=True, exist_ok=True)
    for item in list(src.iterdir()):
        target = dst / item.name
        if item.is_dir():
            _merge_dir_if_present(item, target)
            try:
                item.rmdir()
            except OSError:
                pass
        else:
            if not target.exists():
                try:
                    shutil.move(str(item), str(target))
                except OSError:
                    pass
    try:
        src.rmdir()
    except OSError:
        pass


def migrate_data_layout() -> None:
    """Safely and idempotently migrate legacy flat runtime paths into data/{user,backups,cache,logs}."""
    file_moves = [
        (BASE_DIR / "config.json", CONFIG_PATH),
        (DATA_DIR / "config.json", CONFIG_PATH),
        (BASE_DIR / "server_secret.json", SECRET_PATH),
        (DATA_DIR / "server_secret.json", SECRET_PATH),
        (BASE_DIR / "media.db", DB_PATH),
        (DATA_DIR / "media.db", DB_PATH),
        (BASE_DIR / "media.db-wal", USER_DATA_DIR / "media.db-wal"),
        (DATA_DIR / "media.db-wal", USER_DATA_DIR / "media.db-wal"),
        (BASE_DIR / "media.db-shm", USER_DATA_DIR / "media.db-shm"),
        (DATA_DIR / "media.db-shm", USER_DATA_DIR / "media.db-shm"),
        (DATA_DIR / "ytdlp_archive.txt", YTDLP_ARCHIVE_PATH),
        (DATA_DIR / "server.log", SERVER_LOG_PATH),
        (DATA_DIR / "tray_boot.log", TRAY_BOOT_LOG_PATH),
    ]
    for src, dst in file_moves:
        try:
            if src.exists() and src.is_file() and not dst.exists():
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.move(str(src), str(dst))
        except OSError:
            pass

    # Merge sprites out of legacy data/thumbnails/sprites before merging thumbnails
    _merge_dir_if_present(DATA_DIR / "thumbnails" / "sprites", SPRITES_DIR)
    dir_moves = [
        (DATA_DIR / "certs", CERTS_DIR),
        (DATA_DIR / ".nodecloud_backup", BACKUPS_DIR),
        (DATA_DIR / ".thumbnails", THUMB_DIR),
        (DATA_DIR / "thumbnails", VIDEO_THUMB_DIR),
        (DATA_DIR / ".covers", COVER_DIR),
        (DATA_DIR / ".covers_books", BOOK_COVER_DIR),
        (DATA_DIR / ".transcode_cache", TRANSCODE_CACHE_DIR),
        (DATA_DIR / ".tray_icons", TRAY_ICONS_DIR),
    ]
    for src_d, dst_d in dir_moves:
        _merge_dir_if_present(src_d, dst_d)


migrate_data_layout()

WEB_BUILD_DIR = BASE_DIR / "mobile_app" / "build" / "web"

CHUNK_SIZE = 1024 * 1024  # 1 MB streaming chunks
UPLOAD_MIN_FREE_BYTES = int(os.environ.get("SERVER_UPLOAD_MIN_FREE_BYTES", str(100 * 1024 * 1024)))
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


CACHE_SUBDIR_NAMES = {
    ".nodecloud_cache",
    ".nodecloud_trash",
    ".nodecloud_uploads",
    ".nodecloud_revisions",
    ".transcode_cache",
    ".covers",
    ".covers_books",
    ".thumbnails",
    "thumbnails",
    "sprites",
    "transcode",
    "tray_icons",
}

VALID_SPEED_TIERS = {"fastest", "lower"}
VALID_TUNNEL_PROVIDERS = {"none", "tailcat", "cloudflared", "rathole", "custom"}


def _sync_drive_tiers(drives: dict[str, str], raw_tiers: Optional[dict[str, str]] = None) -> dict[str, str]:
    """Normalize drive speed tiers, defaulting to one 'fastest' drive and 'lower' for others."""
    tiers: dict[str, str] = {}
    src = raw_tiers or {}
    fastest_assigned = False
    for drv in drives:
        t = str(src.get(drv) or "").strip().lower()
        if t == "fastest" and not fastest_assigned:
            tiers[drv] = "fastest"
            fastest_assigned = True
        elif t in VALID_SPEED_TIERS:
            tiers[drv] = "lower"
        else:
            tiers[drv] = ""

    if not fastest_assigned and drives:
        # Prefer SSD-named drive or first configured drive
        picked = next((k for k in drives if "ssd" in k.lower()), None)
        if picked is None:
            picked = next(iter(drives))
        tiers[picked] = "fastest"

    for drv in drives:
        if tiers.get(drv) not in VALID_SPEED_TIERS:
            tiers[drv] = "lower"
    return tiers


def _normalize_tunnel_config(raw: Optional[dict]) -> dict:
    src = raw if isinstance(raw, dict) else {}
    provider = str(src.get("provider") or "none").strip().lower()
    if provider not in VALID_TUNNEL_PROVIDERS:
        provider = "none"
    return {
        "provider": provider,
        "binary_path": str(src.get("binary_path") or "").strip(),
        "auto_start": bool(src.get("auto_start", False)),
        "rathole_config_path": str(src.get("rathole_config_path") or "").strip(),
    }


def _normalize_url_sync_config(raw: Optional[dict], top_cfg: Optional[dict] = None) -> dict:
    src = raw if isinstance(raw, dict) else {}
    top = top_cfg if isinstance(top_cfg, dict) else {}
    gist_id = str(src.get("gist_id") or top.get("sync_gist_id") or "").strip()
    pointer_url = str(src.get("sync_pointer_url") or top.get("sync_pointer_url") or "").strip()
    if pointer_url and not pointer_url.lower().startswith("https://"):
        pointer_url = ""
    return {
        "gist_id": gist_id,
        "sync_pointer_url": pointer_url,
    }


def _load_server_config() -> tuple[str, int, str, bool, str, bool, bool, dict[str, str], dict[str, str], set[str], int, int, dict, dict]:
    default_storage = str(DATA_DIR / "storage")
    default_drives = {"Storage_Main": default_storage}
    default_skip = {
        "$recycle.bin", "system volume information", "windows",
        "program files", "program files (x86)", "node_modules", "build",
        ".nodecloud_cache", ".nodecloud_trash", ".nodecloud_uploads",
        ".nodecloud_revisions", ".transcode_cache",
    }
    host = os.environ.get("SERVER_HOST", "").strip()
    port = int(os.environ.get("SERVER_PORT", "8000"))
    network_mode = os.environ.get("SERVER_NETWORK_MODE", "").strip().lower()
    tls_env = os.environ.get("SERVER_TLS_ENABLED", "").strip().lower()
    # Default Local HTTPS to enabled so Android clients can connect immediately
    # with certificate pinning; allow explicit opt-out via env or config.json.
    tls_enabled = tls_env in {"1", "true", "yes", "on"} if tls_env else True
    remote_url = os.environ.get("SERVER_REMOTE_URL", "").strip().rstrip("/")
    strict_env = os.environ.get("SERVER_STRICT_SIGNED_AUTH", "").strip().lower()
    strict_signed_auth = strict_env in {"1", "true", "yes", "on"}
    mtls_env = os.environ.get("SERVER_MTLS_ENABLED", "").strip().lower()
    mtls_enabled = mtls_env in {"1", "true", "yes", "on"}
    max_transcodes = int(os.environ.get("SERVER_MAX_CONCURRENT_TRANSCODES", "1"))
    idle_timeout = int(os.environ.get("SERVER_TRANSCODE_IDLE_TIMEOUT_SEC", "90"))
    drives = default_drives
    raw_tiers: dict[str, str] = {}
    skip_dirs = default_skip
    tunnel_cfg = _normalize_tunnel_config(None)
    url_sync_cfg = _normalize_url_sync_config(None)

    cfg_path = CONFIG_PATH if CONFIG_PATH.exists() else (DATA_DIR / "config.json" if (DATA_DIR / "config.json").exists() else (BASE_DIR / "config.json"))
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            if not network_mode and isinstance(cfg.get("network_mode"), str):
                network_mode = cfg["network_mode"].strip().lower()
            if not tls_env and "tls_enabled" in cfg:
                tls_enabled = bool(cfg.get("tls_enabled"))
            if not remote_url and isinstance(cfg.get("remote_url"), str):
                remote_url = cfg["remote_url"].strip().rstrip("/")
            if not strict_env and "strict_signed_auth" in cfg:
                strict_signed_auth = bool(cfg.get("strict_signed_auth"))
            if not mtls_env and "mtls_enabled" in cfg:
                mtls_enabled = bool(cfg.get("mtls_enabled"))
            if not tls_enabled and mtls_enabled:
                print("[WARN] Contradictory config (tls_enabled=false with mtls_enabled=true); disabling mTLS automatically.")
                mtls_enabled = False
                if isinstance(cfg, dict) and cfg.get("mtls_enabled"):
                    cfg["mtls_enabled"] = False
                    try:
                        cfg_path.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
                    except OSError:
                        pass
            if not host and isinstance(cfg.get("host"), str) and cfg["host"].strip():
                host = cfg["host"].strip()
            if cfg.get("port") is not None:
                port = int(cfg["port"])
            if cfg.get("max_concurrent_transcodes") is not None and not os.environ.get("SERVER_MAX_CONCURRENT_TRANSCODES"):
                max_transcodes = int(cfg["max_concurrent_transcodes"])
            if cfg.get("transcode_idle_timeout_sec") is not None and not os.environ.get("SERVER_TRANSCODE_IDLE_TIMEOUT_SEC"):
                idle_timeout = int(cfg["transcode_idle_timeout_sec"])
            if isinstance(cfg.get("drive_tiers"), dict):
                raw_tiers = {str(k): str(v).strip().lower() for k, v in cfg["drive_tiers"].items()}
            if isinstance(cfg.get("drives"), dict) and cfg["drives"]:
                parsed_drives: dict[str, str] = {}
                for k, v in cfg["drives"].items():
                    sk = str(k)
                    if isinstance(v, dict):
                        p = str(v.get("path") or "").strip()
                        if p:
                            parsed_drives[sk] = p
                        if v.get("speed_tier") and sk not in raw_tiers:
                            raw_tiers[sk] = str(v["speed_tier"]).strip().lower()
                    elif str(v).strip():
                        parsed_drives[sk] = str(v)
                if parsed_drives:
                    drives = parsed_drives
            if isinstance(cfg.get("skip_scan_dirs"), list):
                skip_dirs = {str(d).strip().lower() for d in cfg["skip_scan_dirs"] if str(d).strip()} | {
                    ".nodecloud_cache", ".nodecloud_trash", ".nodecloud_uploads",
                    ".nodecloud_revisions", ".transcode_cache",
                }
            if isinstance(cfg.get("tunnel"), dict):
                tunnel_cfg = _normalize_tunnel_config(cfg.get("tunnel"))
            url_sync_cfg = _normalize_url_sync_config(cfg.get("url_sync"), cfg)
        except Exception as exc:
            print(f"[WARN] Failed to load {cfg_path}: {exc}")

    if not tls_enabled and mtls_enabled:
        print("[WARN] Contradictory environment config (tls_enabled=false with mtls_enabled=true); disabling mTLS.")
        mtls_enabled = False
    if network_mode not in {"trusted_lan", "localhost_only"}:
        network_mode = "localhost_only" if host == "127.0.0.1" else "trusted_lan"

    if not host or host in {"0.0.0.0", "127.0.0.1"}:
        host = "127.0.0.1" if network_mode == "localhost_only" else "0.0.0.0"

    if remote_url and not remote_url.lower().startswith("https://"):
        remote_url = ""
    if remote_url:
        # Quick Tunnel hosts are temporary and must never become a saved
        # "stable" remote route.
        try:
            hostname = (urlsplit(remote_url).hostname or "").lower()
            if hostname == "trycloudflare.com" or hostname.endswith(".trycloudflare.com"):
                remote_url = ""
        except ValueError:
            remote_url = ""

    max_transcodes = max(1, min(2, max_transcodes))
    idle_timeout = max(15, min(600, idle_timeout))
    drive_tiers = _sync_drive_tiers(drives, raw_tiers)
    return (
        host,
        port,
        network_mode,
        tls_enabled,
        remote_url,
        strict_signed_auth,
        mtls_enabled,
        drives,
        drive_tiers,
        skip_dirs,
        max_transcodes,
        idle_timeout,
        tunnel_cfg,
        url_sync_cfg,
    )


(
    SERVER_HOST,
    SERVER_PORT,
    NETWORK_MODE,
    TLS_ENABLED,
    REMOTE_URL,
    STRICT_SIGNED_AUTH,
    MTLS_ENABLED,
    DRIVES,
    DRIVE_TIERS,
    SKIP_SCAN_DIRS,
    MAX_CONCURRENT_TRANSCODES,
    TRANSCODE_IDLE_TIMEOUT_SEC,
    TUNNEL_CONFIG,
    URL_SYNC_CONFIG,
) = _load_server_config()
PERSISTED_REMOTE_URL = REMOTE_URL
LIVE_TLS_ENABLED: Optional[bool] = None


def set_live_tls_enabled(enabled: Optional[bool]) -> None:
    """Record the TLS mode of the currently running main listener (None resets to config)."""
    global LIVE_TLS_ENABLED
    LIVE_TLS_ENABLED = None if enabled is None else bool(enabled)


def get_live_tls_enabled() -> bool:
    """Return the active main listener's TLS state (falling back to TLS_ENABLED when unset)."""
    return bool(TLS_ENABLED) if LIVE_TLS_ENABLED is None else bool(LIVE_TLS_ENABLED)


def get_cors_allowed_origins() -> list[str]:
    """Return explicit allowed CORS origins (never wildcard '*')."""
    origins: list[str] = []
    for scheme in ("http", "https"):
        for host in ("127.0.0.1", "localhost", "[::1]"):
            origins.append(f"{scheme}://{host}:{SERVER_PORT}")
            origins.append(f"{scheme}://{host}:{SERVER_PORT + 1}")
            origins.append(f"{scheme}://{host}")
    if REMOTE_URL and REMOTE_URL.lower().startswith("https://"):
        parsed = urlsplit(REMOTE_URL)
        if parsed.scheme and parsed.netloc:
            origins.append(f"{parsed.scheme}://{parsed.netloc}")
    extra_env = os.environ.get("SERVER_CORS_ORIGINS", "").strip()
    if extra_env:
        for item in extra_env.split(","):
            val = item.strip().rstrip("/")
            if val and val != "*" and val not in origins:
                origins.append(val)
    return list(dict.fromkeys(origins))


def get_drive_tier(drive: str) -> str:
    """Return 'fastest' or 'lower' for a configured drive."""
    if set(DRIVES.keys()) != set(DRIVE_TIERS.keys()):
        sync_drive_tiers_in_place()
    t = str(DRIVE_TIERS.get(drive) or "").strip().lower()
    if t in VALID_SPEED_TIERS:
        return t
    synced = _sync_drive_tiers(DRIVES, DRIVE_TIERS)
    return synced.get(drive, "lower")


def sync_drive_tiers_in_place(raw_tiers: Optional[dict[str, str]] = None) -> dict[str, str]:
    merged = dict(DRIVE_TIERS)
    if raw_tiers:
        merged.update({str(k): str(v).strip().lower() for k, v in raw_tiers.items()})
    synced = _sync_drive_tiers(DRIVES, merged)
    DRIVE_TIERS.clear()
    DRIVE_TIERS.update(synced)
    return dict(DRIVE_TIERS)


def ensure_default_drive_tiers_persisted(cfg_path: Optional[Path] = None) -> dict[str, str]:
    """Ensure every drive in config.json has an explicit speed_tier ('fastest' or 'lower')."""
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}
    existing_tiers = cfg.get("drive_tiers") if isinstance(cfg.get("drive_tiers"), dict) else None
    synced = sync_drive_tiers_in_place(existing_tiers)
    if existing_tiers != synced:
        cfg["drives"] = dict(DRIVES)
        cfg["drive_tiers"] = synced
        target_cfg.parent.mkdir(parents=True, exist_ok=True)
        target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return synced


def set_drive_tier(drive: str, speed_tier: str, cfg_path: Optional[Path] = None) -> dict[str, str]:
    """Assign 'fastest' or 'lower' to a drive, demoting any other 'fastest' drive automatically."""
    clean_tier = (speed_tier or "").strip().lower()
    if clean_tier not in VALID_SPEED_TIERS:
        raise ValueError("speed_tier must be 'fastest' or 'lower'")
    if drive not in DRIVES:
        raise KeyError(drive)

    new_tiers = {k: DRIVE_TIERS.get(k, "lower") for k in DRIVES}
    if clean_tier == "fastest":
        for k in new_tiers:
            new_tiers[k] = "fastest" if k == drive else "lower"
    else:
        new_tiers[drive] = "lower"
        # Ensure at least one drive remains fastest if multiple drives exist, unless admin explicitly demotes
        # Keep existing values (other drives are already 'lower' if this was the only 'fastest')

    DRIVE_TIERS.clear()
    DRIVE_TIERS.update(new_tiers)

    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}
    cfg["drives"] = dict(DRIVES)
    cfg["drive_tiers"] = dict(DRIVE_TIERS)
    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return dict(DRIVE_TIERS)


def get_fastest_online_drive() -> Optional[tuple[str, Path]]:
    """Return (drive_key, resolved_root) for the drive tagged 'fastest' if online and writable."""
    if set(DRIVES.keys()) != set(DRIVE_TIERS.keys()):
        sync_drive_tiers_in_place()
    for drv, raw_path in DRIVES.items():
        if DRIVE_TIERS.get(drv) != "fastest":
            continue
        root = Path(raw_path)
        try:
            if not root.exists() or not root.is_dir():
                return None
            resolved = root.resolve()
            cache_dir = resolved / ".nodecloud_cache"
            cache_dir.mkdir(parents=True, exist_ok=True)
            if not os.access(cache_dir, os.W_OK):
                return None
            return drv, resolved
        except OSError:
            return None
    return None


def get_active_cache_dir() -> Path:
    """Resolve server runtime cache root: <fastest_drive>/.nodecloud_cache when online, else DATA_DIR/cache."""
    fastest = get_fastest_online_drive()
    if fastest is not None:
        return fastest[1] / ".nodecloud_cache"
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    return CACHE_DIR


def _ensure_cache_subdir(name: str) -> Path:
    p = get_active_cache_dir() / name
    try:
        p.mkdir(parents=True, exist_ok=True)
        return p
    except OSError:
        fb = CACHE_DIR / name
        fb.mkdir(parents=True, exist_ok=True)
        return fb


def get_cache_thumbnails_dir() -> Path:
    return _ensure_cache_subdir("thumbnails")


def get_cache_sprites_dir() -> Path:
    return _ensure_cache_subdir("sprites")


def get_cache_covers_dir() -> Path:
    return _ensure_cache_subdir("covers")


def get_cache_books_dir() -> Path:
    return _ensure_cache_subdir("covers_books")


def get_cache_transcode_dir() -> Path:
    return _ensure_cache_subdir("transcode")


def get_cache_subs_dir() -> Path:
    return _ensure_cache_subdir("subs")


def set_network_security_config(
    *,
    remote_url: Optional[str] = None,
    strict_signed_auth: Optional[bool] = None,
    mtls_enabled: Optional[bool] = None,
    cfg_path: Optional[Path] = None,
) -> dict:
    """Persist remote_url, strict_signed_auth, and mtls_enabled in config.json."""
    global REMOTE_URL, STRICT_SIGNED_AUTH, MTLS_ENABLED
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}

    if remote_url is not None:
        clean_url = remote_url.strip().rstrip("/")
        if clean_url and not clean_url.lower().startswith("https://"):
            raise ValueError("remote_url must start with https://")
        if clean_url:
            try:
                hostname = (urlsplit(clean_url).hostname or "").lower()
                if hostname == "trycloudflare.com" or hostname.endswith(".trycloudflare.com"):
                    clean_url = ""
            except ValueError:
                clean_url = ""
        REMOTE_URL = clean_url
        global PERSISTED_REMOTE_URL
        PERSISTED_REMOTE_URL = clean_url
        cfg["remote_url"] = clean_url

    if strict_signed_auth is not None:
        STRICT_SIGNED_AUTH = bool(strict_signed_auth)
        cfg["strict_signed_auth"] = STRICT_SIGNED_AUTH

    if mtls_enabled is not None:
        if bool(mtls_enabled) and not TLS_ENABLED:
            raise ValueError("mTLS requires Local HTTPS (tls_enabled=true) to be enabled first.")
        MTLS_ENABLED = bool(mtls_enabled)
        cfg["mtls_enabled"] = MTLS_ENABLED

    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return {
        "remote_url": REMOTE_URL,
        "strict_signed_auth": STRICT_SIGNED_AUTH,
        "mtls_enabled": MTLS_ENABLED,
    }


def get_tunnel_config() -> dict:
    return dict(TUNNEL_CONFIG)


def set_runtime_remote_url(url: Optional[str]) -> str:
    """Use a configured remote route in preference to an ephemeral tunnel URL."""
    global REMOTE_URL
    clean = (url or "").strip().rstrip("/")
    if PERSISTED_REMOTE_URL:
        REMOTE_URL = PERSISTED_REMOTE_URL
    elif clean and clean.lower().startswith("https://"):
        REMOTE_URL = clean
    else:
        REMOTE_URL = PERSISTED_REMOTE_URL
    return REMOTE_URL


def set_tunnel_config(
    *,
    provider: Optional[str] = None,
    binary_path: Optional[str] = None,
    auto_start: Optional[bool] = None,
    rathole_config_path: Optional[str] = None,
    cfg_path: Optional[Path] = None,
) -> dict:
    """Persist tunnel configuration (excluding secrets) into config.json."""
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}

    cur = _normalize_tunnel_config(cfg.get("tunnel") if isinstance(cfg.get("tunnel"), dict) else TUNNEL_CONFIG)
    if provider is not None:
        clean_prov = provider.strip().lower()
        if clean_prov not in VALID_TUNNEL_PROVIDERS:
            raise ValueError("provider must be 'none', 'tailcat', 'cloudflared', 'rathole', or 'custom'")
        cur["provider"] = clean_prov
    if binary_path is not None:
        cur["binary_path"] = binary_path.strip()
    if auto_start is not None:
        cur["auto_start"] = bool(auto_start)
    if rathole_config_path is not None:
        cur["rathole_config_path"] = rathole_config_path.strip()

    TUNNEL_CONFIG.clear()
    TUNNEL_CONFIG.update(cur)
    cfg["tunnel"] = dict(cur)
    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return dict(TUNNEL_CONFIG)


def get_url_sync_config() -> dict:
    return dict(URL_SYNC_CONFIG)


def set_url_sync_config(
    *,
    gist_id: Optional[str] = None,
    sync_pointer_url: Optional[str] = None,
    cfg_path: Optional[Path] = None,
) -> dict:
    """Persist non-secret encrypted URL sync metadata (gist_id & public raw pointer URL)."""
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}

    cur = _normalize_url_sync_config(
        cfg.get("url_sync") if isinstance(cfg.get("url_sync"), dict) else URL_SYNC_CONFIG,
        cfg,
    )
    if gist_id is not None:
        cur["gist_id"] = gist_id.strip()
    if sync_pointer_url is not None:
        clean_ptr = sync_pointer_url.strip()
        if clean_ptr and not clean_ptr.lower().startswith("https://"):
            raise ValueError("sync_pointer_url must start with https://")
        cur["sync_pointer_url"] = clean_ptr

    URL_SYNC_CONFIG.clear()
    URL_SYNC_CONFIG.update(cur)
    cfg["url_sync"] = dict(cur)
    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return dict(URL_SYNC_CONFIG)


def set_tls_enabled(enabled: bool, cfg_path: Optional[Path] = None) -> dict:
    """Persist tls_enabled boolean in config.json (and auto-disable mTLS when TLS is turned off)."""
    global TLS_ENABLED, MTLS_ENABLED
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}
    TLS_ENABLED = bool(enabled)
    cfg["tls_enabled"] = TLS_ENABLED
    if not TLS_ENABLED and (MTLS_ENABLED or cfg.get("mtls_enabled")):
        MTLS_ENABLED = False
        cfg["mtls_enabled"] = False
    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return {"tls_enabled": TLS_ENABLED, "mtls_enabled": MTLS_ENABLED}


def set_network_mode(mode: str, cfg_path: Optional[Path] = None) -> dict:
    """Persist network_mode ('trusted_lan' or 'localhost_only') and update host."""
    global SERVER_HOST, NETWORK_MODE
    clean_mode = (mode or "").strip().lower()
    if clean_mode not in {"trusted_lan", "localhost_only"}:
        raise ValueError("network_mode must be 'trusted_lan' or 'localhost_only'")
    target_cfg = cfg_path or CONFIG_PATH
    cfg: dict = {}
    if target_cfg.exists():
        try:
            cfg = json.loads(target_cfg.read_text(encoding="utf-8"))
        except Exception:
            cfg = {}
    new_host = "127.0.0.1" if clean_mode == "localhost_only" else "0.0.0.0"
    cfg["network_mode"] = clean_mode
    cfg["host"] = new_host
    target_cfg.parent.mkdir(parents=True, exist_ok=True)
    target_cfg.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    NETWORK_MODE = clean_mode
    SERVER_HOST = new_host
    return {"network_mode": clean_mode, "host": new_host}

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


def get_volume_id(path: str | Path) -> str:
    """Resolve a path to its underlying physical volume GUID/root for deduplication."""
    p = Path(path)
    if sys.platform == "win32":
        try:
            k32 = ctypes.windll.kernel32
            resolved = str(p.resolve())
            mount_buf = ctypes.create_unicode_buffer(260)
            if k32.GetVolumePathNameW(resolved, mount_buf, 260):
                guid_buf = ctypes.create_unicode_buffer(260)
                if k32.GetVolumeNameForVolumeMountPointW(mount_buf.value, guid_buf, 260):
                    val = guid_buf.value.strip()
                    if val:
                        return val.upper()
                if mount_buf.value.strip():
                    return mount_buf.value.strip().upper()
        except Exception:
            pass
    try:
        return f"dev:{os.stat(p).st_dev}"
    except OSError:
        anchor = str(p.resolve().anchor).upper() if p.anchor else str(p).upper()
        return anchor or str(p)
