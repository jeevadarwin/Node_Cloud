import json
import os
import re
import shutil
import subprocess
import threading
import time
import unicodedata
import urllib.request
import uuid
from collections import deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Optional
from urllib.parse import parse_qs, urlencode, urlparse, urlunparse

import backend.core.config as _cfg
from backend.core.auth import get_online_drives, is_file_available
from backend.core.config import DATA_DIR
from backend.core.database import _db_lock, get_db
from backend.services.scanner import index_audio_file, is_in_music_folder
from backend.services.search_index import upsert_track_fts
from backend.services.uploads import InsufficientStorageError, check_available_upload_space

PROGRESS_RE = re.compile(r"\[download\]\s+(\d+(?:\.\d+)?)%")
DEST_RE = re.compile(r"\[download\]\s+Destination:\s+(.+)")
PLAYLIST_ITEM_RE = re.compile(r"\[download\]\s+Downloading item\s+(\d+)\s+of\s+(\d+)")
YT_ERR_ID_RE = re.compile(r"\[youtube\]\s+([A-Za-z0-9_-]{6,15}):")
YTDLP_FRAG_RE = re.compile(r"\.f\d{2,4}\.[^.]+$", re.IGNORECASE)
YTDLP_PART_RE = re.compile(r"(\.part|\.ytdl|\.temp\.[^.]+|\.part-frag\d*)$", re.IGNORECASE)
MEDIA_EXTS = {".mp3", ".m4a", ".mp4", ".webm", ".flac", ".ogg", ".opus"}
SKIP_SCAN_DIRS = {"$recycle.bin", "system volume information", ".nodecloud_trash"}


def get_persistent_archive_path() -> Path:
    """Return the single persistent yt-dlp archive path inside USER_DATA_DIR (or DATA_DIR in tests)."""
    if DATA_DIR != _cfg.DATA_DIR:
        DATA_DIR.mkdir(parents=True, exist_ok=True)
        return DATA_DIR / "ytdlp_archive.txt"
    _cfg.YTDLP_ARCHIVE_PATH.parent.mkdir(parents=True, exist_ok=True)
    return _cfg.YTDLP_ARCHIVE_PATH


def normalize_song_title(raw: str) -> str:
    """Normalize a song/track title for pre-flight duplicate matching."""
    s = unicodedata.normalize("NFKC", raw or "").strip().lower()
    s = re.sub(r"^\d+\s*[-._)]\s*", "", s)
    s = re.sub(
        r"\s*[\[(][^\])]*(?:official(?:\s+(?:audio|video))?|lyrics?|audio\s+only|"
        r"visuali[sz]er|4k|hd|remaster(?:ed)?)[^\])]*[\])]\s*$",
        "",
        s,
    )
    s = re.sub(
        r"\s*[-|–]\s*(?:official(?:\s+(?:audio|video))?|lyrics?|audio\s+only|"
        r"visuali[sz]er|4k|hd|remaster(?:ed)?)\s*$",
        "",
        s,
    )
    s = re.sub(r"[^\w\s]", " ", s, flags=re.UNICODE)
    return re.sub(r"\s+", " ", s).strip()


def _collect_existing_normalized_titles(base_folder: Path) -> set[str]:
    titles: set[str] = set()
    if base_folder.exists():
        for dp, dns, fns in os.walk(base_folder, followlinks=False):
            dns[:] = [d for d in dns if not d.startswith(".") and d.lower() not in SKIP_SCAN_DIRS]
            for fn in fns:
                fp = Path(fn)
                if fp.suffix.lower() in MEDIA_EXTS:
                    nt = normalize_song_title(fp.stem)
                    if nt:
                        titles.add(nt)
    try:
        online_drives = get_online_drives()
        if online_drives:
            with _db_lock:
                conn = get_db()
                try:
                    rows = conn.execute("SELECT drive, title, filename FROM tracks").fetchall()
                finally:
                    conn.close()
            for r in rows:
                if r["drive"] in online_drives:
                    for cand in (r["title"] or "", Path(r["filename"] or "").stem):
                        nt = normalize_song_title(cand)
                        if nt:
                            titles.add(nt)
    except Exception:
        pass
    return titles


