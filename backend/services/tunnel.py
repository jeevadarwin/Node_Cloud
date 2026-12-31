import atexit
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from logging.handlers import RotatingFileHandler
from pathlib import Path
from typing import Callable, Optional

import httpx

import backend.core.config as cfg_mod
from backend.core.auth import (
    SecretRedactingFilter,
    get_cloudflared_token,
    get_server_identity,
    get_tailcat_identity,
    get_tailcat_region_id,
    has_cloudflared_token,
    redact_secret_text,
    set_tailcat_identity,
)

_SHELL_META_RE = re.compile(r'[;|&$`<>!\r\n"\']')
_TRYCLOUDFLARE_RE = re.compile(r"https://([a-zA-Z0-9-]+)\.trycloudflare\.com\b", re.IGNORECASE)
_CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)

CLOUDFLARED_RELEASE_URL = (
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
)
MAX_CONSECUTIVE_FAILURES = 5


def _get_tunnel_logger() -> logging.Logger:
    logger = logging.getLogger("nodecloud.tunnel")
    logger.setLevel(logging.INFO)
    if not any(isinstance(f, SecretRedactingFilter) for f in logger.filters):
        logger.addFilter(SecretRedactingFilter())
    target_path = os.path.abspath(str(cfg_mod.SERVER_LOG_PATH.resolve()))
    root_has_same_file = any(
        isinstance(h, logging.FileHandler)
        and os.path.abspath(getattr(h, "baseFilename", "")) == target_path
        for h in logging.getLogger("").handlers
    )
    if not root_has_same_file and not logger.handlers:
        try:
            cfg_mod.LOGS_DIR.mkdir(parents=True, exist_ok=True)
            handler = RotatingFileHandler(
                target_path,
                maxBytes=5 * 1024 * 1024,
                backupCount=2,
                encoding="utf-8",
            )
            handler.setFormatter(logging.Formatter("%(asctime)s [TUNNEL] %(levelname)s: %(message)s"))
            handler.addFilter(SecretRedactingFilter())
            logger.addHandler(handler)
        except Exception:
            pass
    return logger


def validate_binary_path(raw_path: str) -> Optional[Path]:
    """Validate an explicit executable path without permitting shell metacharacters."""
    clean = (raw_path or "").strip()
    if not clean or _SHELL_META_RE.search(clean):
        return None
    try:
        candidate = Path(clean).expanduser()
        if candidate.is_file():
            return candidate.resolve()
        if not candidate.is_absolute():
            bin_candidate = (cfg_mod.BIN_DIR / candidate).resolve()
            if bin_candidate.is_file():
                return bin_candidate
    except OSError:
        return None
    return None


def _standard_windows_candidates(provider: str) -> list[Path]:
    if provider == "cloudflared":
        local_app = os.environ.get("LOCALAPPDATA", "")
        prog_files = os.environ.get("ProgramFiles", r"C:\Program Files")
        prog_files_x86 = os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")
        candidates = [
            Path(prog_files_x86) / "cloudflared" / "cloudflared.exe",
            Path(prog_files) / "cloudflared" / "cloudflared.exe",
        ]
        if local_app:
            candidates.append(Path(local_app) / "Microsoft" / "WinGet" / "Links" / "cloudflared.exe")
        return candidates
    return []


