# Node Cloud

Private, local-first personal cloud and media server for your PC and Android phone — with zero cloud accounts, single-QR pairing, Local HTTPS security, and built-in Tailcat peer-to-peer remote access.

---

## 1. What Node Cloud Is

Node Cloud turns any desktop or laptop into a self-hosted hub for your photos, music, videos, e-books, documents, and folders:

- **Private Local-First Storage:** Your files, SQLite database, thumbnails, and backups stay strictly on your own drives — no third-party servers or subscriptions.
- **Shared Libraries, Isolated Profiles:** Share selected media libraries across the household while keeping personal playlists, playback history, reading progress, bookmarks, and private spaces separated per profile.
- **Single-QR Phone Pairing:** Scan one QR code in the Android app to configure your local server URL, certificate fingerprint, per-device credentials, and Tailcat remote address together.
- **Local HTTPS by Default:** Serves your local network over TLS with SHA-256 certificate pinning and ECDSA request signing.
- **Zero-Account Tailcat Remote Access:** Reach your PC from cellular data or anywhere in the world through encrypted peer-to-peer NAT traversal / global DERP relays, with no cloud sign-in or router port forwarding required.

---

## 2. Quick Start (Fastest Way Using GitHub Releases)

1. **Clone the repository and install Python dependencies:**
   ```bash
   git clone <your-repo-url>
   cd Server
   pip install -r requirements.txt
   ```
   *(Optional)* Install `ffmpeg` (for video previews, subtitles, and mobile audio compression) and `yt-dlp` (for the built-in downloader). On Windows:
   ```powershell
   winget install Gyan.FFmpeg yt-dlp.yt-dlp
   ```

2. **Add the prebuilt Tailcat sidecar (optional for remote access):**
   - Download `tailcat-sidecar.exe` (Windows) from the **GitHub Releases** page.
   - Place it in `data/bin/tailcat-sidecar.exe` (create the `data/bin/` folder if needed).

3. **Start Node Cloud on your PC:**
   - **Windows (Background Tray App):** Double-click [Start_Node_Cloud_Tray.bat](Start_Node_Cloud_Tray.bat) or run `pythonw tray.py`.
   - **Cross-Platform (Windows / Linux / macOS):**
     ```bash
     python main.py
     ```

4. **Open the Local Admin Dashboard:**
   - On Windows, double-click [Open_Admin_UI.bat](Open_Admin_UI.bat), or open `http://127.0.0.1:8001/admin` in your browser when Local HTTPS is enabled (`http://127.0.0.1:8000/admin` if TLS is disabled).
   - Enable **Online Access (Tailcat)** from the Admin Dashboard if you want remote access away from home.
   - On shared or public Wi-Fi, switch Network Mode to **Localhost Only (`127.0.0.1`)** and use Tailcat instead of opening LAN ports. On a private home Wi-Fi or mobile hotspot, allow TCP port `8000` on your **Private** firewall profile only.

5. **Install the Android App and Pair in One Scan:**
   - Download the slim `app-arm64-v8a-release.apk` from **GitHub Releases** and install it on your Android phone (compatible with Pixel, Samsung, OnePlus, Xiaomi, Vivo, iQOO, and stock Android).
   - Open the app -> tap **Scan Pairing QR** -> scan the QR code shown in the Admin Dashboard. Your phone automatically connects over Local HTTPS on Wi-Fi and fails over smoothly to Tailcat when you leave home.

---

## 3. Adding Drives and Profiles

Everything can be configured visually from `http://127.0.0.1:8001/admin` without editing JSON files:

- **Drives:** Click **Add Folder / Drive** in the Admin Dashboard to mount local folders or external drives (for example `./data/storage` or external USB storage paths) and trigger a live scan without restarting.
  *(If you prefer manual configuration, copy [config.example.json](config.example.json) to `data/user/config.json` before starting.)*
- **Profiles & Roles:** Create per-person profiles and generate per-device QR codes with either **Full Access** or **Read-Only** permissions from the Admin Dashboard.

---

## 4. Building From Source (For Developers)

**Prerequisites:** Python 3.12+, Go 1.27+, Android NDK 28+ (with `ANDROID_NDK_HOME` configured), and Flutter SDK (Dart `^3.13.7`).

- **Build the Tailcat desktop sidecar and Android native `.so` libraries:**
  ```powershell
  powershell -ExecutionPolicy Bypass -File native/tailcat/build.ps1
  ```
  *(Pass `-DesktopOS linux` or `-DesktopOS darwin` on Linux or macOS.)*

- **Build the split Android release APKs (creates slim per-ABI APKs):**
  ```bash
  cd mobile_app
  flutter pub get
  flutter build apk --release --split-per-abi
  ```

- **Build the optional Web UI bundle (served by FastAPI at `/`):**
  ```bash
  cd mobile_app
  flutter build web --release
  ```
  *(Without the web build, `GET /` returns `404` while `/admin` and all `/api/*` endpoints continue working.)*

- **Run all test suites:**
  ```bash
  # Go (Tailcat sidecar & DERP fallback)
  cd native/tailcat && go test -p 1 ./...

  # Backend (Python syntax + pytest)
  python -m compileall -q main.py tray.py books.py backend
  python -m pytest -q

  # Mobile app (Flutter analyzer + tests)
  cd mobile_app
  flutter analyze
  flutter test -j 1
  ```

---

## 5. Security and Privacy Overview

- **Local HTTPS with Certificate Pinning:** Generates a local TLS certificate automatically (`tls_enabled: true`) and pins its SHA-256 fingerprint inside the pairing payload.
- **Hardware-Backed Request Signing:** Each phone generates a device-bound ECDSA P-256 keypair inside Android Keystore and signs API requests and streaming uploads with nonce + timestamp replay protection.
- **Per-Device Revocable Tokens:** Every paired device gets its own hashed token in `authorized_devices`; lost phones can be revoked individually from `/admin` in one click.
- **Protected Secret Storage:** Server signing keys, tokens, and Tailcat keys are stored with owner-only file permissions and Windows DPAPI encryption where available, and redacted across logs.
- **End-to-End Encrypted Remote Transport:** Tailcat tunnels traffic directly between your phone and your PC over WireGuard encryption using ephemeral P2P UDP or stateless global DERP relays — no third-party accounts required.
- **Local Admin CSRF & Origin Isolation:** `/admin` and `/api/admin/*` strictly accept localhost requests with `Host`/`Origin` validation and CSRF session tokens.

---

## License

MIT License — see [LICENSE](LICENSE).
