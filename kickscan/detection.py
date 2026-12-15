"""Detektoren (austauschbar):

- YoloDetector: Ultralytics YOLO (person + sports ball, COCO). Braucht
  `pip install ultralytics` + optional ein fein-trainiertes Fußball-Modell
  (KS_YOLO_WEIGHTS). Hinweis Lizenz: Ultralytics ist AGPL-3.0 — dieses
  Projekt bleibt MIT; wer YOLO ausliefert, muss dessen Lizenz beachten.
- BlobDetector: Demo-/Test-Detektor ohne Modelle (farbige Objekte auf
  grünem Grund). NICHT für echte Spiele gedacht, hält aber die Pipeline
  ohne GPU/Download testbar — und beweist die Kette End-zu-End.
- make_tracker: ByteTrack aus `supervision` (MIT), wenn verfügbar,
  sonst der eingebaute IoU-Tracker.
"""
from __future__ import annotations

from .tracking import Detection, IoUTracker
from .teams import jersey_color

COCO_PERSON = 0
COCO_SPORTS_BALL = 32


class YoloDetector:
    name = "yolo"

    def __init__(self, weights: str = "yolo11m.pt", device: str | None = None):
        from ultralytics import YOLO  # optional, schwer (torch)

        self.model = YOLO(weights)
        self.device = device

    def detect(self, frame) -> list[Detection]:
        kwargs = {"verbose": False}
        if self.device:
            kwargs["device"] = self.device
        results = self.model(frame, **kwargs)[0]
        out = []
        for box in results.boxes:
            cls = int(box.cls[0])
            if cls == COCO_PERSON:
                kind = "person"
            elif cls == COCO_SPORTS_BALL:
                kind = "ball"
            else:
                continue
            x1, y1, x2, y2 = [float(v) for v in box.xyxy[0]]
            conf = float(box.conf[0]) if box.conf is not None else 1.0
            color = jersey_color(frame, (x1, y1, x2, y2)) if kind == "person" else None
            out.append(Detection((x1, y1, x2, y2), conf, kind, color))
        return out


class BlobDetector:
    """Demo-Detektor: findet sättigte Objekte auf (annahm.) grünem Platz.

    Große Blobs = Personen, kleine runde = Ball. Nur für synthetische
    Tests/Demos ohne Modell-Download gedacht.
    """
    name = "blob-demo"

    def detect(self, frame) -> list[Detection]:
        import cv2
        import numpy as np

        hsv = cv2.cvtColor(frame, cv2.COLOR_BGR2HSV)
        # Grün (Platz) maskieren, Rest = Objekte
        green = cv2.inRange(hsv, np.array([35, 40, 40]), np.array([90, 255, 255]))
        mask = cv2.bitwise_not(green)
        mask = cv2.morphologyEx(mask, cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
        # RETR_TREE: Objekte *innerhalb* der Pitch-Linien werden sonst nicht gesehen
        contours, _ = cv2.findContours(mask, cv2.RETR_TREE,
                                       cv2.CHAIN_APPROX_SIMPLE)
        h, w = frame.shape[:2]
        out = []
        for cnt in contours:
            x, y, cw, ch = cv2.boundingRect(cnt)
            area = cw * ch
            if area < 0.0004 * w * h or area > 0.05 * w * h:
                continue  # Rauschen bzw. Pitch-Linien selbst
            if ch > h * 0.03 and ch > cw * 1.2:
                kind = "person"
            elif area < 0.002 * w * h:
                kind = "ball"
            else:
                kind = "person"
            bbox = (float(x), float(y), float(x + cw), float(y + ch))
            color = jersey_color(frame, bbox) if kind == "person" else None
            out.append(Detection(bbox, 0.9, kind, color))
        out.sort(key=lambda d: d.bbox[0])
        return out


def make_detector(mode: str, weights: str = "yolo11m.pt"):
    """auto: YOLO wenn importierbar + Gewicht(e) vorhanden, sonst Blob-Demo."""
    if mode == "blob":
        return BlobDetector()
    try:
        import ultralytics  # noqa: F401
        return YoloDetector(weights)
    except Exception:
        if mode == "yolo":
            raise RuntimeError(
                "KS_DETECTOR=yolo, aber ultralytics ist nicht installiert. "
                "In der VM installiert der Installer es (--with-yolo); "
                "lokal: pip install ultralytics")
        return BlobDetector()


def make_tracker():
    """ByteTrack (supervision, MIT), wenn vorhanden, sonst IoU-Tracker."""
    try:
        import supervision as sv  # noqa: F401
        return _SupervisionByteTrack()
    except Exception:
        return IoUTracker()


class _SupervisionByteTrack:
    """Dünner Adapter: supervision.ByteTrack auf unsere Detection-Liste."""

    def __init__(self):
        import supervision as sv
        self._tracker = sv.ByteTrack()
        self._next_fallback = 100000

    def update(self, detections, frame_idx):
        import numpy as np
        persons = [d for d in detections if d.kind == "person"]
        if not persons:
            return []
        from .tracking import Track
        xyxy = np.array([d.bbox for d in persons], dtype=float)
        conf = np.array([d.conf for d in persons], dtype=float)
        cls = np.zeros(len(persons), dtype=int)
        # supervision erwartet xyxy/conf/class_id-Dicts
        try:
            from supervision import Detections
            dets = Detections(xyxy=xyxy, confidence=conf, class_id=cls)
            tracked = self._tracker.update_with_detections(dets)
            ids = tracked.tracker_id
            boxes = tracked.xyxy
        except Exception:
            ids = np.arange(len(persons)); boxes = xyxy
        out = []
        for i, det in enumerate(persons):
            tid = int(ids[i]) if ids is not None and i < len(ids) else i
            bbox = tuple(float(v) for v in boxes[i]) if i < len(boxes) else det.bbox
            out.append(Track(tid, bbox, "person", det.conf, det.color, 0,
                             [(frame_idx, bbox)]))
        return out
