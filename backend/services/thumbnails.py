import base64
import io
import json
import shutil
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Optional

from mutagen.flac import Picture
from PIL import Image, ImageOps

import backend.core.config as cfg_mod
from backend.core.config import (
    COVER_DIR,
    THUMB_DIR,
    THUMB_MAX_SIZE,
    VIDEO_THUMB_DIR,
    find_ffmpeg,
)


def _thumb_dir() -> Path:
    if THUMB_DIR != cfg_mod.THUMB_DIR:
        return THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()


def _cover_dir() -> Path:
    if COVER_DIR != cfg_mod.COVER_DIR:
        return COVER_DIR
    return cfg_mod.get_cache_covers_dir()


def _video_thumb_dir() -> Path:
    if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR:
        return VIDEO_THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()

HEIF_ENABLED = False
try:
    from pillow_heif import register_heif_opener

    register_heif_opener()
    HEIF_ENABLED = True
except ImportError:
    pass


def _dms_to_deg(dms, ref: str) -> Optional[float]:
    try:
        d, m, s = [float(x) for x in dms]
        val = d + m / 60.0 + s / 3600.0
        if ref in ("S", "W"):
            val = -val
        return round(val, 6)
    except Exception:
        return None


def extract_exif_and_thumb(
    file_path: Path, file_hash: str
) -> tuple[str, int, int, Optional[float], Optional[float]]:
    """
    Extract DateTimeOriginal (fallback to mtime), GPS latitude/longitude, image dimensions,
    and generate a 400px WebP thumbnail in THUMB_DIR/{file_hash}.webp.
    """
    mtime_str = datetime.fromtimestamp(file_path.stat().st_mtime).strftime("%Y-%m-%d %H:%M:%S")
    taken_at = mtime_str
    width, height = 0, 0
    lat, lon = None, None

    tdir = _thumb_dir()
    tdir.mkdir(parents=True, exist_ok=True)
    thumb_path = tdir / f"{file_hash}.webp"

    try:
        with Image.open(file_path) as img:
            exif = img.getexif()
            if exif:
                raw_dt = exif.get(36867) or exif.get(36868) or exif.get(306)
                if raw_dt and isinstance(raw_dt, str):
                    try:
                        parsed = datetime.strptime(raw_dt.strip()[:19], "%Y:%m:%d %H:%M:%S")
                        taken_at = parsed.strftime("%Y-%m-%d %H:%M:%S")
                    except ValueError:
                        pass
                try:
                    gps = exif.get_ifd(34853)
                    if gps and 2 in gps and 4 in gps:
                        lat = _dms_to_deg(gps[2], str(gps.get(1, "N")))
                        lon = _dms_to_deg(gps[4], str(gps.get(3, "E")))
                except Exception:
                    pass

            transposed = ImageOps.exif_transpose(img)
            width, height = transposed.size

            if not thumb_path.exists():
                thumb_img = transposed.copy()
                thumb_img.thumbnail(THUMB_MAX_SIZE, Image.Resampling.LANCZOS)
                if thumb_img.mode not in ("RGB", "RGBA"):
                    thumb_img = thumb_img.convert("RGB")
                elif thumb_img.mode == "RGBA":
                    bg = Image.new("RGB", thumb_img.size, (20, 20, 20))
                    bg.paste(thumb_img, mask=thumb_img.split()[3])
                    thumb_img = bg
                thumb_img.save(thumb_path, format="WEBP", quality=80)
    except Exception as exc:
        print(f"[WARN] Thumbnail/EXIF failed for {file_path.name}: {exc}")

    return taken_at, width, height, lat, lon


def _fmt_exif_ratio(val) -> Optional[float]:
    try:
        return float(val)
    except Exception:
        return None


