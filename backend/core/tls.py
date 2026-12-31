import hashlib
import ipaddress
import socket
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Iterable, Optional

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from backend.core.config import CA_CERT_PATH, CA_KEY_PATH, CERT_PATH, KEY_PATH
from backend.core.database import _db_lock, get_db


def detect_san_ips(extra_ips: Optional[Iterable[str]] = None) -> list[str]:
    ips: list[str] = ["127.0.0.1", "::1"]
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
            ip = info[4][0]
            if ip and ip not in ips:
                ips.append(ip)
    except OSError:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        if ip and ip not in ips:
            ips.append(ip)
    except OSError:
        pass
    if extra_ips:
        for ip in extra_ips:
            clean = (ip or "").strip()
            if clean and clean not in ips:
                ips.append(clean)
    return ips


def compute_cert_sha256(cert: x509.Certificate) -> str:
    der = cert.public_bytes(serialization.Encoding.DER)
    return hashlib.sha256(der).hexdigest().upper()


_CERT_INFO_CACHE: dict[tuple[str, int, int], dict] = {}


def get_cert_info(cert_path: Path = CERT_PATH) -> Optional[dict]:
    if not cert_path.exists():
        return None
    try:
        st = cert_path.stat()
        cache_key = (str(cert_path.resolve()), int(st.st_mtime_ns), int(st.st_size))
        cached = _CERT_INFO_CACHE.get(cache_key)
        if cached is not None:
            return dict(cached)
        cert = x509.load_pem_x509_certificate(cert_path.read_bytes())
        sans: list[str] = []
        try:
            ext = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            for name in ext:
                if isinstance(name, x509.DNSName):
                    sans.append(f"DNS:{name.value}")
                elif isinstance(name, x509.IPAddress):
                    sans.append(f"IP:{name.value}")
        except x509.ExtensionNotFound:
            pass
        info = {
            "cert_path": str(cert_path),
            "cert_sha256": compute_cert_sha256(cert),
            "sans": sans,
            "not_before": cert.not_valid_before_utc.isoformat(),
            "not_after": cert.not_valid_after_utc.isoformat(),
        }
        _CERT_INFO_CACHE[cache_key] = dict(info)
        return info
    except Exception:
        return None


def ensure_tls_certificate(
    cert_path: Path = CERT_PATH,
    key_path: Path = KEY_PATH,
    force_regenerate: bool = False,
    extra_ips: Optional[Iterable[str]] = None,
) -> dict:
    if not force_regenerate and cert_path.exists() and key_path.exists():
        info = get_cert_info(cert_path)
        if info is not None:
            info["key_path"] = str(key_path)
            info["regenerated"] = False
            return info

    cert_path.parent.mkdir(parents=True, exist_ok=True)
    key_path.parent.mkdir(parents=True, exist_ok=True)

    private_key = ec.generate_private_key(ec.SECP256R1())
    now = datetime.now(timezone.utc)
    subject = issuer = x509.Name(
        [
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Node Cloud"),
            x509.NameAttribute(NameOID.COMMON_NAME, "Node Cloud Local Server"),
        ]
    )

    san_names: list[x509.GeneralName] = [x509.DNSName("localhost")]
    san_labels: list[str] = ["DNS:localhost"]
    for raw_ip in detect_san_ips(extra_ips=extra_ips):
        try:
            ip_obj = ipaddress.ip_address(raw_ip)
            san_names.append(x509.IPAddress(ip_obj))
            san_labels.append(f"IP:{ip_obj}")
        except ValueError:
            continue

    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(now + timedelta(days=825))
        .add_extension(x509.SubjectAlternativeName(san_names), critical=False)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]),
            critical=False,
        )
        .sign(private_key, hashes.SHA256())
    )

    key_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )
    cert_pem = cert.public_bytes(serialization.Encoding.PEM)

    key_path.write_bytes(key_pem)
    cert_path.write_bytes(cert_pem)

    return {
        "cert_path": str(cert_path),
        "key_path": str(key_path),
        "cert_sha256": compute_cert_sha256(cert),
        "sans": san_labels,
        "not_before": cert.not_valid_before_utc.isoformat(),
        "not_after": cert.not_valid_after_utc.isoformat(),
        "regenerated": True,
    }


