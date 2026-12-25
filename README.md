# Node Cloud — Personal Offline Media & File Server

An offline-first personal cloud server powered by **FastAPI + Uvicorn + SQLite** for Windows/PC and a **Flutter** client for Android and Web. Built to turn a laptop and external HDDs into a private, hotspot-friendly hub for files, photos, music, videos, audiobooks, and notes.

---

## Features

- **Multi-Drive Storage Management (`E:/`, `F:/`, local folders):** Live free/used capacity per drive, offline drive detection, folder browsing, upload progress tracking, rename, move, download, and delete.
- **Immich-Style Photo & Video Gallery:** Date-grouped timeline, SHA-256 duplicate prevention, EXIF timestamp & GPS extraction, SSD-cached 400px WebP thumbnails, and mobile camera-roll sync.
- **YouTube Music-Style Audio/Video Player:** `mutagen` metadata & album art caching, `.lrc`/`.srt`/embedded lyrics, playlists, listening analytics (`Today` / `7 Days` / `All Time`), Songs on Repeat, and redundant SSD/HDD play-log backup.
- **Jellyfin/Netflix-Style Video Streaming:** HTTP `206 Partial Content` Byte-Range seeking, `ffprobe` metadata, `ffmpeg` thumbnails & optional live remux/transcode (`?transcode=1`), `.srt` → `.vtt` subtitles, and resume timestamps.
- **Built-in YouTube / YT Music Downloader:** `yt-dlp` + `ffmpeg` + `deno`/`node` background queue, `.m4a` extraction, `+faststart` MP4 merging, automatic unavailable-track recovery, and leftover temp-file cleanup.
- **Audiblez Audiobook Generator (`Kokoro-82M`):** Converts `.epub`, `.pdf`, `.docx`, `.pptx`, `.md`, `.py`, and `.txt` into chapterized audiobooks with background CPU-safe conversion and playback resume.
- **Obsidian-Style Documents Vault:** Organize folders and read/edit `.md`, `.txt`, `.py`, `.pdf` (page-rendered via PyMuPDF), `.docx`, and `.pptx` directly inside the app.
- **Android Native Media Controls & LAN Auto-Discovery:** `audio_service` `BaseAudioHandler` lock-screen controls + automatic `/24` hotspot subnet discovery.

---

## Tech Stack

- **Backend:** Python 3.12, FastAPI, Uvicorn, SQLite (`media.db`), Mutagen, Pillow / pillow-heif, PyMuPDF, EbookLib, BeautifulSoup4, Audiblez
- **External CLI Tools:** `ffmpeg` / `ffprobe`, `yt-dlp`, `deno` or `node`, `eSpeak NG`
- **Mobile & Web UI:** Flutter (`http`, `shared_preferences`, `file_picker`, `just_audio`, `audio_service`, `media_kit`, `cached_network_image`, `permission_handler`, `flutter_local_notifications`)

---

## Setup Instructions

### 1. Configure Drives (`config.json`)
Copy `config.example.json` to `config.json` and edit your storage paths:

```powershell
Copy-Item config.example.json config.json
```

Example `config.json`:
```json
{
  "host": "0.0.0.0",
  "port": 8000,
  "drives": {
    "Storage_Main": "./storage",
    "HDD_1": "E:/",
    "HDD_2": "F:/"
  },
  "skip_scan_dirs": [
    "$recycle.bin",
    "system volume information",
    "node_modules",
    "build"
  ]
}
```
> If `config.json` is omitted, the server falls back to `./storage` on port `8000`.

### 2. Install Python Dependencies & System Tools (Windows 11)
```powershell
pip install -r requirements.txt
winget install Gyan.FFmpeg
winget install yt-dlp.yt-dlp
winget install DenoLand.Deno
winget install eSpeak-NG.eSpeak-NG
```

### 3. Run the Server
```powershell
python main.py
```
- **Local Web UI:** Open `http://localhost:8000`
- **Allow Port 8000 through Windows Firewall (Admin PowerShell):**
  ```powershell
  New-NetFirewallRule -DisplayName "Node Cloud Port 8000" -Direction Inbound -Protocol TCP -LocalPort 8000 -Action Allow -Profile Any
  ```
- **Optional Auto-Start on Boot (Windows Task Scheduler):**
  ```powershell
  $Action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$(Get-Location)\start_server.vbs`""
  $Trigger = New-ScheduledTaskTrigger -AtLogOn
  $Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName "LocalMediaServer" -Action $Action -Trigger $Trigger -Settings $Settings -RunLevel Highest
  ```

### 4. Build the Flutter Android APK / Web UI
```powershell
cd mobile_app
flutter pub get
flutter build apk --release
# Optional Web UI bundle served by FastAPI at /:
flutter build web --release
```
Output APK: `mobile_app/build/app/outputs/flutter-apk/app-release.apk`.

---

## Security & Authentication

- **API Token Auth (Enabled by Default):**
  - On first launch, `main.py` checks `SERVER_API_TOKEN` (env var) or `server_secret.json`. If neither exists, it generates a 32-byte URL-safe token (`secrets.token_urlsafe(32)`) and writes it to `server_secret.json` (gitignored).
  - Every `/api/*` endpoint (except lightweight `GET /api/ping`) requires the token via `X-API-Key`, `Authorization: Bearer <token>`, or `?token=<token>` (for streaming/image URLs).
  - Copy the token from `server_secret.json` into **Settings → Server & API Token** in the Android or Web client.
- **Path Confinement:** File browse, upload, rename, move, stream, and delete routes resolve paths with `Path.resolve()` and enforce `is_relative_to(drive_root)` to prevent directory traversal.
- **Trusted LAN Mode:** Designed for local Wi-Fi / mobile hotspot networks (plain HTTP). If you want to disable token auth on a private LAN, set `SERVER_DISABLE_AUTH=1` in your environment before launching `main.py` (not recommended on shared networks).

---

## License

MIT License — see [LICENSE](LICENSE).
