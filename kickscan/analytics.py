"""Spieler- und Teamstatistik aus Meter-Tracks.

Eingabe läuft über "frames": Liste von Dicts
  {"t": Sekunden, "players": [{"id", "x", "y", "team"}], "ball": {"x","y"}|None}
x/y in Pitch-Metern (nach Homography) oder Pixeln (unkalibriert, dann
sind Distanz/Speed nur relative Werte — im Ergebnis markiert).
"""
from __future__ import annotations

import math
from collections import defaultdict

SPRINT_MS = 6.2  # ~22 km/h


def _median(values: list[float]) -> float:
    s = sorted(values)
    n = len(s)
    if n == 0:
        return 0.0
    return s[n // 2] if n % 2 else 0.5 * (s[n // 2 - 1] + s[n // 2])


def smooth_series(points: list[dict], window: int = 5) -> list[dict]:
    """Laufender Median je Track gegen Detektions-Jitter (für Distanz/Speed)."""
    by_id: dict[int, list[dict]] = defaultdict(list)
    for fr in frames_all(points):
        for p in fr["players"]:
            by_id[p["id"]].append({"t": fr["t"], "x": p["x"], "y": p["y"],
                                   "team": p.get("team", 0)})
    out: dict[int, list[dict]] = {}
    half = window // 2
    for pid, series in by_id.items():
        smoothed = []
        for i, cur in enumerate(series):
            lo = max(0, i - half); hi = min(len(series), i + half + 1)
            smoothed.append({
                "t": cur["t"], "team": cur["team"],
                "x": _median([s["x"] for s in series[lo:hi]]),
                "y": _median([s["y"] for s in series[lo:hi]]),
            })
        out[pid] = smoothed
    return out


def frames_all(frames):
    return frames


def player_stats(smoothed: dict[int, list[dict]], calibrated: bool) -> dict:
    players = {}
    for pid, series in smoothed.items():
        distance = 0.0
        top_speed = 0.0
        sprint_samples = 0
        speed_sum = 0.0; speed_n = 0
        for a, b in zip(series, series[1:]):
            dt = b["t"] - a["t"]
            if dt <= 0 or dt > 2.5:  # Lücke = neuer Abschnitt, nicht springen
                continue
            step = math.hypot(b["x"] - a["x"], b["y"] - a["y"])
            speed = step / dt
            if speed > 15:  # physikalisch unsinnig (Tracking-Fehler)
                continue
            distance += step
            speed_sum += speed; speed_n += 1
            top_speed = max(top_speed, speed)
            if speed >= SPRINT_MS:
                sprint_samples += 1
        span = (series[-1]["t"] - series[0]["t"]) / 60.0 if len(series) > 1 else 0
        players[str(pid)] = {
            "id": pid,
            "team": series[0]["team"] if series else 0,
            "distance_m": round(distance, 1),
            "top_speed": round(top_speed * 3.6, 1) if calibrated else None,
            "avg_speed": round((speed_sum / speed_n) * 3.6, 1)
                         if calibrated and speed_n else None,
            "sprint_samples": sprint_samples,
            "minutes_tracked": round(span, 1),
            "samples": len(series),
        }
    return players


def heatmap(smoothed: dict[int, list[dict]], length: float, width: float,
            cols: int = 21, rows: int = 14) -> dict:
    grid = [[0] * cols for _ in range(rows)]
    per_player: dict[str, list[list[int]]] = {}
    for pid, series in smoothed.items():
        g = [[0] * cols for _ in range(rows)]
        for s in series:
            c = min(cols - 1, max(0, int(s["x"] / length * cols)))
            r = min(rows - 1, max(0, int(s["y"] / width * rows)))
            g[r][c] += 1
            grid[r][c] += 1
        per_player[str(pid)] = g
    max_v = max((max(row) for row in grid), default=0) or 1
    return {"cols": cols, "rows": rows, "max": max_v,
            "grid": grid, "per_player": per_player}


def team_shape(frames, length: float) -> dict:
    """Centroid, Kompaktheit und Drittel-Besetzung pro Team über die Zeit."""
    shape = {0: [], 1: []}
    thirds = {0: [0, 0, 0], 1: [0, 0, 0]}
    for fr in frames:
        by_team: dict[int, list[dict]] = defaultdict(list)
        for p in fr["players"]:
            if p.get("team") in (0, 1):
                by_team[p["team"]].append(p)
        for team, members in by_team.items():
            cx = sum(m["x"] for m in members) / len(members)
            cy = sum(m["y"] for m in members) / len(members)
            spread = sum(math.hypot(m["x"] - cx, m["y"] - cy)
                         for m in members) / len(members)
            shape[team].append({"t": fr["t"], "cx": round(cx, 1),
                                "cy": round(cy, 1), "spread_m": round(spread, 1)})
            for m in members:
                thirds[team][min(2, int(m["x"] / length * 3))] += 1
    return {"centroids": shape, "thirds": thirds}


def possession_and_events(frames, length: float, width: float) -> dict:
    """Ballbesitz (nächster Spieler am Ball) + experimentelle Events.

    Events sind Heuristiken (Pässe über Besitzzwechsel, Schüsse über
    schnelle Ballbewegung in Torrichtung) — als solche markiert.
    """
    poss = {0: 0, 1: 0, -1: 0}
    events: list[dict] = []
    owner = None
    owner_since = 0.0
    ball_prev = None
    last_shot_t = -999.0
    for fr in frames:
        ball = fr.get("ball")
        if not ball or not fr["players"]:
            continue
        nearest = min(fr["players"],
                      key=lambda p: math.hypot(p["x"] - ball["x"],
                                               p["y"] - ball["y"]))
        dist = math.hypot(nearest["x"] - ball["x"], nearest["y"] - ball["y"])
        team = nearest.get("team", 0) if dist < 3.0 else -1
        poss[team] = poss.get(team, 0) + 1
        if team in (0, 1) and owner is not None and team != owner \
                and fr["t"] - owner_since >= 1.0:
            events.append({"t": round(fr["t"], 1), "type": "pass_or_turnover",
                           "from_team": owner, "to_team": team,
                           "x": round(ball["x"], 1), "y": round(ball["y"], 1),
                           "confidence": "experimental"})
        if team in (0, 1):
            owner = team; owner_since = fr["t"]
        # Schuss-Heuristik: Ball schnell Richtung Torlinie
        if ball_prev is not None:
            dt = fr["t"] - ball_prev["t"]
            if 0 < dt <= 0.5:
                vx = (ball["x"] - ball_prev["x"]) / dt
                near_left = ball["x"] < length * 0.08 and vx < -6
                near_right = ball["x"] > length * 0.92 and vx > 6
                if (near_left or near_right) and fr["t"] - last_shot_t > 10:
                    last_shot_t = fr["t"]
                    events.append({"t": round(fr["t"], 1), "type": "shot",
                                   "team": team, "x": round(ball["x"], 1),
                                   "y": round(ball["y"], 1),
                                   "confidence": "experimental"})
        ball_prev = {"t": fr["t"], "x": ball["x"], "y": ball["y"]}
    total = sum(poss.values()) or 1
    return {
        "possession_pct": {str(k): round(100 * v / total, 1)
                           for k, v in poss.items()},
        "events": events,
    }


def compute_stats(frames, pitch_length: float, pitch_width: float,
                  calibrated: bool) -> dict:
    smoothed = smooth_series(frames)
    players = player_stats(smoothed, calibrated)
    shape = team_shape(frames, pitch_length)
    poss = possession_and_events(frames, pitch_length, pitch_width)
    result = {
        "calibrated": calibrated,
        "units": "m" if calibrated else "px (unkalibriert)",
        "players": players,
        "heatmap": heatmap(smoothed, max(pitch_length, 1), max(pitch_width, 1))
                   if calibrated else None,
        "team_shape": shape,
        "possession_pct": poss["possession_pct"],
        "events": poss["events"],
        "team_totals": {},
    }
    totals: dict[str, dict] = {}
    for p in players.values():
        t = totals.setdefault(str(p["team"]),
                              {"distance_m": 0.0, "players": 0, "sprints": 0})
        t["distance_m"] += p["distance_m"]; t["players"] += 1
        t["sprints"] += p["sprint_samples"]
    for t in totals.values():
        t["distance_m"] = round(t["distance_m"], 1)
    result["team_totals"] = totals
    return result
