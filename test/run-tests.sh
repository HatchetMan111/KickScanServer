#!/usr/bin/env bash
# =============================================================================
# KickScanServer Mock-Harness (kein Proxmox-Host nötig)
#
# Läuft als unprivilegierter User: `unshare -rm` mappt auf root (EUID 0 →
# Root-Prüfung testbar) und isoliert Schreibpfade per Mount-Namespace.
# Alle qm/wget/curl/ssh/scp/git/systemctl/lspci/pvesm/python3/...-Aufrufe
# werden über test/fakebin gemockt – die "VM" ist der Namespace selbst
# (ssh-Mock führt remote-Befehle lokal aus).
#
# Aufruf:   test/run-tests.sh            (alle Cases)
#           test/run-tests.sh <name> ... (nur bestimmte Cases)
# =============================================================================
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HARNESS_DIR")"
FAKEBIN="$HARNESS_DIR/fakebin"
ASSETS="$REPO/tests/assets"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
WORK="/tmp/kickscan-harness.$$"
INSTALLER="$REPO/install/kickscan.sh"

PASS=0
FAIL=0
FAILED_CASES=()

ok()   { echo "OK   $*" >> "$RESULTS_FILE"; }
fail() { echo "FAIL $*" >> "$RESULTS_FILE"; }

assert_eq() {
    local got="$1" want="$2" msg="$3"
    if [[ "$got" == "$want" ]]; then ok "$msg"; else fail "$msg (got=[$got] want=[$want])"; fi
}
assert_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then ok "$msg"; else fail "$msg (fehlt: [$needle])"; fi
}
assert_not_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then fail "$msg (enthaelt unerwartet: [$needle])"; else ok "$msg"; fi
}
assert_file() {
    if [[ -e "$1" ]]; then ok "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}
assert_no_file() {
    if [[ ! -e "$1" ]]; then ok "$2"; else fail "$2 (Datei existiert: $1)"; fi
}

run_installer() {
    OUT=$(bash "$INSTALLER" "$@" < /dev/null 2>&1)
    RC=$?
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
    return 0
}

seed_token_files() {
    mkdir -p "$KS_ETC_DIR"
    printf 'seededtoken-seededtoken-seededtoken-seededtoken-0123456789ab' > "$KS_ETC_DIR/token"
}

seed_preset() {
    local preset="$1"
    mkdir -p "$HARNESS_STATE/vms" "$HARNESS_STATE/systemd"
    # IOMMU/GPU-Treiber-Default: IOMMU an, vfio gebunden
    mkdir -p "$HARNESS_STATE/iommu/0" "$HARNESS_STATE/drivers/vfio-pci" "$HARNESS_STATE/drivers/nvidia"
    mkdir -p "$HARNESS_STATE/pci/0000:01:00.0"
    ln -sfn "$HARNESS_STATE/drivers/vfio-pci" "$HARNESS_STATE/pci/0000:01:00.0/driver"
    case "$preset" in
        fresh) ;;
        occupied200) printf 'running other-vm 10.0.0.200\n' > "$HARNESS_STATE/vms/200" ;;
        dup) printf 'running kickscan 10.0.0.208\n' > "$HARNESS_STATE/vms/208" ;;
        existing-stopped)
            printf 'stopped kickscan 10.0.0.205\n' > "$HARNESS_STATE/vms/205"
            echo "--hostpci0 0000:01:00.0,pcie=1" > "$HARNESS_STATE/qm-set-205.args"
            seed_token_files
            ;;
        status-running)
            printf 'running kickscan 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            touch "$HARNESS_STATE/systemd/kickscan.service.active"
            seed_token_files
            ;;
        status-stopped)
            printf 'stopped kickscan 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            ;;
        uninstall)
            printf 'running kickscan 10.0.0.207\n' > "$HARNESS_STATE/vms/207"
            ;;
        iommu-off)
            rm -rf "$HARNESS_STATE/iommu"; mkdir -p "$HARNESS_STATE/iommu"
            ;;
        driver-inuse)
            ln -sfn "$HARNESS_STATE/drivers/nvidia" "$HARNESS_STATE/pci/0000:01:00.0/driver"
            ;;
        prepare)
            mkdir -p "$(dirname "${KICKSCAN_KERNEL_CMDLINE:?}")"
            printf 'root=/dev/sda2 ro quiet\n' > "$KICKSCAN_KERNEL_CMDLINE"
            ;;
        *)
            echo "unbekanntes Preset: $preset" >&2
            exit 64
            ;;
    esac
}

