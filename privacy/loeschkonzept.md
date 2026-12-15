# Löschkonzept (Vorlage)

KickScan löscht Rohdaten automatisch nach der in der VM konfigurierten
Frist (`KS_RETENTION_DAYS`, Default 30 Tage) — per Purge-Job/Endpunkt
`POST /api/admin/purge`. Backups laufen rollierend und werden mitgelöscht.

| Datenart | Frist (Festlegung des Vereins) | Umsetzung |
|---|---|---|
| Rohvideo (Upload/Live-Segmente) | 30 Tage nach Spiel | Purge-Job löscht `*.mp4/mov/...` in `data/matches/` |
| GPS-Rohdateien | 30 Tage nach Spiel | Purge-Job löscht `gps/*.raw` |
| Track-Dateien mit Spieler-Codes | Saisonende, dann Code-Schlüssel löschen | manuell durch Admin, danach nur anonyme Teamwerte |
| Anonyme Team-Aggregate (Heatmaps gesamt) | unbefristet, sobald keine Rückschlüsse mehr möglich | Prüfung durch Vorstand |
| Server-Backups | max. 30 Tage rollierend | Backup-Skript des Vereins |
| Zugriffs-Logs | 90 Tage | Log-Rotation |

## Betroffenenrechte abwickeln
1. Anfrage über Vorstandskontakt entgegennehmen, Identität verhältnismäßig prüfen.
2. Eigene Daten (Videoausschnitt/Tracks/GPS) zusammenstellen — bei Ausschnitten
   andere Personen ggf. unkenntlich machen.
3. Löschung/Widerspruch: Datensätze des Spielers aus dem Match entfernen
   (Match löschen oder Pseudonym-Schlüssel vernichten und neu anonymisieren).
4. Antwort innerhalb eines Monats dokumentieren.

## Verantwortlich
Name: ____________________  Rolle: ____________________  Vertreter:in: ____________________
