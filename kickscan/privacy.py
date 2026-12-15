"""Datenschutz-Features (lokal-first, DSGVO by design):

- Privacy-Masken: Rechtecke (Tribüne/Weg/Nachbargrundstück) werden vor
  jeder Verarbeitung geschwärzt.
- Ton wird beim Ingest entfernt (ffmpeg -an) — Audio ist für die Analyse
  nicht nötig und rechtlich die heikelste Komponente.
- Löschfristen: abgelaufene Rohvideos/GPS-Rohdaten werden automatisch
  entfernt (Retention-Job).
- Keine Cloud, keine Telemetrie, keine Gesichtserkennung, keine Namen
  im System (nur Codes P01, P02, ...).
"""
from __future__ import annotations

import shutil
import subprocess
import time
from pathlib import Path


def apply_masks(frame, masks: list[list[float]] | None):
    """Masks = normalisierte Rechtecke [x1,y1,x2,y2] (0..1) -> schwarz."""
    if not masks:
        return frame
    h, w = frame.shape[:2]
    for m in masks:
        x1, y1, x2, y2 = m
        px1 = max(0, min(w - 1, int(x1 * w))); px2 = max(0, min(w, int(x2 * w)))
        py1 = max(0, min(h - 1, int(y1 * h))); py2 = max(0, min(h, int(y2 * h)))
        frame[py1:py2, px1:px2] = 0
    return frame


def strip_audio(src: str | Path, dst: str | Path) -> bool:
    """Kopiert Video ohne Tonspur (falls ffmpeg vorhanden)."""
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return False
    cmd = [ffmpeg, "-y", "-i", str(src), "-an", "-c:v", "copy", str(dst)]
    result = subprocess.run(cmd, capture_output=True, timeout=3600)
    return result.returncode == 0 and Path(dst).exists()


RAW_SUFFIXES = {".mp4", ".mov", ".mkv", ".avi", ".webm"}


def purge_expired(root: Path, retention_days: int, dry_run: bool = False) -> dict:
    """Löscht Rohvideos + GPS-Rohdaten älter als retention_days."""
    cutoff = time.time() - retention_days * 86400
    removed, kept, freed = [], 0, 0
    if not root.exists():
        return {"removed": removed, "kept": 0, "freed_bytes": 0}
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        is_raw = path.suffix.lower() in RAW_SUFFIXES or \
            path.suffix.lower() in {".gpx", ".csv"} and "gps" in path.parts
        if not is_raw:
            continue
        if path.stat().st_mtime < cutoff:
            size = path.stat().st_size
            removed.append(str(path.relative_to(root)))
            freed += size
            if not dry_run:
                path.unlink(missing_ok=True)
        else:
            kept += 1
    return {"removed": removed, "kept": kept, "freed_bytes": freed}
