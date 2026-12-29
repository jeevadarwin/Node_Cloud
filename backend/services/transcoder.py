import atexit
import shutil
import subprocess
import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

import backend.core.config as cfg_mod
from backend.core.config import (
    MAX_CONCURRENT_TRANSCODES,
    TRANSCODE_CACHE_DIR,
    TRANSCODE_IDLE_TIMEOUT_SEC,
    find_ffmpeg,
)

QUALITY_PROFILES = {
    "1080p": {"height": 1080, "bitrate": "4500k", "maxrate": "4950k", "bufsize": "9000k"},
    "720p": {"height": 720, "bitrate": "2500k", "maxrate": "2750k", "bufsize": "5000k"},
    "480p": {"height": 480, "bitrate": "1100k", "maxrate": "1250k", "bufsize": "2200k"},
}


class TranscodeBusyError(Exception):
    def __init__(self, active: int, limit: int):
        self.active = active
        self.limit = limit
        super().__init__(f"Transcode slots full ({active}/{limit})")


@dataclass
class TranscodeSession:
    session_id: str
    video_id: int
    device_key: str
    quality: str
    session_dir: Path
    playlist_name: str
    process: Optional[subprocess.Popen] = None
    created_at: float = field(default_factory=time.time)
    last_access_at: float = field(default_factory=time.time)


