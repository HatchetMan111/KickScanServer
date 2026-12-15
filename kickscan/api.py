"""KickScan HTTP-API (FastAPI).

Alles lokal: keine Cloud, keine Telemetrie. Optionaler Token-Schutz
(KS_TOKEN / ?token=...) wie bei den anderen LichtValley-Servern.
"""
from __future__ import annotations

import json
import shutil
import threading
from pathlib import Path

from fastapi import FastAPI, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

from . import gps as gps_mod
from . import pipeline, privacy, store
from .config import get_settings
from .homography import PITCH_PRESETS
from .ingest import LiveSession, RtspRecorder

SETTINGS = get_settings()
SETTINGS.ensure_dirs()
DB = store.connect(SETTINGS.db_path)
WEB_DIR = Path(__file__).resolve().parent.parent / "web"
JOBS: dict[int, dict] = {}
LIVE: dict[int, LiveSession] = {}
_lock = threading.Lock()


def _new_out_dir(match_name: str) -> Path:
    safe = "".join(c if c.isalnum() or c in "-_" else "_" for c in match_name)[:40]
    path = SETTINGS.matches_dir / f"{int(__import__('time').time())}-{safe or 'match'}"
    path.mkdir(parents=True, exist_ok=True)
    return path


def _run_pipeline(match_id: int, video: Path, out_dir: Path,
                  points, preset: str) -> None:
    with _lock:
        JOBS[match_id] = {"status": "running", "progress": {}}
    store.set_status(DB, match_id, "processing")

    def progress(info):
        with _lock:
            JOBS[match_id]["progress"] = info

    try:
        result = pipeline.process_video(
            video, out_dir, pitch_points=points, preset=preset,
            sample_fps=SETTINGS.sample_fps, progress_cb=progress)
        with _lock:
            JOBS[match_id] = {"status": "done", "meta": result["meta"]}
        store.set_status(DB, match_id, "done")
    except Exception as exc:
        with _lock:
            JOBS[match_id] = {"status": "error", "error": str(exc)}
        store.set_status(DB, match_id, f"error: {exc}")


app = FastAPI(title="KickScan", version="0.1.0")


@app.middleware("http")
async def token_guard(request: Request, call_next):
    if SETTINGS.token and request.url.path.startswith("/api/"):
        token = request.query_params.get("token") or \
            request.headers.get("x-kickscan-token", "")
        if token != SETTINGS.token:
            return JSONResponse({"detail": "Token fehlt/falsch (?token=...)"},
                                status_code=401)
    return await call_next(request)


@app.get("/api/health")
def health():
    from .detection import make_detector
    det = make_detector(SETTINGS.detector, SETTINGS.yolo_weights) \
        if SETTINGS.detector != "auto" else None
    return {
        "ok": True, "version": "0.1.0",
        "detector_mode": SETTINGS.detector,
        "detector": getattr(det, "name", "auto (YOLO wenn verfügbar, sonst Demo)"),
        "delay_sec": SETTINGS.delay_sec,
        "retention_days": SETTINGS.retention_days,
        "presets": list(PITCH_PRESETS.keys()),
        "ffmpeg": bool(shutil.which("ffmpeg")),
    }


@app.get("/api/matches")
def list_matches():
    out = []
    for m in store.list_matches(DB):
        with _lock:
            job = JOBS.get(m["id"], {})
        m["job"] = job
        m["live"] = m["id"] in LIVE
        out.append(m)
    return out


@app.post("/api/matches/upload")
async def upload_match(name: str = Form("Spiel"), preset: str = Form("11er"),
                       calibration: str = Form(""),
                       video: UploadFile = File(...)):
    out_dir = _new_out_dir(name)
    dest = out_dir / f"raw{Path(video.filename or 'video.mp4').suffix or '.mp4'}"
    with dest.open("wb") as fh:
        shutil.copyfileobj(video.file, fh)
    points = json.loads(calibration) if calibration else None
    mid = store.create_match(DB, name, out_dir, "upload", dest, preset, points)
    threading.Thread(target=_run_pipeline,
                     args=(mid, dest, out_dir, points, preset),
                     daemon=True).start()
    return {"id": mid, "out_dir": str(out_dir)}