# ── Cases ──────────────────────────────────────────────────────────────────
case_fresh_install() {
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0"
    assert_contains "$OUT" "KickScan ist bereit!" "Summary erscheint"
    assert_contains "$OUT" "http://10.0.0.42:8785/?token=" "Summary zeigt VM-IP + Port + Token-URL"
    assert_contains "$OUT" "aabbccdd00112233aabbccdd00112233" "generierter API-Token in Summary"
    assert_contains "$OUT" "MockRootPW1234" "VM-Root-PW in Summary"
    assert_contains "$OUT" "NVIDIA-GPU in der VM: NVIDIA GeForce RTX 4060" "GPU in der VM verifiziert"
    assert_contains "$OUT" "Cloud-Image geladen + SHA-512 verifiziert" "Cloud-Image mit SHA-512 geprüft"

    local c s d
    c=$(cat "$HARNESS_STATE/qm-create-200.args" 2>/dev/null || echo "")
    assert_contains "$c" "--name kickscan" "VM heißt 'kickscan'"
    assert_contains "$c" "--machine q35" "q35 für PCIe-Passthrough"
    assert_contains "$c" "--memory 12288" "RAM 12288 MB (Default)"
    assert_contains "$c" "--onboot 1" "onboot=1 (Reboot-sicher)"

    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_contains "$s" "--hostpci0 0000:01:00.0,pcie=1" "GPU-VGA per hostpci durchgereicht"
    assert_contains "$s" "--hostpci1 0000:01:00.1,pcie=1" "GPU-Audio mit durchgereicht"
    assert_contains "$s" "order=scsi0;ide2" "Boot-Reihenfolge gequotet mit Semikolon"
    assert_contains "$s" "scsi0 local-lvm:vm-200-disk-1" "importierte Disk als scsi0"
    assert_contains "$s" "--ciuser root" "root per cloud-init"
    assert_contains "$s" "ip=dhcp" "DHCP per cloud-init"

    d=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$d" "qm importdisk 200" "Disk importiert"
    assert_contains "$d" "qm disk resize 200 scsi0 80G" "Disk auf 80 GB vergrößert"

    assert_file "$KS_SYSTEMD_DIR/kickscan.service" "kickscan-Unit installiert"
    local u
    u=$(cat "$KS_SYSTEMD_DIR/kickscan.service" 2>/dev/null || echo "")
    assert_contains "$u" "python -m kickscan serve" "Unit startet kickscan serve"
    assert_contains "$u" "EnvironmentFile=$KS_ETC_DIR/kickscan.env" "Unit nutzt Env-Datei"
    if grep -q "__PORT__\|__TOKEN__" <<< "$u"; then
        fail "keine Platzhalter mehr in der Unit"
    else
        ok "keine Platzhalter mehr in der Unit"
    fi

    assert_file "$KS_ETC_DIR/token" "Token-Datei geschrieben"
    local envc
    envc=$(cat "$KS_ETC_DIR/kickscan.env" 2>/dev/null || echo "")
    assert_contains "$envc" "KS_PORT=8785" "Env: Port 8785"
    assert_contains "$envc" "KS_DELAY_SEC=300" "Env: Delay 300 s (Default)"
    assert_contains "$envc" "KS_RETENTION_DAYS=30" "Env: Retention 30 Tage"
    assert_contains "$envc" "KS_DETECTOR=yolo" "Env: Detector yolo"

    local piplog
    piplog=$(cat "$HARNESS_STATE/pip-calls.log" 2>/dev/null || echo "")
    assert_contains "$piplog" "ultralytics" "pip install ultralytics (YOLO)"
    assert_contains "$piplog" "requirements.txt" "pip install Kern- requirements"
    local gitlog
    gitlog=$(cat "$HARNESS_STATE/git-calls.log" 2>/dev/null || echo "")
    assert_contains "$gitlog" "clone" "Code per git clone geholt"

    assert_file "$KS_DATA_DIR/driver-ok" "Treiber-Marker gesetzt"
    assert_file "$KS_DATA_DIR/app-ok" "App-Marker gesetzt"
    assert_file "$HARNESS_STATE/systemd/kickscan.service.active" "kickscan-Service aktiv"
    assert_file /var/lib/vz/template/cloud/debian-13-generic-amd64.qcow2 "Debian-13-Cloud-Image im Storage"
    assert_no_file /var/lib/vz/template/cloud/debian-13-generic-amd64.qcow2.part "kein .part-Rest"
    assert_file /var/log/kickscan-setup.log "Inner-Setup-Log geschrieben"
    if [[ -f "$HARNESS_STATE/vms/200" ]]; then ok "VM-ID 200 vergeben"; else fail "VM-ID 200 vergeben"; fi
}

