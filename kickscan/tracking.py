"""Leichtgewichtiger IoU-Tracker (Fallback ohne ByteTrack/supervision).

Für den Produktivbetrieb kann supervision.ByteTrack verwendet werden
(siehe detection.make_tracker) — der Algorithmus hier ist bewusst simpel
und deterministisch, damit Tests ohne Zusatzpakete laufen.
"""
from __future__ import annotations

from dataclasses import dataclass, field


@dataclass
class Detection:
    bbox: tuple  # x1, y1, x2, y2 (Pixel)
    conf: float = 1.0
    kind: str = "person"  # person | ball
    color: tuple | None = None  # mittlerer Trikot-Farbwert (BGR)


@dataclass
class Track:
    track_id: int
    bbox: tuple
    kind: str
    conf: float = 1.0
    color: tuple | None = None
    misses: int = 0
    history: list = field(default_factory=list)  # (frame_idx, bbox)


def iou(a, b) -> float:
    x1 = max(a[0], b[0]); y1 = max(a[1], b[1])
    x2 = min(a[2], b[2]); y2 = min(a[3], b[3])
    inter = max(0.0, x2 - x1) * max(0.0, y2 - y1)
    union = ((a[2] - a[0]) * (a[3] - a[1]) +
             (b[2] - b[0]) * (b[3] - b[1]) - inter)
    return inter / union if union > 0 else 0.0


class IoUTracker:
    def __init__(self, max_age_frames: int = 15, iou_threshold: float = 0.25):
        self.max_age = max_age_frames
        self.iou_threshold = iou_threshold
        self.tracks: dict[int, Track] = {}
        self._next_id = 1

    def update(self, detections: list[Detection], frame_idx: int) -> list[Track]:
        persons = [d for d in detections if d.kind == "person"]
        # Kandidaten nach IoU sortieren (greedy, beste Paare zuerst)
        pairs = []
        for tid, tr in self.tracks.items():
            if tr.kind != "person":
                continue
            for di, det in enumerate(persons):
                score = iou(tr.bbox, det.bbox)
                if score >= self.iou_threshold:
                    pairs.append((score, tid, di))
        pairs.sort(reverse=True)
        used_tracks: set[int] = set()
        used_dets: set[int] = set()
        for _score, tid, di in pairs:
            if tid in used_tracks or di in used_dets:
                continue
            used_tracks.add(tid); used_dets.add(di)
            tr = self.tracks[tid]
            det = persons[di]
            tr.bbox = det.bbox; tr.conf = det.conf; tr.color = det.color
            tr.misses = 0
            tr.history.append((frame_idx, det.bbox))
        for tid, tr in list(self.tracks.items()):
            if tr.kind == "person" and tid not in used_tracks:
                tr.misses += 1
                if tr.misses > self.max_age:
                    del self.tracks[tid]
        for di, det in enumerate(persons):
            if di not in used_dets:
                tid = self._next_id; self._next_id += 1
                self.tracks[tid] = Track(
                    tid, det.bbox, det.kind, det.conf, det.color, 0,
                    [(frame_idx, det.bbox)])
        current = [t for t in self.tracks.values()
                   if t.history and t.history[-1][0] == frame_idx]
        seen: set[int] = set()
        out = []
        for t in current:
            if t.track_id not in seen:
                seen.add(t.track_id)
                out.append(t)
        return out