@app.get("/api/matches/{match_id}")
def get_match(match_id: int):
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    out_dir = Path(m["out_dir"])
    for fname in ("meta.json", "stats.json"):
        p = out_dir / fname
        if p.exists():
            m[fname[:-5]] = json.loads(p.read_text(encoding="utf-8"))
    m["gps"] = store.list_gps(DB, match_id)
    with _lock:
        m["job"] = JOBS.get(match_id, {})
    return m


@app.delete("/api/matches/{match_id}")
def delete_match(match_id: int):
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    if match_id in LIVE:
        LIVE[match_id].stop(finish=False)
        del LIVE[match_id]
    store.delete_match(DB, match_id)
    shutil.rmtree(m["out_dir"], ignore_errors=True)
    return {"deleted": match_id}


@app.get("/api/matches/{match_id}/frame")
def match_frame(match_id: int, t: float = Query(1.0)):
    m = store.get_match(DB, match_id)
    if not m or not m["video_path"]:
        raise HTTPException(404, "Kein Video")
    frame_path = Path(m["out_dir"]) / "frame.jpg"
    if not pipeline.extract_frame(m["video_path"], frame_path, t):
        raise HTTPException(500, "Frame konnte nicht extrahiert werden")
    return FileResponse(frame_path, media_type="image/jpeg")


@app.post("/api/matches/{match_id}/calibrate")
async def calibrate(match_id: int, request: Request):
    body = await request.json()
    points = body.get("points") or []
    preset = body.get("preset") or "11er"
    if len(points) < 4:
        raise HTTPException(400, "Mindestens 4 Punkte [TL,TR,BR,BL] nötig")
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    store.set_calibration(DB, match_id, points, preset)
    out_dir = Path(m["out_dir"])
    if not (out_dir / "tracks_px.json").exists():
        raise HTTPException(400, "Noch keine Tracks — erst verarbeiten")
    result = pipeline.recalibrate(out_dir, points, preset)
    return {"meta": result["meta"], "stats": result["stats"]}


@app.get("/api/matches/{match_id}/tracks")
def match_tracks(match_id: int, step: int = Query(1, ge=1)):
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    p = Path(m["out_dir"]) / "tracks.json"
    if not p.exists():
        raise HTTPException(404, "Noch keine Tracks")
    frames = json.loads(p.read_text(encoding="utf-8"))
    return frames[::step]


@app.get("/api/matches/{match_id}/export.csv")
def export_csv(match_id: int):
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    p = Path(m["out_dir"]) / "tracks.csv"
    if not p.exists():
        raise HTTPException(404, "Kein CSV-Export vorhanden")
    return FileResponse(p, media_type="text/csv", filename=f"match-{match_id}.csv")


# ── Near-Live (RTSP, fester Kamerastandpunkt, Delay-Verarbeitung) ──────────

@app.post("/api/live/start")
async def live_start(request: Request):
    body = await request.json()
    url = body.get("rtsp_url", "")
    name = body.get("name", "Live-Spiel")
    preset = body.get("preset", "11er")
    delay = int(body.get("delay_sec", SETTINGS.delay_sec))
    points = body.get("points")
    if not url.startswith(("rtsp://", "rtmp://")):
        raise HTTPException(400, "rtsp_url muss mit rtsp:// beginnen")
    out_dir = _new_out_dir(name)
    mid = store.create_match(DB, name, out_dir, "live", "", preset, points,
                             delay_sec=delay)
    recorder = RtspRecorder(url, out_dir / "segments", SETTINGS.segment_sec)
    seg_results: dict[int, str] = {}

    def process_segment(seg_path: Path, idx: int):
        seg_out = out_dir / f"seg-{idx:05d}"
        pipeline.process_video(seg_path, seg_out, pitch_points=points,
                               preset=preset,
                               sample_fps=SETTINGS.sample_fps)
        seg_results[idx] = str(seg_out)
        store.set_status(DB, mid, "recording")

    session = LiveSession(recorder, delay, process_segment)
    session.start()
    LIVE[mid] = session
    store.set_status(DB, mid, "recording")
    return {"id": mid, "delay_sec": delay, "out_dir": str(out_dir)}


