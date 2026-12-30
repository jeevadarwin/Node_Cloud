import ctypes
import socket
import sys
from pathlib import Path

import httpx

from backend.core.single_instance import NamedMutex, is_port_in_use
import tray


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def test_requirements_has_no_pystray():
    reqs = (Path(__file__).resolve().parents[1] / "requirements.txt").read_text(encoding="utf-8").lower()
    assert "pystray" not in reqs


def test_win32_structs_and_generated_icons_load_and_destroy(tmp_path):
    icons = tray.generate_tray_icons(tmp_path)
    assert set(icons.keys()) == {"running", "stopped", "amber"}
    for p in icons.values():
        assert p.exists() and p.stat().st_size > 0

    if sys.platform != "win32":
        return

    wc = tray.WNDCLASSEXW()
    wc.cbSize = ctypes.sizeof(tray.WNDCLASSEXW)
    assert wc.cbSize > 0

    nid = tray.NOTIFYICONDATAW()
    nid.cbSize = ctypes.sizeof(tray.NOTIFYICONDATAW)
    nid.szTip = "Node Cloud Test"
    assert nid.cbSize >= 952
    assert nid.szTip == "Node Cloud Test"

    for state_key, p in icons.items():
        hicon = tray.user32.LoadImageW(
            None,
            str(p),
            tray.IMAGE_ICON,
            0,
            0,
            tray.LR_LOADFROMFILE | tray.LR_DEFAULTSIZE,
        )
        assert hicon, f"LoadImageW failed for {state_key}"
        assert tray.user32.DestroyIcon(hicon) != 0


def test_single_instance_mutex_and_ownership():
    name = r"Local\NodeCloudUnitTestMutex_98765"
    m1 = NamedMutex(name)
    m2 = NamedMutex(name)

    assert m1.acquire() is True
    assert m1.is_owned is True

    # Second concurrent acquisition fails and does not claim ownership.
    assert m2.acquire() is False
    assert m2.is_owned is False
    m2.release()  # Safe no-op when unowned
    assert m1.is_owned is True

    # After release, m2 can acquire cleanly.
    m1.release()
    assert m1.is_owned is False
    assert m2.acquire() is True
    assert m2.is_owned is True
    m2.release()


def test_winreg_startup_toggle_temp_key():
    if sys.platform != "win32":
        return
    test_val = "NodeCloudTestTemp_VerifyOnly"
    try:
        tray.set_startup_enabled(False, value_name=test_val)
        assert tray.is_startup_enabled(value_name=test_val) is False

        assert tray.set_startup_enabled(True, value_name=test_val) is True
        assert tray.is_startup_enabled(value_name=test_val) is True

        assert tray.set_startup_enabled(False, value_name=test_val) is False
        assert tray.is_startup_enabled(value_name=test_val) is False
    finally:
        tray.set_startup_enabled(False, value_name=test_val)


def test_server_controller_start_stop_restart_with_null_stdio(isolated_env):
    isolated_env["cfg_path"].write_text('{"tls_enabled": false}', encoding="utf-8")
    port = _free_port()
    assert is_port_in_use(port) is False

    states: list[str] = []
    ctrl = tray.ServerController(
        on_state_change=lambda st, _err, _toast: states.append(st),
        mutex_name=f"Local\\NodeCloudTestServerMutex_{port}",
        host_override="127.0.0.1",
        port_override=port,
    )

    orig_out, orig_err = sys.stdout, sys.stderr
    try:
        # Simulate pythonw.exe windowed mode where stdout/stderr are None.
        sys.stdout = None
        sys.stderr = None

        assert ctrl.start(wait_timeout=8.0) is True
        assert ctrl.state == "running"
        assert sys.stdout is not None and sys.stderr is not None
        r1 = httpx.get(f"http://127.0.0.1:{port}/api/ping", timeout=3.0)
        assert r1.status_code == 200
        assert r1.json()["ok"] is True

        ctrl.stop(timeout=5.0)
        assert ctrl.state == "stopped"

        # Second start() cycle in the same process must succeed cleanly.
        assert ctrl.start(wait_timeout=8.0) is True
        assert ctrl.state == "running"
        r2 = httpx.get(f"http://127.0.0.1:{port}/api/ping", timeout=3.0)
        assert r2.status_code == 200
    finally:
        ctrl.stop(timeout=5.0)
        try:
            if sys.stdout is not orig_out and sys.stdout is not None:
                sys.stdout.close()
            if sys.stderr is not orig_err and sys.stderr is not None:
                sys.stderr.close()
        except Exception:
            pass
        sys.stdout, sys.stderr = orig_out, orig_err

    assert "running" in states and "stopped" in states
