# Node Cloud — Personal Offline Media & File Server

An offline-first personal cloud server powered by **FastAPI + Uvicorn + SQLite** for Windows/PC and a **Flutter** client for Android and Web. Built to turn a laptop and external HDDs into a private, hotspot-friendly hub for files, photos, music, videos, e-books, and notes.

## Built-in Tailcat Online Access

The server sidecar and Android forwarder are built from the same pinned upstream
Tailcat module (`github.com/tailscale/tailcat v0.8.0`) in `native/tailcat/go.mod`.
The server advertises only the Node Cloud TCP port. Android uses a bundled
Go C-shared library to open a loopback listener; requests continue through the
existing per-device token and ECDSA request-signing checks.

Developer build prerequisites are Go 1.27.5 (or a Go toolchain that can select
it automatically) and, for Android, Android NDK 28 or newer. Set
`ANDROID_NDK_HOME` if the NDK is not under `%LOCALAPPDATA%\Android\Sdk\ndk`.
From the project root, run:

```powershell
./native/tailcat/build.ps1
```

The script runs the Go tests, builds `data/bin/tailcat-sidecar.exe`, and builds
arm64-v8a and x86_64 Android shared libraries into the app's `jniLibs` tree.
The native artifacts are generated outputs and should not be committed. For a
desktop Linux or macOS sidecar, use `-DesktopOS linux` or `-DesktopOS darwin`.
Tailcat addresses and key material are bearer secrets; the server stores them
in the protected secret store and the phone stores its paired address in
Flutter Secure Storage.

> [!IMPORTANT]
> **Network Binding & Firewall Guidance:** Use `localhost_only` (`127.0.0.1`) with an outbound HTTPS tunnel when on shared or untrusted Wi-Fi. When using `trusted_lan` (`0.0.0.0`) on a private home network or mobile hotspot, enable **HTTPS / TLS** in the Admin Dashboard, keep your Windows Firewall profile on **Private**, and never expose port `8000` directly to public Wi-Fi or the open internet without TLS.

---

## Features

- **Multi-Drive Storage Management (`E:/`, `F:/`, local folders):** Live free/used capacity per drive, offline drive detection, folder browsing, upload overwrite conflict checks (`409 Conflict`), atomic move/rename DB re-indexing, and a **30-day Recycle Bin** (`.nodecloud_trash`) with one-click restore.
- **Immich-Style Photo & Video Gallery:** Date-grouped timeline, SHA-256 duplicate prevention, exact-hash duplicate review (`/api/duplicates`), EXIF timestamp & GPS extraction, SSD-cached 400px WebP thumbnails, and mobile camera-roll sync.
- **YouTube Music-Style Audio/Video Player:** `mutagen` metadata & album art caching, `.lrc`/`.srt`/embedded lyrics, playlists, listening analytics (`Today` / `7 Days` / `All Time`), Songs on Repeat, and redundant SSD/HDD play-log backup.
- **Jellyfin/Netflix-Style Video Streaming:** HTTP `206 Partial Content` Byte-Range seeking, `ffprobe` metadata, `ffmpeg` thumbnails & optional live remux/transcode (`?transcode=1`), `.srt` → `.vtt` subtitles, and resume timestamps.
- **Built-in YouTube / YT Music Downloader:** `yt-dlp` + `ffmpeg` + `deno`/`node` background queue, `.m4a` extraction, `+faststart` MP4 merging, automatic unavailable-track recovery, and leftover temp-file cleanup.
- **Books & Reading Library (`.pdf`, `.epub`, `.txt`, `.md`):** Incremental chapter loading, PyMuPDF PDF page rendering + Table of Contents + page thumbnails, bookmarks, color-coded highlights/annotations, reading analytics, missing-book relinking, and cross-device reading progress sync.
- **Obsidian-Style Documents Vault:** Organize folders and read/edit `.md`, `.txt`, `.py`, `.pdf` (page-rendered via PyMuPDF), `.docx`, and `.pptx` directly inside the app.
- **PC Admin Dashboard (`127.0.0.1:8000/admin`) & QR Pairing:** Localhost-only drive picker, live rescan without restarting, offline SVG QR pairing, and per-device token revocation.

---

## Tech Stack

- **Backend:** Python 3.12, FastAPI, Uvicorn, SQLite (`data/user/media.db`), Mutagen, Pillow / pillow-heif, PyMuPDF, `qrcode`
- **External CLI Tools:** `ffmpeg` / `ffprobe`, `yt-dlp`, `deno` or `node`
- **Mobile & Web UI:** Flutter (`http`, `flutter_secure_storage`, `mobile_scanner`, `shared_preferences`, `file_picker`, `just_audio`, `audio_service`, `media_kit`, `cached_network_image`, `permission_handler`, `flutter_local_notifications`)

---

## Setup Instructions

### 1. Configure Drives (`data/user/config.json`)
Copy `config.example.json` to `data/user/config.json` and edit your storage paths (or add folders visually in the PC Admin Dashboard):

```powershell
New-Item -ItemType Directory -Force data\user | Out-Null
Copy-Item config.example.json data\user\config.json
```

Example `data/user/config.json`:
```json
{
  "host": "0.0.0.0",
  "port": 8000,
  "drives": {
    "Storage_Main": "./data/storage",
    "HDD_1": "E:/",
    "HDD_2": "F:/"
  },
  "skip_scan_dirs": [
    "$recycle.bin",
    "system volume information",
    "node_modules",
    "build",
    ".nodecloud_trash"
  ]
}
```
> If `data/user/config.json` is omitted, the server falls back to `./data/storage` on port `8000`.

