"""Near-Live-Ingest: RTSP-Kamera -> 30s-Segmente -> Verarbeitung mit Rückstand.

Die Kamera bleibt fest auf dem ganzen Feld (kein Schwenk/Tracking nötig).
ffmpeg nimmt ohne Tonspur auf (DSGVO: Audio deaktiviert) und schneidet
Segmente. Ein Worker-Prozess verarbeitet Segmente erst, wenn sie älter
als `delay_sec` sind (Standard 300 s = 5 Min) — dadurch bleibt der
Rückstand konstant, solange die Auswertung schneller als Echtzeit läuft.
"""
from __future__ import annotations

import shutil
import subprocess
import threading
import time
from pathlib import Path


class RtspRecorder:
    def __init__(self, url: str, out_dir: Path, segment_sec: int = 30):
        self.url = url
        self.out_dir = Path(out_dir)
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.segment_sec = segment_sec
        self.proc: subprocess.Popen | None = None
        self.started_at = time.time()

    def start(self) -> None:
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            raise RuntimeError("ffmpeg nicht gefunden (im VM-Setup enthalten)")
        pattern = str(self.out_dir / "seg-%05d.mp4")
        cmd = [ffmpeg, "-y", "-rtsp_transport", "tcp", "-i", self.url,
               "-an",  # KEIN Ton (Datenschutz + Dateigröße)
               "-c:v", "copy",
               "-f", "segment", "-segment_time", str(self.segment_sec),
               "-reset_timestamps", "1", pattern]
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
        self.started_at = time.time()

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.proc = None

    @property
    def running(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def segments(self) -> list[Path]:
        return sorted(self.out_dir.glob("seg-*.mp4"))


class LiveSession:
    """Aufnahme + Delay-Verarbeitung für ein laufendes Match."""

    def __init__(self, recorder: RtspRecorder, delay_sec: int,
                 process_fn, poll_sec: float = 5.0):
        self.recorder = recorder
        self.delay_sec = delay_sec
        self.process_fn = process_fn  # (segment_path, index) -> None
        self.poll_sec = poll_sec
        self.processed: set[int] = set()
        self.errors: list[str] = []
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.started_at = time.time()

    # Index aus Dateiname seg-00007.mp4 ableiten
    @staticmethod
    def _index(path: Path) -> int:
        try:
            return int(path.stem.split("-")[-1])
        except ValueError:
            return -1

    def ready_segments(self, now: float | None = None) -> list[Path]:
        now = now or time.time()
        ready = []
        for seg in self.recorder.segments():
            idx = self._index(seg)
            if idx in self.processed:
                continue
            # Segment gilt als fertig, wenn das nächste existiert oder
            # es älter als delay_sec ist (letztes Segment vor Stopp).
            if seg.stat().st_mtime <= now - 2 and \
                    (seg.stat().st_mtime <= now - self.delay_sec
                     or not self.recorder.running):
                ready.append(seg)
        return ready

    def _run(self) -> None:
        while not self._stop.is_set():
            for seg in self.ready_segments():
                idx = self._index(seg)
                try:
                    self.process_fn(seg, idx)
                except Exception as exc:  # weiterlaufen, Fehler sammeln
                    self.errors.append(f"Segment {seg.name}: {exc}")
                self.processed.add(idx)
            time.sleep(self.poll_sec)

    def start(self) -> None:
        self.recorder.start()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        self.started_at = time.time()

    def stop(self, finish: bool = True) -> dict:
        if finish:
            # Recorder stoppen, dann restliche Segmente abarbeiten
            self.recorder.stop()
            for seg in self.ready_segments():
                idx = self._index(seg)
                try:
                    self.process_fn(seg, idx)
                except Exception as exc:
                    self.errors.append(f"Segment {seg.name}: {exc}")
                self.processed.add(idx)
        else:
            self.recorder.stop()
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=5)
        return {"processed_segments": sorted(self.processed),
                "errors": self.errors,
                "segments_total": len(self.recorder.segments())}
