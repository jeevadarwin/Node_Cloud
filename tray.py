import asyncio
import atexit
import ctypes
import json
import logging
import os
import sys
import threading
import time
import traceback
import webbrowser
from datetime import datetime
from pathlib import Path
from typing import Callable, Optional

PROJECT_ROOT = Path(__file__).resolve().parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

# Ensure Startup / shortcut launches resolve relative paths (data/) properly.
os.chdir(PROJECT_ROOT)

if sys.stdout is None:
    sys.stdout = open(os.devnull, "w", encoding="utf-8")
if sys.stderr is None:
    sys.stderr = open(os.devnull, "w", encoding="utf-8")

TRAY_BOOT_LOG_PATH = PROJECT_ROOT / "data" / "logs" / "tray_boot.log"


def _log_boot_error(context: str, exc: Optional[BaseException] = None) -> None:
    """Write timestamped boot/startup diagnostics to data/tray_boot.log."""
    try:
        TRAY_BOOT_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
        ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        tb = traceback.format_exc() if exc is not None else ""
        with open(TRAY_BOOT_LOG_PATH, "a", encoding="utf-8") as f:
            f.write(f"[{ts}] {context}\n")
            if tb and tb.strip() != "NoneType: None":
                f.write(tb)
                if not tb.endswith("\n"):
                    f.write("\n")
    except Exception:
        pass

try:
    from PIL import Image, ImageDraw

    from backend.core.auth import install_log_redaction
    from backend.core.config import (
        BASE_DIR,
        CONFIG_PATH,
        DATA_DIR,
        SERVER_LOG_PATH,
        TRAY_ICONS_DIR,
        set_live_tls_enabled,
        set_network_mode,
    )
    from backend.core.single_instance import (
        SERVER_MUTEX_NAME,
        TRAY_MUTEX_NAME,
        NamedMutex,
        is_port_in_use,
    )
    from backend.routers.admin import _detect_local_ipv4s
    from backend.services.audit import record_audit
except Exception as _boot_exc:
    _log_boot_error(f"Startup import failure in tray.py: {_boot_exc}", _boot_exc)
    raise

STARTUP_REG_PATH = r"Software\Microsoft\CurrentVersion\Run"
STARTUP_APPROVED_REG_PATH = r"Software\Microsoft\CurrentVersion\Explorer\StartupApproved\Run"
STARTUP_VALUE_NAME = "NodeCloud"

STATUS_DOT_COLORS = {
    "running": (74, 222, 128, 255),   # Green
    "stopped": (113, 113, 122, 255),  # Gray
    "amber": (245, 158, 11, 255),     # Starting / Error
}


def _configure_file_logging() -> None:
    """Attach a single UTF-8 FileHandler on the root logger without duplicating child handlers."""
    SERVER_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    target_path = os.path.abspath(str(SERVER_LOG_PATH.resolve()))
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s")

    root_logger = logging.getLogger("")
    root_logger.setLevel(logging.INFO)
    root_handlers = [
        h
        for h in root_logger.handlers
        if isinstance(h, logging.FileHandler)
        and os.path.abspath(getattr(h, "baseFilename", "")) == target_path
    ]
    if not root_handlers:
        fh = logging.FileHandler(target_path, encoding="utf-8")
        fh.setFormatter(fmt)
        root_logger.addHandler(fh)
    elif len(root_handlers) > 1:
        for extra in root_handlers[1:]:
            root_logger.removeHandler(extra)
            try:
                extra.close()
            except Exception:
                pass

    # Child loggers propagate to the root logger, so ensure none keep duplicate
    # FileHandlers targeting the same log file.
    for name in ("uvicorn", "uvicorn.error", "uvicorn.access", "fastapi", "nodecloud.tunnel"):
        logger = logging.getLogger(name)
        logger.setLevel(logging.INFO)
        logger.propagate = True
        for h in list(logger.handlers):
            if (
                isinstance(h, logging.FileHandler)
                and os.path.abspath(getattr(h, "baseFilename", "")) == target_path
            ):
                logger.removeHandler(h)
                try:
                    h.close()
                except Exception:
                    pass
    install_log_redaction()


def read_configured_host_port() -> tuple[str, int]:
    host = os.environ.get("SERVER_HOST", "").strip()
    port = int(os.environ.get("SERVER_PORT", "8000"))
    network_mode = os.environ.get("SERVER_NETWORK_MODE", "").strip().lower()
    cfg_path = CONFIG_PATH if CONFIG_PATH.exists() else (BASE_DIR / "config.json")
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            if not network_mode and isinstance(cfg.get("network_mode"), str):
                network_mode = cfg["network_mode"].strip().lower()
            if not host and isinstance(cfg.get("host"), str) and cfg["host"].strip():
                host = cfg["host"].strip()
            if cfg.get("port") is not None:
                port = int(cfg["port"])
        except Exception:
            pass
    if network_mode not in {"trusted_lan", "localhost_only"}:
        network_mode = "localhost_only" if host == "127.0.0.1" else "trusted_lan"
    if not host or host in {"0.0.0.0", "127.0.0.1"}:
        host = "127.0.0.1" if network_mode == "localhost_only" else "0.0.0.0"
    return host, port


