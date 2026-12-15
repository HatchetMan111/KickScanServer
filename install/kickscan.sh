#!/usr/bin/env bash
# =============================================================================
#  ⚽ KickScan – One-Click-Installer (Proxmox VE, VM + optionale GPU)
#  https://github.com/HatchetMan111/KickScanServer
#
#  Installiert KickScan als VM: Amateur-Fußballanalyse von EINER festen
#  Kamera aufs ganze Spielfeld (kein Schwenk) — Spieler-/Ball-Tracking,
#  Team-Erkennung, Kalibrierung aufs Spielfeld, Heatmaps/Laufdaten,
#  GPS-Handy-Import, Near-Live mit einstellbarer Verzögerung (Default
#  5 Min). Alles lokal in der VM, keine Cloud, kein Ton, DSGVO-Defaults.
#
#  Voraussetzungen (siehe README):
#    - Für volle Geschwindigkeit: NVIDIA-GPU (RTX 3060+) + IOMMU im BIOS an
#      (Host-Vorbereitung einmalig mit --prepare-host, dann Host rebooten)
#    - Ohne GPU geht es auch (--gpu none): CPU-Modus, deutlich langsamer,
#      eher für Tests/kleine Feldgrößen nach dem Spiel.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)"
#
#  Update / Deinstall / Status / Host vorbereiten / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --prepare-host | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche/fremde Zeichen in Strings sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="kickscan"
REPO_OWNER="HatchetMan111"
REPO_NAME="KickScanServer"
REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}.git"
VM_ID=""                     # leer = automatisch nächste freie ID (qm+pct)
ID_SCAN_START=200
VM_HOSTNAME="kickscan"
VM_STORAGE=""                # leer = automatisch (local-lvm bevorzugt)
STORAGE_SET=false
VM_DISK=80                   # GB – Videos (4K ~10-20 GB/Spiel) + Modelle
VM_CORES=4
VM_MEMORY=12288              # MB
VM_BRIDGE="vmbr0"
BRIDGE_SET=false
VM_IP="dhcp"                 # oder statisch, z. B. 192.168.1.60/24
VM_GATEWAY=""
PORT=8785                    # KickScan-Web/API-Port
DEBIAN_VER="13"              # 12 | 13
GPU_MODE_OPT="auto"          # auto | none | <PCI-Adresse 0000:01:00.0>
GPU_AUDIO=true
WITH_YOLO=true               # ultralytics+supervision in der VM installieren
DELAY_SEC=300                # Near-Live-Rückstand (s)
RETENTION_DAYS=30            # DSGVO-Löschfrist Rohdaten (Tage)
PREPARE_HOST=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
SSH_KEY=""
SSH_KEY_DIR="${KICKSCAN_SSH_KEY_DIR:-/root/.kickscan-vm}"
VM_ROOT_PASSWORD=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# shellcheck disable=SC2016  # Single Quotes sind Absicht (Einzeiler-Vorlage)
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KickScanServer/main/install/kickscan.sh)"'

# Pfade in der VM überschreibbar (Harness: /etc im User-NS nicht beschreibbar)
KS_APP_DIR="${KS_APP_DIR:-/opt/kickscan}"
KS_DATA_DIR="${KS_DATA_DIR:-/var/lib/kickscan}"
KS_ETC_DIR="${KS_ETC_DIR:-/etc/kickscan}"
KS_SYSTEMD_DIR="${KS_SYSTEMD_DIR:-/etc/systemd/system}"

# Host-seitige Passthrough-Dateien (--prepare-host), überschreibbar für Tests
VFIO_CONF="${KICKSCAN_VFIO_CONF:-/etc/modprobe.d/vfio.conf}"
NVIDIA_BLACKLIST_FILE="${KICKSCAN_BLACKLIST_CONF:-/etc/modprobe.d/blacklist-nvidia-host.conf}"
MODULES_LOAD_FILE="${KICKSCAN_MODULES_LOAD:-/etc/modules-load.d/vfio.conf}"
KERNEL_CMDLINE_FILE="${KICKSCAN_KERNEL_CMDLINE:-/etc/kernel/cmdline}"
GRUB_DEFAULTS_FILE="${KICKSCAN_GRUB_DEFAULTS:-/etc/default/grub}"
PCI_DEV_DIR="${KICKSCAN_PCI_DEV_DIR:-/sys/bus/pci/devices}"
IOMMU_DIR="${KICKSCAN_IOMMU_DIR:-/sys/kernel/iommu_groups}"

SSH_OPTS_BASE=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
               -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR)

GPU_ADDR=""
GPU_AUDIO_ADDR=""
GPU_NAME=""
GPU_DRIVER_INUSE=""
GPU_MODE="cuda"              # cuda | cpu (aus GPU_MODE_OPT abgeleitet)
API_TOKEN=""

# ── Farben & Logging ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then rm -rf "$TMP_DIR"; fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${VM_ID:-}" ]] && command -v qm >/dev/null 2>&1 && qm status "$VM_ID" &>/dev/null; then
        info "VM-Setup-Log (falls schon erreichbar):"
        vm_ssh "$(get_vm_ip "$VM_ID")" "tail -n 40 /var/log/kickscan-setup.log" 2>/dev/null | sed 's/^/    /' || true
        info "VM $VM_ID wurde NICHT gelöscht – Inspektion: PVE-GUI → VM $VM_ID → Console"
        info "Aufräumen: qm stop $VM_ID && qm destroy $VM_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    local id="$ID_SCAN_START" occupied=false
    while true; do
        occupied=false
        if command -v qm >/dev/null 2>&1 && qm list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied && command -v pct >/dev/null 2>&1 \
                && pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied; then break; fi
        id=$((id + 1))
    done
    echo "$id"
}

find_vm_id_by_hostname() {
    qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" '$2==h {print $1; exit}'
}

