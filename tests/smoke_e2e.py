"""Synthetischer End-to-End-Smoke (kein echtes Spielmaterial nötig):

Erzeugt ein Fake-Video (grüner Platz, blaue/rote Rechteck-Spieler,
weißer Ball), läuft die volle Pipeline mit Blob-Demo-Detektor +
Kalibrierung und prüft Tracks/Stats/Dateien.
Aufruf: python3 tests/smoke_e2e.py
"""
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import cv2
import numpy as np

from kickscan.detection import BlobDetector
from kickscan.pipeline import process_video

W, H, FPS, SEC = 1280, 720, 10, 10


def make_video(path: Path) -> None:
    writer = cv2.VideoWriter(str(path), cv2.VideoWriter_fourcc(*"mp4v"),
                             FPS, (W, H))
    for f in range(FPS * SEC):
        frame = np.full((H, W, 3), (40, 140, 40), dtype=np.uint8)  # BGR grün
        t = f / FPS
        # Pitch-Linien grob (weiß)
        cv2.rectangle(frame, (90, 70), (1190, 650), (255, 255, 255), 3)
        # 3 blaue + 3 rote Spieler laufen
        for i in range(3):
            x = int(180 + i * 120 + t * 18)
            y = int(180 + i * 60 + (10 if i % 2 else -10))
            cv2.rectangle(frame, (x, y), (x + 22, y + 62), (220, 80, 30), -1)
            x2 = int(700 + i * 130 - t * 15)
            y2 = int(420 + i * 45)
            cv2.rectangle(frame, (x2, y2), (x2 + 22, y2 + 62), (30, 30, 220), -1)
        # Ball bewegt sich
        bx = int(300 + t * 45); by = int(320 + t * 8)
        cv2.circle(frame, (bx, by), 7, (255, 255, 255), -1)
        writer.write(frame)
    writer.release()


def main() -> None:
    tmp = Path(tempfile.mkdtemp(prefix="kickscan-smoke-"))
    video = tmp / "fake-match.mp4"
    make_video(video)
    out = tmp / "out"
    points = [[90, 70], [1190, 70], [1190, 650], [90, 650]]  # TL TR BR BL
    result = process_video(video, out, pitch_points=points, preset="11er",
                           sample_fps=5.0, detector=BlobDetector())
    meta, stats = result["meta"], result["stats"]
    print("Meta:", {k: meta[k] for k in ("detector", "calibrated", "sampled_frames")})
    print("Spieler:", len(stats["players"]), "Events:", len(stats["events"]))
    for fname in ("tracks.json", "tracks_px.json", "stats.json",
                  "tracks.csv", "meta.json"):
        assert (out / fname).exists(), f"Datei fehlt: {fname}"
    tracks = json.loads((out / "tracks.json").read_text())
    assert len(tracks) >= 40, f"zu wenige Frames: {len(tracks)}"
    found = sum(len(f["players"]) for f in tracks) / len(tracks)
    print(f"Ø Spieler/Frame: {found:.1f}")
    assert found >= 4, "Detektor findet zu wenig Spieler im Fake-Video"
    assert meta["calibrated"] is True
    dist = [p["distance_m"] for p in stats["players"].values()]
    assert dist and max(dist) > 2, f"Keine Laufdistanz in Metern: {dist}"
    assert stats["heatmap"] is not None
    teams = {p["team"] for p in stats["players"].values()}
    print("Teams erkannt:", teams, "| max. Distanz:", max(dist), "m")
    print(f"SMOKE OK → {out}")


if __name__ == "__main__":
    main()
