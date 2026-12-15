"""KickScan-Konfiguration (Umgebungsvariablen, Präfix KS_)."""
from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path


def _int(name: str, default: int) -> int:
    try:
        return int(os.environ.get(name, default))
    except ValueError:
        return default


def _float(name: str, default: float) -> float:
    try:
        return float(os.environ.get(name, default))
    except ValueError:
        return default


@dataclass
class Settings:
    data_dir: Path = Path(os.environ.get("KS_DATA_DIR", "data"))
    detector: str = os.environ.get("KS_DETECTOR", "auto")  # auto|yolo|blob
    yolo_weights: str = os.environ.get("KS_YOLO_WEIGHTS", "yolo11m.pt")
    sample_fps: float = _float("KS_SAMPLE_FPS", 5.0)
    delay_sec: int = _int("KS_DELAY_SEC", 300)  # Near-Live Rückstand (s)
    retention_days: int = _int("KS_RETENTION_DAYS", 30)
    segment_sec: int = _int("KS_SEGMENT_SEC", 30)
    token: str = os.environ.get("KS_TOKEN", "")  # leer = kein Token-Schutz
    host: str = os.environ.get("KS_HOST", "0.0.0.0")
    port: int = _int("KS_PORT", 8785)

    @property
    def matches_dir(self) -> Path:
        return self.data_dir / "matches"

    @property
    def db_path(self) -> Path:
        return self.data_dir / "kickscan.db"

    def ensure_dirs(self) -> None:
        self.matches_dir.mkdir(parents=True, exist_ok=True)


def get_settings() -> Settings:
    return Settings()