@app.post("/api/live/{match_id}/stop")
def live_stop(match_id: int):
    session = LIVE.pop(match_id, None)
    if not session:
        raise HTTPException(404, "Kein Live-Take für dieses Match aktiv")
    m = store.get_match(DB, match_id)
    summary = session.stop(finish=True)
    if m:
        _finalize_live(match_id, Path(m["out_dir"]),
                       json.loads(m["calibration_json"] or "null"),
                       m["preset"])
        store.set_status(DB, match_id, "done")
    return summary


def _finalize_live(match_id: int, out_dir: Path, points, preset: str) -> None:
    """Segment-Tracks zeitlich aneinanderhängen -> tracks.json/stats.json."""
    from . import analytics as az
    import json as _json

    frames: list[dict] = []
    offset = 0.0
    seg_dirs = sorted(p for p in out_dir.glob("seg-*") if p.is_dir())
    for sd in seg_dirs:
        tp = sd / "tracks.json"
        if not tp.exists():
            continue
        seg_frames = _json.loads(tp.read_text(encoding="utf-8"))
        for fr in seg_frames:
            fr = dict(fr); fr["t"] = round(fr["t"] + offset, 2)
            frames.append(fr)
        if seg_frames:
            offset += seg_frames[-1]["t"] + 1.0 / max(SETTINGS.sample_fps, 0.1)
    length, width = pipeline.preset_dims(preset)
    stats = az.compute_stats(frames, length, width,
                             calibrated=bool(points))
    (out_dir / "tracks.json").write_text(json.dumps(frames), encoding="utf-8")
    (out_dir / "stats.json").write_text(
        json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
    pipeline._write_tracks_csv(frames, out_dir / "tracks.csv")
    meta = {"source": "live-rtsp", "segments": len(seg_dirs),
            "calibrated": bool(points), "preset": preset,
            "pitch_points_px": points, "warnings": []}
    (out_dir / "meta.json").write_text(
        json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")


@app.get("/api/live/{match_id}/status")
def live_status(match_id: int):
    session = LIVE.get(match_id)
    if not session:
        raise HTTPException(404, "Kein Live-Take aktiv")
    return {
        "recording": session.recorder.running,
        "delay_sec": session.delay_sec,
        "processed_segments": sorted(session.processed),
        "segments_total": len(session.recorder.segments()),
        "errors": session.errors,
        "elapsed_sec": int(__import__("time").time() - session.started_at),
    }


# ── GPS (Handy-Logger) ───────────────────────────────────────────────────────

@app.post("/api/matches/{match_id}/gps")
async def upload_gps(match_id: int, label: str = Form(...),
                     corners: str = Form(""),
                     preset: str = Form("11er"),
                     file: UploadFile = File(...)):
    m = store.get_match(DB, match_id)
    if not m:
        raise HTTPException(404, "Match nicht gefunden")
    content = await file.read()
    try:
        points = gps_mod.parse_any(file.filename or "track.gpx", content)
    except Exception as exc:
        raise HTTPException(400, f"GPS-Datei nicht lesbar: {exc}")
    if len(points) < 10:
        raise HTTPException(400, "Zu wenige GPS-Punkte (<10)")
    meters = gps_mod.to_local_meters(points)
    calibrated = False
    if corners:
        corner_latlon = json.loads(corners)  # [[lat,lon] x4] TL,TR,BR,BL
        # Ecken in lokale Meter des ersten Punkts umrechnen
        corner_pts = gps_mod.to_local_meters(
            [{"t": 0, "lat": la, "lon": lo} for la, lo in corner_latlon])
        # Ursprung der Track-Punkte vs. Ecken gleichziehen: Ecken relativ
        # zum ersten Track-Punkt (to_local nutzt eigenen Ursprung) ->
        # Homographie ist translationsinvariant genug über 4 Punkte, solange
        # beide Mengen denselben Ursprung haben: daher Ecken über Origin
        # des Tracks neu rechnen:
        import math as _math
        lat0 = _math.radians(points[0]["lat"]); lon0 = _math.radians(points[0]["lon"])
        corner_m = [[6371000.0 * (_math.radians(lo) - lon0) * _math.cos(lat0),
                     6371000.0 * (_math.radians(la) - lat0)]
                    for la, lo in corner_latlon]
        meters = gps_mod.to_pitch_points(meters, corner_m, preset)
        calibrated = True
    stats = gps_mod.gps_stats(meters)
    stats["calibrated_pitch"] = calibrated
    # Rohdatei lokal ablegen (Retention löscht sie nach Frist)
    out_dir = Path(m["out_dir"]) / "gps"
    out_dir.mkdir(exist_ok=True)
    (out_dir / f"{label}.raw").write_bytes(content)
    gid = store.add_gps(DB, match_id, label, file.filename or "", -1,
                        stats, meters)
    return {"id": gid, "stats": stats}


@app.get("/api/gps/{gps_id}/points")
def gps_points(gps_id: int):
    d = store.get_gps_points(DB, gps_id)
    if not d:
        raise HTTPException(404, "GPS-Datensatz nicht gefunden")
    return {"label": d["label"], "stats": d["stats"], "points": d["points"]}


# ── Gegen-Import (Interoperabilität, kein Code aus dem AGPL-Repo) ──────────

@app.post("/api/import/tracks")
async def import_tracks(name: str = Form("Import"), preset: str = Form("11er"),
                        file: UploadFile = File(...)):
    """Importiert generische Track-JSONs (z. B. Gegen-Exporte).

    Erwartetes Format: {"frames":[{"t":..,"players":[{"id","x","y","team"}],
    "ball":{"x","y"}|null}]} — x/y in Metern (pitch-heim) oder Pixeln.
    """
    content = await file.read()
    try:
        data = json.loads(content)
    except Exception:
        raise HTTPException(400, "Keine gültige JSON-Datei")
    frames = data.get("frames") or data.get("tracks") or []
    if not frames:
        raise HTTPException(400, "Keine 'frames' in der Datei gefunden")
    out_dir = _new_out_dir(name)
    length, width = pipeline.preset_dims(preset)
    calibrated = bool(data.get("calibrated", True))
    norm = []
    for fr in frames:
        players = [{"id": p.get("id", i), "x": p.get("x", p.get("px")),
                    "y": p.get("y", p.get("py")), "team": p.get("team", 0)}
                   for i, p in enumerate(fr.get("players", []))]
        ball = fr.get("ball")
        if ball and "x" not in ball and "px" in ball:
            ball = {"x": ball["px"], "y": ball["py"]}
        norm.append({"t": fr.get("t", 0), "players": players, "ball": ball})
    from . import analytics as az
    stats = az.compute_stats(norm, length, width, calibrated=calibrated)
    (out_dir / "tracks.json").write_text(
        json.dumps(norm, ensure_ascii=False), encoding="utf-8")
    (out_dir / "stats.json").write_text(
        json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
    # tracks_px für optionale Nachkalibrierung mitspeichern (Pixel-Felder)
    px_frames = [{"t": fr["t"],
                  "players": [{"id": p["id"], "px": p["x"], "py": p["y"],
                               "team": p["team"], "bbox": [0, 0, 0, 0]}
                              for p in fr["players"]],
                  "ball": ({"px": fr["ball"]["x"], "py": fr["ball"]["y"]}
                           if fr["ball"] else None)} for fr in norm]
    (out_dir / "tracks_px.json").write_text(
        json.dumps(px_frames), encoding="utf-8")
    pipeline._write_tracks_csv(norm, out_dir / "tracks.csv")
    (out_dir / "meta.json").write_text(json.dumps(
        {"source": "import", "calibrated": calibrated, "preset": preset,
         "warnings": []}, ensure_ascii=False, indent=1), encoding="utf-8")
    mid = store.create_match(DB, name, out_dir, "import", "", preset)
    store.set_status(DB, mid, "done")
    return {"id": mid, "frames": len(norm)}


@app.post("/api/admin/purge")
def purge(retention_days: int | None = None):
    result = privacy.purge_expired(
        SETTINGS.matches_dir,
        retention_days if retention_days is not None else SETTINGS.retention_days)
    return result


if WEB_DIR.exists():
    app.mount("/", StaticFiles(directory=str(WEB_DIR), html=True),
              name="web")


def main():
    import uvicorn
    uvicorn.run(app, host=SETTINGS.host, port=SETTINGS.port)


if __name__ == "__main__":
    main()
