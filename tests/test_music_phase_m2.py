from datetime import datetime, timedelta
from pathlib import Path

import backend.core.database as db_mod
import backend.services.scanner as scan_mod


def _make_fake_audio(path: Path, payload: bytes = b"ID3" + b"\x01\x02\x03\x04" * 4096) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return path


def test_albums_artists_genres_grouping(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    t1_path = _make_fake_audio(root / "Music" / "ArtistA" / "song1.mp3", b"ID3" + b"1" * 40000)
    t2_path = _make_fake_audio(root / "Music" / "ArtistA" / "song2.mp3", b"ID3" + b"2" * 40000)
    t3_path = _make_fake_audio(root / "Music" / "ArtistB" / "song3.mp3", b"ID3" + b"3" * 40000)

    id1 = scan_mod.index_audio_file(drv, root, t1_path)
    id2 = scan_mod.index_audio_file(drv, root, t2_path)
    id3 = scan_mod.index_audio_file(drv, root, t3_path)
    assert id1 and id2 and id3

    with db_mod.get_db() as conn:
        conn.execute(
            "UPDATE tracks SET artist='Nova', album='Midnight', album_artist='Nova', genre='Synthwave', year=2024, duration=180 WHERE id IN (?, ?)",
            (id1, id2),
        )
        conn.execute(
            "UPDATE tracks SET artist='Echo', album='Sunrise', album_artist='Echo', genre='Ambient', year=2025, duration=210 WHERE id = ?",
            (id3,),
        )
        conn.commit()

    albums = client.get("/api/music/albums", headers=headers).json()["albums"]
    assert len(albums) == 2
    mid = next(a for a in albums if a["album"] == "Midnight")
    assert mid["track_count"] == 2
    assert mid["total_duration"] == 360.0
    assert mid["year"] == 2024

    artists = client.get("/api/music/artists", headers=headers).json()["artists"]
    assert len(artists) == 2
    nova = next(a for a in artists if a["artist"] == "Nova")
    assert nova["track_count"] == 2
    assert nova["album_count"] == 1

    genres = client.get("/api/music/genres", headers=headers).json()["genres"]
    assert len(genres) == 2
    synth = next(g for g in genres if g["genre"] == "Synthwave")
    assert synth["track_count"] == 2


def test_synced_lrc_parsing_and_offset_persistence(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    audio_path = _make_fake_audio(root / "Music" / "lyric_track.mp3", b"ID3" + b"L" * 40000)
    lrc_path = root / "Music" / "lyric_track.lrc"
    lrc_path.write_text(
        "[00:01.50]First line\n[00:05.00][00:25.00]Chorus line\n",
        encoding="utf-8",
    )

    tid = scan_mod.index_audio_file(drv, root, audio_path)
    assert tid is not None

    lyr_res = client.get(f"/api/music/lyrics/{tid}", headers=headers)
    assert lyr_res.status_code == 200
    body = lyr_res.json()
    assert body["has_synced"] is True
    assert len(body["lines"]) == 3
    assert body["lines"][0]["time_ms"] == 1500
    assert body["lines"][1]["time_ms"] == 5000
    assert body["lines"][2]["time_ms"] == 25000
    assert body["lines"][2]["text"] == "Chorus line"
    assert "First line" in body["plain_text"]

    off_res = client.post(f"/api/music/lyrics/{tid}/offset", json={"offset_ms": 15000}, headers=headers)
    assert off_res.status_code == 200
    assert off_res.json()["offset_ms"] == 10000  # clamped to -10000..10000

    lyr_res2 = client.get(f"/api/music/lyrics/{tid}", headers=headers).json()
    assert lyr_res2["offset_ms"] == 10000


def test_smart_playlists_from_play_logs(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    id_most = scan_mod.index_audio_file(drv, root, _make_fake_audio(root / "Music" / "most.mp3", b"ID3" + b"M" * 40000))
    id_forg = scan_mod.index_audio_file(drv, root, _make_fake_audio(root / "Music" / "forg.mp3", b"ID3" + b"F" * 40000))
    id_never = scan_mod.index_audio_file(drv, root, _make_fake_audio(root / "Music" / "never.mp3", b"ID3" + b"N" * 40000))
    assert id_most and id_forg and id_never

    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    old_str = (datetime.now() - timedelta(days=45)).strftime("%Y-%m-%d %H:%M:%S")

    with db_mod.get_db() as conn:
        for _ in range(5):
            conn.execute(
                "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed) VALUES (?, ?, 120, 1)",
                (id_most, now_str),
            )
        for _ in range(3):
            conn.execute(
                "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed) VALUES (?, ?, 100, 1)",
                (id_forg, old_str),
            )
        conn.commit()

    sp_list = client.get("/api/music/smart-playlists", headers=headers).json()["smart_playlists"]
    slugs = {s["slug"]: s for s in sp_list}
    assert slugs["most_played"]["track_count"] == 2
    assert slugs["forgotten_favorites"]["track_count"] == 1
    assert slugs["never_played"]["track_count"] == 1

    most_detail = client.get("/api/music/smart-playlists/most_played", headers=headers).json()["tracks"]
    assert most_detail[0]["id"] == id_most

    forg_detail = client.get("/api/music/smart-playlists/forgotten_favorites", headers=headers).json()["tracks"]
    assert [t["id"] for t in forg_detail] == [id_forg]

    never_detail = client.get("/api/music/smart-playlists/never_played", headers=headers).json()["tracks"]
    assert [t["id"] for t in never_detail] == [id_never]


def test_music_reports_monthly_and_yearly(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    tid = scan_mod.index_audio_file(drv, root, _make_fake_audio(root / "Music" / "rep.mp3", b"ID3" + b"R" * 40000))
    assert tid is not None

    with db_mod.get_db() as conn:
        conn.execute("UPDATE tracks SET title='Horizon', artist='Skyline', genre='Lo-Fi' WHERE id=?", (tid,))
        conn.execute(
            "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed, title, artist) VALUES (?, '2026-05-10 14:20:00', 180, 1, 'Horizon', 'Skyline')",
            (tid,),
        )
        conn.execute(
            "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed, title, artist) VALUES (?, '2026-05-11 14:40:00', 240, 1, 'Horizon', 'Skyline')",
            (tid,),
        )
        conn.execute(
            "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed, title, artist) VALUES (?, '2026-08-03 20:10:00', 300, 1, 'Horizon', 'Skyline')",
            (tid,),
        )
        conn.commit()

    m_rep = client.get("/api/music/reports?period=monthly&year=2026&month=5", headers=headers).json()
    assert m_rep["total_plays"] == 2
    assert m_rep["total_listen_seconds"] == 420
    assert m_rep["active_days"] == 2
    assert m_rep["peak_hour"] == 14
    assert m_rep["top_artists"][0]["artist"] == "Skyline"
    assert len(m_rep["daily_breakdown"]) == 2

    y_rep = client.get("/api/music/reports?period=yearly&year=2026", headers=headers).json()
    assert y_rep["total_plays"] == 3
    assert y_rep["total_listen_seconds"] == 720
    assert y_rep["active_days"] == 3
    assert len(y_rep["monthly_breakdown"]) == 2