def extract_rich_exif(file_path: Path) -> dict:
    """Extract resolution and detailed EXIF camera fields from an image file using Pillow."""
    out = {
        "width": 0,
        "height": 0,
        "camera_make": "",
        "camera_model": "",
        "lens": "",
        "iso": None,
        "aperture": "",
        "shutter_speed": "",
        "focal_length": "",
        "lat": None,
        "lon": None,
    }
    if not file_path.exists() or not file_path.is_file():
        return out
    try:
        with Image.open(file_path) as img:
            transposed = ImageOps.exif_transpose(img)
            out["width"], out["height"] = transposed.size
            exif = img.getexif()
            if not exif:
                return out
            out["camera_make"] = str(exif.get(271) or "").strip()
            out["camera_model"] = str(exif.get(272) or "").strip()
            try:
                sub = exif.get_ifd(0x8769)
            except Exception:
                sub = {}
            if sub:
                out["lens"] = str(sub.get(0xA434) or "").strip()
                iso_val = sub.get(0x8827)
                if iso_val is not None:
                    try:
                        out["iso"] = int(iso_val[0] if isinstance(iso_val, (tuple, list)) else iso_val)
                    except Exception:
                        pass
                fnum = _fmt_exif_ratio(sub.get(0x829D))
                if fnum and fnum > 0:
                    out["aperture"] = f"f/{fnum:.1f}" if fnum % 1 else f"f/{int(fnum)}"
                exp = _fmt_exif_ratio(sub.get(0x829A))
                if exp and exp > 0:
                    if exp < 1:
                        out["shutter_speed"] = f"1/{max(1, round(1.0 / exp))}s"
                    else:
                        out["shutter_speed"] = f"{exp:.1f}s" if exp % 1 else f"{int(exp)}s"
                fl = _fmt_exif_ratio(sub.get(0x920A))
                if fl and fl > 0:
                    out["focal_length"] = f"{fl:.0f}mm" if fl >= 10 else f"{fl:.1f}mm"
            try:
                gps = exif.get_ifd(34853)
                if gps and 2 in gps and 4 in gps:
                    out["lat"] = _dms_to_deg(gps[2], str(gps.get(1, "N")))
                    out["lon"] = _dms_to_deg(gps[4], str(gps.get(3, "E")))
            except Exception:
                pass
    except Exception:
        pass
    return out