def read_configured_tls_enabled() -> bool:
    tls_env = os.environ.get("SERVER_TLS_ENABLED", "").strip().lower()
    if tls_env:
        return tls_env in {"1", "true", "yes", "on"}
    import backend.core.config as cfg_mod

    cfg_path = cfg_mod.CONFIG_PATH if cfg_mod.CONFIG_PATH.exists() else (BASE_DIR / "config.json")
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            if "tls_enabled" in cfg:
                return bool(cfg.get("tls_enabled"))
        except Exception:
            pass
    return True


def generate_tray_icons(icon_dir: Path = TRAY_ICONS_DIR) -> dict[str, Path]:
    """Generate crisp multi-size RGBA .ico files for running, stopped, and amber states."""
    icon_dir.mkdir(parents=True, exist_ok=True)
    paths: dict[str, Path] = {}
    for state_key, dot_color in STATUS_DOT_COLORS.items():
        img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
        draw = ImageDraw.Draw(img)

        # Dark rounded square base
        draw.rounded_rectangle(
            (3, 3, 60, 60),
            radius=14,
            fill=(18, 20, 26, 255),
            outline=(58, 66, 82, 255),
            width=2,
        )

        # Monochrome Node Cloud emblem (cloud silhouette + node dot)
        cloud_color = (236, 242, 250, 255)
        draw.ellipse((15, 24, 33, 42), fill=cloud_color)
        draw.ellipse((23, 17, 43, 37), fill=cloud_color)
        draw.ellipse((34, 24, 49, 40), fill=cloud_color)
        draw.rounded_rectangle((20, 30, 45, 42), radius=5, fill=cloud_color)

        # Subtle node dot inside cloud
        draw.ellipse((29, 30, 35, 36), fill=(18, 20, 26, 255))

        # Status dot at bottom-right with dark halo ring
        draw.ellipse((41, 41, 61, 61), fill=(18, 20, 26, 255))
        draw.ellipse((44, 44, 58, 58), fill=dot_color)

        out_path = icon_dir / f"nodecloud_{state_key}.ico"
        img.save(
            out_path,
            format="ICO",
            sizes=[(16, 16), (32, 32), (48, 48), (64, 64)],
        )
        paths[state_key] = out_path
    return paths


def _build_startup_command() -> str:
    py_exe = Path(sys.executable)
    pyw = py_exe.with_name("pythonw.exe")
    script_path = Path(__file__).resolve()
    if pyw.exists() and pyw.is_file():
        return f'"{pyw}" "{script_path}"'
    bat_path = PROJECT_ROOT / "Start_Node_Cloud_Tray.bat"
    if bat_path.exists() and bat_path.is_file():
        return f'"{bat_path}"'
    return f'"{py_exe}" "{script_path}"'


def is_startup_enabled(value_name: str = STARTUP_VALUE_NAME) -> bool:
    if sys.platform != "win32":
        return True
    import winreg

    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, STARTUP_REG_PATH, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, value_name)
            return bool(str(val).strip())
    except FileNotFoundError:
        return False
    except OSError:
        return False


def set_startup_enabled(enabled: bool, value_name: str = STARTUP_VALUE_NAME) -> bool:
    if sys.platform != "win32":
        return True
    import winreg

    if enabled:
        cmd = _build_startup_command()
        with winreg.CreateKeyEx(
            winreg.HKEY_CURRENT_USER, STARTUP_REG_PATH, 0, winreg.KEY_SET_VALUE
        ) as key:
            winreg.SetValueEx(key, value_name, 0, winreg.REG_SZ, cmd)
        try:
            with winreg.OpenKey(
                winreg.HKEY_CURRENT_USER, STARTUP_APPROVED_REG_PATH, 0, winreg.KEY_SET_VALUE
            ) as approved_key:
                winreg.DeleteValue(approved_key, value_name)
        except FileNotFoundError:
            pass
        except OSError:
            pass
        return True

    try:
        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER, STARTUP_REG_PATH, 0, winreg.KEY_SET_VALUE
        ) as key:
            winreg.DeleteValue(key, value_name)
    except FileNotFoundError:
        pass
    return False


