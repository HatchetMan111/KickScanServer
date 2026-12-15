# ⚽ KickScan — Amateur-Fußballanalyse (Proxmox-VM)

> Repository: [github.com/HatchetMan111/KickScanServer](https://github.com/HatchetMan111/KickScanServer)

**Lokale Fußballanalyse für Amateurvereine** — eine Proxmox-VM, die Spiele
von **einer festen Kamera aufs ganze Spielfeld** (kein Schwenk nötig)
auswertet: Spieler- & Ball-Tracking, Team-Erkennung, Kalibrierung aufs
Spielfeld (Meter-Koordinaten), Heatmaps, Laufdaten pro Spieler,
Ballbesitz-/Event-Heuristiken, GPS-Handy-Import und Near-Live mit
einstellbarer Verzögerung (z. B. 5 Min). Alles **lokal in der VM** —
keine Cloud, kein Abo, kein Ton, keine Gesichtserkennung.

Gebaut auf den Ideen von [pitch-eye](https://github.com/Nam-T/pitch-eye)
(feste Kamera, Homography, ByteTrack), [Gegen](https://github.com/fattymango/gegen)
(Amateur-Fokus — KickScan importiert Gegen-kompatible Track-JSONs),
[Roboflow sports](https://github.com/roboflow/sports) (MIT-CV-Bausteine)
und [football_analysis](https://github.com/abdullahtarek/football_analysis)
(YOLO + Teamfarben + Perspektive). Eigener Code: MIT (siehe LICENSE/NOTICE).

## Installation (Proxmox-VM, One-Click)

Einmalig nur für GPU-Passthrough auf dem Proxmox-Host als `root`:

```bash
# 1) Host fürs Durchreichen vorbereiten (vfio/IOMMU), danach Host NEU STARTEN
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --prepare-host

# 2) VM installieren (erkennt die NVIDIA-GPU automatisch)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)"
```

Ohne GPU (CPU-Demo, langsam) oder mit Optionen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --gpu none --no-yolo
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --delay-sec 600 --port 8799 --id 210
```

Die Summary am Ende zeigt die Web-UI-URL **mit Token** — diese URL im
Browser öffnen (der Token wird lokal gemerkt). Der Token ist ein
Passwort: Port nur im LAN/VPN nutzen, **nie ins Internet exponieren**.

| Modus | Befehl | Erwartung |
|---|---|---|
| GPU (RTX 3060+, IOMMU an) | Default | Verarbeitung ≥ Echtzeit möglich → konstanter Delay-Modus (z. B. 5 Min) |
| CPU (`--gpu none`) | `--gpu none` | Nach dem Spiel analysieren; für ein ganzes 4K-Spiel langsam |
| Ohne YOLO | `--no-yolo` | Nur Blob-Demo-Detektor (Tests) — **keine** echten Spielergebnisse |

## So läuft ein Spiel

1. **Kamera fest installieren:** Mittellinie, 6–10 m hoch (Mast/Dach),
   15–30 m hinter der Seitenlinie, **ganzes Feld inkl. beider Tore** im
   Bild. Danach nie mehr verstellen (Kalibrierung gilt pro Position).
   4K ist Pflichtprogramm fürs 11er-Feld — der Ball hat sonst ~5 Pixel.
2. **Live oder Upload:**
   - *Live:* RTSP-URL der Kamera ins Formular, Verzögerung z. B. 300 s.
     KickScan nimmt in 30-s-Segmenten auf (ohne Ton!) und verarbeitet
     sie mit Rückstand. Stopp-Button schließt das Spiel ab.
   - *Upload:* Video hochladen, Verarbeitung läuft im Hintergrund.
3. **Kalibrieren:** Standbild laden, 4 Spielfeld-Ecken anklicken
   (oben-links → oben-rechts → unten-rechts → unten-links), speichern.
   Alle Positionen/Stats werden sofort in **Meter** neu berechnet —
   ohne Neu-Analyse. Feldgrößen: 11er/9er/7er/5er vorbelegt.
4. **Auswerten:** 2D-Replay mit Zeitstrahl, Heatmap, Spieler-Tabelle
   (Distanz, Ø-/Top-Speed, Sprints), Team-Shape (Centroids, Drittel),
   Ballbesitz und Events (Pässe/Schüsse sind *Heuristiken* — Ball ist
   aus der Totale klein; Spieler-Tracking ist die robuste Basis).
5. **GPS dazu (optional):** Spieler-Handys mit
   [GPSLogger](https://f-droid.org/packages/com.mendhak.gpslogger/)
   (frei, ohne Konto) vor dem Spiel starten; GPX/CSV im Detail-Panel
   hochladen. Mit den 4 GPS-Ecken des Felds landen die Routen direkt
   in Pitch-Metern — echte Spieler-Zuordnung statt Video-Track-Rätsel.
6. **Weiterverwenden:** Tracks als CSV exportieren oder Gegen-Track-JSONs
   importieren; offene Formate für eigene Auswertungen (z. B. floodlight).

## Was KickScan (noch) nicht kann — ehrlich

- **Ball-Events sind experimentell.** Aus 4K-Totale ist der Ball winzig;
  Pässe/Schüsse sind Heuristiken mit Fehlern. Für verlässliche
  Ball-Stats braucht es 8K, Kachel-Inferenz oder eine zweite Kamera.
- **ID-Tausch:** Bei Spielergräppeln können Track-IDs vertauschen
  (farbähnliche Trikots, Torwarte/Schiedsrichter in Sonderfarben
  werden als „sonstige“ markiert). GPS-Handys heilen die Zuordnung.
- **Nur feste Kamera.** Schwenkende TV-Kameras, Schnitte, Handkamera
  und Stadion-Übertragungen sind nicht unterstützt (bewusst:
  eine Position, ein Winkel, keine Kamerabewegung herausrechnen).
- **CPU-Modus ist langsam.** Für 90 Min 4K-Video auf CPU eher im
  Stundenbereich — als Live-Box ungeeignet.

## Hardware-Richtwerte (Vereins-Set)

| Posten | Richtwert |
|---|---|
| 4K-PoE-Kamera (RTSP, fest) + Mast | ~150–250 € |
| Proxmox-Host mit RTX 3060 12 GB (gebraucht) oder vorhandener Host mit freier GPU | ~400–600 € |
| 15–18 gebrauchte Android-Handys (GPS) + Laderegal + Taschen | ~700 € |
| **Gesamt (ausbaubar, ohne Abo)** | **~1.200–1.600 €** |

Start auch mit 0 € möglich: vorhandene Actioncam/Handy am Mast,
Laptop mit NVIDIA-GPU als Proxmox-Host, Spieler-Handys für GPS.

## Datenschutz (lokal by design)

Alles bleibt im Vereinsnetz: keine Cloud, keine Telemetrie, **kein Ton**
(Aufnahmen werden ohne Audiospur gespeichert), keine Gesichtserkennung,
Spieler nur als Codes (P01…), Privacy-Masken für Tribüne/Weg konfigurierbar,
Rohvideos/GPS werden nach Frist (Default 30 Tage) automatisch gelöscht.
Vorlagen für Zweckfestlegung, Hinweisschild, Spieler-Infoblatt,
Löschkonzept und Verarbeitungsverzeichnis liegen in [`privacy/`](privacy/).
Vor dem ersten Einsatz DSGVO-Pflichten lokal abhaken (Art. 13-Info,
DSFA-Prüfung, Einwilligung für GPS) — Details siehe `privacy/zweckfestlegung.md`.

## Betrieb (in der VM)

```bash
# Dienst
systemctl status kickscan
journalctl -u kickscan -e --no-pager

# Konfiguration: /etc/kickscan/kickscan.env
#   KS_PORT, KS_DELAY_SEC, KS_RETENTION_DAYS, KS_DETECTOR, KS_TOKEN, KS_DATA_DIR

# Lösch-Job (Retention) von Hand auslösen:
curl -X POST "http://127.0.0.1:8785/api/admin/purge?token=<TOKEN>"
```

Update/Status/Deinstall (auf dem Proxmox-Host):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --update
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)" --uninstall --yes
```

## Entwicklung lokal (ohne Proxmox)

Voraussetzungen: Python 3.10+, ffmpeg, OpenCV. YOLO ist optional —
ohne `ultralytics` läuft der Demo-Detektor (synthetische Tests).

```bash
pip install -r requirements.txt
KS_DETECTOR=blob python3 -m kickscan serve        # UI + API auf :8785

# Ein Video offline analysieren (mit Kalibrierungspunkten TL,TR,BR,BL in Pixeln)
python3 -m kickscan process spiel.mp4 --preset 11er --out runs/spiel1 \
  --points "100,80;1800,60;1900,900;80,950"

# Tests (Unit, ohne GPU/Netz)
python3 tests/test_core.py
PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 python3 -m pytest tests -q   # falls lokale Plugins spinnen
python3 tests/smoke_e2e.py                                    # synthetisches Spielvideo → Pipeline

# Installer-Test ohne Proxmox-Host (Mock-Harness, 22 Cases)
bash test/run-tests.sh
```

Echte Erkennung in der VM:

```bash
# in der VM (Installer macht das mit --gpu):
venv/bin/python -m pip install ultralytics supervision
# optional fein-trainiertes Fußball-Modell statt COCO-Default:
# KS_YOLO_WEIGHTS=/pfad/modell.pt in /etc/kickscan/kickscan.env setzen
```

## Architektur

```
kickscan/
  api.py        FastAPI: Upload/Live/GPS/Import, Token-Guard, Static-UI
  pipeline.py   Video -> Detektion -> Tracking -> Teams -> Meter -> Stats
  detection.py  YOLO (optional) / Blob-Demo; ByteTrack-Adapter (supervision)
  tracking.py   IoU-Tracker (Fallback, deterministisch)
  teams.py      Trikotfarbe -> eigenes 2-/3-Means-Clustering
  homography.py 4-Punkt-Kalibrierung Bild->Pitch-Meter, Feld-Preset 11er/9er/7er/5er
  analytics.py  Distanz/Speed (geglättet), Heatmaps, Shape, Ballbesitz, Events*
  gps.py        GPX/CSV-Import, ENU-Meter, Filterung, Pitch-Transform
  ingest.py     RTSP -> 30s-Segmente (ffmpeg, -an) -> Delay-Worker
  privacy.py    Privacy-Masken, Ton entfernen, Retention-Purge
  store.py      SQLite (Matches, GPS-Geräte) — thread-sicher
  config.py/cli.py  KS_*-Env, Befehle serve/process/purge
web/            Vanilla-JS-UI (kein Build): Upload, Live, Replay, Kalibrierung, GPS
install/        Proxmox-VM-Installer (GPU-Passthrough optional, Mock-getestet)
privacy/        DSGVO-Vorlagen für Vereine
tests/          Core-Unit-Tests + synthetischer E2E-Smoke
test/           Installer-Mock-Harness (fakebin: qm/ssh/git/…)
```

*Events = Heuristiken (Pässe über Besitzzwechsel, Schüsse über schnelle
Ballbewegung Richtung Tor). Spieler-Positionsdaten sind die verlässliche Basis.

## Lizenz

MIT (eigener Code, siehe LICENSE). Laufzeit-Hinweis: Ultralytics YOLO ist
AGPL-3.0 und wird nur optional auf Wunsch des Betreibers installiert
(`--no-yolo` überspringt es) — siehe NOTICE.md.