get_vm_ip() {
    local out=""
    out=$(qm guest exec "$1" -- hostname -I 2>/dev/null \
        | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' \
        | sed 's/\\n.*//' | awk '{print $1}' || true)
    echo "$out"
}

vm_ssh() {
    local ip="$1" cmd="$2"
    ssh "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "root@${ip}" "$cmd"
}

vm_scp() {
    local ip="$1" src="$2" dst="$3"
    scp "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "$src" "root@${ip}:${dst}"
}

ensure_vm_running() {
    local id="$1"
    if qm status "$id" 2>/dev/null | grep -q "status: running"; then
        return 0
    fi
    info "VM ist gestoppt – starte sie ..."
    qm start "$id"
    wait_for_vm_agent "$id"
}

wait_for_vm_agent() {
    local id="$1" tries=0 ip=""
    info "Warte auf qemu-guest-agent + Netzwerk in der VM ..."
    while true; do
        ip=$(get_vm_ip "$id")
        if [[ -n "$ip" ]]; then ok "VM-IP: $ip"; return 0; fi
        tries=$((tries + 1))
        if [[ $tries -ge 120 ]]; then
            err "VM hat nach 120 s keine IP über den Guest-Agent geliefert."
            info "Prüfe: qm guest exec $id -- hostname -I ; DHCP an $VM_BRIDGE?"
            return 1
        fi
        sleep 2
    done
}

wait_for_vm_down() {
    local id="$1" tries=0
    info "Warte, bis die VM heruntergefahren ist (Reboot) ..."
    while [[ $tries -lt 25 ]]; do
        if [[ -z "$(get_vm_ip "$id")" ]]; then ok "VM ist heruntergefahren"; return 0; fi
        tries=$((tries + 1)); sleep 2
    done
    warn "Kein Shutdown beobachtet – mache mit der Warte-Schleife weiter."
    return 0
}

verify_vm_dns() {
    local ip="$1" ok_count=0 tries=0
    info "Prüfe DNS in der VM (3x hintereinander) ..."
    while true; do
        if vm_ssh "$ip" "getent hosts cloud.debian.org pypi.org >/dev/null 2>&1"; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then ok "DNS in der VM funktioniert (3x bestätigt)"; return 0; fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then break; fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8"
    if [[ -n "$host_ns" ]]; then ns_list="$host_ns $ns_list"; fi
    warn "DNS in der VM defekt – schreibe Fallback-Nameserver ($ns_list)"
    vm_ssh "$ip" "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf
        mkdir -p /etc/dhcp/dhclient-enter-hooks.d
        printf 'make_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns"
    if vm_ssh "$ip" "getent hosts cloud.debian.org pypi.org >/dev/null 2>&1"; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt"
        return 0
    fi
    die "DNS in der VM weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: qm guest exec $VM_ID -- getent hosts pypi.org"
}

wait_for_ssh() {
    local ip="$1" tries=0
    info "Warte auf SSH-Zugang (cloud-init) ..."
    while true; do
        if vm_ssh "$ip" "echo ssh-ok" 2>/dev/null | grep -q "ssh-ok"; then
            ok "SSH-Zugang steht"; return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "SSH-Login nach 60 s nicht möglich (Cloud-Init fertig?)."
            info "Prüfe: qm console $VM_ID (PVE-GUI noVNC)."
            return 1
        fi
        sleep 2
    done
}

# ── Host-GPU erkennen & IOMMU prüfen ───────────────────────────────────────
normalize_pci_addr() {
    local a="$1"
    if [[ "$a" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$ ]]; then
        a="0000:$a"
    fi
    echo "${a,,}"
}

detect_nvidia_gpu() {
    # Füllt GPU_ADDR/GPU_AUDIO_ADDR/GPU_NAME via lspci (VGA/3D + Audio-Funktion).
    # Wichtig: NVIDIA-Zeile suchen — auf vielen Hosts steht die Intel-iGPU ZUERST.
    GPU_ADDR=""; GPU_AUDIO_ADDR=""; GPU_NAME=""
    local line addr desc
    line=$(lspci -nn 2>/dev/null | grep -iE 'VGA compatible controller|3D controller' | grep -i nvidia | head -1 || true)
    if [[ -n "$line" ]]; then
        addr=$(echo "$line" | awk '{print $1}')
        GPU_ADDR=$(normalize_pci_addr "$addr")
        desc=$(echo "$line" | grep -oE 'NVIDIA Corporation .*' | sed -E 's/^NVIDIA Corporation //; s/ \[10de:[^]]*\].*//' || true)
        GPU_NAME=$(echo "$desc" | sed -E 's/.*NVIDIA //')
        [[ -z "$GPU_NAME" ]] && GPU_NAME="NVIDIA ($GPU_ADDR)"
    fi
    local audio_base=""
    if [[ -n "$GPU_ADDR" ]]; then
        audio_base="${GPU_ADDR%.[0-9]*}.1"
        local aline
        aline=$(lspci -nn -s "$audio_base" 2>/dev/null | grep -i nvidia | head -1 || true)
        if [[ -n "$aline" ]]; then
            GPU_AUDIO_ADDR=$(normalize_pci_addr "$(echo "$aline" | awk '{print $1}')")
        fi
    fi
}

reject_if_host_driver_active() {
    # Läuft der Host-nvidia-Treiber auf der Karte, muss erst vfio binden
    # (--prepare-host). Driver-Name aus /sys/.../driver (robust, kein lspci-k nötig).
    GPU_DRIVER_INUSE=""
    if [[ -n "$GPU_ADDR" && -e "$PCI_DEV_DIR/$GPU_ADDR/driver" ]]; then
        GPU_DRIVER_INUSE=$(basename "$(readlink -f "$PCI_DEV_DIR/$GPU_ADDR/driver" 2>/dev/null || echo "")")
    fi
    if [[ "$GPU_DRIVER_INUSE" == "nvidia" ]]; then
        die "Die NVIDIA-GPU ($GPU_ADDR) wird aktuell vom HOST-Treiber genutzt.
  Einmalig vorbereiten und Host NEU STARTEN:  ${ONE_LINER} --prepare-host
  Danach KickScan installieren (GPU wird per vfio der VM übergeben)."
    fi
}

check_iommu() {
    local groups=""
    # shellcheck disable=SC2010  # Gruppennamen sind numerisch (0,1,2...) – ls|grep ist hier Absicht
    groups=$(ls "$IOMMU_DIR" 2>/dev/null | grep -E '^[0-9]+$' | head -1 || true)
    if [[ -z "$groups" ]]; then
        die "IOMMU ist AUS (keine Gruppen in $IOMMU_DIR gefunden).
  IOMMU/VT-d im BIOS/UEFI aktivieren (Intel VT-d bzw. AMD-Vi), dann Host booten
  und prüfen: ls $IOMMU_DIR
  Ist IOMMU an, hängt die GPU aber noch am Host-Treiber, hilft einmalig:
    ${ONE_LINER} --prepare-host   (dann Host rebooten)
  Alternative ohne GPU: ${ONE_LINER} --gpu none   (CPU-Modus, langsam)"
    fi
    # shellcheck disable=SC2010  # s.o.
    ok "IOMMU ist an ($(ls "$IOMMU_DIR" 2>/dev/null | grep -cE '^[0-9]+$') Gruppen)"
}

resolve_gpu_mode() {
    if [[ "$GPU_MODE_OPT" == "none" ]]; then
        GPU_MODE="cpu"
        warn "CPU-Modus (--gpu none): keine GPU – Analyse läuft auf CPU (langsam, Demo-/Testbetrieb)."
        return 0
    fi
    if [[ "$GPU_MODE_OPT" != "auto" ]]; then
        GPU_ADDR=$(normalize_pci_addr "$GPU_MODE_OPT")
        GPU_NAME="NVIDIA (manuell gewählt, $GPU_ADDR)"
        local aline
        aline=$(lspci -nn -s "${GPU_ADDR%.[0-9]*}.1" 2>/dev/null | grep -i nvidia | head -1 || true)
        if [[ -n "$aline" ]]; then
            GPU_AUDIO_ADDR=$(normalize_pci_addr "$(echo "$aline" | awk '{print $1}')")
        fi
    else
        detect_nvidia_gpu
        if [[ -z "$GPU_ADDR" ]]; then
            die "Keine NVIDIA-GPU auf dem Host gefunden (lspci).
  Optionen: GPU einbauen + IOMMU an, oder CPU-Demo-Modus:  ${ONE_LINER} --gpu none"
        fi
    fi
    GPU_MODE="cuda"
    info "NVIDIA-GPU erkannt: $GPU_NAME ($GPU_ADDR)"
    check_iommu
    reject_if_host_driver_active
    if [[ -n "$GPU_DRIVER_INUSE" && "$GPU_DRIVER_INUSE" != "vfio-pci" ]]; then
        warn "GPU-Treiber auf dem Host: $GPU_DRIVER_INUSE – erwartet vfio-pci (nach --prepare-host + Reboot)."
    fi
}

# ── Host-Vorbereitung (--prepare-host): IOMMU + vfio, dann Reboot nötig ────
do_prepare_host() {
    header "🔧 Host vorbereiten (IOMMU-Parameter + vfio für GPU-Passthrough)"
    if [[ $EUID -ne 0 ]]; then die "Bitte als root ausführen (auf dem Proxmox-Host)."; fi
    detect_nvidia_gpu
    if [[ -z "$GPU_ADDR" ]]; then
        die "Keine NVIDIA-GPU gefunden (lspci) – Host-Vorbereitung nicht möglich."
    fi
    info "GPU: $GPU_NAME ($GPU_ADDR)"
    # vfio erwartet Vendor:Device-IDs (10de:2504), keine PCI-Adressen
    local vid="" aid=""
    vid=$(lspci -nn -s "$GPU_ADDR" 2>/dev/null | grep -oE '\[10de:[0-9a-fA-F]{4}\]' | head -1 | tr -d '[]')
    if [[ -n "$GPU_AUDIO_ADDR" ]]; then
        aid=$(lspci -nn -s "$GPU_AUDIO_ADDR" 2>/dev/null | grep -oE '\[10de:[0-9a-fA-F]{4}\]' | head -1 | tr -d '[]')
    fi
    if [[ -z "$vid" ]]; then die "GPU-Vendor-/Device-ID konnte aus lspci nicht gelesen werden."; fi
    local ids="$vid"
    [[ -n "$aid" ]] && ids="$ids,$aid"
    info "vfio-IDs: $ids"

    mkdir -p "$(dirname "$VFIO_CONF")" "$(dirname "$NVIDIA_BLACKLIST_FILE")" "$(dirname "$MODULES_LOAD_FILE")"
    cat > "$VFIO_CONF" <<EOF
# KickScanServer: NVIDIA-GPU per vfio an VM übergeben (von --prepare-host)
options vfio-pci ids=${ids} disable_vga=1
EOF
    cat > "$NVIDIA_BLACKLIST_FILE" <<'EOF'
# KickScanServer: Host-nvidia-Treiber sperren (GPU gehört der VM)
blacklist nvidia
blacklist nvidia_uvm
blacklist nvidia_drm
blacklist nvidia_modeset
EOF
    cat > "$MODULES_LOAD_FILE" <<'EOF'
vfio
vfio_pci
vfio_iommu_type1
EOF
    ok "vfio-Konfiguration geschrieben ($VFIO_CONF)"

    # Kernel-Cmdline (PVE: /etc/kernel/cmdline, sonst grub) – idempotent anhängen
    local target=""
    if [[ -f "$KERNEL_CMDLINE_FILE" ]]; then target="$KERNEL_CMDLINE_FILE"; fi
    if [[ -n "$target" ]]; then
        mkdir -p "$(dirname "$target")"
        [[ -f "$target" ]] || : > "$target" 2>/dev/null || true
        local cl
        cl=$(cat "$target" 2>/dev/null || true)
        local changed=false
        for param in intel_iommu=on amd_iommu=on iommu=pt; do
            if ! grep -qw "$param" "$target" 2>/dev/null; then
                # ans Zeilenende anhängen (Cmdline ist einzeilig)
                if [[ "$cl" != *"$param"* ]]; then
                    printf '%s %s' "$param" "" >> "$target" 2>/dev/null || true
                    changed=true
                fi
            fi
        done
        if $changed; then ok "Kernel-Parameter ergänzt ($target)"; else info "Kernel-Parameter bereits gesetzt"; fi
    elif [[ -f "$GRUB_DEFAULTS_FILE" ]]; then
        warn "Kein /etc/kernel/cmdline – GRUB-Eintrag bitte manuell prüfen: intel_iommu=on amd_iommu=on iommu=pt in GRUB_CMDLINE_LINUX_DEFAULT"
    fi
    command -v pve-efiboot-tool >/dev/null 2>&1 && pve-efiboot-tool refresh >/dev/null 2>&1 || true
    command -v update-grub >/dev/null 2>&1 && update-grub >/dev/null 2>&1 || true

    header "✅ Host vorbereitet"
    echo ""
    echo -e "  ${YELLOW}${BOLD}Bitte jetzt den Proxmox-Host NEU STARTEN.${NC}"
    echo "  Danach KickScan installieren:"
    echo "    ${ONE_LINER}"
    echo ""
    echo "  Kontrolle nach dem Reboot:  ls /sys/kernel/iommu_groups"
    echo "                              lspci -nnk -s $GPU_ADDR   (Kernel driver in use: vfio-pci)"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
print_help() {
    cat <<EOF
⚽ KickScan – Proxmox-VM-Installer (Amateur-Fußballanalyse, feste Kamera)

Aufruf (Einzeiler auf dem Proxmox-Host als root):
  ${ONE_LINER} [OPTIONEN]

Optionen:
  --id <id>            VM-ID (>=100; Default: nächste freie ab ${ID_SCAN_START})
  --hostname <name>    VM-Hostname (Default: kickscan)
  --port <port>        Web/API-Port in der VM (Default: ${PORT})
  --storage <name>     Proxmox-Storage für die VM-Disk (Default: local-lvm/Auto)
  --bridge <name>      Netzwerk-Bridge (Default: vmbr0)
  --ip <cidr>          Statische VM-IP, z. B. 192.168.1.60/24 (Default: DHCP)
  --gateway <ip>       Gateway bei statischer IP
  --cores <n>          vCPUs (Default: 4)
  --memory <mb>        RAM in MB (Default: 12288)
  --disk <gb>          Disk in GB (Default: 80)
  --gpu auto|none|<pci>  NVIDIA-Passthrough (auto), CPU-Modus (none) oder
                       feste PCI-Adresse, z. B. 0000:01:00.0 (Default: auto)
  --no-yolo            Kein ultralytics/supervision installieren (Demo-Detektor)
  --delay-sec <s>      Near-Live-Verzögerung in Sekunden (Default: 300)
  --retention-days <d> Löschfrist für Rohvideos/GPS in Tagen (Default: 30)
  --prepare-host       Host für GPU-Passthrough vorbereiten (dann Host rebooten)
  --update             Bestehende VM aktualisieren (Token/Daten bleiben)
  --status             Status der VM anzeigen
  --uninstall          VM löschen (fragt nach; mit --yes sofort)
  --force              Bei Install: vorhandene VM mit gleichem Hostname ersetzen
  --yes                Bestätigungen überspringen (nur --uninstall sinnvoll)
  --debug              bash -x-Trace aktivieren
  -h, --help           Diese Hilfe

Beispiele:
  ${ONE_LINER}
  ${ONE_LINER} --prepare-host
  ${ONE_LINER} --gpu none --no-yolo
  ${ONE_LINER} --update --id 210
EOF
}

need_value() {
    # $1=Option $2=Wert – Abbruch mit klarer Diagnose
    if [[ -z "${2:-}" ]]; then
        die "$1 braucht einen Wert (z. B. $1 ${3:-...})."
    fi
}

is_positive_int() { [[ "${1:-}" =~ ^[0-9]+$ ]] && [[ "$1" -gt 0 ]]; }

parse_args() {
    local args=("$@")
    # $0-Fallback: bash -c "$(...) --status" übergibt --status als $0
    if [[ "$0" == --* ]]; then
        args=("$0" "${args[@]}")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        local a="${args[$i]}"
        case "$a" in
            -h|--help) print_help; exit 0 ;;
            --debug) set -x ;;
            --prepare-host) PREPARE_HOST=true ;;
            --update) UPDATE=true ;;
            --status) STATUS_CHECK=true ;;
            --uninstall) UNINSTALL=true ;;
            --force) FORCE_RECREATE=true ;;
            --yes) ASSUME_YES=true ;;
            --id)
                need_value "$a" "${args[$((i+1))]:-}" "210"; i=$((i+1))
                VM_ID="${args[$i]}"
                if ! [[ "$VM_ID" =~ ^[0-9]+$ ]] || [[ "$VM_ID" -lt 100 ]]; then
                    die "--id muss eine Zahl >= 100 sein (mit --id $VM_ID übergeben)."
                fi ;;
            --hostname) need_value "$a" "${args[$((i+1))]:-}" "kickscan"; i=$((i+1)); VM_HOSTNAME="${args[$i]}" ;;
            --port)
                need_value "$a" "${args[$((i+1))]:-}" "8785"; i=$((i+1)); PORT="${args[$i]}"
                if ! is_positive_int "$PORT" || [[ "$PORT" -gt 65535 ]]; then
                    die "--port muss eine Zahl 1-65535 sein (mit --port $PORT übergeben)."
                fi ;;
            --storage) need_value "$a" "${args[$((i+1))]:-}" "local-lvm"; i=$((i+1)); VM_STORAGE="${args[$i]}"; STORAGE_SET=true ;;
            --bridge) need_value "$a" "${args[$((i+1))]:-}" "vmbr0"; i=$((i+1)); VM_BRIDGE="${args[$i]}"; BRIDGE_SET=true ;;
            --ip) need_value "$a" "${args[$((i+1))]:-}" "192.168.1.60/24"; i=$((i+1)); VM_IP="${args[$i]}" ;;
            --gateway) need_value "$a" "${args[$((i+1))]:-}" "192.168.1.1"; i=$((i+1)); VM_GATEWAY="${args[$i]}" ;;
            --cores)
                need_value "$a" "${args[$((i+1))]:-}" "4"; i=$((i+1)); VM_CORES="${args[$i]}"
                is_positive_int "$VM_CORES" || die "--cores muss eine positive Zahl sein." ;;
            --memory)
                need_value "$a" "${args[$((i+1))]:-}" "12288"; i=$((i+1)); VM_MEMORY="${args[$i]}"
                is_positive_int "$VM_MEMORY" || die "--memory muss eine positive Zahl (MB) sein." ;;
            --disk)
                need_value "$a" "${args[$((i+1))]:-}" "80"; i=$((i+1)); VM_DISK="${args[$i]}"
                is_positive_int "$VM_DISK" || die "--disk muss eine positive Zahl (GB) sein." ;;
            --gpu) need_value "$a" "${args[$((i+1))]:-}" "auto"; i=$((i+1)); GPU_MODE_OPT="${args[$i]}" ;;
            --no-yolo) WITH_YOLO=false ;;
            --delay-sec)
                need_value "$a" "${args[$((i+1))]:-}" "300"; i=$((i+1)); DELAY_SEC="${args[$i]}"
                if ! [[ "$DELAY_SEC" =~ ^[0-9]+$ ]] || [[ "$DELAY_SEC" -gt 3600 ]]; then
                    die "--delay-sec muss 0-3600 sein (mit --delay-sec $DELAY_SEC übergeben)."
                fi ;;
            --retention-days)
                need_value "$a" "${args[$((i+1))]:-}" "30"; i=$((i+1)); RETENTION_DAYS="${args[$i]}"
                is_positive_int "$RETENTION_DAYS" || die "--retention-days muss eine positive Zahl sein." ;;
            *) die "Unbekannte Option: $a  (Hilfe: --help)" ;;
        esac
        i=$((i + 1))
    done
}

