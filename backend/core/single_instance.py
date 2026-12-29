import ctypes
import socket
import sys
from typing import Optional

TRAY_MUTEX_NAME = r"Local\NodeCloudTrayMutex"
SERVER_MUTEX_NAME = r"Local\NodeCloudServerMutex"
ERROR_ALREADY_EXISTS = 183


def is_port_in_use(port: int, host: str = "127.0.0.1", timeout: float = 0.25) -> bool:
    """Fast TCP pre-check to see if a port is already accepting connections."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            return sock.connect_ex((host, int(port))) == 0
    except OSError:
        return False


if sys.platform == "win32":
    from ctypes import wintypes

    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _kernel32.CreateMutexW.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCWSTR]
    _kernel32.CreateMutexW.restype = wintypes.HANDLE
    _kernel32.ReleaseMutex.argtypes = [wintypes.HANDLE]
    _kernel32.ReleaseMutex.restype = wintypes.BOOL
    _kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    _kernel32.CloseHandle.restype = wintypes.BOOL


class NamedMutex:
    """Single-instance Windows named mutex guard (no-op on non-Windows)."""

    def __init__(self, name: str) -> None:
        self.name = name
        self._handle: Optional[int] = None
        self._owned: bool = False

    @property
    def is_owned(self) -> bool:
        return self._owned

    def acquire(self) -> bool:
        if sys.platform != "win32":
            self._owned = True
            return True
        if self._owned and self._handle:
            return True

        ctypes.set_last_error(0)
        handle = _kernel32.CreateMutexW(None, True, self.name)
        err = ctypes.get_last_error()
        if not handle:
            return False

        if err == ERROR_ALREADY_EXISTS:
            # Close the duplicated handle without releasing an unowned mutex.
            _kernel32.CloseHandle(handle)
            self._handle = None
            self._owned = False
            return False

        self._handle = int(handle)
        self._owned = True
        return True

    def release(self) -> None:
        if sys.platform != "win32":
            self._owned = False
            return
        handle = self._handle
        owned = self._owned
        self._handle = None
        self._owned = False
        if handle and owned:
            try:
                _kernel32.ReleaseMutex(handle)
            except Exception:
                pass
            try:
                _kernel32.CloseHandle(handle)
            except Exception:
                pass

    def __enter__(self) -> "NamedMutex":
        self.acquire()
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.release()
