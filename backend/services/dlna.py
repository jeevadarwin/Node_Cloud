import hashlib
import ipaddress
import socket
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from html import escape
from typing import Optional

SSDP_ADDR = "239.255.255.250"
SSDP_PORT = 1900
AV_TRANSPORT_TYPE = "urn:schemas-upnp-org:service:AVTransport:1"


def is_private_lan_url(url: str) -> bool:
    """Strictly allow HTTP URLs targeting RFC1918 private LAN IPs (SSRF guard)."""
    try:
        parsed = urllib.parse.urlparse(url)
        if parsed.scheme.lower() not in {"http"}:
            return False
        host = (parsed.hostname or "").strip()
        if not host:
            return False
        ip = ipaddress.ip_address(host)
        return (
            ip.version == 4
            and ip.is_private
            and not ip.is_loopback
            and not ip.is_link_local
            and not ip.is_multicast
            and not ip.is_unspecified
        )
    except ValueError:
        return False


def parse_device_description(xml_text: str, location: str) -> Optional[dict]:
    """Parse UPnP device description XML and extract AVTransport control_url."""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return None

    friendly_name = ""
    control_url = ""
    for elem in root.iter():
        tag = elem.tag.split("}")[-1]
        if tag == "friendlyName" and not friendly_name and elem.text:
            friendly_name = elem.text.strip()
        elif tag == "service":
            stype = ""
            ctrl = ""
            for child in elem:
                ctag = child.tag.split("}")[-1]
                if ctag == "serviceType" and child.text:
                    stype = child.text.strip()
                elif ctag == "controlURL" and child.text:
                    ctrl = child.text.strip()
            if "AVTransport" in stype and ctrl:
                control_url = urllib.parse.urljoin(location, ctrl)
                break

    if not control_url or not is_private_lan_url(control_url):
        return None

    dev_id = hashlib.sha1(location.encode("utf-8")).hexdigest()[:12]
    return {
        "id": dev_id,
        "name": friendly_name or urllib.parse.urlparse(location).hostname or "DLNA TV",
        "location": location,
        "control_url": control_url,
    }


def discover_dlna_devices(timeout_sec: float = 2.0) -> list[dict]:
    """Send SSDP M-SEARCH on LAN and fetch UPnP AVTransport descriptions."""
    msg = (
        "M-SEARCH * HTTP/1.1\r\n"
        f"HOST: {SSDP_ADDR}:{SSDP_PORT}\r\n"
        'MAN: "ssdp:discover"\r\n'
        "MX: 1\r\n"
        f"ST: {AV_TRANSPORT_TYPE}\r\n"
        "\r\n"
    ).encode("utf-8")

    locations: set[str] = set()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.settimeout(timeout_sec)
        sock.sendto(msg, (SSDP_ADDR, SSDP_PORT))
        while True:
            try:
                data, _ = sock.recvfrom(4096)
            except socket.timeout:
                break
            text = data.decode("utf-8", errors="ignore")
            for line in text.splitlines():
                if line.lower().startswith("location:"):
                    loc = line.split(":", 1)[1].strip()
                    if is_private_lan_url(loc):
                        locations.add(loc)
    except OSError:
        pass
    finally:
        sock.close()

    devices: list[dict] = []
    seen_ctrl: set[str] = set()
    for loc in sorted(locations):
        if not is_private_lan_url(loc):
            continue
        try:
            req = urllib.request.Request(loc, headers={"User-Agent": "NodeCloud-DLNA/1.0"})
            with urllib.request.urlopen(req, timeout=2.0) as resp:
                xml_text = resp.read(262144).decode("utf-8", errors="ignore")
            parsed = parse_device_description(xml_text, loc)
            if parsed and parsed["control_url"] not in seen_ctrl:
                seen_ctrl.add(parsed["control_url"])
                devices.append(parsed)
        except Exception:
            continue
    return devices


def _send_soap(control_url: str, action: str, inner_xml: str) -> None:
    if not is_private_lan_url(control_url):
        raise ValueError("Blocked non-LAN DLNA control URL")

    envelope = (
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        f"<s:Body>{inner_xml}</s:Body>"
        "</s:Envelope>"
    ).encode("utf-8")

    req = urllib.request.Request(
        control_url,
        data=envelope,
        method="POST",
        headers={
            "Content-Type": 'text/xml; charset="utf-8"',
            "SOAPACTION": f'"{AV_TRANSPORT_TYPE}#{action}"',
        },
    )
    with urllib.request.urlopen(req, timeout=4.0) as resp:
        resp.read(4096)


def cast_play(control_url: str, media_url: str, title: str = "Node Cloud Video") -> None:
    safe_url = escape(media_url)
    safe_title = escape(title or "Node Cloud Video")
    didl = escape(
        f'<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        f'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        f'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        f'<item id="0" parentID="-1" restricted="1">'
        f"<dc:title>{safe_title}</dc:title>"
        f"<upnp:class>object.item.videoItem</upnp:class>"
        f'<res protocolInfo="http-get:*:video/mp4:*">{safe_url}</res>'
        f"</item></DIDL-Lite>"
    )
    set_uri_xml = (
        f'<u:SetAVTransportURI xmlns:u="{AV_TRANSPORT_TYPE}">'
        "<InstanceID>0</InstanceID>"
        f"<CurrentURI>{safe_url}</CurrentURI>"
        f"<CurrentURIMetaData>{didl}</CurrentURIMetaData>"
        "</u:SetAVTransportURI>"
    )
    _send_soap(control_url, "SetAVTransportURI", set_uri_xml)

    play_xml = (
        f'<u:Play xmlns:u="{AV_TRANSPORT_TYPE}">'
        "<InstanceID>0</InstanceID>"
        "<Speed>1</Speed>"
        "</u:Play>"
    )
    _send_soap(control_url, "Play", play_xml)


def cast_control(control_url: str, command: str, seek_seconds: float = 0.0) -> None:
    cmd = (command or "").strip().lower()
    if cmd == "play":
        _send_soap(
            control_url,
            "Play",
            f'<u:Play xmlns:u="{AV_TRANSPORT_TYPE}"><InstanceID>0</InstanceID><Speed>1</Speed></u:Play>',
        )
    elif cmd == "pause":
        _send_soap(
            control_url,
            "Pause",
            f'<u:Pause xmlns:u="{AV_TRANSPORT_TYPE}"><InstanceID>0</InstanceID></u:Pause>',
        )
    elif cmd == "stop":
        _send_soap(
            control_url,
            "Stop",
            f'<u:Stop xmlns:u="{AV_TRANSPORT_TYPE}"><InstanceID>0</InstanceID></u:Stop>',
        )
    elif cmd == "seek":
        total = max(0, int(seek_seconds))
        h = total // 3600
        m = (total % 3600) // 60
        s = total % 60
        target = f"{h:02d}:{m:02d}:{s:02d}"
        _send_soap(
            control_url,
            "Seek",
            f'<u:Seek xmlns:u="{AV_TRANSPORT_TYPE}"><InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>{target}</Target></u:Seek>',
        )
    else:
        raise ValueError(f"Unsupported cast command: {command}")