def generate_gallery_video_thumb(orig_path: Path, file_hash: str) -> bool:
    tdir = _thumb_dir()
    tdir.mkdir(parents=True, exist_ok=True)
    thumb_path = tdir / f"{file_hash}.webp"
    if thumb_path.exists() and thumb_path.stat().st_size >= 2500:
        return True
    ffmpeg_bin = find_ffmpeg()
    if not ffmpeg_bin or not orig_path.exists():
        return False
    jpg_tmp = tdir / f"{file_hash}_tmp.jpg"
    try:
        for ss in ("1", "0.2", "0"):
            subprocess.run(
                [
                    ffmpeg_bin, "-y", "-ss", ss, "-i", str(orig_path),
                    "-an", "-vframes", "1", "-vf", "scale=400:-2", str(jpg_tmp),
                ],
                capture_output=True,
                timeout=15,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            if jpg_tmp.exists() and jpg_tmp.stat().st_size > 0:
                break
        if jpg_tmp.exists() and jpg_tmp.stat().st_size > 0:
            with Image.open(jpg_tmp) as vim:
                vim.convert("RGB").save(thumb_path, format="WEBP", quality=80)
            jpg_tmp.unlink(missing_ok=True)
            return thumb_path.exists()
    except Exception:
        pass
    return False


def extract_audio_cover_bytes(audio_file) -> Optional[bytes]:
    """Extract embedded album art bytes from ID3, MP4, FLAC, or OGG/Opus."""
    if not audio_file:
        return None
    tags = getattr(audio_file, "tags", None)
    if tags:
        for key in list(tags.keys()):
            if str(key).startswith("APIC"):
                frame = tags[key]
                if hasattr(frame, "data") and frame.data:
                    return frame.data
        if "covr" in tags and tags["covr"]:
            return bytes(tags["covr"][0])
        if "metadata_block_picture" in tags and tags["metadata_block_picture"]:
            try:
                raw = base64.b64decode(tags["metadata_block_picture"][0])
                pic = Picture(raw)
                return pic.data
            except Exception:
                pass
    pics = getattr(audio_file, "pictures", None)
    if pics:
        return pics[0].data
    return None


def cache_track_cover(track_id: int, cover_bytes: Optional[bytes]) -> int:
    if not cover_bytes:
        return 0
    cdir = _cover_dir()
    cdir.mkdir(parents=True, exist_ok=True)
    cover_path = cdir / f"{track_id}.webp"
    try:
        with Image.open(io.BytesIO(cover_bytes)) as img:
            img = img.convert("RGB")
            img.thumbnail((300, 300), Image.Resampling.LANCZOS)
            img.save(cover_path, format="WEBP", quality=82)
        return 1
    except Exception:
        return 0


def probe_video(file_path: Path) -> tuple[float, str, str]:
    ffprobe_bin = shutil.which("ffprobe")
    if not ffprobe_bin:
        return 0.0, "", ""
    try:
        proc = subprocess.run(
            [
                ffprobe_bin,
                "-v", "quiet",
                "-print_format", "json",
                "-show_format",
                "-show_streams",
                str(file_path),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode != 0:
            return 0.0, "", ""
        info = json.loads(proc.stdout)
        dur = float(info.get("format", {}).get("duration") or 0)
        vcodec, acodec, res = "", "", ""
        for st in info.get("streams", []):
            if st.get("codec_type") == "video" and not vcodec:
                vcodec = st.get("codec_name", "")
                w, h = st.get("width"), st.get("height")
                if w and h:
                    res = f"{w}x{h}"
            elif st.get("codec_type") == "audio" and not acodec:
                acodec = st.get("codec_name", "")
        codec_str = "/".join(p for p in (vcodec, acodec) if p)
        return dur, res, codec_str
    except Exception:
        return 0.0, "", ""


def probe_video_streams(file_path: Path) -> dict:
    container = file_path.suffix.lstrip(".").lower()
    result = {
        "duration": 0.0,
        "resolution": "",
        "video_codec": "",
        "audio_codec": "",
        "container": container,
        "subtitles": [],
    }
    ffprobe_bin = shutil.which("ffprobe")
    if not ffprobe_bin:
        return result
    try:
        proc = subprocess.run(
            [
                ffprobe_bin,
                "-v", "quiet",
                "-print_format", "json",
                "-show_format",
                "-show_streams",
                str(file_path),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode != 0:
            return result
        info = json.loads(proc.stdout)
        result["duration"] = float(info.get("format", {}).get("duration") or 0)
        sub_idx = 0
        for st in info.get("streams", []):
            ctype = st.get("codec_type")
            if ctype == "video" and not result["video_codec"]:
                result["video_codec"] = st.get("codec_name", "")
                w, h = st.get("width"), st.get("height")
                if w and h:
                    result["resolution"] = f"{w}x{h}"
            elif ctype == "audio" and not result["audio_codec"]:
                result["audio_codec"] = st.get("codec_name", "")
            elif ctype == "subtitle":
                tags = st.get("tags") or {}
                result["subtitles"].append({
                    "index": sub_idx,
                    "codec": st.get("codec_name", ""),
                    "language": tags.get("language") or "und",
                    "title": tags.get("title") or "",
                })
                sub_idx += 1
    except Exception:
        pass
    return result


def generate_video_thumb(video_id: int, file_path: Path, duration: float) -> str:
    ffmpeg_bin = find_ffmpeg()
    if not ffmpeg_bin:
        return ""
    vdir = _video_thumb_dir()
    vdir.mkdir(parents=True, exist_ok=True)
    out_path = vdir / f"{video_id}.jpg"
    if out_path.exists():
        return str(out_path)
    seek_sec = max(1, int(duration * 0.1)) if duration > 10 else 1
    try:
        proc = subprocess.run(
            [
                ffmpeg_bin,
                "-y",
                "-ss", str(seek_sec),
                "-i", str(file_path),
                "-an",
                "-vframes", "1",
                "-vf", "scale=480:-2",
                "-q:v", "4",
                str(out_path),
            ],
            capture_output=True,
            timeout=20,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode == 0 and out_path.exists():
            return str(out_path)
    except Exception:
        pass
    return ""