def resolve_tunnel_binary(provider: str, configured_path: str = "") -> tuple[Optional[Path], str]:
    """Locate tunnel binary from explicit path, data/bin/, PATH, or standard Windows locations."""
    clean_prov = (provider or "none").strip().lower()
    if clean_prov not in cfg_mod.VALID_TUNNEL_PROVIDERS:
        return None, f"Unsupported provider: {clean_prov}"
    if clean_prov in {"none", "custom"}:
        return None, ""

    explicit = (configured_path or "").strip()
    if explicit:
        validated = validate_binary_path(explicit)
        if validated is None:
            return None, f"Invalid or missing binary_path: {redact_secret_text(explicit)}"
        return validated, ""

    if clean_prov == "tailcat":
        exe_names = ["tailcat-sidecar.exe", "tailcat-sidecar"]
    elif clean_prov == "cloudflared":
        exe_names = ["cloudflared.exe", "cloudflared"]
    else:
        exe_names = ["rathole.exe", "rathole"]
    for name in exe_names:
        in_bin = cfg_mod.BIN_DIR / name
        if in_bin.is_file():
            return in_bin.resolve(), ""
    for name in exe_names:
        which_hit = shutil.which(name)
        if which_hit:
            p = Path(which_hit)
            if p.is_file():
                return p.resolve(), ""

    for win_cand in _standard_windows_candidates(clean_prov):
        try:
            if win_cand.is_file():
                return win_cand.resolve(), ""
        except OSError:
            continue

    return None, f"{clean_prov} binary not found in PATH or {cfg_mod.BIN_DIR}"


def _default_download_cloudflared(dest_tmp: Path) -> None:
    dest_tmp.parent.mkdir(parents=True, exist_ok=True)
    with httpx.Client(follow_redirects=True, timeout=120.0) as client:
        with client.stream("GET", CLOUDFLARED_RELEASE_URL) as resp:
            resp.raise_for_status()
            with open(dest_tmp, "wb") as f:
                for chunk in resp.iter_bytes(chunk_size=128 * 1024):
                    if chunk:
                        f.write(chunk)
                f.flush()
                os.fsync(f.fileno())


def ensure_cloudflared_installed(
    *,
    configured_path: str = "",
    download_fn: Optional[Callable[[Path], None]] = None,
) -> Path:
    """Return resolved cloudflared binary, atomically downloading to data/bin/cloudflared.exe if missing."""
    existing, _ = resolve_tunnel_binary("cloudflared", configured_path)
    if existing is not None:
        return existing

    target_name = "cloudflared.exe" if sys.platform == "win32" else "cloudflared"
    dest = cfg_mod.BIN_DIR / target_name
    tmp = cfg_mod.BIN_DIR / f"{target_name}.tmp"
    cfg_mod.BIN_DIR.mkdir(parents=True, exist_ok=True)
    try:
        (download_fn or _default_download_cloudflared)(tmp)
        if not tmp.is_file() or tmp.stat().st_size <= 0:
            raise RuntimeError("Downloaded cloudflared binary was empty")
        os.replace(str(tmp), str(dest))
        if sys.platform != "win32":
            os.chmod(dest, 0o755)
        return dest.resolve()
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