def preflight_skip_existing_entries(
    yt_dlp_bin: str,
    url: str,
    base_folder: Path,
    archive_path: Path,
) -> int:
    """Skip playlist/single entries whose normalized title already exists in the library.

    Records skipped YouTube IDs directly into `archive_path` and returns the skip count.
    """
    existing_titles = _collect_existing_normalized_titles(base_folder)
    if not existing_titles:
        return 0
    try:
        res = subprocess.run(
            [
                yt_dlp_bin,
                "--flat-playlist",
                "--dump-single-json",
                "--ignore-errors",
                "--no-warnings",
                url,
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=25,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if res.returncode != 0 or not res.stdout.strip():
            return 0
        payload = json.loads(res.stdout)
    except Exception:
        return 0

    entries = payload.get("entries") if isinstance(payload, dict) else None
    if not isinstance(entries, list):
        entries = [payload] if isinstance(payload, dict) else []

    archive_path.parent.mkdir(parents=True, exist_ok=True)
    recorded: set[str] = set()
    if archive_path.exists():
        try:
            for line in archive_path.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.strip():
                    recorded.add(line.strip())
        except OSError:
            pass

    new_lines: list[str] = []
    skipped_existing = 0
    seen_in_request: set[str] = set()
    for ent in entries:
        if not isinstance(ent, dict):
            continue
        vid = str(ent.get("id") or "").strip()
        title = str(ent.get("title") or "").strip()
        if not vid or not title:
            continue
        normalized_title = normalize_song_title(title)
        is_duplicate_in_request = bool(normalized_title) and normalized_title in seen_in_request
        if normalized_title:
            seen_in_request.add(normalized_title)
        if normalized_title in existing_titles or is_duplicate_in_request:
            skipped_existing += 1
            entry_line = f"youtube {vid}"
            if entry_line not in recorded:
                recorded.add(entry_line)
                new_lines.append(entry_line)

    if new_lines:
        try:
            with open(archive_path, "a", encoding="utf-8") as af:
                for ln in new_lines:
                    af.write(ln + "\n")
        except OSError:
            pass
    return skipped_existing


def _sanitize_folder_name(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*]+', "_", (name or "").strip()).strip(". ")
    return cleaned or "Playlist"


def _append_archive_ids(archive_path: Path, video_ids: list[str]) -> None:
    if not video_ids:
        return
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    recorded: set[str] = set()
    if archive_path.exists():
        try:
            recorded = {
                ln.strip()
                for ln in archive_path.read_text(encoding="utf-8", errors="replace").splitlines()
                if ln.strip()
            }
        except OSError:
            pass
    to_add: list[str] = []
    for vid in video_ids:
        v = (vid or "").strip()
        if not v:
            continue
        entry = f"youtube {v}"
        if entry not in recorded:
            recorded.add(entry)
            to_add.append(entry)
    if to_add:
        try:
            with open(archive_path, "a", encoding="utf-8") as af:
                for ln in to_add:
                    af.write(ln + "\n")
        except OSError:
            pass


def _cleanup_orphaned_fragments(folder: Path, before_names: Optional[set[str]] = None) -> None:
    if not folder.exists():
        return
    for dp, _dns, fns in os.walk(folder, followlinks=False):
        for fn in fns:
            if before_names is not None and fn in before_names:
                continue
            if YTDLP_FRAG_RE.search(fn) or YTDLP_PART_RE.search(fn):
                try:
                    (Path(dp) / fn).unlink(missing_ok=True)
                except OSError:
                    pass


def compute_library_diff(
    yt_dlp_bin: str,
    url: str,
    archive_path: Path,
    ignore_archive: bool = False,
) -> dict:
    """Inspect playlist/video URL and diff against verified on-disk online tracks."""
    try:
        res = subprocess.run(
            [
                yt_dlp_bin,
                "--flat-playlist",
                "--dump-single-json",
                "--ignore-errors",
                "--no-warnings",
                url,
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if res.returncode != 0 or not res.stdout.strip():
            return {"ok": False, "is_playlist": False, "playlist_name": "", "entries": [], "missing": [], "existing_slots": {}, "already_on_server": 0}
        payload = json.loads(res.stdout)
    except Exception:
        return {"ok": False, "is_playlist": False, "playlist_name": "", "entries": [], "missing": [], "existing_slots": {}, "already_on_server": 0}

    is_playlist = isinstance(payload, dict) and isinstance(payload.get("entries"), list)
    playlist_name = (str(payload.get("title") or "").strip()) if is_playlist else ""
    raw_entries = payload.get("entries") if is_playlist else ([payload] if isinstance(payload, dict) else [])

    online_drives = get_online_drives()
    by_video_id: dict[str, int] = {}
    by_norm_title: dict[str, int] = {}
    missing_source_vid_ids: dict[int, str] = {}
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT id, drive, rel_path, filename, title, COALESCE(source_video_id, '') AS source_video_id FROM tracks"
            ).fetchall()
            for r in rows:
                if not is_file_available(r["drive"], r["rel_path"], online_drives):
                    continue
                tid = int(r["id"])
                svid = (r["source_video_id"] or "").strip()
                if svid and svid not in by_video_id:
                    by_video_id[svid] = tid
                for cand in (r["title"] or "", Path(r["filename"] or r["rel_path"]).stem):
                    nt = normalize_song_title(cand)
                    if nt and nt not in by_norm_title:
                        by_norm_title[nt] = tid
                if not svid:
                    missing_source_vid_ids[tid] = ""
        finally:
            conn.close()

    entries: list[dict] = []
    missing: list[dict] = []
    existing_slots: dict[int, int] = {}
    already_vids: list[str] = []
    backfill_pairs: list[tuple[str, int]] = []
    duplicate_slots: dict[int, int] = {}
    pending_title_slots: dict[str, int] = {}

    for idx, ent in enumerate(raw_entries):
        if not isinstance(ent, dict):
            continue
        vid = str(ent.get("id") or "").strip()
        title = str(ent.get("title") or "").strip()
        if title in {"[Deleted video]", "[Private video]"}:
            continue
        raw_u = str(ent.get("webpage_url") or ent.get("url") or "").strip()
        if raw_u and not raw_u.startswith("http"):
            entry_url = f"https://www.youtube.com/watch?v={vid or raw_u}"
        elif raw_u:
            entry_url = raw_u
        elif vid:
            entry_url = f"https://www.youtube.com/watch?v={vid}"
        else:
            continue

        item_meta = {"index": idx, "video_id": vid, "title": title or vid, "url": entry_url}
        entries.append(item_meta)

        # ignore_archive only disables yt-dlp's historical ID archive. It must
        # never bypass the library check, or Force Re-download creates another
        # library copy of tracks that are already present.
        matched_tid: Optional[int] = None
        normalized_title = normalize_song_title(title) if title else ""
        if vid and vid in by_video_id:
            matched_tid = by_video_id[vid]
        elif normalized_title:
            matched_tid = by_norm_title.get(normalized_title)

        if matched_tid is not None:
            existing_slots[idx] = matched_tid
            if vid:
                already_vids.append(vid)
                if matched_tid in missing_source_vid_ids:
                    backfill_pairs.append((vid, matched_tid))
        elif normalized_title and normalized_title in pending_title_slots:
            # A playlist can contain the same song more than once under
            # different YouTube IDs. Download it once and reuse its track row.
            duplicate_slots[idx] = pending_title_slots[normalized_title]
        else:
            missing.append(item_meta)
            if normalized_title:
                pending_title_slots[normalized_title] = idx

    if backfill_pairs:
        with _db_lock:
            conn = get_db()
            try:
                conn.executemany(
                    "UPDATE tracks SET source_video_id = ? WHERE id = ? AND COALESCE(source_video_id, '') = ''",
                    backfill_pairs,
                )
                conn.commit()
            finally:
                conn.close()

    if already_vids:
        _append_archive_ids(archive_path, already_vids)

    return {
        "ok": True,
        "is_playlist": is_playlist,
        "playlist_name": playlist_name,
        "entries": entries,
        "missing": missing,
        "existing_slots": existing_slots,
        "duplicate_slots": duplicate_slots,
        "already_on_server": len(existing_slots),
    }


def sync_playlist_tracks(
    playlist_name: str,
    profile_id: int,
    ordered_track_ids: list[int],
) -> tuple[Optional[int], int]:
    """Find or create a profile-owned playlist and upsert ordered track IDs."""
    clean_name = (playlist_name or "").strip()
    if not clean_name or not ordered_track_ids:
        return None, 0
    added = 0
    with _db_lock:
        conn = get_db()
        try:
            existing = conn.execute(
                "SELECT id FROM playlists WHERE LOWER(TRIM(name)) = LOWER(TRIM(?)) AND profile_id = ?",
                (clean_name, profile_id),
            ).fetchone()
            if existing:
                pl_id = int(existing["id"])
                existing_tids = {
                    int(r["track_id"])
                    for r in conn.execute("SELECT track_id FROM playlist_tracks WHERE playlist_id = ?", (pl_id,)).fetchall()
                }
                pos_row = conn.execute(
                    "SELECT COALESCE(MAX(position), -1) + 1 AS next_pos FROM playlist_tracks WHERE playlist_id = ?",
                    (pl_id,),
                ).fetchone()
                next_pos = int(pos_row["next_pos"])
            else:
                cur = conn.execute(
                    "INSERT INTO playlists (name, created_at, profile_id) VALUES (?, ?, ?)",
                    (clean_name, datetime.now().strftime("%Y-%m-%d %H:%M:%S"), profile_id),
                )
                pl_id = int(cur.lastrowid)
                existing_tids = set()
                next_pos = 0

            for tid in ordered_track_ids:
                if tid not in existing_tids:
                    conn.execute(
                        "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, ?)",
                        (pl_id, tid, next_pos),
                    )
                    existing_tids.add(tid)
                    next_pos += 1
                    added += 1
            conn.commit()
        finally:
            conn.close()
    return pl_id, added


def build_item_download_cmd(
    yt_dlp_bin: str,
    ffmpeg_bin: str,
    out_tmpl: str,
    mode: str,
    download_subs: bool,
    item_url: str,
    extractor_fallback: bool = False,
) -> list[str]:
    """Build deterministic per-item yt-dlp command (never skips verified-missing items via archive)."""
    cmd = [
        yt_dlp_bin,
        "--ffmpeg-location", str(Path(ffmpeg_bin).parent),
        "--no-overwrites",
        "--retries", "5",
        "--fragment-retries", "5",
        "--extractor-retries", "3",
        "--socket-timeout", "30",
        "--newline",
        "--embed-thumbnail",
        "--add-metadata",
        "-o", out_tmpl,
    ]
    js_rt = _find_js_runtime()
    if js_rt:
        rt_name, rt_path = js_rt
        cmd.extend(["--js-runtimes", f"{rt_name}:{rt_path}"])
    if download_subs:
        cmd.extend([
            "--write-subs",
            "--write-auto-subs",
            "--sub-langs", "en.*",
            "--convert-subs", "srt",
            "--embed-subs",
        ])
    if mode == "audio_only":
        cmd.extend([
            "-f", "bestaudio[ext=m4a]/bestaudio[acodec!=none]/best",
            "-x",
            "--audio-format", "m4a",
            "--parse-metadata", "title:%(title)s",
        ])
    else:
        cmd.extend([
            "-f", "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best",
            "--merge-output-format", "mp4",
            "--postprocessor-args", "ffmpeg:-movflags +faststart",
        ])
    if extractor_fallback:
        cmd.extend(["--extractor-args", "youtube:player_client=android,web"])
    cmd.append(item_url)
    return cmd


def _find_binary(name: str, extra_paths: Optional[list[Path]] = None) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    local_app = Path(os.environ.get("LOCALAPPDATA", ""))
    candidates: list[Path] = []
    if str(local_app):
        candidates.append(local_app / "Microsoft" / "WinGet" / "Links" / f"{name}.exe")
    if extra_paths:
        candidates.extend(extra_paths)
    for c in candidates:
        if c.exists() and c.is_file():
            return str(c)
    if str(local_app):
        pkg_dir = local_app / "Microsoft" / "WinGet" / "Packages"
        if pkg_dir.exists():
            for match in pkg_dir.rglob(f"{name}.exe"):
                return str(match)
    return None


def _find_yt_dlp() -> Optional[str]:
    return _find_binary("yt-dlp")


def _find_ffmpeg() -> Optional[str]:
    return _find_binary("ffmpeg", [Path(r"C:\ffmpeg\bin\ffmpeg.exe")])


def _find_js_runtime() -> Optional[tuple[str, str]]:
    deno = _find_binary("deno", [Path.home() / ".deno" / "bin" / "deno.exe"])
    if deno:
        return ("deno", deno)
    node = _find_binary("node", [Path(r"C:\Program Files\nodejs\node.exe"), Path(r"C:\Program Files (x86)\nodejs\node.exe")])
    if node:
        return ("node", node)
    return None


def _normalize_youtube_url(url: str) -> str:
    u = url.strip()
    parsed = urlparse(u)
    if parsed.netloc.lower() == "music.youtube.com" and parsed.path.startswith("/playlist"):
        qs = parse_qs(parsed.query)
        if "list" in qs:
            new_query = urlencode({"list": qs["list"][0]})
            return urlunparse(("https", "www.youtube.com", "/playlist", "", new_query, ""))
    return u


def get_downloader_status(drives: dict[str, str]) -> dict:
    return {
        "yt_dlp_available": bool(_find_yt_dlp()),
        "ffmpeg_available": bool(_find_ffmpeg()),
        "winget_yt_dlp": "winget install yt-dlp.yt-dlp",
        "winget_ffmpeg": "winget install Gyan.FFmpeg",
        "drives": [
            {"drive": k, "path": v, "available": Path(v).exists()}
            for k, v in drives.items()
        ],
    }


def cleanup_broken_downloads(drives: dict[str, str], dry_run: bool = True) -> dict:
    matched: list[str] = []
    candidates: list[dict] = []
    errors: list[str] = []
    freed_bytes = 0
    for _dname, raw_path in drives.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        for dp, dns, fns in os.walk(root, followlinks=False):
            dns[:] = [d for d in dns if d.lower() not in SKIP_SCAN_DIRS]
            for fn in fns:
                fp = Path(dp) / fn
                ext = fp.suffix.lower()
                try:
                    sz = fp.stat().st_size
                except OSError:
                    continue
                is_broken = (
                    bool(YTDLP_FRAG_RE.search(fn))
                    or bool(YTDLP_PART_RE.search(fn))
                    or (ext in MEDIA_EXTS and sz == 0)
                )
                if not is_broken:
                    continue
                matched.append(str(fp))
                candidates.append({
                    "filename": fn,
                    "path": str(fp),
                    "size_bytes": sz,
                })
                if dry_run:
                    freed_bytes += sz
                else:
                    try:
                        fp.unlink()
                        freed_bytes += sz
                    except OSError as exc:
                        errors.append(f"{fp}: {exc}")
    return {
        "dry_run": dry_run,
        "matched_count": len(matched),
        "freed_bytes": freed_bytes,
        "total_reclaimable_bytes": freed_bytes,
        "candidates": candidates[:500],
        "files": matched[:500],
        "errors": errors,
    }


_MAX_CONCURRENT_DOWNLOADS = 2
_ESTIMATED_MIN_DOWNLOAD_BYTES = 50 * 1024 * 1024


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def _classify_failure(err_msg: str) -> str:
    low = (err_msg or "").lower()
    if any(k in low for k in ("no space left", "disk full", "insufficient_storage", "enospc")):
        return "insufficient_storage"
    if any(k in low for k in ("ffmpeg", "ffprobe", "postprocessing", "conversion", "mux")):
        return "ffmpeg_error"
    if any(k in low for k in ("sign in", "age-restricted", "confirm your age", "cookies", "login", "members-only", "private video")):
        return "auth_or_age_restricted"
    if any(k in low for k in ("video unavailable", "not available", "removed", "copyright", "terminated", "deleted")):
        return "unavailable"
    if any(k in low for k in ("timed out", "timeout", "connection", "network", "name resolution", "http error 5", "unable to download webpage", "socket")):
        return "network"
    if "cancelled" in low:
        return "cancelled"
    return "unknown"


class DownloadManager:
    def __init__(self, on_complete: Optional[Callable[[Optional[dict]], None]] = None):
        self._jobs: dict[str, dict] = {}
        self._procs: dict[str, subprocess.Popen] = {}
        self._lock = threading.Lock()
        self._semaphore = threading.Semaphore(_MAX_CONCURRENT_DOWNLOADS)
        self._on_complete = on_complete
        self._load_persisted_jobs()

    def _load_persisted_jobs(self) -> None:
        try:
            with _db_lock:
                conn = get_db()
                try:
                    rows = conn.execute(
                        "SELECT * FROM download_jobs ORDER BY created_at ASC LIMIT 200"
                    ).fetchall()
                    now = _now_iso()
                    for r in rows:
                        status = r["status"]
                        current_item = r["current_item"] or ""
                        failure_cat = r["failure_category"]
                        if status in {"running", "queued"}:
                            status = "interrupted"
                            current_item = "Interrupted by server restart"
                            conn.execute(
                                "UPDATE download_jobs SET status = ?, current_item = ?, updated_at = ? WHERE job_id = ?",
                                (status, current_item, now, r["job_id"]),
                            )
                        try:
                            failed_items = json.loads(r["failed_items_json"] or "[]")
                        except Exception:
                            failed_items = []
                        try:
                            log_tail = json.loads(r["log_tail_json"] or "[]")
                        except Exception:
                            log_tail = []
                        self._jobs[r["job_id"]] = {
                            "job_id": r["job_id"],
                            "url": r["url"],
                            "drive": r["drive"],
                            "mode": r["mode"],
                            "status": status,
                            "progress_percent": float(r["progress_percent"] or 0.0),
                            "current_item": current_item,
                            "downloaded_count": int(r["downloaded_count"] or 0),
                            "done_count": int(r["downloaded_count"] or 0),
                            "skipped_count": int(r["skipped_count"] or 0),
                            "skipped_existing": int(r["already_on_server"] or 0),
                            "already_on_server": int(r["already_on_server"] or 0),
                            "missing_count": int(r["missing_count"] or 0),
                            "added_to_playlist": int(r["added_to_playlist"] or 0),
                            "playlist_name": r["playlist_name"] or "",
                            "playlist_id": r["playlist_id"],
                            "profile_id": int(r["profile_id"] or 1),
                            "failed_count": int(r["failed_count"] or 0),
                            "failed_items": failed_items,
                            "log_tail": log_tail,
                            "output_folder": r["output_folder"] or "",
                            "failure_category": failure_cat,
                            "created_at": r["created_at"] or "",
                            "updated_at": r["updated_at"] or "",
                        }
                    conn.commit()
                finally:
                    conn.close()
        except Exception:
            pass

    def _persist_job(self, job: dict) -> None:
        try:
            now = _now_iso()
            job["updated_at"] = now
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        """
                        INSERT INTO download_jobs (
                            job_id, url, drive, mode, status, progress_percent, current_item,
                            downloaded_count, skipped_count, failed_count,
                            failed_items_json, log_tail_json, output_folder, failure_category,
                            profile_id, playlist_name, playlist_id, already_on_server, missing_count, added_to_playlist,
                            created_at, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(job_id) DO UPDATE SET
                            status = excluded.status,
                            progress_percent = excluded.progress_percent,
                            current_item = excluded.current_item,
                            downloaded_count = excluded.downloaded_count,
                            skipped_count = excluded.skipped_count,
                            failed_count = excluded.failed_count,
                            failed_items_json = excluded.failed_items_json,
                            log_tail_json = excluded.log_tail_json,
                            failure_category = excluded.failure_category,
                            profile_id = excluded.profile_id,
                            playlist_name = excluded.playlist_name,
                            playlist_id = excluded.playlist_id,
                            already_on_server = excluded.already_on_server,
                            missing_count = excluded.missing_count,
                            added_to_playlist = excluded.added_to_playlist,
                            updated_at = excluded.updated_at
                        """,
                        (
                            job["job_id"],
                            job["url"],
                            job["drive"],
                            job["mode"],
                            job["status"],
                            float(job.get("progress_percent") or 0.0),
                            job.get("current_item") or "",
                            int(job.get("downloaded_count") or 0),
                            int(job.get("skipped_count") or 0),
                            int(job.get("failed_count") or 0),
                            json.dumps(job.get("failed_items") or []),
                            json.dumps(job.get("log_tail") or []),
                            job.get("output_folder") or "",
                            job.get("failure_category"),
                            int(job.get("profile_id") or 1),
                            job.get("playlist_name") or "",
                            job.get("playlist_id"),
                            int(job.get("already_on_server") or 0),
                            int(job.get("missing_count") or 0),
                            int(job.get("added_to_playlist") or 0),
                            job.get("created_at") or now,
                            now,
                        ),
                    )
                    conn.commit()
                finally:
                    conn.close()
        except Exception:
            pass

    def list_jobs(self) -> list[dict]:
        with self._lock:
            return [dict(j) for j in reversed(list(self._jobs.values()))]

    def start_job(
        self,
        url: str,
        drive_name: str,
        drive_root: Path,
        mode: str = "mixed",
        download_subs: bool = True,
        subfolder: str = "",
        ignore_archive: bool = False,
        profile_id: int = 1,
    ) -> str:
        yt_dlp_bin = _find_yt_dlp()
        if not yt_dlp_bin:
            raise RuntimeError("yt-dlp is not installed. Run: winget install yt-dlp.yt-dlp")

        ffmpeg_bin = _find_ffmpeg()
        if not ffmpeg_bin:
            raise RuntimeError("ffmpeg is not installed or not found. Run: winget install Gyan.FFmpeg")

        # Pre-check available disk space before launching download
        check_available_upload_space(drive_name, drive_root, _ESTIMATED_MIN_DOWNLOAD_BYTES)

        clean_url = _normalize_youtube_url(url)
        job_id = uuid.uuid4().hex[:10]
        default_dir = "Videos" if mode == "video_only" else "Music"
        base_folder = drive_root / subfolder.strip() if subfolder.strip() else drive_root / default_dir
        base_folder.mkdir(parents=True, exist_ok=True)

        archive_file = get_persistent_archive_path()
        failed_log = base_folder / "failed_log.txt"
        out_tmpl = str(base_folder / "%(playlist_title|Single)s" / "%(title)s.%(ext)s")

        cmd = [
            yt_dlp_bin,
            "--ffmpeg-location", str(Path(ffmpeg_bin).parent),
            "--ignore-errors",
            "--no-abort-on-error",
            "--retries", "10",
            "--fragment-retries", "10",
            "--extractor-retries", "3",
            "--socket-timeout", "30",
            "--sleep-interval", "2",
            "--no-overwrites",
            "--newline",
            "--embed-thumbnail",
            "--add-metadata",
        ]

        if not ignore_archive:
            cmd.extend(["--download-archive", str(archive_file)])

        cmd.extend(["-o", out_tmpl])

        js_rt = _find_js_runtime()
        if js_rt:
            rt_name, rt_path = js_rt
            cmd.extend(["--js-runtimes", f"{rt_name}:{rt_path}"])

        if download_subs:
            cmd.extend([
                "--write-subs",
                "--write-auto-subs",
                "--sub-langs", "en.*",
                "--convert-subs", "srt",
                "--embed-subs",
            ])

        if mode == "audio_only":
            cmd.extend([
                "-f", "bestaudio[ext=m4a]/bestaudio[acodec!=none]/best",
                "-x",
                "--audio-format", "m4a",
                "--parse-metadata", "title:%(title)s",
            ])
        else:
            cmd.extend([
                "-f", "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best",
                "--merge-output-format", "mp4",
                "--postprocessor-args", "ffmpeg:-movflags +faststart",
            ])

        cmd.append(clean_url)

        now = _now_iso()
        job = {
            "job_id": job_id,
            "url": clean_url,
            "drive": drive_name,
            "drive_root": str(drive_root),
            "mode": mode,
            "download_subs": download_subs,
            "ffmpeg_bin": ffmpeg_bin,
            "profile_id": int(profile_id or 1),
            "status": "queued",
            "progress_percent": 0.0,
            "current_item": "Queued...",
            "downloaded_count": 0,
            "done_count": 0,
            "skipped_count": 0,
            "skipped_existing": 0,
            "already_on_server": 0,
            "missing_count": 0,
            "added_to_playlist": 0,
            "playlist_name": "",
            "playlist_id": None,
            "failed_count": 0,
            "failed_items": [],
            "log_tail": [],
            "output_folder": str(base_folder),
            "failure_category": None,
            "created_at": now,
            "updated_at": now,
        }

        with self._lock:
            self._jobs[job_id] = job
        self._persist_job(job)

        threading.Thread(
            target=self._run_job,
            args=(job_id, cmd, failed_log, yt_dlp_bin, base_folder, archive_file, ignore_archive),
            daemon=True,
        ).start()
        return job_id

    def get_job(self, job_id: str) -> Optional[dict]:
        with self._lock:
            j = self._jobs.get(job_id)
            return dict(j) if j else None

    def _fetch_playlist_titles(self, yt_dlp_bin: str, url: str) -> dict[str, str]:
        if "list=" not in url:
            return {}
        try:
            res = subprocess.run(
                [
                    yt_dlp_bin,
                    "--flat-playlist",
                    "--print",
                    "%(playlist_index)s\t%(title)s",
                    "--ignore-errors",
                    "--no-warnings",
                    url,
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=20,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            titles: dict[str, str] = {}
            for row in res.stdout.splitlines():
                if "\t" in row:
                    idx_s, title = row.split("\t", 1)
                    idx_s = idx_s.strip()
                    if idx_s and title.strip():
                        titles[idx_s] = title.strip()
            return titles
        except Exception:
            return {}

    def _check_ytmusic_redirect(self, video_id: str) -> Optional[str]:
        try:
            req = urllib.request.Request(
                f"https://music.youtube.com/watch?v={video_id}",
                headers={
                    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
                    "Accept-Language": "en-US,en;q=0.9",
                },
            )
            with urllib.request.urlopen(req, timeout=10) as resp:
                html = resp.read().decode("utf-8", errors="replace")
            for m in re.finditer(r'"videoId"\s*:\s*"([A-Za-z0-9_-]{11})"', html):
                cand = m.group(1)
                if cand != video_id:
                    return cand
        except Exception:
            pass
        return None

    def _run_recovery(
        self,
        job_id: str,
        base_cmd: list[str],
        base_folder: Path,
        idx_s: str,
        video_id: str,
        track_title: str,
    ) -> bool:
        cleaned: list[str] = []
        skip_next = False
        for arg in base_cmd[:-1]:
            if skip_next:
                skip_next = False
                continue
            if arg in {"-o", "--download-archive"}:
                skip_next = True
                continue
            cleaned.append(arg)

        rec_out = str(base_folder / "Recovered" / "%(title)s.%(ext)s")
        (base_folder / "Recovered").mkdir(parents=True, exist_ok=True)

        targets: list[str] = []
        if video_id:
            redir = self._check_ytmusic_redirect(video_id)
            if redir:
                targets.append(f"https://www.youtube.com/watch?v={redir}")
        clean_title = track_title.strip()
        if clean_title and clean_title not in {"[Deleted video]", "[Private video]"}:
            targets.append(f"ytsearch1:{clean_title} official audio")

        for tgt in targets:
            try:
                res = subprocess.run(
                    cleaned + ["-o", rec_out, tgt],
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=180,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
                if res.returncode == 0:
                    return True
            except Exception:
                continue
        return False

    def _run_job(
        self,
        job_id: str,
        cmd: list[str],
        failed_log: Path,
        yt_dlp_bin: str,
        base_folder: Path,
        archive_file: Optional[Path] = None,
        ignore_archive: bool = False,
    ) -> None:
        self._semaphore.acquire()
        try:
            with self._lock:
                job = self._jobs[job_id]
                if job["status"] == "cancelled":
                    self._persist_job(job)
                    return
                job["status"] = "running"
                job["current_item"] = "Comparing playlist against server library..."
                drive_name = job["drive"]
                drive_root = Path(job.get("drive_root") or _cfg.DRIVES.get(drive_name, str(base_folder))).resolve()
                mode = job["mode"]
                download_subs = bool(job.get("download_subs", True))
                ffmpeg_bin = str(job.get("ffmpeg_bin") or _find_ffmpeg() or "ffmpeg")
                profile_id = int(job.get("profile_id") or 1)
            self._persist_job(job)

            tail: deque[str] = deque(maxlen=40)
            url = cmd[-1]
            eff_archive = archive_file or get_persistent_archive_path()
            diff = compute_library_diff(yt_dlp_bin, url, eff_archive, ignore_archive=ignore_archive)

            if diff["ok"] and diff["entries"]:
                is_playlist = bool(diff["is_playlist"])
                playlist_name = diff["playlist_name"]
                entries = diff["entries"]
                missing_items = diff["missing"]
                slots: dict[int, int] = dict(diff["existing_slots"])

                with self._lock:
                    job["playlist_name"] = playlist_name
                    job["already_on_server"] = diff["already_on_server"]
                    job["missing_count"] = len(missing_items)
                    job["skipped_existing"] = diff["already_on_server"]
                    job["skipped_count"] = diff["already_on_server"] + len(diff.get("duplicate_slots", {}))
                    tail.append(
                        f"[diff] {diff['already_on_server']} on server • "
                        f"{len(diff.get('duplicate_slots', {}))} duplicate playlist entries skipped • "
                        f"{len(missing_items)} missing"
                    )
                    job["log_tail"] = list(tail)
                self._persist_job(job)

                # Create/sync playlist early with songs already on server
                if is_playlist and playlist_name and slots:
                    ordered_existing = [slots[e["index"]] for e in entries if e["index"] in slots]
                    pl_id, added_cnt = sync_playlist_tracks(playlist_name, profile_id, ordered_existing)
                    with self._lock:
                        job["playlist_id"] = pl_id
                        job["added_to_playlist"] = added_cnt
                    self._persist_job(job)

                dest_sub = base_folder / (_sanitize_folder_name(playlist_name) if is_playlist else "Single")
                dest_sub.mkdir(parents=True, exist_ok=True)
                out_tmpl = str(dest_sub / "%(title)s.%(ext)s")

                total_missing = len(missing_items)
                for m_pos, item in enumerate(missing_items, start=1):
                    if self._jobs[job_id]["status"] == "cancelled":
                        break
                    vid = item["video_id"]
                    label = item["title"] or vid
                    item_url = item["url"]
                    with self._lock:
                        job["current_item"] = f"({m_pos}/{total_missing}) {label}"
                        job["progress_percent"] = round(((m_pos - 1) / max(1, total_missing)) * 100.0, 1)
                    self._persist_job(job)

                    before_names = {p.name for p in dest_sub.iterdir()} if dest_sub.exists() else set()
                    ok_path: Optional[Path] = None
                    last_err = ""

                    for use_fallback in (False, True):
                        if self._jobs[job_id]["status"] == "cancelled":
                            break
                        item_cmd = build_item_download_cmd(
                            yt_dlp_bin,
                            ffmpeg_bin,
                            out_tmpl,
                            mode,
                            download_subs,
                            item_url,
                            extractor_fallback=use_fallback,
                        )
                        proc = subprocess.Popen(
                            item_cmd,
                            stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT,
                            text=True,
                            encoding="utf-8",
                            errors="replace",
                            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                        )
                        with self._lock:
                            self._procs[job_id] = proc
                        detected_dest: Optional[Path] = None
                        if proc.stdout:
                            for raw in proc.stdout:
                                line = raw.strip()
                                if not line:
                                    continue
                                tail.append(line)
                                with self._lock:
                                    job["log_tail"] = list(tail)
                                    m_prog = PROGRESS_RE.search(line)
                                    if m_prog:
                                        sub_p = float(m_prog.group(1)) / 100.0
                                        job["progress_percent"] = round(
                                            (((m_pos - 1) + sub_p) / max(1, total_missing)) * 100.0, 1
                                        )
                                for prefix in ("[ExtractAudio] Destination:", "[Merger] Merging formats into ", "[download] Destination:"):
                                    if prefix in line:
                                        cand_str = line.split(prefix, 1)[1].strip().strip('"')
                                        if cand_str:
                                            detected_dest = Path(cand_str)
                                if line.lstrip().startswith("ERROR:"):
                                    last_err = line.lstrip()[6:].strip()
                        rc = proc.wait()
                        if rc == 0:
                            if detected_dest and detected_dest.exists() and detected_dest.is_file() and not YTDLP_FRAG_RE.search(detected_dest.name):
                                ok_path = detected_dest
                            else:
                                # Locate newly written merged/audio file
                                for p in dest_sub.iterdir():
                                    if p.is_file() and p.name not in before_names and not YTDLP_FRAG_RE.search(p.name) and not YTDLP_PART_RE.search(p.name) and p.suffix.lower() in MEDIA_EXTS:
                                        ok_path = p
                                        break
                            if ok_path is not None:
                                break
                        _cleanup_orphaned_fragments(dest_sub, before_names)
                        if self._jobs[job_id]["status"] == "cancelled":
                            break

                    if self._jobs[job_id]["status"] == "cancelled":
                        break

                    if ok_path is None and "Video unavailable" in last_err:
                        if self._run_recovery(job_id, cmd, base_folder, str(item["index"] + 1), vid, label):
                            rec_dir = base_folder / "Recovered"
                            if rec_dir.exists():
                                cand_rec = sorted(
                                    [p for p in rec_dir.iterdir() if p.is_file() and p.suffix.lower() in MEDIA_EXTS],
                                    key=lambda p: p.stat().st_mtime,
                                    reverse=True,
                                )
                                if cand_rec:
                                    ok_path = cand_rec[0]

                    if ok_path is not None and ok_path.exists():
                        _append_archive_ids(eff_archive, [vid])
                        if mode == "audio_only" or is_in_music_folder(ok_path, drive_root) or ok_path.suffix.lower() in {".m4a", ".mp3", ".flac", ".ogg", ".opus", ".wav"}:
                            new_tid = index_audio_file(drive_name, drive_root, ok_path, source_video_id=vid)
                            if new_tid is not None:
                                upsert_track_fts(new_tid)
                                slots[item["index"]] = new_tid
                        with self._lock:
                            job["downloaded_count"] += 1
                            job["done_count"] = job["downloaded_count"]
                        self._persist_job(job)
                    else:
                        _cleanup_orphaned_fragments(dest_sub, before_names)
                        err_text = last_err or "Download or mux failed"
                        with self._lock:
                            job["failed_count"] += 1
                            job["failure_category"] = _classify_failure(err_text)
                            fail_entry = f"{label} — {err_text}"
                            job.setdefault("failed_items", []).append(fail_entry)
                            with open(failed_log, "a", encoding="utf-8") as fl:
                                fl.write(fail_entry + "\n")
                        self._persist_job(job)

                for duplicate_idx, canonical_idx in diff.get("duplicate_slots", {}).items():
                    if canonical_idx in slots:
                        slots[duplicate_idx] = slots[canonical_idx]

                if is_playlist and playlist_name and slots and self._jobs[job_id]["status"] != "cancelled":
                    ordered_all = [slots[e["index"]] for e in entries if e["index"] in slots]
                    pl_id, added_now = sync_playlist_tracks(playlist_name, profile_id, ordered_all)
                    with self._lock:
                        job["playlist_id"] = pl_id
                        job["added_to_playlist"] = int(job.get("added_to_playlist") or 0) + added_now
                    self._persist_job(job)

                with self._lock:
                    if job["status"] != "cancelled":
                        job["status"] = "completed" if job["failed_count"] == 0 else "completed_with_errors"
                        job["progress_percent"] = 100.0
                    self._procs.pop(job_id, None)
                self._persist_job(job)
                if self._on_complete:
                    self._on_complete(job)
                return

            # Fallback monolithic run if flat-playlist metadata probe failed
            if archive_file is not None:
                skipped_existing = preflight_skip_existing_entries(yt_dlp_bin, url, base_folder, archive_file)
                if skipped_existing > 0:
                    with self._lock:
                        job["skipped_existing"] = skipped_existing
                        job["skipped_count"] += skipped_existing
                        tail.append(f"[preflight] Skipped {skipped_existing} existing track(s) in library")
                        job["log_tail"] = list(tail)
                    self._persist_job(job)

            titles_by_idx = self._fetch_playlist_titles(yt_dlp_bin, url)
            current_idx = ""
            pending_recoveries: list[tuple[str, str, str, str]] = []
            last_persist = time.monotonic()

            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            with self._lock:
                self._procs[job_id] = proc

            if proc.stdout:
                for raw in proc.stdout:
                    line = raw.strip()
                    if not line:
                        continue
                    tail.append(line)
                    dirty_important = False
                    with self._lock:
                        job = self._jobs[job_id]
                        job["log_tail"] = list(tail)
                        m_prog = PROGRESS_RE.search(line)
                        if m_prog:
                            job["progress_percent"] = float(m_prog.group(1))
                        m_dest = DEST_RE.search(line)
                        if m_dest:
                            job["current_item"] = Path(m_dest.group(1)).name
                        m_item = PLAYLIST_ITEM_RE.search(line)
                        if m_item:
                            idx_s, total_s = m_item.group(1), m_item.group(2)
                            current_idx = idx_s
                            t = titles_by_idx.get(idx_s)
                            job["current_item"] = f"Item {idx_s} of {total_s} — {t}" if t else f"Item {idx_s} of {total_s}"
                        if "has already been recorded in the archive" in line:
                            job["skipped_count"] += 1
                            dirty_important = True
                        elif "[ExtractAudio] Destination:" in line or "[ExtractAudio] Not converting audio" in line or "[Merger] Merging formats into" in line:
                            job["downloaded_count"] += 1
                            dirty_important = True
                        stripped = line.lstrip()
                        if stripped.startswith("ERROR:"):
                            err_msg = stripped[6:].strip()
                            if "Video unavailable" in err_msg:
                                m_id = YT_ERR_ID_RE.search(err_msg)
                                vid = m_id.group(1) if m_id else ""
                                t_title = titles_by_idx.get(current_idx, "")
                                pending_recoveries.append((current_idx, vid, t_title, err_msg))
                            else:
                                job["failed_count"] += 1
                                job["failure_category"] = _classify_failure(err_msg)
                                fail_entry = f"{job.get('current_item', 'Unknown')} — {err_msg}"
                                job.setdefault("failed_items", []).append(fail_entry)
                                with open(failed_log, "a", encoding="utf-8") as fl:
                                    fl.write(fail_entry + "\n")
                                dirty_important = True
                    now_m = time.monotonic()
                    if dirty_important or (now_m - last_persist) >= 3.0:
                        self._persist_job(job)
                        last_persist = now_m

            rc = proc.wait()

            if pending_recoveries and self._jobs[job_id]["status"] != "cancelled":
                for idx_s, vid, t_title, err_msg in pending_recoveries:
                    if self._jobs[job_id]["status"] == "cancelled":
                        break
                    label = t_title or vid or f"Item {idx_s}"
                    with self._lock:
                        self._jobs[job_id]["current_item"] = f"Recovering: {label}"
                    ok = self._run_recovery(job_id, cmd, base_folder, idx_s, vid, t_title)
                    with self._lock:
                        job = self._jobs[job_id]
                        if ok:
                            job["downloaded_count"] += 1
                            tail.append(f"[recover] Recovered: {label}")
                            job["log_tail"] = list(tail)
                        else:
                            job["failed_count"] += 1
                            job["failure_category"] = _classify_failure(err_msg)
                            fail_entry = f"{label} — {err_msg}"
                            job.setdefault("failed_items", []).append(fail_entry)
                            with open(failed_log, "a", encoding="utf-8") as fl:
                                fl.write(fail_entry + "\n")
                    self._persist_job(job)

            with self._lock:
                job = self._jobs[job_id]
                if job["status"] != "cancelled":
                    job["status"] = "completed" if (rc == 0 and job["failed_count"] == 0) else "completed_with_errors"
                    job["progress_percent"] = 100.0
                    if rc != 0 and not job.get("failure_category") and job["failed_count"] > 0:
                        job["failure_category"] = "unknown"
                self._procs.pop(job_id, None)
            self._persist_job(job)

            if self._on_complete:
                self._on_complete(job)
        except Exception as exc:
            with self._lock:
                job = self._jobs[job_id]
                job["status"] = "failed"
                job["current_item"] = str(exc)
                job["failure_category"] = _classify_failure(str(exc))
                self._procs.pop(job_id, None)
            self._persist_job(job)
        finally:
            self._semaphore.release()

    def cancel_job(self, job_id: str) -> bool:
        with self._lock:
            proc = self._procs.get(job_id)
            job = self._jobs.get(job_id)
            if not job:
                return False
            job["status"] = "cancelled"
            job["failure_category"] = "cancelled"
            if proc and proc.poll() is None:
                proc.terminate()
        self._persist_job(job)
        return True
