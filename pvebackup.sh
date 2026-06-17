#!/usr/bin/env bash
#
# pve-backup.sh
# -------------
# Back up Proxmox VE guests (containers and/or VMs) AND the host/cluster
# configuration in one run. Intended as a safety net before maintenance
# such as the 8 -> 9 upgrade, or as a recurring (cron) safeguard.
#
# Two independent parts:
#   1. GUEST backups  -> native `vzdump` archives (restorable with qmrestore/
#      pct restore or via the GUI).
#   2. CONFIG backup  -> a single tarball of the important host + cluster
#      config: /etc/pve (pmxcfs) and its backing DB, network, storage.cfg,
#      apt sources, ssh host keys, package selection, and metadata.
#
# Run this ON EACH NODE you care about. /etc/pve is cluster-wide (identical
# on every node), but guests and node-local files (/etc/network/interfaces,
# ssh host keys, etc.) are per-node.
#
# Usage:
#   ./pve-backup.sh                         # all CONTAINERS + host config
#   ./pve-backup.sh --guests all            # containers AND VMs + config
#   ./pve-backup.sh --guests vm             # only VMs + config
#   ./pve-backup.sh --ids "100 101 105"     # only these guest IDs + config
#   ./pve-backup.sh --config-only           # only host/cluster config
#   ./pve-backup.sh --no-config             # only guests, skip config
#   ./pve-backup.sh --out /mnt/backup       # choose output root
#   ./pve-backup.sh --storage pbs-store     # send vzdump to a PVE storage
#   ./pve-backup.sh --mode stop             # snapshot(default)|suspend|stop
#   ./pve-backup.sh --compress zstd         # zstd(default)|gzip|lzo|none
#   ./pve-backup.sh --retention-days 14     # prune backups older than N days
#   ./pve-backup.sh --dry-run               # show what would happen
#
set -Eeuo pipefail

###############################################################################
# Defaults / config
###############################################################################
GUESTS="ct"                 # ct | vm | all | none
IDS=""                      # explicit space-separated VMIDs (overrides GUESTS)
OUT_ROOT="/var/lib/vz/backups"   # base output dir (config + default dumpdir)
STORAGE=""                  # if set, vzdump uses this PVE storage instead of dumpdir
MODE="snapshot"             # snapshot | suspend | stop
COMPRESS="zstd"             # zstd | gzip | lzo | none
DO_CONFIG=1
DO_GUESTS=1
RETENTION_DAYS=0            # 0 = no pruning
DRY_RUN=0

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
HOSTNAME_S="$(hostname -s 2>/dev/null || hostname)"
LOG_FILE=""                 # set after OUT_ROOT is known

umask 077                   # config tarball contains secrets (shadow, ssh keys)

###############################################################################
# Pretty output
###############################################################################
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi
_log() { local m="$*"; echo "$m"; [[ -n "$LOG_FILE" ]] && echo "$(date '+%F %T') $m" >>"$LOG_FILE" || true; }
log()  { _log "${C_BLU}[$(date +%H:%M:%S)]${C_RST} $*"; }
info() { _log "${C_GRN}[INFO]${C_RST} $*"; }
warn() { _log "${C_YEL}[WARN]${C_RST} $*"; }
err()  { _log "${C_RED}[FAIL]${C_RST} $*" >&2; }
hr()   { echo "${C_BLD}--------------------------------------------------------------------${C_RST}"; }
banner(){ hr; echo "${C_BLD}  $*${C_RST}"; hr; }
die()  { err "$*"; exit 1; }
trap 'err "Unexpected error on line $LINENO."; exit 1' ERR

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
    case "$1" in
        --guests)         GUESTS="${2:?}"; shift 2 ;;
        --ids)            IDS="${2:?}"; shift 2 ;;
        --out)            OUT_ROOT="${2:?}"; shift 2 ;;
        --storage)        STORAGE="${2:?}"; shift 2 ;;
        --mode)           MODE="${2:?}"; shift 2 ;;
        --compress)       COMPRESS="${2:?}"; shift 2 ;;
        --config-only)    DO_GUESTS=0; shift ;;
        --no-config)      DO_CONFIG=0; shift ;;
        --retention-days) RETENTION_DAYS="${2:?}"; shift 2 ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)
            grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'; exit 0 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

case "$GUESTS" in ct|vm|all|none) ;; *) die "--guests must be ct|vm|all|none" ;; esac
case "$MODE"   in snapshot|suspend|stop) ;; *) die "--mode must be snapshot|suspend|stop" ;; esac
case "$COMPRESS" in zstd|gzip|lzo|none) ;; *) die "--compress must be zstd|gzip|lzo|none" ;; esac