class ServerController:
    """Runs FastAPI + Uvicorn in a dedicated background thread with clean stop/start."""

    def __init__(
        self,
        on_state_change: Optional[Callable[[str, str, Optional[str]], None]] = None,
        mutex_name: str = SERVER_MUTEX_NAME,
        host_override: Optional[str] = None,
        port_override: Optional[int] = None,
    ) -> None:
        self._lock = threading.RLock()
        self._on_state_change = on_state_change
        self._mutex_name = mutex_name
        self._host_override = host_override
        self._port_override = port_override
        self._server_mutex: Optional[NamedMutex] = None
        self._thread: Optional[threading.Thread] = None
        self._server = None
        self._local_admin_server = None
        self._local_admin_port: Optional[int] = None
        self._state = "stopped"
        self._last_error = ""
        self._host, self._port = self._resolve_host_port()

    def _resolve_host_port(self) -> tuple[str, int]:
        host, port = read_configured_host_port()
        if self._host_override is not None:
            host = self._host_override
        if self._port_override is not None:
            port = int(self._port_override)
        return host, port

    @property
    def state(self) -> str:
        with self._lock:
            return self._state

    @property
    def last_error(self) -> str:
        with self._lock:
            return self._last_error

    @property
    def host(self) -> str:
        with self._lock:
            return self._host

    @property
    def port(self) -> int:
        with self._lock:
            return self._port

    @property
    def tls_enabled(self) -> bool:
        with self._lock:
            return getattr(self, "_tls_enabled", False)

    def lan_ip(self) -> str:
        try:
            ips = _detect_local_ipv4s()
            return ips[0] if ips else "127.0.0.1"
        except Exception:
            return "127.0.0.1"

    def _emit_state(self, state: str, error: str = "", toast: Optional[str] = None) -> None:
        with self._lock:
            self._state = state
            self._last_error = error
        if self._on_state_change is not None:
            try:
                self._on_state_change(state, error, toast)
            except Exception:
                pass

    def start(self, wait_timeout: float = 6.0) -> bool:
        with self._lock:
            if self._state in ("running", "starting") and self._thread and self._thread.is_alive():
                return True

            host, port = self._resolve_host_port()
            tls_enabled = read_configured_tls_enabled()
            self._host = host
            self._port = port
            self._tls_enabled = tls_enabled

            mutex = NamedMutex(self._mutex_name)
            if not mutex.acquire():
                msg = f"Port {port} busy (server already running)"
                self._emit_state("error", msg, msg)
                return True

            if is_port_in_use(port):
                mutex.release()
                msg = f"Port {port} busy"
                self._emit_state("error", msg, msg)
                return True

            self._server_mutex = mutex
            self._emit_state("starting", "", None)

        if sys.stdout is None:
            sys.stdout = open(os.devnull, "w", encoding="utf-8")
        if sys.stderr is None:
            sys.stderr = open(os.devnull, "w", encoding="utf-8")

        _configure_file_logging()
        import uvicorn
        from backend.app import app, install_windows_disconnect_noise_filter

        set_live_tls_enabled(tls_enabled)
        install_windows_disconnect_noise_filter()

        ready_event = threading.Event()
        startup_err: list[str] = []

        uvicorn_kwargs: dict = {
            "host": host,
            "port": port,
            "log_config": None,
            "access_log": True,
            "timeout_keep_alive": 45,
            "timeout_graceful_shutdown": 1,
        }
        if tls_enabled:
            import ssl
            import backend.core.config as cfg_mod
            from backend.core.tls import ensure_local_ca, ensure_tls_certificate

            tls_info = ensure_tls_certificate()
            uvicorn_kwargs["ssl_certfile"] = tls_info["cert_path"]
            uvicorn_kwargs["ssl_keyfile"] = tls_info["key_path"]
            if cfg_mod.MTLS_ENABLED:
                ca_info = ensure_local_ca()
                uvicorn_kwargs["ssl_ca_certs"] = ca_info["ca_cert_path"]
                uvicorn_kwargs["ssl_cert_reqs"] = ssl.CERT_OPTIONAL

        config = uvicorn.Config(app, **uvicorn_kwargs)
        server = uvicorn.Server(config)
        # Never install signal handlers from a non-main thread.
        server.install_signal_handlers = lambda: None  # type: ignore[method-assign]

        def _worker() -> None:
            loop = asyncio.new_event_loop()
            asyncio.set_event_loop(loop)
            install_windows_disconnect_noise_filter(loop)
            try:
                async def _serve_and_watch() -> None:
                    serve_task = loop.create_task(server.serve())
                    local_admin_server = None
                    local_admin_task = None
                    local_admin_port = port + 1
                    if tls_enabled and not is_port_in_use(local_admin_port):
                        local_admin_config = uvicorn.Config(
                            app,
                            host="127.0.0.1",
                            port=local_admin_port,
                            log_config=None,
                            access_log=True,
                            timeout_keep_alive=45,
                            timeout_graceful_shutdown=1,
                        )
                        local_admin_server = uvicorn.Server(local_admin_config)
                        local_admin_server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
                        with self._lock:
                            self._local_admin_server = local_admin_server
                            self._local_admin_port = local_admin_port
                        local_admin_task = loop.create_task(local_admin_server.serve())
                    elif tls_enabled:
                        logging.getLogger(__name__).warning(
                            "Local HTTP admin listener not started: port %s is busy",
                            local_admin_port,
                        )
                    while not server.started and not serve_task.done():
                        await asyncio.sleep(0.05)
                    if local_admin_server is not None and local_admin_task is not None:
                        while not local_admin_server.started and not local_admin_task.done() and not serve_task.done():
                            await asyncio.sleep(0.05)
                    if server.started:
                        scheme = "https" if tls_enabled else "http"
                        self._emit_state(
                            "running",
                            "",
                            f"Running at {scheme}://{self.lan_ip()}:{port}",
                        )
                        if local_admin_server is not None:
                            logging.getLogger(__name__).info(
                                "Local admin (HTTP, loopback only): http://127.0.0.1:%s/admin",
                                local_admin_port,
                            )
                        ready_event.set()
                    try:
                        await serve_task
                    finally:
                        if local_admin_server is not None:
                            local_admin_server.should_exit = True
                        if local_admin_task is not None:
                            try:
                                await local_admin_task
                            except Exception:
                                pass

                loop.run_until_complete(_serve_and_watch())
            except BaseException as exc:
                startup_err.append(str(exc))
            finally:
                try:
                    pending = asyncio.all_tasks(loop)
                    for task in pending:
                        task.cancel()
                    if pending:
                        loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
                except Exception:
                    pass
                try:
                    loop.close()
                except Exception:
                    pass

                ready_event.set()
                with self._lock:
                    if self._server is server:
                        self._server = None
                    self._local_admin_server = None
                    self._local_admin_port = None
                    if self._server_mutex is not None:
                        self._server_mutex.release()
                        self._server_mutex = None
                set_live_tls_enabled(None)
                if startup_err:
                    self._emit_state("error", startup_err[0], f"Server error: {startup_err[0]}")
                elif self.state != "stopped":
                    self._emit_state("stopped", "", "Server disconnected")

        with self._lock:
            self._server = server
            thread = threading.Thread(target=_worker, name="NodeCloudUvicorn", daemon=True)
            self._thread = thread
        thread.start()

        deadline = time.monotonic() + max(0.5, wait_timeout)
        while time.monotonic() < deadline:
            if ready_event.wait(timeout=0.1):
                break
            if not thread.is_alive():
                break

        return self.state == "running"

    def stop(self, timeout: float = 5.0) -> None:
        with self._lock:
            server = self._server
            local_admin_server = self._local_admin_server
            thread = self._thread
            ports_to_wait = [
                p
                for p in (self._port, self._local_admin_port)
                if isinstance(p, int) and p > 0
            ]
            if (
                server is None
                and local_admin_server is None
                and (thread is None or not thread.is_alive())
            ):
                if self._server_mutex is not None:
                    self._server_mutex.release()
                    self._server_mutex = None
                self._emit_state("stopped", "", None)
                return
            if server is not None:
                server.should_exit = True
            if local_admin_server is not None:
                local_admin_server.should_exit = True

        if thread is not None and thread.is_alive():
            half_wait = max(0.5, timeout * 0.6)
            thread.join(timeout=half_wait)
            if thread.is_alive():
                if server is not None:
                    server.force_exit = True
                if local_admin_server is not None:
                    local_admin_server.force_exit = True
                thread.join(timeout=max(0.5, timeout - half_wait))

        deadline = time.monotonic() + 1.5
        while time.monotonic() < deadline:
            if not any(is_port_in_use(p) for p in ports_to_wait):
                break
            time.sleep(0.05)

        with self._lock:
            self._server = None
            self._local_admin_server = None
            self._local_admin_port = None
            self._thread = None
            if self._server_mutex is not None:
                self._server_mutex.release()
                self._server_mutex = None
        set_live_tls_enabled(None)
        self._stop_tunnel_safe()
        self._emit_state("stopped", "", "Server disconnected")

    @staticmethod
    def _stop_tunnel_safe() -> None:
        try:
            from backend.services.tunnel import tunnel_manager

            tunnel_manager.stop()
        except Exception:
            pass

    def restart(self) -> bool:
        self.stop()
        return self.start()