case_id_skip() {
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0 (belegte ID 200)"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "belegte ID 200 nicht erneut vergeben"
    assert_file "$HARNESS_STATE/qm-create-201.args" "nächste freie ID 201 vergeben"
}

case_gpu_none() {
    run_installer --gpu none
    assert_eq "$RC" 0 "CPU-Demo-Install-Exit-Code 0"
    assert_contains "$OUT" "CPU-Modus" "CPU-Modus-Warnung erscheint"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_not_contains "$s" "hostpci" "kein Passthrough im CPU-Modus"
    assert_contains "$OUT" "GPU-Modus: cpu" "Summary zeigt CPU-Modus"
}

case_no_yolo() {
    run_installer --no-yolo
    assert_eq "$RC" 0 "Install ohne YOLO Exit-Code 0"
    local piplog envc
    piplog=$(cat "$HARNESS_STATE/pip-calls.log" 2>/dev/null || echo "")
    assert_not_contains "$piplog" "ultralytics" "kein ultralytics ohne --no-yolo-Gegenteil"
    envc=$(cat "$KS_ETC_DIR/kickscan.env" 2>/dev/null || echo "")
    assert_contains "$envc" "KS_DETECTOR=blob" "Env: Blob-Demo-Detektor"
    assert_contains "$OUT" "Blob-Demo" "Summary warnt vor Demo-Detektor"
}

case_delay_option() {
    run_installer --delay-sec 600 --retention-days 14 --port 8799
    assert_eq "$RC" 0 "Install mit Optionen Exit-Code 0"
    local envc
    envc=$(cat "$KS_ETC_DIR/kickscan.env" 2>/dev/null || echo "")
    assert_contains "$envc" "KS_DELAY_SEC=600" "Env: Delay 600 s übernommen"
    assert_contains "$envc" "KS_RETENTION_DAYS=14" "Env: Retention 14 Tage übernommen"
    assert_contains "$envc" "KS_PORT=8799" "Env: Port 8799 übernommen"
    assert_contains "$OUT" "http://10.0.0.42:8799/" "Summary zeigt Custom-Port"
}

case_no_gpu_die() {
    run_installer
    assert_eq "$RC" 1 "ohne NVIDIA-GPU (auto) → Abbruch Exit 1"
    assert_contains "$OUT" "Keine NVIDIA-GPU" "Diagnose: keine NVIDIA"
    assert_contains "$OUT" "--gpu none" "Hinweis auf CPU-Demo-Modus"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt (Abbruch vor Erzeugung)"
}

case_iommu_off_die() {
    run_installer
    assert_eq "$RC" 1 "IOMMU aus → Abbruch Exit 1"
    assert_contains "$OUT" "IOMMU ist AUS" "Diagnose: IOMMU aus"
    assert_contains "$OUT" "--prepare-host" "Hinweis auf --prepare-host"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt"
}

case_driver_inuse_die() {
    run_installer
    assert_eq "$RC" 1 "Host-NVIDIA-Treiber aktiv → Abbruch Exit 1"
    assert_contains "$OUT" "wird aktuell vom HOST-Treiber genutzt" "Diagnose: vfio nötig"
    assert_contains "$OUT" "--prepare-host" "Hinweis auf --prepare-host"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt"
}

case_prepare_host() {
    run_installer --prepare-host
    assert_eq "$RC" 0 "prepare-host-Exit-Code 0"
    assert_contains "$OUT" "Host NEU STARTEN" "Reboot-Anweisung erscheint"
    local vf
    vf=$(cat "$KICKSCAN_VFIO_CONF" 2>/dev/null || echo "")
    assert_contains "$vf" "options vfio-pci ids=10de:2504,10de:22bd" "vfio-IDs (VGA+Audio) geschrieben"
    assert_contains "$vf" "disable_vga=1" "disable_vga gesetzt"
    local bl
    bl=$(cat "$KICKSCAN_BLACKLIST_CONF" 2>/dev/null || echo "")
    assert_contains "$bl" "blacklist nvidia_uvm" "Host-Treiber gesperrt"
    local cl
    cl=$(cat "$KICKSCAN_KERNEL_CMDLINE" 2>/dev/null || echo "")
    assert_contains "$cl" "intel_iommu=on" "IOMMU-Parameter angehängt"
    assert_contains "$cl" "amd_iommu=on" "auch amd_iommu gesetzt"
    assert_no_file "$HARNESS_STATE/vms/200" "prepare-host legt keine VM an"
}

