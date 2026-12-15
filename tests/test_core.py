"""KickScan Core-Tests (ohne YOLO/GPU/Netz). Aufruf: python3 -m pytest tests -q
oder einzeln: python3 tests/test_core.py"""
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import numpy as np
from kickscan import analytics, gps as gps_mod, privacy
from kickscan.homography import compute_homography, apply_homography, pitch_corners
from kickscan.teams import assign_teams
from kickscan.tracking import Detection, IoUTracker


def test_homography_corners():
    # Bild-Ecken (schräg) -> Pitch-Ecken exakt
    img_pts = [[100, 80], [1800, 60], [1900, 950], [80, 980]]
    m = compute_homography(img_pts, pitch_corners("11er"))
    mapped = apply_homography(m, img_pts)
    expected = pitch_corners("11er")
    err = float(np.max(np.abs(mapped - expected)))
    assert err < 1.0, f"Homography-Fehler {err}"
    # Mittelpunkt bleibt ≈ Feldmitte
    mid = apply_homography(m, [[995, 505]])[0]
    assert abs(mid[0] - 52.5) < 3 and abs(mid[1] - 34) < 3


def test_iou_tracker_keeps_id():
    tr = IoUTracker()
    f0 = tr.update([Detection((0, 0, 20, 60)), Detection((100, 0, 120, 60))], 0)
    ids0 = sorted(t.track_id for t in f0)
    f1 = tr.update([Detection((2, 0, 22, 60)), Detection((102, 0, 122, 60))], 1)
    ids1 = sorted(t.track_id for t in f1)
    assert ids0 == ids1 and len(ids1) == 2
    # Neue Person -> neue ID
    f2 = tr.update([Detection((2, 0, 22, 60)), Detection((500, 0, 520, 60))], 2)
    assert len({t.track_id for t in f2}) == 2


def test_team_assignment():
    colors = {}
    for i in range(5):
        colors[i] = (200, 30, 30)      # Blau (BGR)
    for i in range(5, 10):
        colors[i] = (30, 30, 210)      # Rot
    teams = assign_teams(colors)
    assert teams[0] == teams[4] and teams[5] == teams[9]
    assert teams[0] != teams[5]


def test_analytics_distance_and_possession():
    frames = []
    for i in range(11):
        x = 10 + i * 1.0  # 1 m pro Sekunde
        frames.append({
            "t": float(i),
            "players": [{"id": 1, "x": x, "y": 30.0, "team": 0},
                        {"id": 2, "x": 90 - i, "y": 30.0, "team": 1}],
            "ball": {"x": x + 0.5, "y": 30.0},
        })
    stats = analytics.compute_stats(frames, 105, 68, calibrated=True)
    assert stats["players"]["1"]["distance_m"] > 7  # Median-Filter kürzt Enden leicht
    assert stats["players"]["1"]["top_speed"] > 3  # km/h, ~3.6
    assert float(stats["possession_pct"]["0"]) > 80
    assert stats["heatmap"] is not None and stats["heatmap"]["max"] >= 1


def test_privacy_masks():
    frame = np.zeros((10, 10, 3), dtype=np.uint8)
    frame[:, :] = 255
    privacy.apply_masks(frame, [[0.0, 0.0, 0.5, 1.0]])
    assert frame[5, 2].sum() == 0 and frame[5, 8].sum() == 765


def test_gps_parse_and_stats():
    # 21 Punkte à 1 m Richtung Nord (9e-6 Grad ≈ 1 m), 1 s Abstand
    trkpts = "".join(
        f'<trkpt lat="48.000000" lon="9.000000"><time>2026-01-01T10:00:{i:02d}Z</time></trkpt>'
        if i == 0 else
        f'<trkpt lat="{48.0 + i * 0.000009:.6f}" lon="9.000000">'
        f'<time>2026-01-01T10:00:{i:02d}Z</time></trkpt>'
        for i in range(21))
    gpx = (f'<?xml version="1.0"?><gpx><trk><trkseg>{trkpts}'
           '</trkseg></trk></gpx>').encode()
    pts = gps_mod.parse_gpx(gpx)
    assert len(pts) == 21
    meters = gps_mod.to_local_meters(pts)
    assert meters[-1]["y"] > 15  # ~22 m Nord
    st = gps_mod.gps_stats(meters)
    assert 15 < st["distance_m"] < 25, st
    # CSV-Variante
    csv_data = b"time,lat,lon\n2026-01-01T10:00:00Z,48.0,9.0\n2026-01-01T10:00:10Z,48.00009,9.0\n"
    pts2 = gps_mod.parse_csv(csv_data)
    assert len(pts2) == 2


