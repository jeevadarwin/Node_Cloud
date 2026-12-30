import asyncio
import email.utils
import hashlib
import subprocess
from pathlib import Path
from typing import AsyncIterator, Optional

from fastapi import HTTPException, Request
from fastapi.responses import StreamingResponse

from backend.core.config import find_ffmpeg

STREAM_CHUNK_SIZE = 256 * 1024  # 256 KB read chunks for low overhead on LAN/relays
AUDIO_SAVER_BITRATE = "128k"
_AUDIO_TRANSCODE_EXTS = {".flac", ".wav", ".aiff", ".aif", ".alac", ".ape", ".wv", ".dsf", ".dff"}


def _parse_range_header(range_header: str, total_size: int) -> tuple[int, int]:
    """Parse an HTTP Range: bytes=... header against total_size."""
    spec = range_header.strip()
    if not spec.lower().startswith("bytes="):
        raise ValueError("Unsupported range unit")
    byte_range = spec[6:].strip()
    if "," in byte_range:
        byte_range = byte_range.split(",", 1)[0].strip()
    if "-" not in byte_range:
        raise ValueError("Malformed range header")
    start_str, end_str = byte_range.split("-", 1)
    start_str = start_str.strip()
    end_str = end_str.strip()
    if not start_str and not end_str:
        raise ValueError("Empty range")
    if not start_str:
        suffix = int(end_str)
        if suffix <= 0:
            raise ValueError("Invalid suffix length")
        start = max(0, total_size - suffix)
        end = total_size - 1
    else:
        start = int(start_str)
        end = int(end_str) if end_str else total_size - 1
    if start < 0 or end < start or start >= total_size:
        raise ValueError("Range out of bounds")
    end = min(end, total_size - 1)
    return start, end


def _read_chunk_sync(target: Path, offset: int, size: int) -> bytes:
    with open(target, "rb") as fh:
        fh.seek(offset)
        return fh.read(size)


async def stream_file_range(
    request: Request,
    target: Path,
    media_type: str,
    *,
    chunk_size: int = STREAM_CHUNK_SIZE,
) -> StreamingResponse:
    """Serve a file with HTTP 206 Partial Content support and async 256 KB chunk reads."""
    stat = await asyncio.to_thread(target.stat)
    total_size = int(stat.st_size)
    etag_src = f"{stat.st_mtime_ns}:{total_size}".encode("ascii")
    etag = f'"{hashlib.sha1(etag_src).hexdigest()}"'
    last_mod = email.utils.formatdate(stat.st_mtime, usegmt=True)

    base_headers = {
        "Accept-Ranges": "bytes",
        "ETag": etag,
        "Last-Modified": last_mod,
    }

    if total_size == 0:
        return StreamingResponse(
            iter(()),
            status_code=200,
            media_type=media_type,
            headers={**base_headers, "Content-Length": "0"},
        )

    range_hdr = (request.headers.get("range") or "").strip()
    status_code = 200
    start = 0
    end = total_size - 1

    if range_hdr:
        try:
            start, end = _parse_range_header(range_hdr, total_size)
            status_code = 206
        except ValueError:
            raise HTTPException(
                status_code=416,
                detail="Requested range not satisfiable",
                headers={"Content-Range": f"bytes */{total_size}"},
            )

    content_length = (end - start) + 1
    headers = {
        **base_headers,
        "Content-Length": str(content_length),
    }
    if status_code == 206:
        headers["Content-Range"] = f"bytes {start}-{end}/{total_size}"

    async def body_iter() -> AsyncIterator[bytes]:
        if request.method.upper() == "HEAD":
            return
        pos = start
        remaining = content_length
        while remaining > 0:
            to_read = min(chunk_size, remaining)
            data = await asyncio.to_thread(_read_chunk_sync, target, pos, to_read)
            if not data:
                break
            pos += len(data)
            remaining -= len(data)
            yield data

    return StreamingResponse(
        body_iter(),
        status_code=status_code,
        media_type=media_type,
        headers=headers,
    )


def should_transcode_audio_saver(target: Path, file_size: int) -> bool:
    """Return True for lossless or high-bitrate (>12 MB) audio files in saver mode."""
    ext = target.suffix.lower()
    if ext in _AUDIO_TRANSCODE_EXTS:
        return True
    return file_size > 12 * 1024 * 1024


def stream_audio_saver(
    target: Path,
    *,
    bitrate: str = AUDIO_SAVER_BITRATE,
    codec: str = "mp3",
) -> Optional[StreamingResponse]:
    """Transcode audio on-the-fly to a mobile-friendly bitrate; returns None if FFmpeg is missing."""
    ffmpeg_bin = find_ffmpeg()
    if not ffmpeg_bin:
        return None

    clean_bitrate = bitrate if bitrate in {"96k", "128k", "160k", "192k"} else AUDIO_SAVER_BITRATE
    if codec == "opus":
        codec_args = ["-c:a", "libopus", "-b:a", clean_bitrate, "-f", "ogg"]
        media_type = "audio/ogg"
    elif codec == "aac":
        codec_args = ["-c:a", "aac", "-b:a", clean_bitrate, "-f", "adts"]
        media_type = "audio/aac"
    else:
        codec_args = ["-c:a", "libmp3lame", "-b:a", clean_bitrate, "-f", "mp3"]
        media_type = "audio/mpeg"

    proc = subprocess.Popen(
        [
            ffmpeg_bin,
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(target),
            "-vn",
            "-map",
            "0:a:0",
            *codec_args,
            "pipe:1",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )

    async def iter_transcoded() -> AsyncIterator[bytes]:
        try:
            assert proc.stdout is not None
            while True:
                chunk = await asyncio.to_thread(proc.stdout.read, 65536)
                if not chunk:
                    break
                yield chunk
        finally:
            if proc.poll() is None:
                proc.kill()

    return StreamingResponse(
        iter_transcoded(),
        status_code=200,
        media_type=media_type,
        headers={"X-Audio-Quality": f"saver-{clean_bitrate}"},
    )