case_driver_reboot() {
    run_installer
    assert_eq "$RC" 0 "Install mit Treiber-Reboot läuft durch"
    assert_file "$HARNESS_STATE/rebooted" "VM-Reboot wurde ausgelöst"
    assert_contains "$OUT" "Neustart" "Reboot-Schleife sichtbar (Phase-Durchlauf)"
    assert_file "$KS_DATA_DIR/driver-ok" "Treiber nach Reboot OK (Marker)"
}

case_update_stopped() {
    run_installer --update
    assert_eq "$RC" 0 "Update-Exit-Code 0 (VM war gestoppt)"
    local calls
    calls=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$calls" "qm start 205" "gestoppte VM wurde automatisch gestartet"
    assert_contains "$OUT" "Update abgeschlossen" "Update-Summary erscheint"
    local tok
    tok=$(cat "$KS_ETC_DIR/token" 2>/dev/null || echo "")
    assert_contains "$tok" "seededtoken" "API-Token blieb erhalten (nicht neu erzeugt)"
    assert_file "$HARNESS_STATE/systemd/kickscan.service.active" "Service nach Update aktiv"
}

case_status_running() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0"
    assert_contains "$OUT" "kickscan.service läuft" "Service-Status"
    assert_contains "$OUT" "NVIDIA GeForce RTX 4060" "GPU im Status"
    assert_contains "$OUT" "Web-UI:" "Web-UI-Zeile"
    assert_contains "$OUT" "?token=seededtoken" "Token-URL im Status"
}

case_status_stopped() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0 (VM gestoppt)"
    assert_contains "$OUT" "VM ist gestoppt" "Stopp-Warnung erscheint"
    assert_contains "$OUT" "qm start 206" "Start-Hinweis mit VM-ID"
}

case_uninstall_yes() {
    run_installer --uninstall --yes
    assert_eq "$RC" 0 "Deinstall-Exit-Code 0"
    assert_no_file "$HARNESS_STATE/vms/207" "VM 207 gelöscht"
    assert_contains "$OUT" "entfernt" "Deinstall-Bestätigung"
}

case_uninstall_confirm() {
    run_installer --uninstall
    assert_eq "$RC" 1 "Deinstall ohne Bestätigung bricht ab"
    assert_file "$HARNESS_STATE/vms/207" "VM 207 NICHT gelöscht (Schutz funktioniert)"
    assert_contains "$OUT" "Keine Bestätigung erhalten" "Abbruch-Message"
    assert_contains "$OUT" "--uninstall --yes" "Erzwinge-Hinweis mit exaktem Befehl"
}

case_dup_hostname() {
    run_installer
    assert_eq "$RC" 1 "Duplikat-Hostname → Abbruch"
    assert_contains "$OUT" "existiert bereits" "Duplikat-Diagnose"
    assert_contains "$OUT" "--update" "Hinweis auf --update"
    assert_contains "$OUT" "--force" "Hinweis auf --force"
}

case_help() {
    run_installer --help
    assert_eq "$RC" 0 "Help-Exit-Code 0"
    assert_contains "$OUT" "--prepare-host" "Help listet --prepare-host"
    assert_contains "$OUT" "--delay-sec" "Help listet --delay-sec"
    assert_contains "$OUT" "--gpu" "Help listet --gpu"
}

