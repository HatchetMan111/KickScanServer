"""GPS-Import für Spieler-Handys (GPX/CSV) — Laufdaten ohne Video-Abhängigkeit.

Ablage: KickScan importiert GPSLogger-Exporte (GPX/KML/CSV, F-Droid) oder
beliebige CSVs mit Zeit/Lat/Lon. Umrechnung in lokale Meter + optional
auf Pitch-Koordinaten per 4 GPS-Ecken des Spielfelds.
"""
from __future__ import annotations

import csv
import io
import math
import xml.etree.ElementTree as ET
from datetime import datetime

from .homography import compute_homography, apply_homography, pitch_corners

EARTH_R = 6371000.0


def _parse_time(raw: str) -> float:
    raw = raw.strip()
    for fmt in ("%Y-%m-%dT%H:%M:%S.%fZ", "%Y-%m-%dT%H:%M:%SZ",
                "%Y-%m-%dT%H:%M:%S.%f%z", "%Y-%m-%d %H:%M:%S",
                "%Y-%m-%dT%H:%M:%S"):
        try:
            dt = datetime.strptime(raw.replace("+00:00", "Z"), fmt)
            return dt.timestamp()
        except ValueError:
            continue
    try:  # numerischer Unix-Zeitstempel
        return float(raw)
    except ValueError:
        return 0.0


def parse_gpx(content: bytes) -> list[dict]:
    root = ET.fromstring(content.decode("utf-8", errors="ignore"))
    points = []
    for elem in root.iter():
        if elem.tag.endswith("trkpt"):
            lat = float(elem.get("lat")); lon = float(elem.get("lon"))
            t = 0.0
            for child in elem:
                if child.tag.endswith("time") and child.text:
                    t = _parse_time(child.text)
            points.append({"t": t, "lat": lat, "lon": lon})
    return sorted(points, key=lambda p: p["t"])


_TIME_KEYS = ("time", "timestamp", "t", "datetime", "date")
_LAT_KEYS = ("lat", "latitude", "gps_lat")
_LON_KEYS = ("lon", "lng", "longitude", "gps_lon", "long")


def parse_csv(content: bytes) -> list[dict]:
    text = content.decode("utf-8-sig", errors="ignore")
    sample = text[:2048]
    try:
        dialect = csv.Sniffer().sniff(sample, delimiters=",;")
    except csv.Error:
        dialect = csv.excel
    reader = csv.DictReader(io.StringIO(text), dialect=dialect)
    fields = {f.lower().strip(): f for f in (reader.fieldnames or [])}

    def pick(keys):
        for k in keys:
            if k in fields:
                return fields[k]
        return None

    kt, klat, klon = pick(_TIME_KEYS), pick(_LAT_KEYS), pick(_LON_KEYS)
    if not (klat and klon):
        raise ValueError("CSV braucht Spalten für Zeit, Latitude, Longitude")
    points = []
    for row in reader:
        try:
            points.append({
                "t": _parse_time(str(row.get(kt, ""))) if kt else float(len(points)),
                "lat": float(row[klat]), "lon": float(row[klon]),
            })
        except (TypeError, ValueError):
            continue
    return sorted(points, key=lambda p: p["t"])


def parse_any(name: str, content: bytes) -> list[dict]:
    lower = name.lower()
    if lower.endswith((".gpx", ".kml")):
        return parse_gpx(content)
    return parse_csv(content)


def to_local_meters(points: list[dict]) -> list[dict]:
    """Lat/Lon -> lokale X/Y-Meter (Ursprung = erster Punkt)."""
    if not points:
        return []
    lat0 = math.radians(points[0]["lat"]); lon0 = math.radians(points[0]["lon"])
    out = []
    for p in points:
        x = EARTH_R * (math.radians(p["lon"]) - lon0) * math.cos(lat0)
        y = EARTH_R * (math.radians(p["lat"]) - lat0)
        out.append({"t": p["t"], "x": round(x, 2), "y": round(y, 2)})
    return out


def _median_step_filter(series: list[dict], window: int = 5) -> list[dict]:
    """Gleitender Median gegen GPS-Jitter (entfernt Ausreißer-Sprünge)."""
    if len(series) < 3:
        return series
    out = []
    half = window // 2
    for i, cur in enumerate(series):
        lo = max(0, i - half); hi = min(len(series), i + half + 1)
        xs = sorted(s["x"] for s in series[lo:hi])
        ys = sorted(s["y"] for s in series[lo:hi])
        out.append({"t": cur["t"], "x": xs[len(xs) // 2], "y": ys[len(ys) // 2]})
    return out


def gps_stats(points_m: list[dict]) -> dict:
    """Distanz/Top-Speed/Sprints aus geglätteten Meter-Punkten."""
    series = _median_step_filter(points_m)
    distance = 0.0; top = 0.0; sprints = 0; speeds = []
    for a, b in zip(series, series[1:]):
        dt = b["t"] - a["t"]
        if dt <= 0 or dt > 5:
            continue
        step = math.hypot(b["x"] - a["x"], b["y"] - a["y"])
        speed = step / dt
        if speed > 12:  # >43 km/h = GPS-Ausreißer, überspringen
            continue
        distance += step; speeds.append(speed)
        top = max(top, speed)
        if speed >= 6.2:
            sprints += 1
    # Heatmap 21x14 auf Pitch-Grenzen des Tracks
    heat = None
    if series:
        xs = [p["x"] for p in series]; ys = [p["y"] for p in series]
        cols, rows = 21, 14
        grid = [[0] * cols for _ in range(rows)]
        x0, x1 = min(xs), max(xs); y0, y1 = min(ys), max(ys)
        sx = max(x1 - x0, 1e-6); sy = max(y1 - y0, 1e-6)
        for p in series:
            c = min(cols - 1, int((p["x"] - x0) / sx * cols))
            r = min(rows - 1, int((p["y"] - y0) / sy * rows))
            grid[r][c] += 1
        heat = {"cols": cols, "rows": rows, "grid": grid,
                "x_range_m": [round(x0, 1), round(x1, 1)],
                "y_range_m": [round(y0, 1), round(y1, 1)]}
    return {
        "points": len(series),
        "distance_m": round(distance, 1),
        "top_speed_kmh": round(top * 3.6, 1),
        "avg_speed_kmh": round((sum(speeds) / len(speeds)) * 3.6, 1) if speeds else 0.0,
        "sprint_samples": sprints,
        "duration_min": round((series[-1]["t"] - series[0]["t"]) / 60, 1)
                        if len(series) > 1 else 0,
        "heatmap": heat,
    }


def to_pitch_points(points_m: list[dict], gps_corners_m: list[list[float]],
                    preset: str = "11er") -> list[dict]:
    """Lokale GPS-Meter → Pitch-Meter über die 4 Spielfeld-Ecken (GPS)."""
    matrix = compute_homography(gps_corners_m, pitch_corners(preset))
    mapped = apply_homography(matrix, [[p["x"], p["y"]] for p in points_m])
    return [{"t": p["t"], "x": round(float(x), 2), "y": round(float(y), 2)}
            for p, (x, y) in zip(points_m, mapped)]