if sys.platform == "win32":
    from ctypes import wintypes

    LRESULT = ctypes.c_ssize_t
    WPARAM = ctypes.c_size_t
    LPARAM = ctypes.c_ssize_t
    HGLOBAL = ctypes.c_void_p
    LPVOID = ctypes.c_void_p
    SIZE_T = ctypes.c_size_t

    WM_NULL = 0x0000
    WM_DESTROY = 0x0002
    WM_CLOSE = 0x0010
    WM_QUERYENDSESSION = 0x0011
    WM_ENDSESSION = 0x0016
    WM_LBUTTONUP = 0x0202
    WM_RBUTTONUP = 0x0205
    WM_APP = 0x8000
    WM_TRAYICON = WM_APP + 1
    WM_SERVER_STATE = WM_APP + 2

    NIM_ADD = 0x00000000
    NIM_MODIFY = 0x00000001
    NIM_DELETE = 0x00000002

    NIF_MESSAGE = 0x00000001
    NIF_ICON = 0x00000002
    NIF_TIP = 0x00000004
    NIF_INFO = 0x00000010

    NIIF_INFO = 0x00000001
    NIIF_NOSOUND = 0x00000010

    IMAGE_ICON = 1
    LR_LOADFROMFILE = 0x00000010
    LR_DEFAULTSIZE = 0x00000040

    WS_OVERLAPPED = 0x00000000

    MF_STRING = 0x00000000
    MF_GRAYED = 0x00000001
    MF_UNCHECKED = 0x00000000
    MF_CHECKED = 0x00000008
    MF_SEPARATOR = 0x00000800

    TPM_LEFTALIGN = 0x0000
    TPM_BOTTOMALIGN = 0x0020
    TPM_RIGHTBUTTON = 0x0002
    TPM_RETURNCMD = 0x0100

    CF_UNICODETEXT = 13
    GMEM_MOVEABLE = 0x0002

    WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wintypes.HWND, wintypes.UINT, WPARAM, LPARAM)

    class WNDCLASSEXW(ctypes.Structure):
        _fields_ = [
            ("cbSize", wintypes.UINT),
            ("style", wintypes.UINT),
            ("lpfnWndProc", WNDPROC),
            ("cbClsExtra", ctypes.c_int),
            ("cbWndExtra", ctypes.c_int),
            ("hInstance", wintypes.HINSTANCE),
            ("hIcon", wintypes.HICON),
            ("hCursor", wintypes.HANDLE),
            ("hbrBackground", wintypes.HBRUSH),
            ("lpszMenuName", wintypes.LPCWSTR),
            ("lpszClassName", wintypes.LPCWSTR),
            ("hIconSm", wintypes.HICON),
        ]

    class NOTIFYICONDATAW(ctypes.Structure):
        _fields_ = [
            ("cbSize", wintypes.DWORD),
            ("hWnd", wintypes.HWND),
            ("uID", wintypes.UINT),
            ("uFlags", wintypes.UINT),
            ("uCallbackMessage", wintypes.UINT),
            ("hIcon", wintypes.HICON),
            ("szTip", ctypes.c_wchar * 128),
            ("dwState", wintypes.DWORD),
            ("dwStateMask", wintypes.DWORD),
            ("szInfo", ctypes.c_wchar * 256),
            ("uTimeoutOrVersion", wintypes.UINT),
            ("szInfoTitle", ctypes.c_wchar * 64),
            ("dwInfoFlags", wintypes.DWORD),
            ("guidItem", ctypes.c_ubyte * 16),
            ("hBalloonIcon", wintypes.HICON),
        ]

    class POINT(ctypes.Structure):
        _fields_ = [("x", wintypes.LONG), ("y", wintypes.LONG)]

    class MSG(ctypes.Structure):
        _fields_ = [
            ("hwnd", wintypes.HWND),
            ("message", wintypes.UINT),
            ("wParam", WPARAM),
            ("lParam", LPARAM),
            ("time", wintypes.DWORD),
            ("pt", POINT),
            ("lPrivate", wintypes.DWORD),
        ]

    user32 = ctypes.WinDLL("user32", use_last_error=True)
    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)

    kernel32.GetModuleHandleW.argtypes = [wintypes.LPCWSTR]
    kernel32.GetModuleHandleW.restype = wintypes.HMODULE
    kernel32.GlobalAlloc.argtypes = [wintypes.UINT, SIZE_T]
    kernel32.GlobalAlloc.restype = HGLOBAL
    kernel32.GlobalLock.argtypes = [HGLOBAL]
    kernel32.GlobalLock.restype = LPVOID
    kernel32.GlobalUnlock.argtypes = [HGLOBAL]
    kernel32.GlobalUnlock.restype = wintypes.BOOL
    kernel32.GlobalFree.argtypes = [HGLOBAL]
    kernel32.GlobalFree.restype = HGLOBAL

    user32.DefWindowProcW.argtypes = [wintypes.HWND, wintypes.UINT, WPARAM, LPARAM]
    user32.DefWindowProcW.restype = LRESULT
    user32.RegisterClassExW.argtypes = [ctypes.POINTER(WNDCLASSEXW)]
    user32.RegisterClassExW.restype = wintypes.ATOM
    user32.CreateWindowExW.argtypes = [
        wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
        ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, LPVOID,
    ]
    user32.CreateWindowExW.restype = wintypes.HWND
    user32.LoadImageW.argtypes = [
        wintypes.HINSTANCE, wintypes.LPCWSTR, wintypes.UINT,
        ctypes.c_int, ctypes.c_int, wintypes.UINT,
    ]
    user32.LoadImageW.restype = wintypes.HANDLE
    user32.DestroyIcon.argtypes = [wintypes.HICON]
    user32.DestroyIcon.restype = wintypes.BOOL
    user32.RegisterWindowMessageW.argtypes = [wintypes.LPCWSTR]
    user32.RegisterWindowMessageW.restype = wintypes.UINT
    user32.CreatePopupMenu.argtypes = []
    user32.CreatePopupMenu.restype = wintypes.HMENU
    user32.AppendMenuW.argtypes = [wintypes.HMENU, wintypes.UINT, ctypes.c_size_t, wintypes.LPCWSTR]
    user32.AppendMenuW.restype = wintypes.BOOL
    user32.TrackPopupMenu.argtypes = [
        wintypes.HMENU, wintypes.UINT, ctypes.c_int, ctypes.c_int,
        ctypes.c_int, wintypes.HWND, LPVOID,
    ]
    user32.TrackPopupMenu.restype = ctypes.c_int
    user32.DestroyMenu.argtypes = [wintypes.HMENU]
    user32.DestroyMenu.restype = wintypes.BOOL
    user32.SetForegroundWindow.argtypes = [wintypes.HWND]
    user32.SetForegroundWindow.restype = wintypes.BOOL
    user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, WPARAM, LPARAM]
    user32.PostMessageW.restype = wintypes.BOOL
    user32.PostQuitMessage.argtypes = [ctypes.c_int]
    user32.PostQuitMessage.restype = None
    user32.GetMessageW.argtypes = [ctypes.POINTER(MSG), wintypes.HWND, wintypes.UINT, wintypes.UINT]
    user32.GetMessageW.restype = wintypes.BOOL
    user32.TranslateMessage.argtypes = [ctypes.POINTER(MSG)]
    user32.TranslateMessage.restype = wintypes.BOOL
    user32.DispatchMessageW.argtypes = [ctypes.POINTER(MSG)]
    user32.DispatchMessageW.restype = LRESULT
    user32.DestroyWindow.argtypes = [wintypes.HWND]
    user32.DestroyWindow.restype = wintypes.BOOL
    user32.GetCursorPos.argtypes = [ctypes.POINTER(POINT)]
    user32.GetCursorPos.restype = wintypes.BOOL
    user32.OpenClipboard.argtypes = [wintypes.HWND]
    user32.OpenClipboard.restype = wintypes.BOOL
    user32.EmptyClipboard.argtypes = []
    user32.EmptyClipboard.restype = wintypes.BOOL
    user32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
    user32.SetClipboardData.restype = wintypes.HANDLE
    user32.CloseClipboard.argtypes = []
    user32.CloseClipboard.restype = wintypes.BOOL

    shell32.Shell_NotifyIconW.argtypes = [wintypes.DWORD, ctypes.POINTER(NOTIFYICONDATAW)]
    shell32.Shell_NotifyIconW.restype = wintypes.BOOL

    gdi32.DeleteObject.argtypes = [wintypes.HANDLE]
    gdi32.DeleteObject.restype = wintypes.BOOL


