import json
from pathlib import Path

import backend.core.database as db_mod
import backend.services.video_previews as previews_mod
from backend.services.dlna import is_private_lan_url, parse_device_description


def _insert_video(drv: str, root: Path, rel_path: str, duration: float = 120.0) -> int:
    fp = root / rel_path
    fp.parent.mkdir(parents=True, exist_ok=True)
    fp.write_bytes(b"\x00\x00\x00\x1cftypisom" + b"\x00" * 4096)
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO videos (
                drive, rel_path, title, file_path, folder_category, size_bytes,
                duration, resolution, codec, audio_codec, container, subtitle_tracks_json, added_at
            )
            VALUES (?, ?, ?, ?, 'Media', ?, ?, '1920x1080', 'h264/aac', 'aac', 'mp4', '[]', '2026-12-26 10:00:00')
            """,
            (drv, rel_path, fp.stem, str(fp), fp.stat().st_size, duration),
        )
        conn.commit()
        row = conn.execute("SELECT id FROM videos WHERE drive=? AND rel_path=?", (drv, rel_path)).fetchone()
        return int(row["id"])


def test_multilang_subtitles_and_srt_to_vtt_conversion(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    vid = _insert_video(drv, root, "Media/movie.mp4")
    (root / "Media" / "movie.en.srt").write_text(
        "1\n00:00:01,000 --> 00:00:03,500\nHello world\n",
        encoding="utf-8",
    )
    (root / "Media" / "movie.ta.vtt").write_text(
        "WEBVTT\n\n00:00:01.000 --> 00:00:03.500\nVanakkam\n",
        encoding="utf-8",
    )

    subs = client.get(f"/api/videos/{vid}/subtitles", headers=headers).json()["subtitles"]
    assert len(subs) == 2
    langs = {s["language"] for s in subs}
    assert langs == {"English", "Tamil"}

    en_track = next(s for s in subs if s["language"] == "English")
    vtt_res = client.get(f"/api/videos/{vid}/subtitle", params={"track": en_track["id"]}, headers=headers)
    assert vtt_res.status_code == 200
    assert vtt_res.text.startswith("WEBVTT")
    assert "00:00:01.000 --> 00:00:03.500" in vtt_res.text
    assert "Hello world" in vtt_res.text


def test_preview_sprite_generation_and_caching(isolated_env, monkeypatch):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    sprites_dir = isolated_env["tmp_path"] / "sprites"
    monkeypatch.setattr(previews_mod, "SPRITES_DIR", sprites_dir)
    monkeypatch.setattr(previews_mod, "find_ffmpeg", lambda: "ffmpeg")

    def _fake_run(cmd, capture_output=True, timeout=90, creationflags=0):
        out_jpg = Path(cmd[-1])
        out_jpg.parent.mkdir(parents=True, exist_ok=True)
        out_jpg.write_bytes(b"\xff\xd8\xff\xe0FAKEJPEG")

        class _R:
            returncode = 0

        return _R()

    monkeypatch.setattr(previews_mod.subprocess, "run", _fake_run)

    vid = _insert_video(drv, root, "Media/clip.mp4", duration=100.0)
    vp = root / "Media" / "clip.mp4"
    meta = previews_mod.generate_sprite_sheet(vid, vp, 100.0)
    assert meta is not None
    assert meta["tile_width"] == 160
    assert meta["tile_height"] == 90
    assert (sprites_dir / f"{vid}.jpg").exists()
    assert (sprites_dir / f"{vid}.json").exists()

    meta_res = client.get(f"/api/videos/{vid}/preview-meta", headers=headers)
    assert meta_res.status_code == 200
    assert meta_res.json()["status"] == "ready"
    assert meta_res.json()["tile_width"] == 160

    sprite_res = client.get(f"/api/videos/{vid}/preview-sprite", headers=headers)
    assert sprite_res.status_code == 200
    assert sprite_res.content.startswith(b"\xff\xd8\xff\xe0")


def test_dlna_ssrf_guard_xml_parser_and_cast_link_auth(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    # SSRF guard: allow private LAN, reject loopback/link-local/public/non-http
    assert is_private_lan_url("http://192.168.1.45:8008/upnp/control") is True
    assert is_private_lan_url("http://10.0.0.25:49152/desc.xml") is True
    assert is_private_lan_url("http://127.0.0.1:8000/desc.xml") is False
    assert is_private_lan_url("http://169.254.169.254/latest/meta-data/") is False
    assert is_private_lan_url("http://8.8.8.8/desc.xml") is False
    assert is_private_lan_url("https://192.168.1.45/desc.xml") is False

    sample_xml = """<?xml version="1.0"?>
    <root xmlns="urn:schemas-upnp-org:device-1-0">
      <device>
        <friendlyName>Living Room TV</friendlyName>
        <serviceList>
          <service>
            <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
            <controlURL>/upnp/control/AVTransport1</controlURL>
          </service>
        </serviceList>
      </device>
    </root>"""
    parsed = parse_device_description(sample_xml, "http://192.168.1.45:1400/xml/device_description.xml")
    assert parsed is not None
    assert parsed["name"] == "Living Room TV"
    assert parsed["control_url"] == "http://192.168.1.45:1400/upnp/control/AVTransport1"

    vid = _insert_video(drv, root, "Media/cast_test.mp4")
    cast_res = client.get(f"/api/videos/{vid}/cast-link", headers=headers)
    assert cast_res.status_code == 200
    body = cast_res.json()
    assert "<svg" in body["qr_svg"]
    assert "exp=" in body["signed_url"] and "sig=" in body["signed_url"]

    # Signed URL works without X-API-Key header
    signed_path = "/" + body["signed_url"].split("://", 1)[1].split("/", 1)[1]
    stream_res = client.get(signed_path)
    assert stream_res.status_code == 200