case_zero_fallback() {
    OUT=$(bash -c "$(cat "$INSTALLER")" --status < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 0 "Exit-Code 0 (\$0-Fallback)"
    assert_contains "$OUT" "Status KickScan" "Option wurde als --status erkannt"
    assert_contains "$OUT" "Web-UI" "Status-Output vollständig"
}

case_zero_fallback_combo() {
    # Exakte Einzeiler-Form mit Optionen: bash -c "$(...)" --status --id 206
    # ($0="--status", $@="--id 206" – beides muss kombiniert werden)
    OUT=$(bash -c "$(cat "$INSTALLER")" --status --id 206 < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 0 "Exit-Code 0 (\$0-Fallback mit --id)"
    assert_contains "$OUT" "VM 206" "explizite --id 206 aus \$0+\$@ erkannt"
    assert_contains "$OUT" "?token=seededtoken" "Token-URL im Status"
}

case_error_chain() {
    run_installer
    assert_eq "$RC" 9 "qm create-Fehler → Exit-Code 9 durchgereicht"
    assert_contains "$OUT" "Installationsfehler – Exit-Code 9" "on_error: Exit-Code genannt"
    assert_contains "$OUT" "Fehlgeschlagener Befehl: qm create" "on_error: fehlgeschlagener Befehl genannt"
    assert_contains "$OUT" "Letzte Logzeilen" "on_error: Log-Auszug"
    assert_contains "$OUT" "--debug" "on_error: bash -x-Hinweis mit exaktem Befehl"
}

case_invalid_args() {
    run_installer --id
    assert_eq "$RC" 1 "fehlender Wert bei --id → Abbruch"
    assert_contains "$OUT" "braucht einen Wert" "Wert-Pflicht-Diagnose"
    run_installer --port abc
    assert_eq "$RC" 1 "nicht-numerischer Port → Abbruch"
    assert_contains "$OUT" "--port muss" "Port-Validierung"
    run_installer --id 42
    assert_eq "$RC" 1 "VM-ID < 100 → Abbruch"
    assert_contains "$OUT" ">= 100" "ID-Range-Diagnose"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt (Validierung vor Erzeugung)"
}

case_id_occupied_die() {
    run_installer --id 200
    assert_eq "$RC" 1 "belegte explizite VM-ID → Abbruch vor Erzeugung"
    assert_contains "$OUT" "bereits belegt" "ID-Diagnose"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "qm create für belegte ID nie aufgerufen"
}

case_non_root() {
    OUT=$(bash "$INSTALLER" < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 1 "nicht-root → Exit 1"
    assert_contains "$OUT" "Bitte als root ausführen" "Root-Prüfung greift"
}

# ── NS-Runner ──────────────────────────────────────────────────────────────
declare -A PRESETS=(
    [fresh_install]=fresh [id_skip]=occupied200 [gpu_none]=fresh [no_yolo]=fresh
    [delay_option]=fresh [no_gpu_die]=fresh [iommu_off_die]=iommu-off
    [driver_inuse_die]=driver-inuse [prepare_host]=prepare [driver_reboot]=fresh
    [update_stopped]=existing-stopped [status_running]=status-running
    [status_stopped]=status-stopped [uninstall_yes]=uninstall
    [uninstall_confirm]=uninstall [dup_hostname]=dup [help]=fresh
    [zero_fallback]=status-running [zero_fallback_combo]=status-running
    [error_chain]=fresh [invalid_args]=fresh
    [id_occupied_die]=occupied200
)

run_case() {
    local name="$1"
    local preset="${PRESETS[$name]:-fresh}"
    local state="$WORK/state-$name"
    rm -rf "$state"
    mkdir -p "$state"
    RESULTS_FILE="$WORK/results-$name.log"
    : > "$RESULTS_FILE"

    local mock_gpu="nvidia" need_reboot=0 fail_create=0 dns_mode="ok"
    case "$name" in
        no_gpu_die) mock_gpu="none" ;;
        driver_reboot) need_reboot=1 ;;
        error_chain) fail_create=1 ;;
    esac

    export HARNESS_STATE="$state" HARNESS_ASSETS="$ASSETS" RESULTS_FILE \
        FAKEBIN_PATH="$FAKEBIN" \
        HARNESS_DNS_MODE="$dns_mode" HARNESS_FAIL_CREATE="$fail_create" \
        HARNESS_MOCK_GPU="$mock_gpu" HARNESS_NEED_REBOOT="$need_reboot" \
        KS_LOCAL_REPO="$REPO" \
        KICKSCAN_SSH_KEY_DIR="$state/sshkey" \
        KICKSCAN_PCI_DEV_DIR="$state/pci" \
        KICKSCAN_IOMMU_DIR="$state/iommu" \
        KS_APP_DIR="$state/fs/opt/kickscan" \
        KS_DATA_DIR="$state/fs/var/lib/kickscan" \
        KS_ETC_DIR="$state/fs/etc/kickscan" \
        KS_SYSTEMD_DIR="$state/fs/etc/systemd/system" \
        KICKSCAN_VFIO_CONF="$state/host/etc/modprobe.d/vfio.conf" \
        KICKSCAN_BLACKLIST_CONF="$state/host/etc/modprobe.d/blacklist-nvidia-host.conf" \
        KICKSCAN_MODULES_LOAD="$state/host/etc/modules-load.d/vfio.conf" \
        KICKSCAN_KERNEL_CMDLINE="$state/host/etc/kernel/cmdline" \
        KICKSCAN_GRUB_DEFAULTS="$state/host/etc/default/grub"

    if [[ "$name" == "non_root" ]]; then
        "case_non_root"
    else
        unshare -rm bash "$SELF" --ns-setup --inner "$name" "$preset" < /dev/null
    fi

    local o x
    o=$(grep -c '^OK' "$RESULTS_FILE" || true)
    x=$(grep -c '^FAIL' "$RESULTS_FILE" || true)
    if [[ "$x" -eq 0 ]]; then
        PASS=$((PASS + 1))
        echo "  ✔ $name  ($o Assertions)"
    else
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$name")
        echo "  ✘ $name  ($x von $((o + x)) Assertions fehlgeschlagen)"
        grep '^FAIL' "$RESULTS_FILE" | sed 's/^/      /'
        if [[ -f "${RESULTS_FILE}.out" ]]; then
            tail -n 25 "${RESULTS_FILE}.out" | sed 's/^/      OUT│ /'
        fi
    fi
}

