import os
import re
import shutil
import subprocess
import threading
import urllib.request
import uuid
from collections import deque
from pathlib import Path
from typing import Callable, Optional
from urllib.parse import parse_qs, urlencode, urlparse, urlunparse

PROGRESS_RE = re.compile(r"\[download\]\s+(\d+(?:\.\d+)?)%")
DEST_RE = re.compile(r"\[download\]\s+Destination:\s+(.+)")
PLAYLIST_ITEM_RE = re.compile(r"\[download\]\s+Downloading item\s+(\d+)\s+of\s+(\d+)")
YT_ERR_ID_RE = re.compile(r"\[youtube\]\s+([A-Za-z0-9_-]{6,15}):")
YTDLP_FRAG_RE = re.compile(r"\.f\d{2,4}\.[^.]+$", re.IGNORECASE)
YTDLP_PART_RE = re.compile(r"(\.part|\.ytdl|\.temp\.[^.]+|\.part-frag\d*)$", re.IGNORECASE)
MEDIA_EXTS = {".mp3", ".m4a", ".mp4", ".webm", ".flac", ".ogg", ".opus"}
SKIP_SCAN_DIRS = {"$recycle.bin", "system volume information"}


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
        "files": matched[:500],
        "errors": errors,
    }


class DownloadManager:
    def __init__(self, on_complete: Optional[Callable[[Optional[dict]], None]] = None):
        self._jobs: dict[str, dict] = {}
        self._procs: dict[str, subprocess.Popen] = {}
        self._lock = threading.Lock()
        self._on_complete = on_complete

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
    ) -> str:
        yt_dlp_bin = _find_yt_dlp()
        if not yt_dlp_bin:
            raise RuntimeError("yt-dlp is not installed. Run: winget install yt-dlp.yt-dlp")

        ffmpeg_bin = _find_ffmpeg()
        if not ffmpeg_bin:
            raise RuntimeError("ffmpeg is not installed or not found. Run: winget install Gyan.FFmpeg")

        clean_url = _normalize_youtube_url(url)
        job_id = uuid.uuid4().hex[:10]
        default_dir = "Videos" if mode == "video_only" else "Music"
        base_folder = drive_root / subfolder.strip() if subfolder.strip() else drive_root / default_dir
        base_folder.mkdir(parents=True, exist_ok=True)

        archive_file = base_folder / "downloaded.txt"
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
                "-f", "bestaudio[ext=m4a]/bestaudio/best",
                "-x",
                "--audio-format", "m4a",
                "--parse-metadata", "title:%(title)s",
            ])
        else:
            cmd.extend([
                "-f", "bestvideo[height<=1080][vcodec^=avc][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080][format_id!=616]+bestaudio/best",
                "--merge-output-format", "mp4",
                "--postprocessor-args", "ffmpeg:-movflags +faststart",
            ])

        cmd.append(clean_url)

        job = {
            "job_id": job_id,
            "url": clean_url,
            "drive": drive_name,
            "mode": mode,
            "status": "running",
            "progress_percent": 0.0,
            "current_item": "Starting...",
            "downloaded_count": 0,
            "skipped_count": 0,
            "failed_count": 0,
            "failed_items": [],
            "log_tail": [],
            "output_folder": str(base_folder),
        }

        with self._lock:
            self._jobs[job_id] = job

        threading.Thread(
            target=self._run_job,
            args=(job_id, cmd, failed_log, yt_dlp_bin, base_folder),
            daemon=True,
        ).start()
        return job_id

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

    def _run_job(self, job_id: str, cmd: list[str], failed_log: Path, yt_dlp_bin: str, base_folder: Path) -> None:
        tail: deque[str] = deque(maxlen=40)
        url = cmd[-1]
        titles_by_idx = self._fetch_playlist_titles(yt_dlp_bin, url)
        current_idx = ""
        pending_recoveries: list[tuple[str, str, str, str]] = []
        try:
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
                        elif "[ExtractAudio] Destination:" in line or "[ExtractAudio] Not converting audio" in line or "[Merger] Merging formats into" in line:
                            job["downloaded_count"] += 1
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
                                fail_entry = f"{job.get('current_item', 'Unknown')} — {err_msg}"
                                job.setdefault("failed_items", []).append(fail_entry)
                                with open(failed_log, "a", encoding="utf-8") as fl:
                                    fl.write(fail_entry + "\n")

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
                            fail_entry = f"{label} — {err_msg}"
                            job.setdefault("failed_items", []).append(fail_entry)
                            with open(failed_log, "a", encoding="utf-8") as fl:
                                fl.write(fail_entry + "\n")

            with self._lock:
                job = self._jobs[job_id]
                if job["status"] != "cancelled":
                    job["status"] = "completed" if (rc == 0 and job["failed_count"] == 0) else "completed_with_errors"
                    job["progress_percent"] = 100.0
                self._procs.pop(job_id, None)

            if self._on_complete:
                self._on_complete(job)
        except Exception as exc:
            with self._lock:
                job = self._jobs[job_id]
                job["status"] = "failed"
                job["current_item"] = str(exc)
                self._procs.pop(job_id, None)

    def cancel_job(self, job_id: str) -> bool:
        with self._lock:
            proc = self._procs.get(job_id)
            job = self._jobs.get(job_id)
            if not job:
                return False
            job["status"] = "cancelled"
            if proc and proc.poll() is None:
                proc.terminate()
            return True
