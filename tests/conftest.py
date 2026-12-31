import atexit
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

ROOT_DIR = Path(__file__).resolve().parents[1]
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

_PYTEST_BOOT_DIR = Path(tempfile.mkdtemp(prefix="nodecloud_pytest_boot_"))
atexit.register(lambda: shutil.rmtree(_PYTEST_BOOT_DIR, ignore_errors=True))
os.environ.setdefault("SERVER_DB_PATH", str(_PYTEST_BOOT_DIR / "boot_media.db"))
os.environ.setdefault("SERVER_CONFIG_PATH", str(_PYTEST_BOOT_DIR / "boot_config.json"))
os.environ.setdefault("SERVER_SECRET_PATH", str(_PYTEST_BOOT_DIR / "boot_secret.json"))

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.routers.admin as admin_router_mod
import backend.routers.books as books_router_mod
import backend.routers.dashboard as dash_router_mod
import backend.routers.downloader as dl_router_mod
import backend.routers.storage as storage_router_mod
import backend.services.duplicates as dup_mod
import backend.services.health as health_mod
import backend.services.scanner as scan_mod
import backend.services.thumbnails as thumb_mod
import backend.services.trash as trash_mod
import backend.services.tunnel as tunnel_mod
import backend.services.uploads as uploads_mod
from backend.app import app
from books import init_books_db


@pytest.fixture()
def isolated_env(tmp_path: Path):
    drv_root = tmp_path / "MockDrive"
    drv_root.mkdir(parents=True)
    test_db = tmp_path / "test_media.db"
    test_secret = tmp_path / "server_secret.json"
    test_cfg = tmp_path / "config.json"

    thumbs = tmp_path / "thumbs"
    covers = tmp_path / "covers"
    vthumbs = tmp_path / "vthumbs"
    bcovers = tmp_path / "bcovers"
    for d in (thumbs, covers, vthumbs, bcovers):
        d.mkdir(parents=True, exist_ok=True)

    test_drives = {"MOCK_DRV": str(drv_root)}
    orig_db_path = db_mod.DB_PATH
    orig_secret_path = auth_mod.SECRET_PATH
    orig_cfg_path = admin_router_mod.CONFIG_PATH
    orig_drives = dict(cfg_mod.DRIVES)
    orig_tiers = dict(cfg_mod.DRIVE_TIERS)
    orig_cfg_mod_path = cfg_mod.CONFIG_PATH
    orig_tls = cfg_mod.TLS_ENABLED
    orig_remote_url = cfg_mod.REMOTE_URL
    orig_persisted_remote_url = cfg_mod.PERSISTED_REMOTE_URL
    orig_strict_sig = cfg_mod.STRICT_SIGNED_AUTH
    orig_mtls = cfg_mod.MTLS_ENABLED
    orig_tunnel_cfg = dict(cfg_mod.TUNNEL_CONFIG)
    orig_sync_cfg = dict(cfg_mod.URL_SYNC_CONFIG)
    orig_bin_dir = cfg_mod.BIN_DIR
    test_bin_dir = tmp_path / "bin"

    for m in (
        cfg_mod,
        auth_mod,
        db_mod,
        scan_mod,
        trash_mod,
        dup_mod,
        health_mod,
        uploads_mod,
        storage_router_mod,
        books_router_mod,
        dl_router_mod,
        admin_router_mod,
        dash_router_mod,
    ):
        if hasattr(m, "DRIVES"):
            m.DRIVES = test_drives

    db_mod.DB_PATH = test_db
    auth_mod.SECRET_PATH = test_secret
    auth_mod._SECRET_LOCK_CACHE = None
    cfg_mod.DRIVE_TIERS.clear()
    cfg_mod.DRIVE_TIERS["MOCK_DRV"] = "fastest"
    cfg_mod.CONFIG_PATH = test_cfg
    cfg_mod.BIN_DIR = test_bin_dir
    cfg_mod.TLS_ENABLED = False
    cfg_mod.REMOTE_URL = ""
    cfg_mod.PERSISTED_REMOTE_URL = ""
    cfg_mod.STRICT_SIGNED_AUTH = False
    cfg_mod.MTLS_ENABLED = False
    cfg_mod.TUNNEL_CONFIG.clear()
    cfg_mod.TUNNEL_CONFIG.update({"provider": "none", "binary_path": "", "auto_start": False, "rathole_config_path": ""})
    cfg_mod.URL_SYNC_CONFIG.clear()
    cfg_mod.URL_SYNC_CONFIG.update({"gist_id": "", "sync_pointer_url": ""})
    auth_mod._NONCE_CACHE.clear()
    admin_router_mod.CONFIG_PATH = test_cfg
    scan_mod.THUMB_DIR = thumbs
    thumb_mod.THUMB_DIR = thumbs
    scan_mod.COVER_DIR = covers
    scan_mod.VIDEO_THUMB_DIR = vthumbs
    trash_mod.BOOK_COVER_DIR = bcovers
    books_router_mod.BOOK_COVER_DIR = bcovers

    auth_mod._load_or_upgrade_secret_store()
    health_mod._HEALTH_CACHE = {"ts": 0.0, "data": None}
    db_mod.init_db()
    init_books_db(db_mod.get_db, db_mod._db_lock)
    db_mod.ensure_drive_roots()

    local_client = TestClient(app, client=("127.0.0.1", 51234))
    local_client.headers["X-Admin-CSRF"] = auth_mod.get_admin_csrf_token()
    remote_client = TestClient(app, client=("192.168.1.55", 51234))
    _, token = auth_mod.mint_device_token("PytestPhone")

    yield {
        "tmp_path": tmp_path,
        "drv_root": drv_root,
        "drive": "MOCK_DRV",
        "db_path": test_db,
        "secret_path": test_secret,
        "cfg_path": test_cfg,
        "local_client": local_client,
        "remote_client": remote_client,
        "token": token,
        "headers": {"X-API-Key": token},
    }

    # Restore globals cleanly
    for m in (
        cfg_mod,
        auth_mod,
        db_mod,
        scan_mod,
        trash_mod,
        dup_mod,
        health_mod,
        uploads_mod,
        storage_router_mod,
        books_router_mod,
        dl_router_mod,
        admin_router_mod,
        dash_router_mod,
    ):
        if hasattr(m, "DRIVES"):
            m.DRIVES = orig_drives
    cfg_mod.DRIVE_TIERS.clear()
    cfg_mod.DRIVE_TIERS.update(orig_tiers)
    cfg_mod.CONFIG_PATH = orig_cfg_mod_path
    cfg_mod.TLS_ENABLED = orig_tls
    cfg_mod.REMOTE_URL = orig_remote_url
    cfg_mod.PERSISTED_REMOTE_URL = orig_persisted_remote_url
    cfg_mod.STRICT_SIGNED_AUTH = orig_strict_sig
    cfg_mod.MTLS_ENABLED = orig_mtls
    tunnel_mod.tunnel_manager.stop()
    cfg_mod.BIN_DIR = orig_bin_dir
    cfg_mod.URL_SYNC_CONFIG.clear()
    cfg_mod.URL_SYNC_CONFIG.update(orig_sync_cfg)
    cfg_mod.TUNNEL_CONFIG.clear()
    cfg_mod.TUNNEL_CONFIG.update(orig_tunnel_cfg)
    auth_mod._NONCE_CACHE.clear()
    admin_router_mod.CONFIG_PATH = orig_cfg_path
    db_mod.DB_PATH = orig_db_path
    auth_mod.SECRET_PATH = orig_secret_path
    auth_mod._SECRET_LOCK_CACHE = None