def test_retention_purge():
    import tempfile
    import time as _time
    root = Path(tempfile.mkdtemp(prefix="ks-purge-"))
    old = root / "match1" / "raw.mp4"
    old.parent.mkdir(parents=True)
    old.write_bytes(b"x" * 100)
    new = root / "match1" / "keep.mp4"
    new.write_bytes(b"y" * 50)
    old_mtime = _time.time() - 40 * 86400
    import os
    os.utime(old, (old_mtime, old_mtime))
    res = privacy.purge_expired(root, retention_days=30)
    assert not old.exists() and new.exists()
    assert res["kept"] == 1 and res["freed_bytes"] == 100


def test_shot_event_detected():
    frames = []
    for i in range(6):
        # Ball rast Richtung linkes Tor (x klein), Spieler 1 daneben
        frames.append({"t": i * 0.2,
                       "players": [{"id": 1, "x": 8.0, "y": 34.0, "team": 0}],
                       "ball": {"x": 9 - i * 1.5, "y": 34.0}})
    stats = analytics.compute_stats(frames, 105, 68, calibrated=True)
    types = [e["type"] for e in stats["events"]]
    assert "shot" in types, stats["events"]


def test_store_threadsafe():
    """DB-Zugriff aus fremdem Thread (FastAPI-Threadpool-Smoke-Bug)."""
    import tempfile
    from concurrent.futures import ThreadPoolExecutor

    from kickscan import store
    root = Path(tempfile.mkdtemp(prefix="ks-store-"))
    conn = store.connect(root / "test.db")
    mid = store.create_match(conn, "Thread-Test", root / "out")
    with ThreadPoolExecutor(2) as ex:
        got = ex.submit(store.get_match, conn, mid).result(timeout=10)
        listed = ex.submit(store.list_matches, conn).result(timeout=10)
    assert got and got["id"] == mid and len(listed) >= 1


def test_live_delay_segments():
    import tempfile
    import time as _time

    from kickscan.ingest import LiveSession, RtspRecorder
    root = Path(tempfile.mkdtemp(prefix="ks-live-"))
    rec = RtspRecorder("rtsp://example.invalid/x", root, segment_sec=30)
    for i in range(3):
        (root / f"seg-{i:05d}.mp4").write_bytes(b"x")
    # Segmente alt genug für 300s-Delay simulieren
    old = _time.time() - 1000
    import os
    for p in root.glob("seg-*.mp4"):
        os.utime(p, (old, old))
    processed = []
    session = LiveSession(rec, delay_sec=300,
                          process_fn=lambda seg, idx: processed.append(idx))
    rec.proc = None  # nicht laufend -> alle alten Segmente "fertig"
    ready = session.ready_segments(now=_time.time())
    assert [s.name for s in ready] == [f"seg-{i:05d}.mp4" for i in range(3)]
    # Frisches Segment darf bei laufendem Recorder nicht drankommen
    fresh = root / "seg-00003.mp4"; fresh.write_bytes(b"x")
    class _P:
        def poll(self): return None
    rec.proc = _P()  # laufend
    ready2 = session.ready_segments(now=_time.time())
    assert fresh not in ready2


def test_strip_audio():
    import shutil
    import subprocess
    import tempfile
    if not shutil.which("ffmpeg"):
        return  # Umgebung ohne ffmpeg: überspringen
    root = Path(tempfile.mkdtemp(prefix="ks-audio-"))
    src = root / "with-audio.mp4"; dst = root / "no-audio.mp4"
    subprocess.run(["ffmpeg", "-y", "-f", "lavfi", "-i",
                    "color=c=green:s=160x90:d=1:r=10",
                    "-f", "lavfi", "-i", "sine=frequency=440:d=1",
                    "-shortest", str(src)],
                   capture_output=True, timeout=120, check=False)
    if not src.exists():
        return
    assert privacy.strip_audio(src, dst)
    out = subprocess.run(["ffprobe", "-v", "quiet", "-show_streams",
                          "-of", "csv=p=0", str(dst)],
                         capture_output=True, text=True, timeout=60)
    assert "audio" not in (out.stdout or "").lower(), out.stdout


if __name__ == "__main__":
    import traceback
    tests = [(n, f) for n, f in sorted(globals().items())
             if n.startswith("test_") and callable(f)]
    failed = 0
    for name, fn in tests:
        try:
            fn()
            print(f"OK   {name}")
        except Exception:
            failed += 1
            print(f"FAIL {name}")
            traceback.print_exc()
    print(f"{len(tests) - failed}/{len(tests)} OK")
    raise SystemExit(1 if failed else 0)