### 2. Install Python Dependencies & System Tools (Windows 11)
```powershell
pip install -r requirements.txt
winget install Gyan.FFmpeg
winget install yt-dlp.yt-dlp
winget install DenoLand.Deno
```

### 3. Run the Server & Pair Your Phone
```powershell
python main.py
```
- **PC Admin Dashboard (Always Available):** Open `http://127.0.0.1:8001/admin` (or double-click [Open_Admin_UI.bat](Open_Admin_UI.bat)) on the host PC when Local HTTPS is enabled (default), or `http://127.0.0.1:8000/admin` when `tls_enabled` is disabled.
- **Browser Web UI (`GET /`):** Requires building the Flutter web bundle (`cd mobile_app && flutter build web --release`). Without that build, `GET /` returns `404` while `/admin` and all `/api/*` endpoints remain available.
- **Android Compatibility:** Works across all Android devices (Samsung, Google Pixel, Xiaomi, OnePlus, Vivo, iQOO, and stock Android) over HTTPS with certificate fingerprint pinning.

#### System Tray (Windows)
For a silent background icon in the Windows 11 notification area (no console window, built with zero extra third-party dependencies using Python's built-in `ctypes` + `winreg` so the project remains MIT-compatible):
- Double-click [Start_Node_Cloud_Tray.bat](Start_Node_Cloud_Tray.bat) (or run `pythonw tray.py`).
- **Left-click** the tray icon to open `http://127.0.0.1:8000/admin`.
- **Right-click** the tray icon to **Disconnect Server / Connect Server**, **Restart Server**, **Copy Server URL**, **Open Data Folder**, toggle **Start with Windows**, or **Quit Node Cloud**.
- **Pinning the Icon (Windows 11):** Open **Settings -> Personalization -> Taskbar -> Other system tray icons** (or drag the icon out of the `^` overflow flyout) and enable **Node Cloud** so status dots (green = running, gray = disconnected, amber = starting/error) stay visible.
- **Avoid Duplicate Instances:** If you previously registered the `LocalMediaServer` Scheduled Task, disable or remove it before enabling **Start with Windows** so two instances do not compete for port `8000`:
  ```powershell
  Disable-ScheduledTask -TaskName "LocalMediaServer"
  ```
- **PC Admin Dashboard (Localhost Only):** Double-click `Open_Admin_UI.bat` or open `http://127.0.0.1:8000/admin` on the host PC to:
  - Manage drives/folders with native folder browse and live rescan.
  - Select your laptop's active hotspot/LAN IP and generate a **Device Pairing QR Code** (per-device revocable token).
  - Revoke lost devices individually or rotate all tokens at once.
- **Allow Port 8000 on Private Networks Only (Admin PowerShell):**
  ```powershell
  New-NetFirewallRule -DisplayName "Node Cloud Port 8000" -Direction Inbound -Protocol TCP -LocalPort 8000 -Action Allow -Profile Private
  ```
- **Optional Auto-Start on Boot (Windows Task Scheduler):**
  ```powershell
  $Action = New-ScheduledTaskAction -Execute "pythonw.exe" -Argument "`"$(Get-Location)\tray.py`"" -WorkingDirectory "$(Get-Location)"
  $Trigger = New-ScheduledTaskTrigger -AtLogOn
  $Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName "LocalMediaServer" -Action $Action -Trigger $Trigger -Settings $Settings -RunLevel Highest
  ```

### 4. Build the Tailcat Native Binaries & Flutter Android APK / Web UI
Compiled native Tailcat binaries (`data/bin/tailcat-sidecar.exe` and Android `libtailcat_bridge.so` in `mobile_app/android/app/src/main/jniLibs/`) are gitignored; rebuild them from source with Go + Android NDK before packaging:
```powershell
powershell -ExecutionPolicy Bypass -File native/tailcat/build.ps1
```
Then build the Flutter client:
```powershell
cd mobile_app
flutter pub get
flutter build apk --release --target-platform android-arm64
# Optional Web UI bundle served by FastAPI at /:
flutter build web --release
```
Output APK: `mobile_app/build/app/outputs/flutter-apk/app-release.apk`.

---

## Security & Authentication

- **Hashed Secret Store & Per-Device Tokens (`data/user/server_secret.json` + `authorized_devices`):**
  - On startup, `backend/core/auth.py` stores only SHA-256 token hashes (`primary_token_hash` and `authorized_devices.token_hash`) alongside an HMAC `signing_secret` in `data/user/server_secret.json` (never stored in plaintext).
  - Pair each phone via `http://127.0.0.1:8000/admin` (**Scan Pairing QR** in the Node Cloud app) so each client gets its own revocable token stored in Android Keystore via `flutter_secure_storage`.
- **Header Auth & Short-Lived Signed URLs:**
  - All `/api/*` endpoints (except `GET /api/ping`) require `X-API-Key` / `Authorization: Bearer <token>` headers, or a short-lived path-scoped HMAC signature (`?exp=<unix_ts>&sig=<hmac>`) minted via `POST /api/auth/sign`.
  - Raw `?token=<key>` query-parameter authentication is completely disabled, and logging filters redact auth headers, `token=`, and `sig=` values across Python and Uvicorn logs.
- **Localhost-Only Admin Access:**
  - `GET /admin` and `/api/admin/*` strictly accept connections only from `127.0.0.1` / `::1` and return `403 Forbidden` to any remote IP.
- **Path Confinement:**
  - File browse, upload, rename, move, stream, and trash routes resolve paths with `Path.resolve()` and enforce `is_relative_to(drive_root)`.
- **Disable Auth on Private LAN (Optional):**
  - Set `SERVER_DISABLE_AUTH=1` before starting `main.py` to run unauthenticated on a trusted private network (not recommended on shared networks).

---

## License

MIT License — see [LICENSE](LICENSE).