###############################################################################
# Pre-flight
###############################################################################
preflight() {
    [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root."
    command -v vzdump >/dev/null 2>&1 || die "'vzdump' not found — is this a Proxmox VE host?"

    mkdir -p "$OUT_ROOT"
    LOG_FILE="${OUT_ROOT}/pve-backup-${HOSTNAME_S}-${TIMESTAMP}.log"
    : >"$LOG_FILE"

    banner "Proxmox VE backup — ${HOSTNAME_S} — ${TIMESTAMP}"
    info "Output root : $OUT_ROOT"
    info "Log file    : $LOG_FILE"
    info "Guests      : ${IDS:+explicit IDs: $IDS}${IDS:-scope=$GUESTS}"
    info "vzdump mode : $MODE   compress: $COMPRESS   ${STORAGE:+storage=$STORAGE}"
    (( DRY_RUN )) && warn "DRY-RUN: no archives will be written and nothing pruned."

    # Free-space sanity check on the output filesystem (best effort).
    local free_mb
    free_mb="$(df -Pm "$OUT_ROOT" | awk 'NR==2 {print $4}')"
    info "Free space on $(df -P "$OUT_ROOT" | awk 'NR==2{print $6}'): ${free_mb} MB"
    (( free_mb < 5120 )) && warn "Less than 5 GB free on the backup target — guest backups may not fit."
    echo
}

###############################################################################
# Determine which guest IDs to back up
###############################################################################
list_ct_ids() { pct list 2>/dev/null | awk 'NR>1 {print $1}'; }
list_vm_ids() { qm  list 2>/dev/null | awk 'NR>1 {print $1}'; }

resolve_ids() {
    local ids=""
    if [[ -n "$IDS" ]]; then
        ids="$IDS"
    else
        case "$GUESTS" in
            ct)  ids="$(list_ct_ids)" ;;
            vm)  ids="$(list_vm_ids)" ;;
            all) ids="$(list_ct_ids; list_vm_ids)" ;;
            none) ids="" ;;
        esac
    fi
    # normalise to space-separated, sorted-unique
    echo "$ids" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -n -u | tr '\n' ' ' | sed 's/ *$//'
}

###############################################################################
# Part 1 — Guest backups via vzdump
###############################################################################
backup_guests() {
    banner "Part 1 — Guest backups (vzdump)"

    local ids; ids="$(resolve_ids)"
    if [[ -z "$ids" ]]; then
        warn "No matching guests to back up (scope='${IDS:-$GUESTS}'). Skipping guest part."
        return 0
    fi
    info "Guests selected: $ids"

    # Build vzdump arguments.
    local -a args=()
    # shellcheck disable=SC2206
    args+=( $ids )
    args+=( --mode "$MODE" )
    args+=( --compress "$COMPRESS" )
    args+=( --notes-template "{{guestname}} | pre-maintenance backup {{node}}" )

    local dumpdir=""
    if [[ -n "$STORAGE" ]]; then
        args+=( --storage "$STORAGE" )
        info "vzdump target: PVE storage '$STORAGE'"
    else
        dumpdir="${OUT_ROOT}/dump"
        mkdir -p "$dumpdir"
        args+=( --dumpdir "$dumpdir" )
        info "vzdump target: $dumpdir"
    fi

    if (( DRY_RUN )); then
        warn "DRY-RUN: would run: vzdump ${args[*]}"
        return 0
    fi

    log "Running: vzdump ${args[*]}"
    # vzdump prints its own per-guest progress; mirror it to the log.
    if vzdump "${args[@]}" 2>&1 | tee -a "$LOG_FILE"; then
        info "Guest backups completed."
    else
        warn "vzdump reported a non-zero exit — review the log for the failing guest(s)."
    fi
}

