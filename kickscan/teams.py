"""Team-Zuordnung über Trikotfarbe (eigener 2-/3-Means, keine sklearn-Abhängigkeit).

Konzept wie in gängigen Tutorial-Pipelines (pitch-eye / football_analysis):
Torso-Farbprobe jeder gel-trackten Person sammeln, clustern, die zwei
größten Cluster = Team A/B, Rest (Schiedsrichter/Torwart in Sonderfarbe) = -1.
"""
from __future__ import annotations

import numpy as np


def jersey_color(frame_bgr, bbox) -> tuple | None:
    """Medianfarbe des Trikotbereichs (25–55 % Höhe, mittlere 50 % Breite)."""
    x1, y1, x2, y2 = [int(v) for v in bbox]
    h, w = frame_bgr.shape[:2]
    x1, x2 = max(0, x1), min(w, x2)
    y1, y2 = max(0, y1), min(h, y2)
    if x2 - x1 < 4 or y2 - y1 < 10:
        return None
    cx1 = x1 + int((x2 - x1) * 0.25); cx2 = x1 + int((x2 - x1) * 0.75)
    cy1 = y1 + int((y2 - y1) * 0.20); cy2 = y1 + int((y2 - y1) * 0.55)
    crop = frame_bgr[cy1:cy2, cx1:cx2]
    if crop.size == 0:
        return None
    median = np.median(crop.reshape(-1, 3), axis=0)
    return tuple(float(v) for v in median)


def _kmeans(points: np.ndarray, k: int, iters: int = 30) -> tuple[np.ndarray, np.ndarray]:
    """Deterministisches k-Means (Init = äquidistante Punkte nach Abstand)."""
    n = len(points)
    centers = [points[0]]
    while len(centers) < k:
        dists = np.min([np.sum((points - c) ** 2, axis=1) for c in centers], axis=0)
        centers.append(points[int(np.argmax(dists))])
    centers = np.array(centers, dtype=float)
    labels = np.zeros(n, dtype=int)
    for _ in range(iters):
        d = np.stack([np.sum((points - c) ** 2, axis=1) for c in centers], axis=1)
        new = np.argmin(d, axis=1)
        if np.array_equal(new, labels):
            break
        labels = new
        for j in range(k):
            members = points[labels == j]
            if len(members):
                centers[j] = members.mean(axis=0)
    return labels, centers


def assign_teams(track_colors: dict[int, tuple]) -> dict[int, int]:
    """track_id -> 0 (Team A), 1 (Team B), -1 (sonstige: Schiri/Torwart).

    Weniger als 6 Tracks oder zu ähnliche Farben -> alle Team 0 (unentschieden).
    """
    ids = [tid for tid, c in track_colors.items() if c is not None]
    if len(ids) < 6:
        return {tid: 0 for tid in ids}
    pts = np.array([track_colors[t] for t in ids], dtype=float)
    k = 3 if len(ids) >= 9 else 2
    labels, centers = _kmeans(pts, k)
    counts = np.bincount(labels, minlength=k)
    # Zwei größte Cluster = Teams; Abstand der Zentren muss klar sein,
    # sonst ist die Farbtrennung unzuverlässig -> alles Team 0.
    order = np.argsort(-counts)
    c0, c1 = centers[order[0]], centers[order[1]]
    if np.linalg.norm(c0 - c1) < 30:  # BGR-Distanz, bewusst niedrig angesetzt
        return {tid: 0 for tid in ids}
    team_of_cluster = {int(order[0]): 0, int(order[1]): 1}
    return {tid: team_of_cluster.get(int(lbl), -1)
            for tid, lbl in zip(ids, labels)}