CASES=(
    fresh_install id_skip gpu_none no_yolo delay_option no_gpu_die iommu_off_die
    driver_inuse_die prepare_host driver_reboot update_stopped status_running
    status_stopped uninstall_yes uninstall_confirm dup_hostname help
    zero_fallback zero_fallback_combo error_chain invalid_args id_occupied_die non_root
)

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

MODE="${1:-host}"
if [[ "$MODE" == "--ns-setup" || "$MODE" == "--inner" ]]; then
    if [[ "$MODE" == "--ns-setup" ]]; then
        shift
        mount --make-rprivate /
        mount -t tmpfs tmpfs /var/lib
        mount -t tmpfs tmpfs /root
        mount -t tmpfs tmpfs /opt
        mount -t tmpfs tmpfs /usr/local/bin
        mount -t tmpfs tmpfs /var/log
        mount -t tmpfs tmpfs /etc/dhcp
        mount -t tmpfs tmpfs /etc/systemd/system
        mkdir -p /var/lib/vz/template/cloud
        cp "$INSTALLER" /root/kickscan-installer.sh
        INSTALLER=/root/kickscan-installer.sh
        RESOLV_SCRATCH="/tmp/kickscan-harness-resolv.$$"
        : > "$RESOLV_SCRATCH"
        mount --bind "$RESOLV_SCRATCH" /etc/resolv.conf
        mkdir -p "$KS_APP_DIR" "$KS_DATA_DIR" "$KS_ETC_DIR" "$KS_SYSTEMD_DIR"
    fi
    shift
    CASE_NAME="${1:?Case-Name fehlt}"
    PRESET="${2:?Preset fehlt}"
    shift 2
    export PATH="$FAKEBIN:$PATH"
    seed_preset "$PRESET"
    "case_$CASE_NAME"
    exit 0
fi

mkdir -p "$WORK"
echo "🧪 KickScanServer Mock-Harness"
echo "   Installer: $INSTALLER"

mkdir -p "$ASSETS"
head -c 1048576 /dev/zero > "$ASSETS/dummy.qcow2" 2>/dev/null || true
printf 'kickscan-proxmox-dummy-qcow2\n' >> "$ASSETS/dummy.qcow2"

echo ""
SELECTED=("${CASES[@]}")
if [[ $# -gt 0 ]]; then
    SELECTED=("$@")
fi
for name in "${SELECTED[@]}"; do
    run_case "$name"
done

echo ""
echo "════════════════════════════════════════"
if [[ $FAIL -eq 0 ]]; then
    echo "✅ ALLE ${PASS} TESTS BESTANDEN"
    echo "════════════════════════════════════════"
    exit 0
else
    echo "❌ ${FAIL} von $((PASS + FAIL)) Tests fehlgeschlagen:"
    for c in "${FAILED_CASES[@]}"; do
        echo "   ✘ $c"
    done
    echo "════════════════════════════════════════"
    exit 1
fi