###############################################################################
# Part 2 — Host & cluster configuration tarball
###############################################################################
backup_config() {
    banner "Part 2 — Host & cluster configuration"

    local cfgdir="${OUT_ROOT}/config"
    mkdir -p "$cfgdir"
    local out="${cfgdir}/pve-config-${HOSTNAME_S}-${TIMESTAMP}.tar.gz"

    # Candidate paths (absolute). Only existing ones are included.
    local candidates=(
        /etc/pve                       # pmxcfs: guest configs, storage.cfg, users, firewall, HA...
        /var/lib/pve-cluster           # config.db — the backing store for /etc/pve
        /etc/network/interfaces
        /etc/network/interfaces.d
        /etc/hostname
        /etc/hosts
        /etc/resolv.conf
        /etc/timezone
        /etc/fstab
        /etc/passwd /etc/group /etc/shadow /etc/gshadow
        /etc/ssh                       # host keys + sshd_config
        /etc/apt                       # repository configuration
        /etc/crontab /etc/cron.d
        /etc/vzdump.conf
        /etc/corosync                  # cluster membership (if clustered)
        /etc/ceph                      # ceph.conf / keyring (if hyperconverged)
        /etc/lvm/lvm.conf
        /etc/sysctl.conf /etc/sysctl.d
        /etc/default/grub
        /etc/multipath.conf /etc/multipath
    )

    # Build the relative path list (tar -C / wants paths without the leading /).
    local -a rel=()
    local p
    for p in "${candidates[@]}"; do
        if [[ -e "$p" ]]; then
            rel+=( "${p#/}" )
        fi
    done

    # Collect metadata into a temp dir that we also fold into the tarball.
    local meta; meta="$(mktemp -d)"
    trap 'rm -rf "$meta"' RETURN
    {
        echo "# Proxmox VE config backup"
        echo "host:      $(hostname -f 2>/dev/null || hostname)"
        echo "date:      $(date -Is)"
        echo "kernel:    $(uname -r)"
    } >"${meta}/MANIFEST.txt"

    # Useful state snapshots (each best-effort).
    pveversion -v                 >"${meta}/pveversion.txt"        2>/dev/null || true
    pct list                      >"${meta}/containers.txt"        2>/dev/null || true
    qm list                       >"${meta}/virtual-machines.txt"  2>/dev/null || true
    pvesm status                  >"${meta}/storage-status.txt"    2>/dev/null || true
    cat /etc/pve/storage.cfg      >"${meta}/storage.cfg"           2>/dev/null || true
    pvecm status                  >"${meta}/cluster-status.txt"    2>/dev/null || true
    pvecm nodes                   >"${meta}/cluster-nodes.txt"     2>/dev/null || true
    dpkg --get-selections         >"${meta}/dpkg-selections.txt"   2>/dev/null || true
    apt-mark showmanual           >"${meta}/apt-manual.txt"        2>/dev/null || true
    ip -br addr                   >"${meta}/ip-addr.txt"           2>/dev/null || true
    lsblk -f                      >"${meta}/lsblk.txt"             2>/dev/null || true

    info "Including config paths:"
    printf '    /%s\n' "${rel[@]}" | tee -a "$LOG_FILE"

    if (( DRY_RUN )); then
        warn "DRY-RUN: would write $out"
        return 0
    fi

    # One tarball: system paths (relative to /) + the metadata dir.
    # --ignore-failed-read tolerates the live pmxcfs fuse mount and transient files.
    log "Writing $out"
    if tar czf "$out" \
            --ignore-failed-read \
            --warning=no-file-changed \
            -C / "${rel[@]}" \
            -C "$(dirname "$meta")" "$(basename "$meta")"
    then
        chmod 600 "$out"
        local size; size="$(du -h "$out" | awk '{print $1}')"
        info "Config archive written: $out (${size})"
        warn "This archive contains secrets (shadow, ssh keys). Keep it private."
    else
        # tar returns 1 on 'file changed' warnings for the live /etc/pve; treat as soft.
        if [[ -s "$out" ]]; then
            chmod 600 "$out"
            warn "tar reported warnings (expected for the live /etc/pve mount); archive still written: $out"
        else
            die "Failed to write config archive."
        fi
    fi
}

###############################################################################
# Optional retention pruning
###############################################################################
prune_old() {
    (( RETENTION_DAYS > 0 )) || return 0
    banner "Retention — pruning backups older than ${RETENTION_DAYS} day(s)"

    local dumpdir="${OUT_ROOT}/dump"
    local cfgdir="${OUT_ROOT}/config"

    # Only prune in directories we manage (never a user-supplied PVE storage).
    if [[ -n "$STORAGE" ]]; then
        warn "Guest backups went to PVE storage '$STORAGE' — manage its retention in"
        warn "the GUI/Datacenter backup-retention settings, not here."
    fi

    local -a targets=()
    [[ -d "$dumpdir" ]] && targets+=( "$dumpdir" )
    [[ -d "$cfgdir"  ]] && targets+=( "$cfgdir" )
    [[ ${#targets[@]} -eq 0 ]] && { info "Nothing local to prune."; return 0; }

    local d f
    for d in "${targets[@]}"; do
        # Match vzdump artefacts and our config tarballs/logs only.
        while IFS= read -r -d '' f; do
            if (( DRY_RUN )); then
                warn "DRY-RUN: would delete $f"
            else
                rm -f -- "$f" && info "Pruned $f"
            fi
        done < <(find "$d" -maxdepth 1 -type f -mtime "+${RETENTION_DAYS}" \
                    \( -name 'vzdump-*' -o -name 'pve-config-*' -o -name 'pve-backup-*.log' \) \
                    -print0)
    done
}

###############################################################################
# Main
###############################################################################
main() {
    preflight
    (( DO_GUESTS )) && backup_guests || info "Skipping guest backups (--config-only)."
    (( DO_CONFIG )) && backup_config || info "Skipping config backup (--no-config)."
    prune_old

    banner "Backup finished"
    info "Location : $OUT_ROOT"
    [[ -d "${OUT_ROOT}/dump" ]]   && info "Guests   : ${OUT_ROOT}/dump"
    [[ -n "$STORAGE" ]]          && info "Guests   : PVE storage '$STORAGE'"
    [[ -d "${OUT_ROOT}/config" ]] && info "Config   : ${OUT_ROOT}/config"
    info "Log      : $LOG_FILE"
    echo
    warn "Reminder: copy these archives to OFF-HOST storage, and test a restore"
    warn "before relying on them (a backup you have not restored is a guess)."
}

main "$@"
