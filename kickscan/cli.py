"""CLI: serve | process | purge | import-gps

Beispiele:
  python -m kickscan serve
  python -m kickscan process spiel.mp4 --preset 11er --out runs/spiel1
  python -m kickscan process spiel.mp4 --preset 11er \\
      --points "100,80;1800,60;1900,900;80,950" --annotate
"""
from __future__ import annotations

import argparse
import json

from .config import get_settings


def _parse_points(raw: str | None):
    if not raw:
        return None
    points = []
    for part in raw.split(";"):
        x, y = part.split(",")
        points.append([float(x), float(y)])
    return points


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="kickscan")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("serve", help="Webserver starten (UI + API)")

    p = sub.add_parser("process", help="Ein Video offline analysieren")
    p.add_argument("video")
    p.add_argument("--out", required=True)
    p.add_argument("--preset", default="11er")
    p.add_argument("--points", default=None,
                   help='Kalibrierung "x,y;x,y;x,y;x,y" = TL,TR,BR,BL (Pixel)')
    p.add_argument("--sample-fps", type=float, default=5.0)
    p.add_argument("--detector", default="auto", choices=["auto", "yolo", "blob"])
    p.add_argument("--annotate", action="store_true")

    sub.add_parser("purge", help="Abgelaufene Rohdaten löschen (DSGVO-Retention)")

    args = parser.parse_args(argv)
    settings = get_settings()
    settings.ensure_dirs()

    if args.cmd == "serve":
        from .api import main as serve_main
        serve_main()
        return 0

    if args.cmd == "process":
        from . import pipeline
        from .detection import make_detector
        detector = make_detector(args.detector, settings.yolo_weights)
        result = pipeline.process_video(
            args.video, args.out,
            pitch_points=_parse_points(args.points), preset=args.preset,
            sample_fps=args.sample_fps, detector=detector,
            annotate=args.annotate)
        print(json.dumps({"meta": result["meta"],
                          "players": len(result["stats"]["players"]),
                          "events": len(result["stats"]["events"])},
                         ensure_ascii=False, indent=1))
        return 0

    if args.cmd == "purge":
        from . import privacy
        result = privacy.purge_expired(settings.matches_dir,
                                       settings.retention_days)
        print(json.dumps(result, ensure_ascii=False, indent=1))
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