class TunnelManager:
    """Manages an optional outbound reverse-tunnel subprocess with safe shutdown and log redaction."""

    def __init__(
        self,
        popen_factory: Optional[Callable[..., subprocess.Popen]] = None,
        download_fn: Optional[Callable[[Path], None]] = None,
    ) -> None:
        self._lock = threading.RLock()
        self._popen_factory = popen_factory or subprocess.Popen
        self._download_fn = download_fn
        self._proc: Optional[subprocess.Popen] = None
        self._monitor_thread: Optional[threading.Thread] = None
        self._install_thread: Optional[threading.Thread] = None
        self._installing = False
        self._stop_event = threading.Event()
        self._stop_requested = False
        self._quick_tunnel_url = ""
        self._last_error = ""
        self._started_at: Optional[float] = None
        self._consecutive_failures = 0
        self._logger = _get_tunnel_logger()
        self._active_provider = ""
        self._tailcat_address = ""
        self._tailcat_region_id = 0
        self._tailcat_path = "offline"
        self._tailcat_healthy = True
        self._tailcat_unhealthy_since: Optional[float] = None
        self._tailcat_unhealthy_grace_sec = 12.0
        self._tailcat_restart_delay_base = 1.0
        self._tailcat_sleep_resume = False
        self._tailcat_ready_queue = None

    def resolve_binary(self, provider: str = "cloudflared", configured_path: str = "") -> tuple[Optional[Path], str]:
        return resolve_tunnel_binary(provider, configured_path)

    def _log_info(self, msg: str) -> None:
        self._logger.info(redact_secret_text(msg))

    def _log_warn(self, msg: str) -> None:
        self._logger.warning(redact_secret_text(msg))

    def is_running(self) -> bool:
        with self._lock:
            return self._proc is not None and self._proc.poll() is None

    def get_status(self) -> dict:
        with self._lock:
            cfg = cfg_mod.get_tunnel_config()
            provider = cfg["provider"]
            running = self._proc is not None and self._proc.poll() is None
            installing = bool(self._installing)
            pid = self._proc.pid if running and self._proc is not None else None
            resolved_bin, bin_err = resolve_tunnel_binary(provider, cfg.get("binary_path", ""))
            binary_found = (
                True if provider in {"none", "custom"} else (resolved_bin is not None)
            )
            # The configured route is user-owned and stable. Quick Tunnel URLs
            # are temporary and must only be used when no route was configured.
            active_url = cfg_mod.PERSISTED_REMOTE_URL or self._quick_tunnel_url or cfg_mod.REMOTE_URL
            if installing:
                state_str = "installing"
            elif running and (active_url or provider != "cloudflared" or has_cloudflared_token()):
                state_str = "online"
            elif running:
                state_str = "starting"
            elif provider == "custom" and active_url:
                state_str = "online"
            elif self._last_error:
                state_str = "error"
            else:
                state_str = "stopped"

            return {
                "provider": provider,
                "status": state_str,
                "running": running,
                "installing": installing,
                "pid": pid,
                "active_remote_url": active_url,
                "configured_remote_url": cfg_mod.PERSISTED_REMOTE_URL,
                "quick_tunnel_url": self._quick_tunnel_url,
                "binary_found": binary_found,
                "resolved_binary": str(resolved_bin) if resolved_bin else "",
                "binary_path": cfg.get("binary_path", ""),
                "auto_start": bool(cfg.get("auto_start", False)),
                "rathole_config_path": cfg.get("rathole_config_path", "")
                or str(cfg_mod.DEFAULT_RATHOLE_CONFIG_PATH),
                "has_cloudflared_token": has_cloudflared_token(),
                "tailcat_path": self._tailcat_path if provider == "tailcat" else "",
                "tailcat_region_id": self._tailcat_region_id if provider == "tailcat" else 0,
                "tailcat_healthy": bool(self._tailcat_healthy) if provider == "tailcat" else True,
                "last_error": self._last_error
                or ("" if installing else (bin_err if provider in {"cloudflared", "rathole"} and not binary_found else "")),
            }

    def _build_launch_spec(self, provider: str, binary: Path, cfg: dict) -> tuple[list[str], dict[str, str]]:
        env = os.environ.copy()
        scheme = "https" if cfg_mod.TLS_ENABLED else "http"
        target_origin = f"{scheme}://127.0.0.1:{cfg_mod.SERVER_PORT}"

        if provider == "cloudflared":
            token = get_cloudflared_token()
            if token:
                env["TUNNEL_TOKEN"] = token
                cmd = [str(binary), "tunnel", "--no-autoupdate", "run"]
            else:
                cmd = [str(binary), "tunnel", "--no-autoupdate"]
                if cfg_mod.TLS_ENABLED:
                    cmd.append("--no-tls-verify")
                cmd.extend(["--url", target_origin])
            return cmd, env

        if provider == "rathole":
            raw_cfg = (cfg.get("rathole_config_path") or "").strip()
            cfg_file = (
                Path(raw_cfg).expanduser()
                if raw_cfg
                else cfg_mod.DEFAULT_RATHOLE_CONFIG_PATH
            )
            if not cfg_file.is_file():
                raise FileNotFoundError(f"Rathole config file not found: {cfg_file}")
            return [str(binary), str(cfg_file.resolve())], env

        raise ValueError(f"Provider '{provider}' does not launch a managed subprocess")

    def _consume_pipe(self, pipe, stream_name: str, proc: subprocess.Popen) -> None:
        if pipe is None:
            return
        try:
            for line in iter(pipe.readline, ""):
                if not line:
                    break
                text = redact_secret_text(line.strip())
                if not text:
                    continue
                m = next(
                    (
                        candidate
                        for candidate in _TRYCLOUDFLARE_RE.finditer(text)
                        if candidate.group(1).lower() != "api"
                    ),
                    None,
                )
                # `api.trycloudflare.com` is Cloudflare's generic API host, not
                # the randomly named public hostname issued for a quick tunnel.
                if m:
                    url = m.group(0).rstrip("/")
                    changed = False
                    with self._lock:
                        if self._proc is proc:
                            changed = self._quick_tunnel_url != url
                            self._quick_tunnel_url = url
                            effective_url = cfg_mod.set_runtime_remote_url(url)
                    self._log_info(f"Quick-tunnel active URL detected: {url}")
                    if changed and effective_url == url:
                        from backend.services.url_sync import push_remote_url_to_sync

                        sid = get_server_identity()["server_id"]
                        threading.Thread(
                            target=push_remote_url_to_sync,
                            args=(url,),
                            kwargs={"server_id": sid},
                            daemon=True,
                        ).start()
                elif "ERR" in text or "error" in text.lower() or "failed" in text.lower():
                    self._log_warn(f"{stream_name}: {text[:300]}")
        except Exception:
            pass
        finally:
            try:
                pipe.close()
            except Exception:
                pass

    def _spawn_locked(self) -> bool:
        cfg = cfg_mod.get_tunnel_config()
        provider = cfg["provider"]
        self._active_provider = provider
        if provider == "none":
            self._last_error = "No tunnel provider selected"
            return False
        if provider == "custom":
            self._last_error = ""
            self._log_info("Custom external reverse-proxy mode active (no managed subprocess)")
            return True

        if provider == "tailcat":
            return self._spawn_tailcat_locked(cfg)

        binary, bin_err = resolve_tunnel_binary(provider, cfg.get("binary_path", ""))
        if binary is None:
            self._last_error = bin_err
            self._log_warn(f"Cannot start tunnel ({provider}): {bin_err}")
            return False

        try:
            cmd, env = self._build_launch_spec(provider, binary, cfg)
        except Exception as exc:
            self._last_error = str(exc)
            self._log_warn(f"Tunnel launch prep failed ({provider}): {exc}")
            return False

        kwargs: dict = {
            "stdin": subprocess.DEVNULL,
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
            "encoding": "utf-8",
            "errors": "replace",
            "bufsize": 1,
            "shell": False,
            "env": env,
            "cwd": str(cfg_mod.USER_DATA_DIR),
        }
        if sys.platform == "win32":
            kwargs["creationflags"] = _CREATE_NO_WINDOW

        try:
            proc = self._popen_factory(cmd, **kwargs)
        except Exception as exc:
            self._last_error = f"Failed to start {provider}: {exc}"
            self._log_warn(self._last_error)
            return False

        self._proc = proc
        self._started_at = time.monotonic()
        self._last_error = ""
        self._log_info(f"Started {provider} tunnel subprocess forwarding 127.0.0.1:{cfg_mod.SERVER_PORT}")

        threading.Thread(
            target=self._consume_pipe,
            args=(getattr(proc, "stderr", None), "stderr", proc),
            name="TunnelStderrReader",
            daemon=True,
        ).start()
        threading.Thread(
            target=self._consume_pipe,
            args=(getattr(proc, "stdout", None), "stdout", proc),
            name="TunnelStdoutReader",
            daemon=True,
        ).start()
        return True

    def _spawn_tailcat_locked(self, cfg: dict) -> bool:
        binary, err = resolve_tunnel_binary("tailcat", cfg.get("binary_path", ""))
        if binary is None:
            self._last_error = "Tailcat sidecar is not installed; build it with native/tailcat/build.ps1"
            self._log_warn(self._last_error)
            return False

        private_key, psk, _ = get_tailcat_identity()
        region_id = get_tailcat_region_id()
        if not private_key or not psk:
            try:
                made = subprocess.run(
                    [str(binary), "keygen"], capture_output=True, text=True,
                    encoding="utf-8", errors="replace", timeout=20, check=True,
                    cwd=str(cfg_mod.USER_DATA_DIR),
                )
                identity = json.loads(made.stdout)
                private_key = str(identity.get("private_key") or "").strip()
                psk = str(identity.get("preshared_key") or "").strip()
                if not private_key or not psk:
                    raise ValueError("empty Tailcat identity")
                set_tailcat_identity(private_key, psk, region_id=0)
                region_id = 0
            except Exception:
                self._last_error = "Tailcat identity generation failed"
                self._log_warn(self._last_error)
                return False

        try:
            self._tailcat_address = ""
            self._tailcat_region_id = region_id
            self._tailcat_path = "offline"
            self._tailcat_healthy = True
            self._tailcat_unhealthy_since = None
            self._tailcat_sleep_resume = False

            kwargs: dict = {
                "stdin": subprocess.PIPE,
                "stdout": subprocess.PIPE,
                "stderr": subprocess.DEVNULL,
                "text": True,
                "encoding": "utf-8",
                "errors": "replace",
                "bufsize": 1,
                "shell": False,
                "cwd": str(cfg_mod.USER_DATA_DIR),
            }
            if sys.platform == "win32":
                kwargs["creationflags"] = _CREATE_NO_WINDOW
            proc = self._popen_factory(
                [str(binary), "serve", str(cfg_mod.SERVER_PORT)], **kwargs
            )
            assert proc.stdin is not None
            stdin_payload: dict = {"private_key": private_key, "preshared_key": psk}
            if region_id > 0:
                stdin_payload["region_id"] = region_id
            proc.stdin.write(json.dumps(stdin_payload))
            proc.stdin.close()
            ready = threading.Event()
            self._tailcat_ready_queue = (proc, ready)
            self._proc = proc
            self._started_at = time.monotonic()
            threading.Thread(
                target=self._consume_tailcat_pipe,
                args=(proc, ready),
                name="NodeCloudTailcatEvents",
                daemon=True,
            ).start()
            if not ready.wait(timeout=35) or proc.poll() is not None or not self._tailcat_address:
                if proc.poll() is None:
                    proc.terminate()
                self._proc = None
                if not self._last_error:
                    self._last_error = "Tailcat did not become ready"
                self._log_warn(self._last_error)
                return False
            self._tailcat_path = "offline"
            self._last_error = ""
            self._log_info("Tailcat Online Access started")
            return True
        except Exception:
            self._proc = None
            self._last_error = "Tailcat process could not start"
            self._log_warn(self._last_error)
            return False

    def _consume_tailcat_pipe(self, proc: subprocess.Popen, ready: threading.Event) -> None:
        pipe = getattr(proc, "stdout", None)
        if pipe is None:
            ready.set()
            return
        try:
            for line in iter(pipe.readline, ""):
                try:
                    item = json.loads(line)
                except Exception:
                    continue
                kind = str(item.get("type") or "")
                if kind == "ready":
                    address = str(item.get("address") or "").strip()
                    raw_region = item.get("region_id")
                    try:
                        ready_region = int(raw_region) if raw_region is not None else 0
                    except (TypeError, ValueError):
                        ready_region = 0
                    try:
                        private_key, psk, _ = get_tailcat_identity()
                        existing_region = get_tailcat_region_id()
                        region_to_store = (
                            ready_region
                            if ready_region > 0
                            else (existing_region if existing_region > 0 else None)
                        )
                        set_tailcat_identity(
                            private_key, psk, address, region_id=region_to_store
                        )
                        self._tailcat_address = address
                        self._tailcat_region_id = int(region_to_store or 0)
                    except Exception:
                        self._tailcat_address = ""
                    self._tailcat_healthy = True
                    self._tailcat_unhealthy_since = None
                    self._tailcat_sleep_resume = False
                    ready.set()
                elif kind == "status":
                    path = str(item.get("path") or "offline")
                    self._tailcat_path = path if path in {"offline", "direct", "relay"} else "offline"
                    healthy_val = item.get("healthy")
                    sleep_resume = bool(item.get("sleep_resume", False))
                    with self._lock:
                        if sleep_resume:
                            self._tailcat_sleep_resume = True
                        if healthy_val is None:
                            is_healthy = True
                        else:
                            is_healthy = bool(healthy_val) or self._tailcat_path != "offline"
                        self._tailcat_healthy = is_healthy
                        if is_healthy and not sleep_resume:
                            self._tailcat_unhealthy_since = None
                            self._consecutive_failures = 0
                        elif self._tailcat_unhealthy_since is None:
                            self._tailcat_unhealthy_since = time.monotonic()
                elif kind == "warning":
                    warn_msg = str(item.get("warning") or "").strip()
                    if warn_msg:
                        self._log_warn(f"Tailcat warning: {redact_secret_text(warn_msg)[:300]}")
                elif kind == "error":
                    message = str(item.get("error") or "Tailcat startup failed").strip()
                    self._last_error = redact_secret_text(message)[:300]
                    ready.set()
        except Exception:
            ready.set()
        finally:
            try:
                pipe.close()
            except Exception:
                pass

    def pairing_tailcat_address(self) -> str:
        with self._lock:
            if self._proc is None or self._proc.poll() is not None:
                return ""
            return self._tailcat_address

    def rotate_tailcat_identity(self) -> dict:
        with self._lock:
            was_running = self._proc is not None and self._proc.poll() is None
        self.stop()
        set_tailcat_identity("", "", "", region_id=0)
        self._tailcat_address = ""
        self._tailcat_region_id = 0
        if was_running:
            return self.start()
        return self.get_status()

    def _monitor_loop(self) -> None:
        while not self._stop_event.is_set():
            with self._lock:
                proc = self._proc
                stop_req = self._stop_requested
                started_at = self._started_at
            if stop_req or proc is None:
                return
            rc = proc.poll()
            if rc is None:
                should_restart_tailcat = False
                reason = ""
                failures = 0
                delay_base = 1.0
                with self._lock:
                    if (
                        self._active_provider == "tailcat"
                        and not self._stop_requested
                        and self._proc is proc
                    ):
                        now_m = time.monotonic()
                        if self._tailcat_sleep_resume:
                            should_restart_tailcat = True
                            reason = "system wake/sleep resume detected"
                        elif (
                            not self._tailcat_healthy
                            and self._tailcat_unhealthy_since is not None
                            and (now_m - self._tailcat_unhealthy_since) >= self._tailcat_unhealthy_grace_sec
                        ):
                            should_restart_tailcat = True
                            reason = "Tailcat relay remained offline past grace period"
                    if should_restart_tailcat:
                        self._proc = None
                        self._tailcat_sleep_resume = False
                        self._tailcat_unhealthy_since = None
                        self._tailcat_healthy = False
                        self._consecutive_failures += 1
                        failures = self._consecutive_failures
                        delay_base = max(0.0, float(self._tailcat_restart_delay_base))
                if should_restart_tailcat:
                    self._log_warn(
                        f"Restarting Tailcat sidecar ({reason}; attempt {failures}/{MAX_CONSECUTIVE_FAILURES})"
                    )
                    try:
                        if proc.poll() is None:
                            proc.terminate()
                            try:
                                proc.wait(timeout=3.0)
                            except Exception:
                                proc.kill()
                    except Exception:
                        pass
                    if failures > MAX_CONSECUTIVE_FAILURES:
                        self._log_warn("Tunnel restart limit reached; staying stopped until manually started")
                        return
                    delay = min(60.0, delay_base * (2 ** min(failures - 1, 5)))
                    if delay > 0 and self._stop_event.wait(timeout=delay):
                        return
                    with self._lock:
                        if self._stop_requested:
                            return
                        if not self._spawn_locked():
                            return
                    continue
                self._stop_event.wait(timeout=0.5)
                continue

            uptime = (time.monotonic() - started_at) if started_at else 0.0
            with self._lock:
                if self._stop_requested or self._proc is not proc:
                    return
                self._proc = None
                if self._quick_tunnel_url:
                    self._quick_tunnel_url = ""
                    cfg_mod.set_runtime_remote_url(None)
                if uptime > 30.0:
                    self._consecutive_failures = 0
                self._consecutive_failures += 1
                failures = self._consecutive_failures
                self._last_error = f"Tunnel exited unexpectedly (code {rc})"

            self._log_warn(f"Tunnel exited with code {rc} (attempt {failures}/{MAX_CONSECUTIVE_FAILURES})")
            if failures > MAX_CONSECUTIVE_FAILURES:
                self._log_warn("Tunnel restart limit reached; staying stopped until manually started")
                return

            delay = min(60.0, 2.0 * (2 ** min(failures - 1, 5)))
            if self._stop_event.wait(timeout=delay):
                return

            with self._lock:
                if self._stop_requested:
                    return
                if not self._spawn_locked():
                    return

    def start(self) -> dict:
        with self._lock:
            if self.is_running():
                return self.get_status()
            self._stop_requested = False
            self._stop_event.clear()
            self._consecutive_failures = 0
            ok = self._spawn_locked()
            if ok and self._proc is not None:
                t = threading.Thread(
                    target=self._monitor_loop,
                    name="NodeCloudTunnelMonitor",
                    daemon=True,
                )
                self._monitor_thread = t
                t.start()
            return self.get_status()

    def start_online_one_click(self, *, install_async: bool = True) -> dict:
        """Enable Online Access: install cloudflared.exe if missing, then start tunnel."""
        with self._lock:
            self._stop_requested = False
            self._stop_event.clear()
            self._last_error = ""
            if self.is_running():
                return self.get_status()
            cfg = cfg_mod.get_tunnel_config()
            resolved, _ = resolve_tunnel_binary("cloudflared", cfg.get("binary_path", ""))
            if resolved is not None:
                return self.start()
            if self._installing:
                return self.get_status()
            self._installing = True

        def _install_and_start() -> None:
            try:
                self._log_info("Installing cloudflared binary into data/bin/...")
                ensure_cloudflared_installed(
                    configured_path=cfg_mod.get_tunnel_config().get("binary_path", ""),
                    download_fn=self._download_fn,
                )
                with self._lock:
                    self._installing = False
                    if self._stop_requested:
                        return
                self.start()
            except Exception as exc:
                with self._lock:
                    self._installing = False
                    self._last_error = f"cloudflared download failed: {redact_secret_text(str(exc))}"
                self._log_warn(self._last_error)

        if install_async:
            t = threading.Thread(target=_install_and_start, name="CloudflaredInstaller", daemon=True)
            self._install_thread = t
            t.start()
            return self.get_status()
        _install_and_start()
        return self.get_status()

    def stop(self, timeout: float = 3.0) -> dict:
        with self._lock:
            self._stop_requested = True
            self._installing = False
            self._stop_event.set()
            self._active_provider = ""
            proc = self._proc
            self._proc = None
            if self._quick_tunnel_url:
                self._quick_tunnel_url = ""
                cfg_mod.set_runtime_remote_url(None)

        if proc is not None:
            try:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=timeout)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=1.5)
            except Exception:
                pass
            for p_attr in ("stdout", "stderr"):
                pipe = getattr(proc, p_attr, None)
                if pipe is not None:
                    try:
                        pipe.close()
                    except Exception:
                        pass
            self._log_info("Tunnel stopped cleanly")

        return self.get_status()


tunnel_manager = TunnelManager()
atexit.register(tunnel_manager.stop)
