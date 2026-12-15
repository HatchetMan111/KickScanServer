# NOTICE / Herkunft der Ideen

KickScan ist eine eigenständige Implementierung (MIT, siehe LICENSE).
Es wurde **kein Code** aus den folgenden Projekten übernommen — sie
dienten als Konzept-Referenz bzw. werden per Datenformaten angebunden:

| Projekt | Rolle für KickScan | Lizenz des Originals |
|---|---|---|
| [Nam-T/pitch-eye](https://github.com/Nam-T/pitch-eye) | Pipeline-Idee: feste Kamera + Homography + ByteTrack + Heatmaps/Speed | keine Lizenz angegeben (daher kein Code übernommen) |
| [fattymango/gegen](https://github.com/fattymango/gegen) | Amateur-Fokus, Anspruch „Pitch einmal pro Spiel finden“; KickScan importiert generische Track-JSONs (Gegen-Exporte sind kompatibel) | AGPL-3.0 (daher nur Interop per Datenformat, kein Code) |
| [roboflow/sports](https://github.com/roboflow/sports) | Optionale CV-Bausteine (Detektion, Kamera-Kalibrierung) — kann später als Detektor-Backend eingehängt werden | MIT |
| [abdullahtarek/football_analysis](https://github.com/abdullahtarek/football_analysis) | Tutorial-Basis der Konzepte (YOLO + Teamfarben-KMeans + perspektivische Transformation) | keine Lizenz angegeben (daher kein Code übernommen) |

Optionale Laufzeit-Abhängigkeiten (nicht Teil dieses Repos):
- **Ultralytics YOLO** (AGPL-3.0) — wird in der VM nur auf Wunsch des
  Betreibers installiert (`--no-yolo` überspringt es). Wer KickScan mit
  YOLO ausliefert/verteilt, muss die AGPL-Bedingungen für YOLO beachten.
- **supervision** (MIT) für ByteTrack im Produktivbetrieb; ohne das Paket
  läuft der eingebaute IoU-Tracker.
- **Roboflow sports / inference** (MIT/Apache) optional als Detector-Backend.

Spieler-Identitäten werden **nicht** über Trikotnummern oder Gesichter
gelöst (bei Amateurmannschaften unzuverlässig + datenschutzrechtlich
heikel) — KickScan nutzt Farb-Cluster der Trikots und konstante Track-IDs,
GPS-Handys liefern die echte Spieler-Zuordnung.