# ── Storage & Bridge wählen ────────────────────────────────────────────────
choose_storage() {
    local table=""
    table=$(LC_ALL=C pvesm status --content images 2>/dev/null || true)
    if [[ -z "$table" ]]; then
        die "pvesm status --content images lieferte nichts – kein Storage mit images-Inhalt?
  Vorhandene Storages: pvesm status --content images"
    fi
    if $STORAGE_SET; then
        if printf '%s\n' "$table" | awk 'NR>1 {print $1}' | grep -qx "$VM_STORAGE"; then
            ok "Storage gewählt: $VM_STORAGE (--storage)"
            return 0
        fi
        die "Storage '$VM_STORAGE' gibt es nicht (oder ohne images-Inhalt).
  Vorhandene Storages (images): $(printf '%s\n' "$table" | awk 'NR>1 {print $1}' | tr '\n' ' ')"
    fi
    local parsed pick
    parsed=$(printf '%s\n' "$table" | LC_ALL=C awk '
        NR==1 { for (i=1;i<=NF;i++) if ($i ~ /KiB/) kib=1; next }
        $3 != "active" { next }
        { nf=NF; if ($NF ~ /%$/) nf=NF-1
          if ($nf ~ /^[0-9]+([.][0-9]+)?$/) { v=$nf; gb = kib ? v/1048576 : v/1073741824 }
          else { v=$(nf-1); u=$nf
                 if (u=="GiB") gb=v; else if (u=="MiB") gb=v/1024
                 else if (u=="TiB") gb=v*1024; else if (u=="KiB") gb=v/1048576
                 else gb=v/1073741824 }
          printf "%s %.1f\n", $1, gb }' || true)
    pick=$(printf '%s\n' "$parsed" | awk '$1=="local-lvm" {print $1; exit}')
    if [[ -z "$pick" ]]; then
        pick=$(printf '%s\n' "$parsed" | LC_ALL=C sort -k2,2nr | head -1 | awk '{print $1}' || true)
    fi
    if [[ -z "$pick" ]]; then
        die "Kein aktiver Storage mit images-Inhalt gefunden.
Vorhandene Storages (images): $(printf '%s\n' "$table" | awk 'NR>1 {print $1}' | tr '\n' ' ')"
    fi
    VM_STORAGE="$pick"
    info "Storage gewählt: $VM_STORAGE (auto; --storage zum Überschreiben)"
    return 0
}

choose_bridge() {
    if $BRIDGE_SET; then return 0; fi
    if ip link show "$VM_BRIDGE" >/dev/null 2>&1; then return 0; fi
    local found=""
    found=$(ip -o link show 2>/dev/null | grep -oE 'vmbr[0-9]+' | head -1 || true)
    if [[ -n "$found" ]]; then
        warn "Bridge $VM_BRIDGE nicht vorhanden – nutze $found (mit --bridge überschreibbar)"
        VM_BRIDGE="$found"
    else
        warn "Keine vmbr*-Bridge gefunden – nehme $VM_BRIDGE an (ggf. --bridge nötig)"
    fi
}

ensure_ssh_key() {
    mkdir -p "$SSH_KEY_DIR"
    chmod 700 "$SSH_KEY_DIR" 2>/dev/null || true
    SSH_KEY="$SSH_KEY_DIR/id_ed25519"
    if [[ ! -f "$SSH_KEY" ]]; then
        ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "kickscan-proxmox-installer" >/dev/null
        ok "VM-SSH-Key erzeugt: $SSH_KEY (bleibt für Updates erhalten)"
    fi
}

# ── In-VM-Setup-Script (idempotent, zwei Phasen) ───────────────────────────
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# KickScan In-VM-Setup (idempotent – safe für Re-Run & Update)
# PHASE=driver: Basis + NVIDIA-Treiber (ggf. mit VM-Reboot dazwischen)
# PHASE=app:    venv + KickScan-Server + systemd-Dienst (Port $PORT)
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

PHASE="${PHASE:-app}"
PORT="${PORT:-8785}"
GPU_INNER="${GPU_MODE:-cuda}"          # cuda | cpu
WITH_YOLO_INNER="${WITH_YOLO:-1}"
DELAY_SEC_INNER="${DELAY_SEC:-300}"
RETENTION_DAYS_INNER="${RETENTION_DAYS:-30}"
REPO_URL_INNER="${REPO_URL:-https://github.com/HatchetMan111/KickScanServer.git}"
UPDATE_INNER="${KS_UPDATE:-0}"
APP_DIR="${KS_APP_DIR:-/opt/kickscan}"
DATA_DIR="${KS_DATA_DIR:-/var/lib/kickscan}"
ETC_DIR="${KS_ETC_DIR:-/etc/kickscan}"
UNIT_DIR="${KS_SYSTEMD_DIR:-/etc/systemd/system}"
DETECTOR_INNER="blob"
if [[ "$WITH_YOLO_INNER" == "1" ]]; then DETECTOR_INNER="yolo"; fi

mkdir -p "$DATA_DIR" "$APP_DIR" "$ETC_DIR" "$UNIT_DIR"

setup_dns() {
    echo ">>> DNS härten (DHCP kann resolv.conf zerschießen) ..."
    mkdir -p /etc/dhcp/dhclient-enter-hooks.d 2>/dev/null || true
    if [[ -d /etc/dhcp/dhclient-enter-hooks.d ]]; then
        printf '# KickScan-VM: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns 2>/dev/null || true
    fi
    if ! getent hosts pypi.org >/dev/null 2>&1; then
        printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf 2>/dev/null || true
    fi
}

enable_nonfree() {
    echo ">>> Debian-Quellen um contrib/non-free(-firmware) ergänzen ..."
    if [[ -f /etc/apt/sources.list.d/debian.sources && -w /etc/apt/sources.list.d/debian.sources ]]; then
        if ! grep -q 'non-free' /etc/apt/sources.list.d/debian.sources; then
            sed -i -E 's/^(Components:.*)$/\1 contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources
        fi
    elif [[ -f /etc/apt/sources.list && -w /etc/apt/sources.list ]]; then
        if ! grep -q 'non-free' /etc/apt/sources.list; then
            sed -i 's/ main$/ main contrib non-free non-free-firmware/' /etc/apt/sources.list
        fi
    fi
}

phase_driver() {
    setup_dns
    enable_nonfree
    echo ">>> Basis-Pakete (Treiber-Phase)"
    apt-get update -qq
    local pkgs="ca-certificates curl python3 python3-venv python3-pip git ffmpeg qemu-guest-agent pciutils"
    if [[ "$GPU_INNER" == "cuda" ]]; then
        # build-essential+dkms: NVIDIA-Kernelmodul wird per DKMS gebaut –
        # ohne Compiler schlägt die Treiber-Installation in der VM fehl.
        pkgs="$pkgs nvidia-driver linux-headers-$(uname -r) build-essential dkms"
    fi
    # shellcheck disable=SC2086  # Wortliste ist Absicht
    apt-get install -y -qq $pkgs >/dev/null
    systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

    if [[ "$GPU_INNER" != "cuda" ]]; then
        touch "$DATA_DIR/driver-ok"
        echo ">>> CPU-Modus: kein NVIDIA-Treiber nötig"
        return 0
    fi
    if nvidia-smi >/dev/null 2>&1; then
        echo ">>> NVIDIA-Treiber aktiv:"
        nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null || true
        touch "$DATA_DIR/driver-ok"
        return 0
    fi
    echo ">>> NVIDIA-Treiber installiert, braucht einen VM-Reboot (Marker fehlt)."
    exit 10
}

phase_app() {
    setup_dns
    echo ">>> Basis-Pakete (App-Phase)"
    apt-get update -qq
    apt-get install -y -qq python3 python3-venv python3-pip git ffmpeg curl qemu-guest-agent >/dev/null
    systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
    id kickscan >/dev/null 2>&1 || useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin kickscan || true

    echo ">>> KickScan-Code holen ($REPO_URL_INNER)"
    if [[ -f "$APP_DIR/kickscan/api.py" && "$UPDATE_INNER" == "1" ]]; then
        git -C "$APP_DIR" pull --ff-only || echo "    (git pull fehlgeschlagen – bestehender Code bleibt)"
    elif [[ ! -f "$APP_DIR/kickscan/api.py" ]]; then
        rm -rf "$APP_DIR"
        git clone --depth 1 "$REPO_URL_INNER" "$APP_DIR"
    else
        echo "    (Code vorhanden, kein Update-Flag – bleibt)"
    fi
    test -f "$APP_DIR/kickscan/api.py" || { echo "FEHLER: KickScan-Code nicht in $APP_DIR" >&2; exit 1; }

    echo ">>> Python-venv + Kern-Pakete"
    if [[ ! -x "$APP_DIR/venv/bin/python" ]]; then
        python3 -m venv "$APP_DIR/venv"
    fi
    "$APP_DIR/venv/bin/python" -m pip install --quiet --upgrade pip || true
    "$APP_DIR/venv/bin/python" -m pip install --quiet -r "$APP_DIR/requirements.txt"

    if [[ "$WITH_YOLO_INNER" == "1" ]]; then
        echo ">>> YOLO (ultralytics/supervision) + torch"
        # PyPI-torch zuerst: Debian 13 liefert Python 3.13, dafür gibt es
        # keine cu121-Wheels mehr – aktuelles PyPI-torch bringt CUDA mit.
        if [[ "$GPU_INNER" == "cuda" ]]; then
            "$APP_DIR/venv/bin/python" -m pip install --quiet torch torchvision || \
            "$APP_DIR/venv/bin/python" -m pip install --quiet torch torchvision --index-url https://download.pytorch.org/whl/cu121
        else
            "$APP_DIR/venv/bin/python" -m pip install --quiet torch torchvision --index-url https://download.pytorch.org/whl/cpu || \
            "$APP_DIR/venv/bin/python" -m pip install --quiet torch torchvision
        fi
        "$APP_DIR/venv/bin/python" -m pip install --quiet ultralytics supervision
    else
        echo ">>> --no-yolo: Blob-Demo-Detektor (keine echten Spielergebnisse)"
    fi

    echo ">>> Konfiguration + Token"
    mkdir -p "$DATA_DIR/matches" "$ETC_DIR"
    if [[ ! -f "$ETC_DIR/token" ]]; then
        openssl rand -hex 24 > "$ETC_DIR/token" 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$ETC_DIR/token"
        chmod 600 "$ETC_DIR/token" || true
        echo "    API-Token neu erzeugt"
    else
        echo "    API-Token bleibt erhalten"
    fi
    local tok=""
    tok=$(cat "$ETC_DIR/token" 2>/dev/null || true)
    {
        echo "KS_DATA_DIR=$DATA_DIR"
        echo "KS_PORT=$PORT"
        echo "KS_HOST=0.0.0.0"
        echo "KS_DELAY_SEC=$DELAY_SEC_INNER"
        echo "KS_RETENTION_DAYS=$RETENTION_DAYS_INNER"
        echo "KS_DETECTOR=$DETECTOR_INNER"
        echo "KS_TOKEN=$tok"
    } > "$ETC_DIR/kickscan.env"
    chmod 600 "$ETC_DIR/kickscan.env" || true
    chown -R kickscan:kickscan "$DATA_DIR" "$ETC_DIR" 2>/dev/null || chown -R kickscan "$DATA_DIR" 2>/dev/null || true

    echo ">>> systemd-Dienst kickscan.service (Port $PORT)"
    cat > "$UNIT_DIR/kickscan.service" <<EOF2
[Unit]
Description=KickScan Fußballanalyse (lokal)
After=network.target

[Service]
Type=simple
User=kickscan
WorkingDirectory=$APP_DIR
EnvironmentFile=$ETC_DIR/kickscan.env
ExecStart=$APP_DIR/venv/bin/python -m kickscan serve
Restart=on-failure
RestartSec=3
ReadWritePaths=$DATA_DIR

[Install]
WantedBy=multi-user.target
EOF2
    systemctl daemon-reload
    systemctl enable --now kickscan.service >/dev/null 2>&1 || systemctl restart kickscan.service
    sleep 2
    if command -v curl >/dev/null 2>&1; then
        local tries=0 code=""
        while [[ $tries -lt 15 ]]; do
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/api/health?token=${tok}" 2>/dev/null || true)
            if [[ "$code" == "200" ]]; then
                echo ">>> KickScan-API antwortet in der VM (HTTP 200)"
                break
            fi
            tries=$((tries + 1)); sleep 2
        done
        if [[ "$code" != "200" ]]; then
            echo "WARNUNG: API-Healthcheck in der VM nicht 200 (letzter Code: ${code:-unbekannt})" >&2
        fi
    fi
    touch "$DATA_DIR/app-ok"
}

case "$PHASE" in
    driver) phase_driver ;;
    app) phase_app ;;
    *) echo "Unbekannte Phase: $PHASE" >&2; exit 64 ;;
