"""Thin compatibility shim re-exporting the modular ytdlp_worker service."""

from backend.services.ytdlp_worker import (
    DownloadManager,
    cleanup_broken_downloads,
    get_downloader_status,
)

__all__ = [
    "DownloadManager",
    "cleanup_broken_downloads",
    "get_downloader_status",
]