class TranscodeManager:
    def __init__(
        self,
        cache_dir: Optional[Path] = None,
        max_concurrent: int = MAX_CONCURRENT_TRANSCODES,
        idle_timeout_sec: int = TRANSCODE_IDLE_TIMEOUT_SEC,
    ):
        self._explicit_cache_dir = cache_dir
        self.max_concurrent = max(1, min(2, int(max_concurrent)))
        self.idle_timeout_sec = max(15, int(idle_timeout_sec))
        self._lock = threading.Lock()
        self._sessions: dict[str, TranscodeSession] = {}
        self._amf_supported: Optional[bool] = None
        self._reaper_started = False

    @property
    def cache_dir(self) -> Path:
        if self._explicit_cache_dir is not None:
            return self._explicit_cache_dir
        return cfg_mod.get_cache_transcode_dir()

    def start_reaper(self) -> None:
        with self._lock:
            if self._reaper_started:
                return
            self._reaper_started = True

        def _loop() -> None:
            while True:
                time.sleep(15)
                try:
                    self.reap_idle_sessions()
                except Exception:
                    pass

        threading.Thread(target=_loop, daemon=True, name="TranscodeIdleReaper").start()

    def purge_all_cache(self) -> None:
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        for child in list(self.cache_dir.iterdir()):
            try:
                if child.is_dir():
                    shutil.rmtree(child, ignore_errors=True)
                else:
                    child.unlink(missing_ok=True)
            except OSError:
                pass

    def _probe_h264_amf(self, ffmpeg_bin: str) -> bool:
        if self._amf_supported is not None:
            return self._amf_supported
        try:
            res = subprocess.run(
                [
                    ffmpeg_bin,
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=c=black:s=64x64:d=0.1",
                    "-c:v",
                    "h264_amf",
                    "-f",
                    "null",
                    "-",
                ],
                capture_output=True,
                timeout=6,
            )
            self._amf_supported = res.returncode == 0
        except Exception:
            self._amf_supported = False
        return self._amf_supported

    def _terminate_session(self, sess: TranscodeSession) -> None:
        proc = sess.process
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=3)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        try:
            shutil.rmtree(sess.session_dir, ignore_errors=True)
        except OSError:
            pass

    def reap_idle_sessions(self, now: Optional[float] = None) -> int:
        cur = now if now is not None else time.time()
        expired: list[TranscodeSession] = []
        with self._lock:
            for sid, sess in list(self._sessions.items()):
                if cur - sess.last_access_at >= self.idle_timeout_sec:
                    expired.append(self._sessions.pop(sid))
        for sess in expired:
            self._terminate_session(sess)
        return len(expired)

    def shutdown_all(self) -> None:
        with self._lock:
            all_sess = list(self._sessions.values())
            self._sessions.clear()
        for sess in all_sess:
            self._terminate_session(sess)
        self.purge_all_cache()

    def stop_session(self, session_id: str) -> bool:
        with self._lock:
            sess = self._sessions.pop(session_id, None)
        if sess is None:
            cand = self.cache_dir / session_id
            if cand.exists() and cand.is_dir():
                shutil.rmtree(cand, ignore_errors=True)
                return True
            return False
        self._terminate_session(sess)
        return True

    def get_session_file(self, session_id: str, filename: str) -> Optional[Path]:
        if not session_id or "/" in session_id or "\\" in session_id or ".." in session_id:
            return None
        if not filename or "/" in filename or "\\" in filename or ".." in filename:
            return None
        with self._lock:
            sess = self._sessions.get(session_id)
            if sess is not None:
                sess.last_access_at = time.time()
                base = sess.session_dir
            else:
                base = self.cache_dir / session_id
        target = (base / filename).resolve()
        if not target.is_relative_to(base.resolve()):
            return None
        return target if target.exists() and target.is_file() else None

    def _build_ffmpeg_command(
        self,
        ffmpeg_bin: str,
        source_path: Path,
        session_dir: Path,
        quality: str,
        start_sec: float,
        source_height: int,
    ) -> tuple[list[str], str]:
        use_amf = self._probe_h264_amf(ffmpeg_bin)
        vcodec_args = (
            ["-c:v", "h264_amf", "-quality", "speed"]
            if use_amf
            else ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-pix_fmt", "yuv420p"]
        )
        cmd = [ffmpeg_bin, "-hide_banner", "-loglevel", "warning"]
        if start_sec > 0:
            cmd += ["-ss", f"{start_sec:.2f}"]
        cmd += ["-i", str(source_path)]

        if quality == "auto":
            src_h = source_height if source_height > 0 else 1080
            variants = [
                (name, prof)
                for name, prof in [("1080p", QUALITY_PROFILES["1080p"]), ("720p", QUALITY_PROFILES["720p"]), ("480p", QUALITY_PROFILES["480p"])]
                if prof["height"] <= max(480, src_h)
            ]
            if not variants:
                variants = [("480p", QUALITY_PROFILES["480p"])]

            var_map_parts: list[str] = []
            for idx, (_, prof) in enumerate(variants):
                h = prof["height"]
                cmd += [
                    "-map",
                    "0:v:0",
                    "-map",
                    "0:a:0?",
                    f"-c:v:{idx}",
                    *(["h264_amf"] if use_amf else ["libx264"]),
                    *([] if use_amf else ["-preset", "veryfast", "-crf", "23", "-pix_fmt", "yuv420p"]),
                    f"-vf:v:{idx}",
                    f"scale=-2:'min(ih,{h})'",
                    f"-b:v:{idx}",
                    prof["bitrate"],
                    f"-maxrate:v:{idx}",
                    prof["maxrate"],
                    f"-bufsize:v:{idx}",
                    prof["bufsize"],
                    f"-c:a:{idx}",
                    "aac",
                    f"-b:a:{idx}",
                    "128k",
                    f"-ac:a:{idx}",
                    "2",
                ]
                var_map_parts.append(f"v:{idx},a:{idx}")

            cmd += [
                "-f",
                "hls",
                "-hls_time",
                "4",
                "-hls_list_size",
                "0",
                "-hls_flags",
                "independent_segments",
                "-master_pl_name",
                "master.m3u8",
                "-var_stream_map",
                " ".join(var_map_parts),
                "-hls_segment_filename",
                str(session_dir / "v%v_seg_%05d.ts"),
                str(session_dir / "v%v_index.m3u8"),
            ]
            return cmd, "master.m3u8"

        prof = QUALITY_PROFILES.get(quality, QUALITY_PROFILES["720p"])
        h = prof["height"]
        cmd += [
            "-map",
            "0:v:0",
            "-map",
            "0:a:0?",
            *vcodec_args,
            "-vf",
            f"scale=-2:'min(ih,{h})'",
            "-b:v",
            prof["bitrate"],
            "-maxrate",
            prof["maxrate"],
            "-bufsize",
            prof["bufsize"],
            "-c:a",
            "aac",
            "-b:a",
            "128k",
            "-ac",
            "2",
            "-f",
            "hls",
            "-hls_time",
            "4",
            "-hls_list_size",
            "0",
            "-hls_flags",
            "independent_segments",
            "-hls_segment_filename",
            str(session_dir / "seg_%05d.ts"),
            str(session_dir / "index.m3u8"),
        ]
        return cmd, "index.m3u8"

    def start_session(
        self,
        video_id: int,
        source_path: Path,
        source_height: int = 1080,
        quality: str = "720p",
        start_sec: float = 0.0,
        device_key: str = "default",
    ) -> TranscodeSession:
        self.reap_idle_sessions()
        ffmpeg_bin = find_ffmpeg()
        if not ffmpeg_bin:
            raise RuntimeError("FFmpeg not found on server")

        norm_q = quality if quality in {"auto", "1080p", "720p", "480p"} else "720p"
        old_same_device: list[TranscodeSession] = []

        with self._lock:
            for sid, sess in list(self._sessions.items()):
                if sess.device_key == device_key:
                    old_same_device.append(self._sessions.pop(sid))

            if len(self._sessions) >= self.max_concurrent:
                # Restore popped same-device? No, if we didn't have a slot we raise busy.
                raise TranscodeBusyError(active=len(self._sessions), limit=self.max_concurrent)

            session_id = uuid.uuid4().hex[:16]
            session_dir = self.cache_dir / session_id
            session_dir.mkdir(parents=True, exist_ok=True)
            cmd, playlist_name = self._build_ffmpeg_command(
                ffmpeg_bin, source_path, session_dir, norm_q, max(0.0, start_sec), source_height
            )
            sess = TranscodeSession(
                session_id=session_id,
                video_id=video_id,
                device_key=device_key,
                quality=norm_q,
                session_dir=session_dir,
                playlist_name=playlist_name,
            )
            self._sessions[session_id] = sess

        for old in old_same_device:
            self._terminate_session(old)

        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            sess.process = proc
        except Exception:
            self.stop_session(sess.session_id)
            raise

        playlist_path = sess.session_dir / sess.playlist_name
        deadline = time.time() + 8.0
        while time.time() < deadline:
            if playlist_path.exists() and playlist_path.stat().st_size > 0:
                sess.last_access_at = time.time()
                return sess
            if proc.poll() is not None:
                err = ""
                try:
                    if proc.stderr:
                        err = proc.stderr.read().decode("utf-8", errors="ignore")[-400:]
                except Exception:
                    pass
                self.stop_session(sess.session_id)
                raise RuntimeError(f"FFmpeg exited early ({proc.returncode}): {err}")
            time.sleep(0.15)

        return sess


transcode_manager = TranscodeManager()
atexit.register(transcode_manager.shutdown_all)