esac
INNEREOF
}

run_inner_phase() {
    local ip="$1" phase="$2" rc=0
    local with_yolo_flag=0 update_flag=0
    if $WITH_YOLO; then with_yolo_flag=1; fi
    if [[ "$phase" == "app" && "$UPDATE" == true ]]; then update_flag=1; fi
    header "⚙️  VM-Setup Phase '$phase' ($ip)"
    local host_dns
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    vm_scp "$ip" "$TMP_DIR/setup-inner.sh" "/root/setup-inner.sh"
    vm_ssh "$ip" "env PHASE=\"$phase\" PORT=\"$PORT\" GPU_MODE=\"$GPU_MODE\" WITH_YOLO=\"$with_yolo_flag\" \
        DELAY_SEC=\"$DELAY_SEC\" RETENTION_DAYS=\"$RETENTION_DAYS\" REPO_URL=\"$REPO_URL\" \
        KS_UPDATE=\"$update_flag\" HOST_DNS=\"$host_dns\" \
        KS_APP_DIR=\"$KS_APP_DIR\" KS_DATA_DIR=\"$KS_DATA_DIR\" KS_ETC_DIR=\"$KS_ETC_DIR\" KS_SYSTEMD_DIR=\"$KS_SYSTEMD_DIR\" \
        bash /root/setup-inner.sh 2>&1 | tee -a /var/log/kickscan-setup.log; exit \${PIPESTATUS[0]}" || rc=$?
    return "$rc"
}

