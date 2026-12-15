"""Pitch-Kalibrierung: Bildpunkte (Feld-Ecken) -> Meter-Koordinaten.

Punktreihenfolge überall: [TL, TR, BR, BL] (linkes oberes, rechtes oberes,
rechtes unteres, linkes unteres Spielfeld-Eck aus Kamerasicht).
Pitch-Koordinaten: x = Länge 0..L (Tor zu Tor), y = Breite 0..W.
"""
from __future__ import annotations

import numpy as np

PITCH_PRESETS = {
    "11er": (105.0, 68.0),
    "9er": (75.0, 50.0),
    "7er": (60.0, 40.0),
    "5er": (40.0, 25.0),
}
POINT_NAMES = ["Ecke oben links", "Ecke oben rechts",
               "Ecke unten rechts", "Ecke unten links"]


def pitch_corners(preset: str = "11er") -> np.ndarray:
    length, width = PITCH_PRESETS.get(preset, PITCH_PRESETS["11er"])
    return np.array([[0, 0], [length, 0], [length, width], [0, width]],
                    dtype=np.float32)


def compute_homography(image_points, pitch_points) -> np.ndarray:
    """3x3-Homography Bild->Pitch aus 4 korrespondierenden Punkten."""
    import cv2

    src = np.array(image_points, dtype=np.float32).reshape(-1, 1, 2)
    dst = np.array(pitch_points, dtype=np.float32).reshape(-1, 1, 2)
    if src.shape[0] < 4:
        raise ValueError("Mindestens 4 Kalibrierpunkte nötig")
    matrix, _ = cv2.findHomography(src, dst, method=0)
    if matrix is None:
        raise ValueError("Homography konnte nicht berechnet werden "
                         "(Punkte kollinear/fehlerhaft?)")
    return matrix


def apply_homography(matrix: np.ndarray, points) -> np.ndarray:
    """Punkte (N,2) durch Homography transformieren -> (N,2) Meter."""
    import cv2

    pts = np.array(points, dtype=np.float32).reshape(-1, 1, 2)
    out = cv2.perspectiveTransform(pts, matrix).reshape(-1, 2)
    return out


def feet_point(bbox) -> tuple[float, float]:
    """Fußpunkt einer Bounding-Box = Mitte der Unterkante."""
    x1, y1, x2, y2 = bbox
    return ((x1 + x2) / 2.0, float(y2))
