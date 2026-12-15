"""SQLite-Ablage: Matches, GPS-Geräte, Jobstatus (lokal, kein Cloud-Sync)."""
from __future__ import annotations

import functools
import json
import sqlite3
import threading
import time
from pathlib import Path

_LOCK = threading.RLock()


def _locked(fn):
    """SQLite-Verbindung ist prozessweit — Zugriffe serialisieren
    (FastAPI-Threadpool + Pipeline-Hintergrundthreads teilen sie)."""

    @functools.wraps(fn)
    def wrapper(*args, **kwargs):
        with _LOCK:
            return fn(*args, **kwargs)

    return wrapper


def connect(db_path: Path) -> sqlite3.Connection:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(db_path, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS matches (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            source_type TEXT NOT NULL DEFAULT 'upload',
            video_path TEXT DEFAULT '',
            out_dir TEXT NOT NULL,
            preset TEXT NOT NULL DEFAULT '11er',
            calibration_json TEXT DEFAULT '',
            status TEXT NOT NULL DEFAULT 'queued',
            delay_sec INTEGER DEFAULT 300,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS gps_devices (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            match_id INTEGER NOT NULL,
            label TEXT NOT NULL,
            device_code TEXT NOT NULL DEFAULT '',
            track_id INTEGER DEFAULT -1,
            stats_json TEXT DEFAULT '',
            points_json TEXT DEFAULT '',
            created_at REAL NOT NULL
        );
        """)
    return conn


def _now() -> float:
    return time.time()


@_locked
def create_match(conn, name, out_dir, source_type="upload", video_path="",
                 preset="11er", calibration=None, delay_sec=300) -> int:
    cur = conn.execute(
        "INSERT INTO matches (name, source_type, video_path, out_dir, preset,"
        " calibration_json, status, delay_sec, created_at, updated_at)"
        " VALUES (?,?,?,?,?,?,?,?,?,?)",
        (name, source_type, str(video_path), str(out_dir), preset,
         json.dumps(calibration) if calibration else "",
         "queued", int(delay_sec), _now(), _now()))
    conn.commit()
    return int(cur.lastrowid)


@_locked
def set_status(conn, match_id: int, status: str) -> None:
    conn.execute("UPDATE matches SET status=?, updated_at=? WHERE id=?",
                 (status, _now(), match_id))
    conn.commit()


@_locked
def set_calibration(conn, match_id: int, points, preset: str) -> None:
    conn.execute(
        "UPDATE matches SET calibration_json=?, preset=?, updated_at=?"
        " WHERE id=?",
        (json.dumps(points), preset, _now(), match_id))
    conn.commit()


@_locked
def list_matches(conn) -> list[dict]:
    rows = conn.execute(
        "SELECT * FROM matches ORDER BY id DESC LIMIT 200").fetchall()
    return [dict(r) for r in rows]


@_locked
def get_match(conn, match_id: int) -> dict | None:
    row = conn.execute("SELECT * FROM matches WHERE id=?",
                       (match_id,)).fetchone()
    return dict(row) if row else None


@_locked
def delete_match(conn, match_id: int) -> bool:
    cur = conn.execute("DELETE FROM matches WHERE id=?", (match_id,))
    conn.execute("DELETE FROM gps_devices WHERE match_id=?", (match_id,))
    conn.commit()
    return cur.rowcount > 0


@_locked
def add_gps(conn, match_id, label, device_code, track_id, stats, points) -> int:
    cur = conn.execute(
        "INSERT INTO gps_devices (match_id, label, device_code, track_id,"
        " stats_json, points_json, created_at) VALUES (?,?,?,?,?,?,?)",
        (match_id, label, device_code, track_id,
         json.dumps(stats), json.dumps(points), _now()))
    conn.commit()
    return int(cur.lastrowid)


@_locked
def list_gps(conn, match_id: int) -> list[dict]:
    rows = conn.execute(
        "SELECT id, match_id, label, device_code, track_id, stats_json,"
        " created_at FROM gps_devices WHERE match_id=? ORDER BY id",
        (match_id,)).fetchall()
    out = []
    for r in rows:
        d = dict(r)
        d["stats"] = json.loads(d.pop("stats_json") or "{}")
        out.append(d)
    return out


@_locked
def get_gps_points(conn, gps_id: int) -> dict | None:
    row = conn.execute("SELECT * FROM gps_devices WHERE id=?",
                       (gps_id,)).fetchone()
    if not row:
        return None
    d = dict(row)
    d["stats"] = json.loads(d.pop("stats_json") or "{}")
    d["points"] = json.loads(d.pop("points_json") or "[]")
    return d