def copy_text_to_clipboard(text: str, hwnd: Optional[int] = None) -> bool:
    if sys.platform != "win32":
        return True
    data = (text + "\0").encode("utf-16-le")
    if not user32.OpenClipboard(hwnd):
        return True
    try:
        user32.EmptyClipboard()
        hmem = kernel32.GlobalAlloc(GMEM_MOVEABLE, len(data))
        if not hmem:
            return True
        ptr = kernel32.GlobalLock(hmem)
        if not ptr:
            kernel32.GlobalFree(hmem)
            return True
        ctypes.memmove(ptr, data, len(data))
        kernel32.GlobalUnlock(hmem)
        if not user32.SetClipboardData(CF_UNICODETEXT, hmem):
            kernel32.GlobalFree(hmem)
            return True
        return True
    finally:
        user32.CloseClipboard()


class NodeCloudTrayApp:
    """Native Win32 system tray UI controlling Node Cloud's FastAPI/Uvicorn server."""

    CMD_ADMIN = 1001
    CMD_TOGGLE_SERVER = 1002
    CMD_RESTART = 1003
    CMD_COPY_URL = 1004
    CMD_OPEN_DATA = 1005
    CMD_NET_LAN = 1008
    CMD_NET_LOCAL = 1009
    CMD_TUNNEL_TOGGLE = 1010
    CMD_TOGGLE_STARTUP = 1006
    CMD_QUIT = 1007

    def __init__(self) -> None:
        self.icon_paths = generate_tray_icons()
        self.hicons: dict[str, int] = {}
        self._load_icons()

        self.hwnd: Optional[int] = None
        self._nid: Optional[NOTIFYICONDATAW] = None
        self._wndproc_ref: Optional[WNDPROC] = None
        self._taskbar_created_msg: int = user32.RegisterWindowMessageW("TaskbarCreated")
        self._pending_toast: Optional[str] = None
        self._toast_lock = threading.Lock()
        self._cleaned_up = False

        self.controller = ServerController(on_state_change=self._on_server_state_changed)

    def _load_icons(self) -> None:
        for key, path in self.icon_paths.items():
            h = user32.LoadImageW(None, str(path), IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE)
            if h:
                self.hicons[key] = int(h)

    def _destroy_icons(self) -> None:
        for h in self.hicons.values():
            if h:
                try:
                    user32.DestroyIcon(h)
                except Exception:
                    pass
        self.hicons.clear()

    def _on_server_state_changed(self, _state: str, _error: str, toast: Optional[str]) -> None:
        if toast:
            with self._toast_lock:
                self._pending_toast = toast
        if self.hwnd:
            user32.PostMessageW(self.hwnd, WM_SERVER_STATE, 0, 0)

    def _current_icon_handle(self) -> int:
        st = self.controller.state
        key = "running" if st == "running" else ("stopped" if st == "stopped" else "amber")
        return self.hicons.get(key) or next(iter(self.hicons.values()), 0)

    def _tooltip_text(self) -> str:
        st = self.controller.state
        host = self.controller.host
        ip = self.controller.lan_ip()
        port = self.controller.port
        loc = "Localhost Only" if host == "127.0.0.1" else f"{ip}:{port}"
        if st == "running":
            txt = f"Node Cloud — Running ({loc})"
        elif st == "starting":
            txt = f"Node Cloud — Starting ({loc})"
        elif st == "error":
            err = self.controller.last_error or f"Port {port} busy"
            txt = f"Node Cloud — Error: {err}"
        else:
            txt = "Node Cloud — Disconnected"
        return txt[:127]

    def _status_menu_label(self) -> str:
        st = self.controller.state
        host = self.controller.host
        ip = self.controller.lan_ip()
        port = self.controller.port
        if st == "running":
            return "Running — Localhost Only" if host == "127.0.0.1" else f"Running — {ip}:{port}"
        if st == "starting":
            return "Starting..."
        if st == "error":
            return f"Error: {self.controller.last_error or f'Port {port} busy'}"
        return "Disconnected"

    def _add_tray_icon(self) -> None:
        if not self.hwnd:
            return
        nid = NOTIFYICONDATAW()
        nid.cbSize = ctypes.sizeof(NOTIFYICONDATAW)
        nid.hWnd = self.hwnd
        nid.uID = 1
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP
        nid.uCallbackMessage = WM_TRAYICON
        nid.hIcon = self._current_icon_handle()
        nid.szTip = self._tooltip_text()
        self._nid = nid
        for attempt in range(31):
            if shell32.Shell_NotifyIconW(NIM_ADD, ctypes.byref(self._nid)):
                return
            if attempt < 30:
                time.sleep(1.0)
        _log_boot_error("Shell_NotifyIconW(NIM_ADD) failed after 30s taskbar-ready retries.")

    def _update_tray_icon(self, toast: Optional[str] = None) -> None:
        if not self.hwnd or self._nid is None:
            return
        nid = self._nid
        nid.cbSize = ctypes.sizeof(NOTIFYICONDATAW)
        nid.hWnd = self.hwnd
        nid.uID = 1
        nid.uCallbackMessage = WM_TRAYICON
        nid.hIcon = self._current_icon_handle()
        nid.szTip = self._tooltip_text()

        if toast:
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_INFO
            nid.szInfoTitle = "Node Cloud"[:63]
            nid.szInfo = toast[:255]
            nid.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND
        else:
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP
            nid.szInfoTitle = ""
            nid.szInfo = ""
            nid.dwInfoFlags = 0

        shell32.Shell_NotifyIconW(NIM_MODIFY, ctypes.byref(nid))

    def _show_context_menu(self) -> None:
        if not self.hwnd:
            return
        pt = POINT()
        user32.GetCursorPos(ctypes.byref(pt))
        user32.SetForegroundWindow(self.hwnd)

        hmenu = user32.CreatePopupMenu()
        if not hmenu:
            return
        try:
            st = self.controller.state
            user32.AppendMenuW(hmenu, MF_STRING | MF_GRAYED, 0, self._status_menu_label())
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_ADMIN, "Open Admin Dashboard")

            toggle_label = "Disconnect Server" if st in ("running", "starting") else "Connect Server"
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_TOGGLE_SERVER, toggle_label)
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_RESTART, "Restart Server")
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_COPY_URL, "Copy Server URL")
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_OPEN_DATA, "Open Data Folder")
            user32.AppendMenuW(hmenu, MF_SEPARATOR, 0, None)

            is_local = self.controller.host == "127.0.0.1"
            user32.AppendMenuW(
                hmenu,
                MF_STRING | (MF_UNCHECKED if is_local else MF_CHECKED),
                self.CMD_NET_LAN,
                "Network: Trusted LAN (0.0.0.0)",
            )
            user32.AppendMenuW(
                hmenu,
                MF_STRING | (MF_CHECKED if is_local else MF_UNCHECKED),
                self.CMD_NET_LOCAL,
                "Network: Localhost Only (127.0.0.1)",
            )
            user32.AppendMenuW(hmenu, MF_SEPARATOR, 0, None)

            tun = self._get_tunnel_status_safe()
            t_prov = str(tun.get("provider") or "none")
            t_run = bool(tun.get("running"))
            if t_prov in ("cloudflared", "rathole"):
                t_status_lbl = f"Remote Tunnel: {'On' if t_run else 'Off'} ({t_prov})"
                t_action_lbl = "Stop Remote Tunnel" if t_run else "Start Remote Tunnel"
                t_action_flags = MF_STRING
            elif t_prov == "custom":
                t_status_lbl = "Remote Tunnel: Custom Proxy"
                t_action_lbl = "Toggle Remote Tunnel"
                t_action_flags = MF_STRING | MF_GRAYED
            else:
                t_status_lbl = "Remote Tunnel: Off (Not configured)"
                t_action_lbl = "Start Remote Tunnel"
                t_action_flags = MF_STRING | MF_GRAYED
            user32.AppendMenuW(hmenu, MF_STRING | MF_GRAYED, 0, t_status_lbl)
            user32.AppendMenuW(hmenu, t_action_flags, self.CMD_TUNNEL_TOGGLE, t_action_lbl)
            user32.AppendMenuW(hmenu, MF_SEPARATOR, 0, None)

            startup_flags = MF_STRING | (MF_CHECKED if is_startup_enabled() else MF_UNCHECKED)
            user32.AppendMenuW(hmenu, startup_flags, self.CMD_TOGGLE_STARTUP, "Start with Windows")
            user32.AppendMenuW(hmenu, MF_SEPARATOR, 0, None)
            user32.AppendMenuW(hmenu, MF_STRING, self.CMD_QUIT, "Quit Node Cloud")

            cmd = user32.TrackPopupMenu(
                hmenu,
                TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD,
                pt.x,
                pt.y,
                0,
                self.hwnd,
                None,
            )
            user32.PostMessageW(self.hwnd, WM_NULL, 0, 0)
        finally:
            user32.DestroyMenu(hmenu)

        if cmd:
            self._handle_menu_command(cmd)

    def _handle_menu_command(self, cmd: int) -> None:
        if cmd == self.CMD_ADMIN:
            webbrowser.open_new_tab(self._admin_url())
        elif cmd == self.CMD_TOGGLE_SERVER:
            if self.controller.state in ("running", "starting"):
                threading.Thread(target=self.controller.stop, daemon=True).start()
            else:
                threading.Thread(target=self.controller.start, daemon=True).start()
        elif cmd == self.CMD_RESTART:
            threading.Thread(target=self.controller.restart, daemon=True).start()
        elif cmd == self.CMD_COPY_URL:
            url = f"{scheme}://{self.controller.lan_ip()}:{self.controller.port}"
            if copy_text_to_clipboard(url, self.hwnd):
                self._update_tray_icon(toast=f"Copied {url}")
        elif cmd == self.CMD_OPEN_DATA:
            DATA_DIR.mkdir(parents=True, exist_ok=True)
            os.startfile(str(DATA_DIR))
        elif cmd in (self.CMD_NET_LAN, self.CMD_NET_LOCAL):
            new_mode = "localhost_only" if cmd == self.CMD_NET_LOCAL else "trusted_lan"
            res = set_network_mode(new_mode, cfg_path=CONFIG_PATH)
            record_audit(
                "network_mode_changed",
                target=res["network_mode"],
                details=f"host={res['host']}",
                actor_name="Tray Controller",
                actor_ip="127.0.0.1",
            )
            self._update_tray_icon(
                toast="Switched to Localhost Only (127.0.0.1)"
                if new_mode == "localhost_only"
                else "Switched to Trusted LAN (0.0.0.0)"
            )
            threading.Thread(target=self.controller.restart, daemon=True).start()
        elif cmd == self.CMD_TUNNEL_TOGGLE:
            threading.Thread(target=self._toggle_tunnel_async, daemon=True).start()
        elif cmd == self.CMD_TOGGLE_STARTUP:
            new_val = not is_startup_enabled()
            set_startup_enabled(new_val)
            self._update_tray_icon(
                toast="Start with Windows enabled" if new_val else "Start with Windows disabled"
            )
        elif cmd == self.CMD_QUIT:
            self.shutdown()

    @staticmethod
    def _get_tunnel_status_safe() -> dict:
        try:
            from backend.services.tunnel import tunnel_manager

            return tunnel_manager.get_status()
        except Exception:
            return {"provider": "none", "running": False, "active_remote_url": ""}

    def _toggle_tunnel_async(self) -> None:
        try:
            from backend.services.tunnel import tunnel_manager

            st = tunnel_manager.get_status()
            if st.get("running"):
                res = tunnel_manager.stop()
                toast = f"Remote Tunnel stopped ({res.get('provider')})"
            else:
                res = tunnel_manager.start()
                if res.get("running"):
                    toast = f"Remote Tunnel started ({res.get('provider')})"
                else:
                    toast = res.get("last_error") or "Failed to start Remote Tunnel"
            with self._toast_lock:
                self._pending_toast = toast
            if self.hwnd:
                user32.PostMessageW(self.hwnd, WM_SERVER_STATE, 0, 0)
        except Exception as exc:
            _log_boot_error(f"Tunnel toggle failed: {exc}", exc)

    def _admin_url(self) -> str:
        if self.controller.tls_enabled:
            return f"http://127.0.0.1:{self.controller.port + 1}/admin"
        return f"http://127.0.0.1:{self.controller.port}/admin"

    def _wndproc(self, hwnd: int, msg: int, wparam: int, lparam: int) -> int:
        if msg == self._taskbar_created_msg and self._taskbar_created_msg != 0:
            self._add_tray_icon()
            return 0
        if msg == WM_TRAYICON:
            mouse_msg = lparam & 0xFFFF
            if mouse_msg == WM_LBUTTONUP:
                webbrowser.open_new_tab(self._admin_url())
            elif mouse_msg == WM_RBUTTONUP:
                self._show_context_menu()
            return 0
        if msg == WM_SERVER_STATE:
            toast = None
            with self._toast_lock:
                toast = self._pending_toast
                self._pending_toast = None
            self._update_tray_icon(toast=toast)
            return 0
        if msg == WM_QUERYENDSESSION:
            return 1
        if msg == WM_ENDSESSION:
            if wparam:
                self.shutdown()
            return 0
        if msg == WM_CLOSE:
            self.shutdown()
            return 0
        if msg == WM_DESTROY:
            user32.PostQuitMessage(0)
            return 0
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam)

    def cleanup(self) -> None:
        if self._cleaned_up:
            return
        self._cleaned_up = True
        try:
            from backend.services.tunnel import tunnel_manager

            tunnel_manager.stop()
        except Exception:
            pass
        try:
            self.controller.stop()
        except Exception:
            pass
        if self._nid is not None:
            try:
                shell32.Shell_NotifyIconW(NIM_DELETE, ctypes.byref(self._nid))
            except Exception:
                pass
            self._nid = None
        self._destroy_icons()

    def shutdown(self) -> None:
        self.cleanup()
        if self.hwnd:
            hwnd = self.hwnd
            self.hwnd = None
            try:
                user32.DestroyWindow(hwnd)
            except Exception:
                user32.PostQuitMessage(0)

    def run(self) -> int:
        hinstance = kernel32.GetModuleHandleW(None)
        class_name = "NodeCloudTrayWindowClass"
        self._wndproc_ref = WNDPROC(self._wndproc)

        wc = WNDCLASSEXW()
        wc.cbSize = ctypes.sizeof(WNDCLASSEXW)
        wc.lpfnWndProc = self._wndproc_ref
        wc.hInstance = hinstance
        wc.lpszClassName = class_name
        user32.RegisterClassExW(ctypes.byref(wc))

        # Hidden top-level window (never ShowWindow; NOT HWND_MESSAGE so TaskbarCreated/WM_ENDSESSION arrive).
        hwnd = user32.CreateWindowExW(
            0,
            class_name,
            "NodeCloudTrayWindow",
            WS_OVERLAPPED,
            0, 0, 0, 0,
            None,
            None,
            hinstance,
            None,
        )
        if not hwnd:
            return 1
        self.hwnd = hwnd
        self._add_tray_icon()
        atexit.register(self.cleanup)

        # Start Uvicorn server in background thread after tray window is ready.
        threading.Thread(target=self.controller.start, daemon=True).start()

        msg = MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))

        self.cleanup()
        return 0


def main() -> int:
    if sys.platform != "win32":
        print("Node Cloud system tray is only supported on Windows.", file=sys.stderr)
        return 0

    tray_mutex = NamedMutex(TRAY_MUTEX_NAME)
    if not tray_mutex.acquire():
        return 0

    try:
        app = NodeCloudTrayApp()
        return app.run()
    except Exception as exc:
        _log_boot_error(f"Unhandled exception in tray main(): {exc}", exc)
        return 1
    finally:
        tray_mutex.release()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except SystemExit:
        raise
    except Exception as exc:
        _log_boot_error(f"Unhandled exception at tray __main__: {exc}", exc)
        raise SystemExit(1)