read_api_token() {
    local ip="$1" tok=""
    tok=$(vm_ssh "$ip" "cat $KS_ETC_DIR/token 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)
    API_TOKEN="$tok"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ip="$1" tries=0 code=""
    header "✅ Verifikation"
    tries=0
    while true; do
        if vm_ssh "$ip" "systemctl is-active --quiet kickscan.service" 2>/dev/null; then
            ok "Service kickscan.service läuft"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service kickscan.service läuft nicht.
  Debug: qm guest exec $VM_ID -- journalctl -u kickscan -e --no-pager | tail -50"
        fi
        sleep 2
    done
    if [[ "$GPU_MODE" == "cuda" ]]; then
        local gpu_line=""
        gpu_line=$(vm_ssh "$ip" "nvidia-smi --query-gpu=name --format=csv,noheader" 2>/dev/null | head -1 || true)
        if [[ -n "$gpu_line" ]]; then
            ok "NVIDIA-GPU in der VM: $gpu_line"
        else
            die "nvidia-smi in der VM liefert nichts – Passthrough/Treiber prüfen.
  Debug: qm guest exec $VM_ID -- lspci -nn | grep -i nvidia
         qm config $VM_ID | grep hostpci"
        fi
    fi
    read_api_token "$ip"
    if [[ -z "$API_TOKEN" ]]; then
        die "API-Token konnte nicht gelesen werden ($KS_ETC_DIR/token in der VM?).
  Debug: qm guest exec $VM_ID -- ls -l $KS_ETC_DIR/"
    fi
    tries=0
    while true; do
        code=$(vm_ssh "$ip" "curl -sL -o /dev/null -w '%{http_code}' --max-time 5 'http://127.0.0.1:${PORT}/api/health?token=${API_TOKEN}'" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            ok "kickscan-API antwortet in der VM (HTTP 200 auf Port $PORT, mit Token)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "kickscan-API antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).
  Debug: qm guest exec $VM_ID -- journalctl -u kickscan -e --no-pager | tail -50"
        fi
        sleep 2
    done
    tries=0
    while true; do
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 8 "http://${ip}:${PORT}/api/health?token=${API_TOKEN}" || true)
        if [[ "$code" == "200" ]]; then
            ok "kickscan-API vom Proxmox-Host erreichbar (http://${ip}:${PORT}/api/health)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            die "kickscan-API vom Host aus nicht erreichbar (HTTP-Code: ${code:-unbekannt}).
  LAN/Firewall prüfen: Port $PORT zur VM-IP freigeben, Bridge korrekt?"
        fi
        sleep 2
    done
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "⚽  KickScan ist bereit!"
    local ip=""
    ip=$(get_vm_ip "$VM_ID")
    [[ -z "$ip" ]] && ip="<VM-IP>"
    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}${BOLD}  🌐 Web-UI:     http://${ip}:${PORT}/?token=${API_TOKEN}${NC}"
    echo -e "  ${GREEN}  🔑 API-Token:  ${API_TOKEN}${NC}"
    echo -e "  ${GREEN}  🖥️  VM:         ${VM_ID} (${VM_HOSTNAME}), GPU-Modus: ${GPU_MODE}${NC}"
    if [[ -n "$VM_ROOT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 VM-Root-PW: ${VM_ROOT_PASSWORD}  (nur für die Rescue-Konsole)${NC}"
    fi
    echo -e "  ${GREEN}  📁 In der VM:  ${KS_APP_DIR}/venv, ${KS_DATA_DIR}/matches, ${KS_ETC_DIR}/token${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. URL oben öffnen (Token steht schon drin – der Browser merkt ihn sich)."
    echo "  2. Kamera fest montieren (Mittellinie, 6-10 m hoch, ganzes Feld im Bild,"
    echo "     KEIN Schwenk nötig). RTSP-URL der Kamera ins Live-Formular eintragen,"
    echo "     Verzögerung z. B. 300 s (5 Min) – die Analyse läuft der Aufnahme"
    echo "     hinterher. Oder ein Video hochladen und danach analysieren."
    echo "  3. Nach dem Spiel: Standbild laden, 4 Spielfeld-Ecken anklicken"
    echo "     (TL→TR→BR→BL), speichern – Spieler stehen dann in echten Metern,"
    echo "     Heatmaps/Distanz/Speed werden neu berechnet."
    echo "  4. Optional GPS-Handys: Spieler-Handys mit GPSLogger (F-Droid) vor dem"
    echo "     Spiel starten; GPX/CSV im Detail-Panel hochladen."
    if [[ "$GPU_MODE" == "cpu" ]]; then
        echo -e "  ${YELLOW}Hinweis: CPU-Modus (--gpu none) ist langsam – für echte Spiele${NC}"
        echo -e "  ${YELLOW}besser: ${ONE_LINER} --prepare-host, Host rebooten, dann:${NC}"
        echo -e "  ${YELLOW}          ${ONE_LINER} --force${NC}"
    fi
    if ! $WITH_YOLO; then
        echo -e "  ${YELLOW}Hinweis: --no-yolo aktiv – nur Blob-Demo-Detektor (keine echten${NC}"
        echo -e "  ${YELLOW}Spielerdaten). Für Produktivbetrieb ohne --no-yolo installieren.${NC}"
    fi
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status --id ${VM_ID}"
    echo "  Update:    ${ONE_LINER} --update --id ${VM_ID}"
    echo "  Deinstall: ${ONE_LINER} --uninstall --id ${VM_ID}"
    echo "  Logs:      qm guest exec ${VM_ID} -- journalctl -u kickscan -e --no-pager"
    echo ""
    warn "Token/Passwörter nur im LAN/VPN nutzen, Port ${PORT} NIEMALS ins Internet"
    warn "exposen. DSGVO: Hinweisschild am Platz + Infoblatt (Vorlagen: privacy/)."
}

# ── Cloud-Image ────────────────────────────────────────────────────────────
ensure_cloud_image() {
    header "🧱 Debian-${DEBIAN_VER}-Cloud-Image (vollautomatisch, kein Install-Menü)"
    local img_dir="/var/lib/vz/template/cloud"
    local img_name="debian-${DEBIAN_VER}-generic-amd64.qcow2"
    local codename="bookworm"
    if [[ "$DEBIAN_VER" == "13" ]]; then codename="trixie"; fi
    local base_url="https://cloud.debian.org/images/cloud/${codename}/latest"
    local img_file="${img_dir}/${img_name}"
    CLOUD_IMG_FILE="$img_file"
    mkdir -p "$img_dir"
    if [[ -f "$img_file" ]]; then
        info "Cloud-Image vorhanden – prüfe SHA-512 ..."
        local tmp_sums="" expected="" actual=""
        tmp_sums=$(mktemp)
        if wget -qO "$tmp_sums" "${base_url}/SHA512SUMS" 2>/dev/null \
            && expected=$(grep -F " ${img_name}" "$tmp_sums" | awk '{print $1}') \
            && [[ -n "$expected" ]]; then
            actual=$(sha512sum "$img_file" | awk '{print $1}')
            if [[ "$actual" == "$expected" ]]; then
                ok "Cloud-Image verifiziert (SHA-512)"
                rm -f "$tmp_sums"
                return 0
            fi
            warn "SHA-512 weicht ab – lade das Image neu ..."
            rm -f "$img_file"
        fi
        rm -f "$tmp_sums"
    fi
    info "Lade Cloud-Image (${base_url}/${img_name}) ..."
    wget -qO "${img_file}.part" "${base_url}/${img_name}"
    local expected="" actual=""
    expected=$(wget -qO- "${base_url}/SHA512SUMS" | grep -F " ${img_name}" | awk '{print $1}' || true)
    if [[ -z "$expected" ]]; then
        die "SHA-512-Summe für das Cloud-Image nicht gefunden (${base_url}/SHA512SUMS)."
    fi
    actual=$(sha512sum "${img_file}.part" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        die "Cloud-Image-SHA-512 stimmt NICHT:
  erwartet: $expected
  erhalten: $actual
  Download wiederholen oder Mirror prüfen."
    fi
    mv "${img_file}.part" "$img_file"
    ok "Cloud-Image geladen + SHA-512 verifiziert"
}

# ── VM-Helfer: Treiber-Phase mit Reboot-Schleife ───────────────────────────
run_driver_phase_with_reboot() {
    local ip="$1" rc=0
    run_inner_phase "$ip" driver || rc=$?
    if [[ "$GPU_MODE" == "cpu" ]]; then return 0; fi
    if vm_ssh "$ip" "test -f $KS_DATA_DIR/driver-ok" 2>/dev/null; then
        return 0
    fi
    warn "NVIDIA-Treiber braucht einen VM-Reboot (Phase meldet: bereit für Neustart) ..."
    vm_ssh "$ip" "systemctl reboot" 2>/dev/null || true
    wait_for_vm_down "$VM_ID"
    wait_for_vm_agent "$VM_ID"
    ip=$(get_vm_ip "$VM_ID")
    wait_for_ssh "$ip"
    rc=0
    run_inner_phase "$ip" driver || rc=$?
    if ! vm_ssh "$ip" "test -f $KS_DATA_DIR/driver-ok" 2>/dev/null; then
        die "NVIDIA-Treiber antwortet auch nach dem VM-Reboot nicht.
  Debug in der VM:  qm guest exec $VM_ID -- lspci -nn | grep -i nvidia
                    qm guest exec $VM_ID -- nvidia-smi
  Passthrough prüfen: qm config $VM_ID | grep hostpci  (IOMMU im BIOS an?)"
    fi
    return 0
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "⚽ Installiere KickScan (VM + optionale GPU, Web/API auf Port ${PORT})"
    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v qm >/dev/null 2>&1; then
        die "qm nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if ! command -v ssh >/dev/null 2>&1 || ! command -v scp >/dev/null 2>&1; then
        die "ssh/scp nicht gefunden – openssh-client wird benötigt."
    fi

    resolve_gpu_mode
    if [[ "$VM_MEMORY" -lt 8192 ]]; then
        warn "Wenig RAM (${VM_MEMORY} MB): Video-Verarbeitung braucht Luft – 12288 MB+ empfohlen."
    fi
    if [[ "$VM_DISK" -lt 40 ]]; then
        warn "Kleine Disk (${VM_DISK} GB): Videos (4K) + Modelle brauchen Platz – 80 GB empfohlen."
    fi

    local all_ids existing
    all_ids=$(qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" '$2==h {print $1}' | tr '\n' ' ' | sed 's/ $//')
    if [[ -n "$all_ids" ]]; then
        existing=${all_ids%% *}
        if [[ "$all_ids" == *" "* ]]; then
            warn "MEHRERE VMs mit Hostname '$VM_HOSTNAME': $all_ids"
            warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
            warn "  qm stop <ID> && qm destroy <ID> --purge   (für jede doppelte ID)"
        fi
        if $FORCE_RECREATE; then
            warn "VM $existing ($VM_HOSTNAME) existiert – --force: lösche und lege neu an (nächste freie ID)."
            warn "Alle Daten in dieser VM (Spiele, Token) gehen verloren!"
            qm stop "$existing" 2>/dev/null || true
            qm destroy "$existing" --purge
        else
            die "VM $all_ids mit Hostname '$VM_HOSTNAME' existiert bereits.
  Update (dieselbe VM, Daten bleiben):  ${ONE_LINER} --update --id $existing
  Neu aufsetzen (löscht VM, wählt nächste freie ID):  ${ONE_LINER} --force"
        fi
    fi

    if [[ -n "$VM_ID" ]]; then
        local id_taken=false
        if qm list 2>/dev/null | awk '{print $1}' | grep -qx "$VM_ID"; then id_taken=true; fi
        if ! $id_taken && command -v pct >/dev/null 2>&1 && pct list 2>/dev/null | awk '{print $1}' | grep -qx "$VM_ID"; then id_taken=true; fi
        if $id_taken; then
            die "VM-ID $VM_ID ist bereits belegt (qm list / pct list).
  Entweder ohne --id installieren (nächste freie ID ab 200) oder eine freie ID wählen:  ${ONE_LINER} --id 210"
        fi
    fi

    choose_storage
    choose_bridge
    ensure_cloud_image
    local img_file="$CLOUD_IMG_FILE"

    if [[ -z "$VM_ID" ]]; then
        VM_ID=$(find_free_id)
        info "Nächste freie VM-ID: $VM_ID"
    fi
    ensure_ssh_key
    TMP_DIR=$(mktemp -d)
    VM_ROOT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
    if [[ -z "$VM_ROOT_PASSWORD" ]]; then
        VM_ROOT_PASSWORD="ks-$(date +%s)"
    fi

    header "🚀 Erzeuge VM $VM_ID ($VM_HOSTNAME)"
    qm create "$VM_ID" \
        --name "$VM_HOSTNAME" \
        --cores "$VM_CORES" \
        --memory "$VM_MEMORY" \
        --cputype host \
        --machine q35 \
        --net0 "virtio,bridge=${VM_BRIDGE},firewall=0" \
        --agent enabled=1 \
        --ostype l26 \
        --vga std \
        --serial0 socket \
        --onboot 1
    ok "VM $VM_ID angelegt"

    local imported_ref=""
    imported_ref=$(qm importdisk "$VM_ID" "$img_file" "$VM_STORAGE" 2>&1 \
        | grep -oE "unused0:[^ ']+" | head -1 || true)
    if [[ -z "$imported_ref" ]]; then
        die "Disk-Import fehlgeschlagen – keine unused0-Referenz in der Ausgabe von qm importdisk.
  Log oben ansehen (Storage '$VM_STORAGE' vorhanden?)."
    fi
    qm set "$VM_ID" --scsihw virtio-scsi-pci \
        --scsi0 "${imported_ref#unused0:},discard=on,iothread=1"
    qm disk resize "$VM_ID" scsi0 "${VM_DISK}G"

    if [[ "$GPU_MODE" == "cuda" ]]; then
        qm set "$VM_ID" --hostpci0 "${GPU_ADDR},pcie=1"
        ok "GPU-Passthrough: hostpci0 = $GPU_ADDR (pcie)"
        if $GPU_AUDIO && [[ -n "$GPU_AUDIO_ADDR" ]]; then
            qm set "$VM_ID" --hostpci1 "${GPU_AUDIO_ADDR},pcie=1"
            ok "GPU-Audio mit durchgereicht: hostpci1 = $GPU_AUDIO_ADDR"
        fi
    else
        warn "CPU-Modus (--gpu none): keine GPU durchgereicht."
    fi

    qm set "$VM_ID" \
        --ide2 "local:cloudinit" \
        --boot "order=scsi0;ide2" \
        --ciuser root \
        --cipassword "$VM_ROOT_PASSWORD" \
        --sshkeys "${SSH_KEY}.pub" \
        --ipconfig0 "ip=${VM_IP}${VM_GATEWAY:+,gateway=${VM_GATEWAY}}"
    ok "Cloud-Init konfiguriert (root + SSH-Key, ${VM_DISK} GB Disk)"

    qm start "$VM_ID"
    ok "VM $VM_ID gestartet"

    wait_for_vm_agent "$VM_ID"
    local vm_ip=""
    vm_ip=$(get_vm_ip "$VM_ID")
    wait_for_ssh "$vm_ip"
    verify_vm_dns "$vm_ip"

    run_driver_phase_with_reboot "$vm_ip"
    vm_ip=$(get_vm_ip "$VM_ID")
    local arc=0
    run_inner_phase "$vm_ip" app || arc=$?
    if [[ "$arc" -ne 0 ]]; then
        die "App-Phase fehlgeschlagen (Exit $arc). Details: VM-Log /var/log/kickscan-setup.log
  Debug: qm guest exec $VM_ID -- tail -n 60 /var/log/kickscan-setup.log"
    fi

    verify_installation "$vm_ip"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update KickScan (Code erneuern, Token/Daten bleiben)"
    if [[ $EUID -ne 0 ]]; then die "Bitte als root ausführen (auf dem Proxmox-Host)."; fi
    local vm_id=""
    if [[ -n "$VM_ID" ]]; then
        vm_id="$VM_ID"
    else
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        die "Keine VM mit Hostname '$VM_HOSTNAME' gefunden.
  Erst installieren:  ${ONE_LINER}"
    fi
    VM_ID="$vm_id"
    ensure_ssh_key
    TMP_DIR=$(mktemp -d)

    # GPU-Modus aus bestehender VM-Config ableiten (hostpci vorhanden?)
    if [[ "$GPU_MODE_OPT" == "none" ]]; then
        GPU_MODE="cpu"
    elif qm config "$VM_ID" 2>/dev/null | grep -q "hostpci"; then
        GPU_MODE="cuda"
        GPU_ADDR=$(qm config "$VM_ID" 2>/dev/null | grep -oE 'hostpci0: [^ ,]+' | awk '{print $2}' | head -1 || true)
    else
        GPU_MODE="cpu"
    fi
    info "VM $VM_ID – GPU-Modus: $GPU_MODE"

    ensure_vm_running "$VM_ID"
    local vm_ip=""
    vm_ip=$(get_vm_ip "$VM_ID")
    wait_for_ssh "$vm_ip"

    local arc=0
    UPDATE=true
    run_inner_phase "$vm_ip" app || arc=$?
    if [[ "$arc" -ne 0 ]]; then
        die "Update fehlgeschlagen (Exit $arc). Details: qm guest exec $VM_ID -- tail -n 60 /var/log/kickscan-setup.log"
    fi
    verify_installation "$vm_ip"
    header "✅ Update abgeschlossen"
    print_summary
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status KickScan"
    if [[ $EUID -ne 0 ]]; then die "Bitte als root ausführen (auf dem Proxmox-Host)."; fi
    local vm_id=""
    if [[ -n "$VM_ID" ]]; then vm_id="$VM_ID"; else vm_id=$(find_vm_id_by_hostname || true); fi
    if [[ -z "$vm_id" ]]; then
        die "Keine VM mit Hostname '$VM_HOSTNAME' gefunden."
    fi
    VM_ID="$vm_id"
    ensure_ssh_key
    local st=""
    st=$(qm status "$VM_ID" 2>/dev/null | awk '{print $2}' || true)
    echo "  VM $VM_ID ($VM_HOSTNAME): ${st:-unbekannt}"
    if [[ "$st" != "running" ]]; then
        warn "VM ist gestoppt – Start: qm start $VM_ID"
        return 0
    fi
    local vm_ip=""
    vm_ip=$(get_vm_ip "$VM_ID")
    if [[ -z "$vm_ip" ]]; then
        warn "VM läuft, aber keine IP über Guest-Agent – qm console $VM_ID prüfen."
        return 0
    fi
    if vm_ssh "$vm_ip" "systemctl is-active --quiet kickscan.service" 2>/dev/null; then
        ok "kickscan.service läuft"
    else
        warn "kickscan.service läuft nicht – Logs: qm guest exec $VM_ID -- journalctl -u kickscan -e --no-pager"
    fi
    local gpu_line=""
    gpu_line=$(vm_ssh "$vm_ip" "nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null" 2>/dev/null | head -1 || true)
    if [[ -n "$gpu_line" ]]; then
        echo "  NVIDIA-GPU in der VM: $gpu_line"
    else
        echo "  GPU-Modus: cpu (keine NVIDIA in der VM)"
    fi
    read_api_token "$vm_ip"
    echo "  Web-UI: http://${vm_ip}:${PORT}/?token=${API_TOKEN:-(fehlt)}"
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  KickScan deinstallieren"
    if [[ $EUID -ne 0 ]]; then die "Bitte als root ausführen (auf dem Proxmox-Host)."; fi
    local vm_id=""
    if [[ -n "$VM_ID" ]]; then vm_id="$VM_ID"; else vm_id=$(find_vm_id_by_hostname || true); fi
    if [[ -z "$vm_id" ]]; then
        die "Keine VM mit Hostname '$VM_HOSTNAME' gefunden – nichts zu entfernen."
    fi
    VM_ID="$vm_id"
    if ! $ASSUME_YES; then
        echo "VM $VM_ID ($VM_HOSTNAME) inkl. aller Spieldaten (Videos, Tracks, Token) wird GELÖSCHT."
        read -r -p "Wirklich löschen? [y/N] " ans </dev/tty 2>/dev/null || ans=""
        if [[ "${ans:-}" != "y" && "${ans:-}" != "Y" && "${ans:-}" != "yes" ]]; then
            die "Keine Bestätigung erhalten – VM $VM_ID bleibt bestehen.
  Zum Löschen ohne Rückfrage: ${ONE_LINER} --uninstall --yes --id $VM_ID"
        fi
    fi
    qm stop "$VM_ID" 2>/dev/null || true
    qm destroy "$VM_ID" --purge
    ok "VM $VM_ID ($VM_HOSTNAME) entfernt"
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

if $PREPARE_HOST; then
    do_prepare_host
    exit 0
fi

if $UNINSTALL; then
    do_uninstall
    exit 0
fi

if $STATUS_CHECK; then
    do_status
    exit 0
fi

if $UPDATE; then
    do_update
    exit 0
fi

do_install
