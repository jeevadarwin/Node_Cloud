import json
import math
import subprocess
import threading
from pathlib import Path
from typing import Optional

import backend.core.config as cfg_mod
from backend.core.config import SPRITES_DIR, find_ffmpeg
from backend.services.transcoder import transcode_manager

TILE_WIDTH = 160
TILE_HEIGHT = 90
SPRITE_COLS = 10
MAX_SPRITE_FRAMES = 120
BASE_INTERVAL_SEC = 10

_gen_lock = threading.Lock()
_generating_ids: set[int] = set()


def _sprites_dir() -> Path:
    if SPRITES_DIR != cfg_mod.SPRITES_DIR:
        return SPRITES_DIR
    return cfg_mod.get_cache_sprites_dir()


def sprite_paths(video_id: int) -> tuple[Path, Path]:
    sdir = _sprites_dir()
    sdir.mkdir(parents=True, exist_ok=True)
    return sdir / f"{video_id}.jpg", sdir / f"{video_id}.json"


def generate_sprite_sheet(video_id: int, video_path: Path, duration_sec: float = 0.0) -> Optional[dict]:
    """Generate tiled JPEG sprite sheet + JSON metadata on SSD."""
    ffmpeg_bin = find_ffmpeg()
    if not ffmpeg_bin or not video_path.exists():
        return None

    jpg_path, meta_path = sprite_paths(video_id)
    dur = max(10.0, float(duration_sec or 0.0))
    interval_sec = max(BASE_INTERVAL_SEC, int(math.ceil(dur / MAX_SPRITE_FRAMES)))
    est_frames = max(1, min(MAX_SPRITE_FRAMES, int(math.ceil(dur / interval_sec))))
    rows = max(1, int(math.ceil(est_frames / SPRITE_COLS)))

    tmp_jpg = jpg_path.with_suffix(".tmp.jpg")
    tmp_meta = meta_path.with_suffix(".tmp.json")
    try:
        cmd = [
            ffmpeg_bin,
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(video_path),
            "-vf",
            f"fps=1/{interval_sec},scale={TILE_WIDTH}:{TILE_HEIGHT},tile={SPRITE_COLS}x{rows}",
            "-frames:v",
            "1",
            "-q:v",
            "5",
            str(tmp_jpg),
        ]
        proc = subprocess.run(
            cmd,
            capture_output=True,
            timeout=90,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode != 0 or not tmp_jpg.exists() or tmp_jpg.stat().st_size == 0:
            tmp_jpg.unlink(missing_ok=True)
            return None

        meta = {
            "interval_sec": interval_sec,
            "tile_width": TILE_WIDTH,
            "tile_height": TILE_HEIGHT,
            "cols": SPRITE_COLS,
            "rows": rows,
            "count": est_frames,
        }
        tmp_meta.write_text(json.dumps(meta), encoding="utf-8")
        tmp_jpg.replace(jpg_path)
        tmp_meta.replace(meta_path)
        return meta
    except Exception:
        tmp_jpg.unlink(missing_ok=True)
        tmp_meta.unlink(missing_ok=True)
        return None


def get_or_start_sprite_meta(video_id: int, video_path: Path, duration_sec: float = 0.0) -> dict:
    jpg_path, meta_path = sprite_paths(video_id)
    if jpg_path.exists() and meta_path.exists():
        try:
            data = json.loads(meta_path.read_text(encoding="utf-8"))
            return {"status": "ready", **data}
        except Exception:
            pass

    if not find_ffmpeg():
        return {"status": "unavailable", "reason": "ffmpeg_missing"}

    # Coordinate with TranscodeManager: never compete with active live transcodes
    with transcode_manager._lock:
        if len(transcode_manager._sessions) > 0:
            return {"status": "generating", "reason": "transcode_active"}

    with _gen_lock:
        if video_id in _generating_ids:
            return {"status": "generating"}
        _generating_ids.add(video_id)

    def _worker() -> None:
        try:
            generate_sprite_sheet(video_id, video_path, duration_sec)
        finally:
            with _gen_lock:
                _generating_ids.discard(video_id)

    threading.Thread(target=_worker, daemon=True, name=f"SpriteGen-{video_id}").start()
    return {"status": "generating"}
