"""Video-Pipeline: Aufnahme -> Detektion -> Tracking -> Teams -> Meter -> Stats.

Schreibt pro Match ins Ausgabeverzeichnis:
  tracks_px.json   Roh-Tracks in Pixeln (+ Ball) — Basis für Neukalibrierung
  tracks.json      Tracks in Pitch-Metern (falls kalibriert), sonst Pixel
  stats.json       Spieler-/Teamstatistik, Heatmaps, Events (experimentell)
  tracks.csv       flache Tabelle (Export / externe Analyse)
  meta.json        Herkunft, Detektor, Kalibrierung, Warnungen

Privacy: Privacy-Masken werden vor der Detektion angewendet, Tonspur
wird beim Ingest entfernt (siehe ingest.py), IDs sind pseudonym.
"""
from __future__ import annotations

import csv
import json
import math
import time
from pathlib import Path

from . import analytics
from .detection import make_detector, make_tracker
from .homography import (compute_homography, apply_homography, feet_point,
                         pitch_corners)
from .privacy import apply_masks
from .teams import assign_teams


def _write_json(path: Path, data) -> None:
    path.write_text(json.dumps(data, ensure_ascii=False, indent=1),
                    encoding="utf-8")


def process_video(video_path: str | Path, out_dir: str | Path,
                  pitch_points=None, preset: str = "11er",
                  sample_fps: float = 5.0, masks=None,
                  detector=None, tracker=None,
                  progress_cb=None, annotate: bool = False) -> dict:
    import cv2

    video_path = Path(video_path); out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    if detector is None:
        detector = make_detector("auto")
    if tracker is None:
        tracker = make_tracker()

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Video kann nicht geöffnet werden: {video_path}")
    src_fps = cap.get(cv2.CAP_PROP_FPS) or 25.0
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0)
    step = max(1, int(round(src_fps / max(sample_fps, 0.1))))

    frames_px: list[dict] = []
    track_colors: dict[int, list[tuple]] = {}
    frame_idx = 0
    sampled = 0
    t0 = time.time()
    writer = None
    if annotate:
        w = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)); h = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
        writer = cv2.VideoWriter(str(out_dir / "annotated.mp4"),
                                 cv2.VideoWriter_fourcc(*"mp4v"), src_fps, (w, h))
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        if frame_idx % step != 0:
            if writer is not None:
                writer.write(frame)
            frame_idx += 1
            continue
        frame = apply_masks(frame, masks)
        detections = detector.detect(frame)
        ball_dets = [d for d in detections if d.kind == "ball"]
        tracked = tracker.update(detections, sampled)
        players = []
        for tr in tracked:
            fx, fy = feet_point(tr.bbox)
            players.append({"id": tr.track_id, "px": round(fx, 1),
                            "py": round(fy, 1),
                            "bbox": [round(v, 1) for v in tr.bbox]})
            if tr.color is not None:
                track_colors.setdefault(tr.track_id, []).append(tr.color)
        ball_px = None
        if ball_dets:
            b = max(ball_dets, key=lambda d: d.conf)
            ball_px = {"px": round((b.bbox[0] + b.bbox[2]) / 2, 1),
                       "py": round((b.bbox[1] + b.bbox[3]) / 2, 1)}
        frames_px.append({"t": round(frame_idx / src_fps, 2),
                          "players": players, "ball": ball_px})
        if writer is not None:
            for tr in tracked:
                x1, y1, x2, y2 = [int(v) for v in tr.bbox]
                cv2.rectangle(frame, (x1, y1), (x2, y2), (0, 255, 0), 2)
                cv2.putText(frame, str(tr.track_id), (x1, max(12, y1 - 4)),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 255, 0), 1)
            writer.write(frame)
        if progress_cb and sampled % 25 == 0:
            progress_cb({"processed_frames": sampled,
                         "total_src_frames": total,
                         "elapsed_sec": round(time.time() - t0, 1)})
        sampled += 1
        frame_idx += 1
    cap.release()
    if writer is not None:
        writer.release()

    # Team-Zuordnung über Median-Trikotfarbe je Track
    median_colors = {}
    for tid, cols in track_colors.items():
        if cols:
            median_colors[tid] = tuple(
                float(sorted(c[i] for c in cols)[len(cols) // 2])
                for i in range(3))
    teams = assign_teams(median_colors)
    for fr in frames_px:
        for p in fr["players"]:
            p["team"] = teams.get(p["id"], 0)

    length, width = preset_dims(preset)
    meta = {
        "detector": getattr(detector, "name", "custom"),
        "sample_fps": sample_fps, "src_fps": src_fps,
        "sampled_frames": sampled,
        "preset": preset, "pitch_m": [length, width],
        "calibrated": False, "warnings": [],
        "privacy_masks": bool(masks),
    }
    if getattr(detector, "name", "") == "blob-demo":
        meta["warnings"].append(
            "Blob-Demo-Detektor aktiv (kein YOLO installiert) — "
            "nur für Tests/Demos, keine echten Spielergebnisse erwarten.")
    _write_json(out_dir / "tracks_px.json", frames_px)
    frames_m = to_meters(frames_px, pitch_points, preset, meta)
    _write_json(out_dir / "tracks.json", frames_m)
    stats = analytics.compute_stats(frames_m, length, width,
                                    calibrated=meta["calibrated"])
    _write_json(out_dir / "stats.json", stats)
    _write_tracks_csv(frames_m, out_dir / "tracks.csv")
    _write_json(out_dir / "meta.json", meta)
    return {"meta": meta, "stats": stats, "out_dir": str(out_dir)}


def preset_dims(preset: str) -> tuple[float, float]:
    from .homography import PITCH_PRESETS
    return PITCH_PRESETS.get(preset, PITCH_PRESETS["11er"])


def to_meters(frames_px, pitch_points, preset: str, meta: dict) -> list[dict]:
    """Pixel-Tracks -> Meter-Tracks (falls Kalibrierung vorhanden)."""
    if not pitch_points or len(pitch_points) < 4:
        meta["warnings"].append(
            "Keine Kalibrierung: Koordinaten sind Pixel, Distanz/Speed "
            "sind nur relativ. Im UI 4 Spielfeld-Ecken anklicken.")
        return [{"t": fr["t"],
                 "players": [{"id": p["id"], "x": p["px"], "y": p["py"],
                              "team": p.get("team", 0)} for p in fr["players"]],
                 "ball": ({"x": fr["ball"]["px"], "y": fr["ball"]["py"]}
                          if fr.get("ball") else None)}
                for fr in frames_px]
    matrix = compute_homography(pitch_points, pitch_corners(preset))
    meta["calibrated"] = True
    meta["pitch_points_px"] = pitch_points
    out = []
    for fr in frames_px:
        pts = [[p["px"], p["py"]] for p in fr["players"]]
        mapped = apply_homography(matrix, pts) if pts else []
        players = [{"id": p["id"], "x": round(float(m[0]), 2),
                    "y": round(float(m[1]), 2), "team": p.get("team", 0)}
                   for p, m in zip(fr["players"], mapped)]
        ball = None
        if fr.get("ball"):
            bm = apply_homography(matrix, [[fr["ball"]["px"], fr["ball"]["py"]]])[0]
            ball = {"x": round(float(bm[0]), 2), "y": round(float(bm[1]), 2)}
        out.append({"t": fr["t"], "players": players, "ball": ball})
    return out


def recalibrate(out_dir: str | Path, pitch_points, preset: str = "11er") -> dict:
    """Erneute Meter-Umrechnung aus tracks_px.json — ohne Neu-Detektion."""
    out_dir = Path(out_dir)
    frames_px = json.loads((out_dir / "tracks_px.json").read_text(encoding="utf-8"))
    meta_path = out_dir / "meta.json"
    meta = json.loads(meta_path.read_text(encoding="utf-8")) if meta_path.exists() else {}
    meta["warnings"] = [w for w in meta.get("warnings", [])
                        if "Keine Kalibrierung" not in w]
    frames_m = to_meters(frames_px, pitch_points, preset, meta)
    _write_json(out_dir / "tracks.json", frames_m)
    _write_json(out_dir / "meta.json", meta)
    length, width = preset_dims(preset)
    stats = analytics.compute_stats(frames_m, length, width,
                                    calibrated=meta["calibrated"])
    _write_json(out_dir / "stats.json", stats)
    _write_tracks_csv(frames_m, out_dir / "tracks.csv")
    return {"meta": meta, "stats": stats}


def _write_tracks_csv(frames, path: Path) -> None:
    with path.open("w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["t_sec", "track_id", "team", "x", "y", "kind"])
        for fr in frames:
            for p in fr["players"]:
                w.writerow([fr["t"], p["id"], p.get("team", 0),
                            p["x"], p["y"], "player"])
            if fr.get("ball"):
                w.writerow([fr["t"], -1, "", fr["ball"]["x"],
                            fr["ball"]["y"], "ball"])


def extract_frame(video_path: str | Path, out_path: str | Path,
                  at_sec: float = 1.0) -> bool:
    import cv2
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        return False
    fps = cap.get(cv2.CAP_PROP_FPS) or 25.0
    cap.set(cv2.CAP_PROP_POS_FRAMES, int(at_sec * fps))
    ok, frame = cap.read()
    if not ok:
        cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
        ok, frame = cap.read()
    cap.release()
    if not ok:
        return False
    return bool(cv2.imwrite(str(out_path), frame))