def ensure_local_ca(
    ca_cert_path: Path = CA_CERT_PATH,
    ca_key_path: Path = CA_KEY_PATH,
    force_regenerate: bool = False,
) -> dict:
    """Create or load the local ECDSA P-256 Root CA for optional client mTLS certs."""
    if not force_regenerate and ca_cert_path.exists() and ca_key_path.exists():
        try:
            cert = x509.load_pem_x509_certificate(ca_cert_path.read_bytes())
            return {
                "ca_cert_path": str(ca_cert_path),
                "ca_key_path": str(ca_key_path),
                "ca_sha256": compute_cert_sha256(cert),
                "regenerated": False,
            }
        except Exception:
            pass

    ca_cert_path.parent.mkdir(parents=True, exist_ok=True)
    ca_key_path.parent.mkdir(parents=True, exist_ok=True)

    ca_key = ec.generate_private_key(ec.SECP256R1())
    now = datetime.now(timezone.utc)
    subject = issuer = x509.Name(
        [
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Node Cloud"),
            x509.NameAttribute(NameOID.COMMON_NAME, "Node Cloud Local Device CA"),
        ]
    )
    ca_cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(ca_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(now + timedelta(days=3650))
        .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=True,
                crl_sign=True,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .sign(ca_key, hashes.SHA256())
    )
    ca_key_path.write_bytes(
        ca_key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )
    )
    ca_cert_path.write_bytes(ca_cert.public_bytes(serialization.Encoding.PEM))
    return {
        "ca_cert_path": str(ca_cert_path),
        "ca_key_path": str(ca_key_path),
        "ca_sha256": compute_cert_sha256(ca_cert),
        "regenerated": True,
    }


def issue_device_client_cert(
    device_id: int,
    device_name: str,
    *,
    ca_cert_path: Path = CA_CERT_PATH,
    ca_key_path: Path = CA_KEY_PATH,
    days: int = 180,
) -> dict:
    """Issue a short-lived (180-day) ECDSA client certificate for mTLS and record its serial."""
    ensure_local_ca(ca_cert_path=ca_cert_path, ca_key_path=ca_key_path)
    ca_cert = x509.load_pem_x509_certificate(ca_cert_path.read_bytes())
    ca_key = serialization.load_pem_private_key(ca_key_path.read_bytes(), password=None)

    client_key = ec.generate_private_key(ec.SECP256R1())
    now = datetime.now(timezone.utc)
    clean_name = (device_name or f"Device {device_id}").strip()[:64]
    serial = x509.random_serial_number()
    serial_hex = format(serial, "X")

    client_cert = (
        x509.CertificateBuilder()
        .subject_name(
            x509.Name(
                [
                    x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Node Cloud"),
                    x509.NameAttribute(NameOID.COMMON_NAME, f"nodecloud-device-{device_id}:{clean_name}"),
                ]
            )
        )
        .issuer_name(ca_cert.subject)
        .public_key(client_key.public_key())
        .serial_number(serial)
        .not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(now + timedelta(days=max(1, int(days))))
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CLIENT_AUTH]),
            critical=False,
        )
        .sign(ca_key, hashes.SHA256())  # type: ignore[arg-type]
    )

    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                "UPDATE authorized_devices SET client_cert_serial = ? WHERE id = ?",
                (serial_hex, int(device_id)),
            )
            conn.commit()
        finally:
            conn.close()

    return {
        "device_id": int(device_id),
        "serial": serial_hex,
        "cert_pem": client_cert.public_bytes(serialization.Encoding.PEM).decode("utf-8"),
        "key_pem": client_key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        ).decode("utf-8"),
        "ca_cert_pem": ca_cert_path.read_text(encoding="utf-8"),
        "not_after": client_cert.not_valid_after_utc.isoformat(),
    }
