#!/usr/bin/env bash
#
# pve8to9-auto.sh
# ---------------
# FULLY UNATTENDED upgrade of a single Proxmox VE 8.4 node to PVE 9.x
# (Debian Bookworm -> Trixie). This INTENTIONALLY removes the interactive
# safety gates of the official procedure. Use only if you accept the risk.
#
# What it does, with NO prompts:
#   1. Brings the node to the latest PVE 8.4.
#   2. If Ceph is installed and older than Squid (19.x), upgrades the Ceph
#      PACKAGES to Squid 19.2 (reef -> squid). It does NOT remove/purge Ceph,
#      even if Ceph is idle/unused. (No OSD dance — packages only; the final
#      reboot restarts any daemons.)
#   3. Switches all repos Bookworm -> Trixie / PVE 9 (deb822).
#   4. Runs the big dist-upgrade non-interactively, auto-keeping your existing
#      config files on any conffile conflict.
#   5. Applies the UEFI/LVM grub fix, runs pve8to9, and reboots.
#
# It is resumable: re-run with --resume to continue after an interruption.
#
# Options:
#   --no-wait        skip the abort countdowns (truly hands-off)
#   --no-reboot      do everything but the final reboot
#   --skip-ceph      do not touch Ceph at all
#   --enterprise     use the Proxmox enterprise repos (needs a subscription)
#   --dry-run        print every action; change nothing
#   --resume         skip phases already completed in a previous run
#   --reset          forget saved progress
#
# RUN FROM CONSOLE / IPMI, or inside tmux/screen over SSH. A network-name
# change or a mid-upgrade SSH drop can otherwise strand the box.
#
set -Eeuo pipefail

###############################################################################
# Config / globals
###############################################################################
NO_WAIT=0
NO_REBOOT=0
SKIP_CEPH=0
ENTERPRISE=0
DRY_RUN=0
RESUME=0

STATE_FILE="/root/.pve8to9-auto.state"
LOG_FILE="/var/log/pve8to9-auto-$(date +%Y%m%d-%H%M%S).log"
APT_BACKUP_DIR="/root/apt-backup-pve8to9-$(date +%Y%m%d-%H%M%S)"

# Non-interactive apt: keep current config on conflicts, restart services freely.
APT_ENV=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none)
APT_OPTS=(-y
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
    -o Dpkg::Use-Pty=0)

if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi
log()  { echo "${C_BLU}[$(date +%H:%M:%S)]${C_RST} $*" | tee -a "$LOG_FILE"; }
info() { echo "${C_GRN}[INFO]${C_RST} $*" | tee -a "$LOG_FILE"; }
warn() { echo "${C_YEL}[WARN]${C_RST} $*" | tee -a "$LOG_FILE"; }
err()  { echo "${C_RED}[FAIL]${C_RST} $*" | tee -a "$LOG_FILE" >&2; }
hr()   { echo "${C_BLD}--------------------------------------------------------------------${C_RST}"; }
banner(){ hr; echo "${C_BLD}  $*${C_RST}"; hr; }
die()  { err "$*"; err "Aborted. Log: $LOG_FILE"; exit 1; }
trap 'err "Unexpected error on line $LINENO. See $LOG_FILE"; exit 1' ERR

# Execute (or, in dry-run, just print) a command.
run() {
    if (( DRY_RUN )); then
        echo "  ${C_YEL}[dry-run]${C_RST} $*" | tee -a "$LOG_FILE"
        return 0
    fi
    log "+ $*"
    "$@"
}

# Abortable countdown (skipped with --no-wait or in dry-run).
countdown() {
    local secs="$1" msg="$2"
    (( NO_WAIT || DRY_RUN )) && return 0
    warn "$msg"
    warn "Press Ctrl-C within ${secs}s to abort..."
    local i
    for (( i=secs; i>0; i-- )); do printf '\r  continuing in %2ds ' "$i"; sleep 1; done
    printf '\r                       \n'
}

# Phase tracking for --resume.
mark_done()  { echo "$1" >>"$STATE_FILE"; }
phase_done() { [[ -f "$STATE_FILE" ]] && grep -qxF "$1" "$STATE_FILE"; }
run_phase() {
    local id="$1" fn="$2"
    if (( RESUME )) && phase_done "$id"; then
        info "Phase '$id' already done — skipping (--resume)."
        return 0
    fi
    "$fn"
    (( DRY_RUN )) || mark_done "$id"
}

###############################################################################
# Args
###############################################################################
for a in "$@"; do
    case "$a" in
        --no-wait)    NO_WAIT=1 ;;
        --no-reboot)  NO_REBOOT=1 ;;
        --skip-ceph)  SKIP_CEPH=1 ;;
        --enterprise) ENTERPRISE=1 ;;
        --dry-run)    DRY_RUN=1 ;;
        --resume)     RESUME=1 ;;
        --reset)      rm -f "$STATE_FILE"; echo "Progress reset."; exit 0 ;;
        -h|--help)    grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'; exit 0 ;;
        *) die "Unknown argument: $a (try --help)" ;;
    esac
done

###############################################################################
# Repo helpers
###############################################################################
pve_component()  { (( ENTERPRISE )) && echo "pve-enterprise"   || echo "pve-no-subscription"; }
pve_uri()        { (( ENTERPRISE )) && echo "https://enterprise.proxmox.com/debian/pve" || echo "http://download.proxmox.com/debian/pve"; }
ceph_uri()       { (( ENTERPRISE )) && echo "https://enterprise.proxmox.com/debian/ceph-squid" || echo "http://download.proxmox.com/debian/ceph-squid"; }
ceph_component() { (( ENTERPRISE )) && echo "enterprise" || echo "no-subscription"; }

disable_list_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        run mv -v "$f" "${f}.bak"
    fi
}

###############################################################################
# Phase 0 — pre-flight (non-blocking where possible)
###############################################################################
preflight() {
    banner "Phase 0 — pre-flight"
    [[ "$(id -u)" -eq 0 ]] || die "Must run as root."
    command -v pveversion >/dev/null 2>&1 || die "Not a Proxmox VE host (no pveversion)."

    local codename; codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-?}")"
    local pmv;      pmv="$(pveversion | sed -n 's/.*pve-manager\/\([0-9.]*\).*/\1/p' | head -n1)"
    info "Debian: ${codename}   pve-manager: ${pmv:-?}"

    if [[ "$codename" == "trixie" ]]; then
        warn "Already on Trixie — looks partially/fully upgraded. Continuing (idempotent steps)."
    elif [[ "$codename" != "bookworm" ]]; then
        warn "Expected 'bookworm', found '${codename}'. Continuing anyway as requested."
    fi

    local free_mb; free_mb="$(df -Pm / | awk 'NR==2{print $4}')"
    info "Free on /: ${free_mb} MB"
    (( free_mb < 2048 )) && die "Under 2 GB free on / — too little to upgrade safely."
    (( free_mb < 5120 )) && warn "Under 5 GB free on / — tight, but proceeding."

    # Non-blocking backup reminder.
    if ! ls /var/lib/vz/backups/dump/vzdump-* >/dev/null 2>&1; then
        warn "No vzdump backups found under /var/lib/vz/backups/dump."
        warn "You asked for full automation, so this is only a reminder, not a stop."
    fi

    if [[ -n "${SSH_CONNECTION:-}" && -z "${TMUX:-}" && -z "${STY:-}" ]]; then
        warn "Plain SSH session (no tmux/screen). If the link drops mid-upgrade you may strand the host."
    fi

    countdown 10 "About to start an UNATTENDED PVE 8 -> 9 upgrade (this WILL modify the system)."
}

###############################################################################
# Phase 1 — latest PVE 8.4
###############################################################################
update_latest_8() {
    banner "Phase 1 — update to latest PVE 8.4"
    run "${APT_ENV[@]}" apt-get update
    run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" dist-upgrade
}

###############################################################################
# Phase 2 — upgrade Ceph packages Reef -> Squid (no removal, no OSD dance)
###############################################################################
upgrade_ceph() {
    banner "Phase 2 — Ceph -> Squid (packages only)"
    if (( SKIP_CEPH )); then info "Skipping Ceph (--skip-ceph)."; return 0; fi
    if ! command -v ceph >/dev/null 2>&1 && [[ ! -f /etc/apt/sources.list.d/ceph.list ]] \
         && ! ls /etc/apt/sources.list.d/ceph*.sources >/dev/null 2>&1; then
        info "No Ceph present — nothing to do."
        return 0
    fi

    local ver major
    ver="$(ceph --version 2>/dev/null | awk '{print $3}' || true)"
    major="${ver%%.*}"
    info "Ceph package version: ${ver:-unknown}"
    if [[ -n "$major" && "$major" =~ ^[0-9]+$ ]] && (( major >= 19 )); then
        info "Ceph already >= Squid (19.x). Nothing to upgrade."
        return 0
    fi

    info "Pointing the Ceph repo at Squid (bookworm stage)."
    # Rewrite any existing reef -> squid in old-style .list files.
    local touched=0 f
    for f in /etc/apt/sources.list.d/ceph.list; do
        if [[ -f "$f" ]] && grep -q 'reef' "$f"; then
            run sed -i 's/reef/squid/g' "$f"; touched=1
        fi
    done
    # Rewrite any deb822 ceph .sources that reference reef.
    for f in /etc/apt/sources.list.d/ceph*.sources; do
        [[ -f "$f" ]] || continue
        if grep -q 'ceph-reef' "$f"; then
            run sed -i 's/ceph-reef/ceph-squid/g' "$f"; touched=1
        fi
    done
    # If no usable ceph repo was found, write a fresh Squid (bookworm) one so apt
    # can actually fetch 19.2. (Common for half-broken installs with no repo file.)
    if (( ! touched )); then
        info "No existing Ceph repo found — writing a fresh ceph-squid (bookworm) repo."
        if (( DRY_RUN )); then
            echo "  [dry-run] write /etc/apt/sources.list.d/ceph.list -> ceph-squid bookworm $(ceph_component)"
        else
            printf 'deb %s bookworm %s\n' "$(ceph_uri)" "$(ceph_component)" \
                > /etc/apt/sources.list.d/ceph.list
            log "wrote /etc/apt/sources.list.d/ceph.list"
        fi
    fi

    run "${APT_ENV[@]}" apt-get update
    run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" dist-upgrade

    # Verify (non-fatal: this is an idle install, so just report).
    ver="$(ceph --version 2>/dev/null | awk '{print $3}' || true)"
    if [[ "$ver" =~ ^19\. ]]; then
        info "Ceph now at ${ver} (Squid). Good."
    else
        warn "Ceph reports '${ver:-unknown}' after upgrade — expected 19.x. Continuing anyway (idle Ceph)."
    fi
}

###############################################################################
# Phase 3 — switch all repos to Trixie / PVE 9
###############################################################################
switch_repos_trixie() {
    banner "Phase 3 — repos -> Trixie / PVE 9"

    if (( ! DRY_RUN )); then
        mkdir -p "$APT_BACKUP_DIR"; cp -a /etc/apt/. "$APT_BACKUP_DIR/"
        info "Backed up /etc/apt to $APT_BACKUP_DIR"
    else
        echo "  [dry-run] backup /etc/apt to $APT_BACKUP_DIR"
    fi

    # Debian base: bookworm -> trixie (old-style and deb822).
    [[ -f /etc/apt/sources.list ]] && run sed -i 's/bookworm/trixie/g' /etc/apt/sources.list
    [[ -f /etc/apt/sources.list.d/debian.sources ]] && run sed -i 's/bookworm/trixie/g' /etc/apt/sources.list.d/debian.sources

    # PVE 9 repo (deb822).
    if (( DRY_RUN )); then
        echo "  [dry-run] write pve.sources -> $(pve_uri) trixie $(pve_component)"
    else
        cat > /etc/apt/sources.list.d/proxmox.sources <<EOF
Types: deb
URIs: $(pve_uri)
Suites: trixie
Components: $(pve_component)
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        log "wrote /etc/apt/sources.list.d/proxmox.sources"
    fi
    # Disable old PVE .list repos.
    disable_list_file /etc/apt/sources.list.d/pve-enterprise.list
    disable_list_file /etc/apt/sources.list.d/pve-install-repo.list
    disable_list_file /etc/apt/sources.list.d/pve-no-subscription.list

    # Ceph repo -> squid trixie (only if Ceph is around).
    if command -v ceph >/dev/null 2>&1 || [[ -f /etc/ceph/ceph.conf ]] \
         || ls /etc/apt/sources.list.d/ceph* >/dev/null 2>&1; then
        if (( DRY_RUN )); then
            echo "  [dry-run] write ceph.sources -> $(ceph_uri) trixie $(ceph_component)"
        else
            cat > /etc/apt/sources.list.d/ceph.sources <<EOF
Types: deb
URIs: $(ceph_uri)
Suites: trixie
Components: $(ceph_component)
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
            log "wrote /etc/apt/sources.list.d/ceph.sources"
        fi
        disable_list_file /etc/apt/sources.list.d/ceph.list
    fi

    # Comment out any leftover bookworm / backports lines in .list files.
    local f
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        if grep -qE 'bookworm|backports' "$f"; then
            run sed -i -E '/bookworm|backports/s/^[[:space:]]*deb/# deb/' "$f"
        fi
    done

    run "${APT_ENV[@]}" apt-get update
}

###############################################################################
# Phase 4 — silence audit socket (avoids log spam during upgrade)
###############################################################################
quiet_audit() {
    banner "Phase 4 — quiet journald audit socket"
    if systemctl is-enabled systemd-journald-audit.socket >/dev/null 2>&1; then
        run systemctl disable --now systemd-journald-audit.socket || true
    else
        info "Audit socket already not enabled."
    fi
}

###############################################################################
# Phase 5 — the big dist-upgrade to Trixie / PVE 9 (unattended)
###############################################################################
dist_upgrade_9() {
    banner "Phase 5 — dist-upgrade to Debian Trixie / PVE 9"
    countdown 10 "FINAL POINT OF NO RETURN: this rewrites the base system to PVE 9."
    # Auto-keep existing config files; auto-restart services.
    run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" dist-upgrade

    # UEFI + LVM-root grub fix.
    if [[ -d /sys/firmware/efi ]]; then
        info "UEFI detected — ensuring grub-efi-amd64 (LVM-root boot fix)."
        run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install grub-efi-amd64 || \
            warn "grub-efi-amd64 install reported an issue — check if you boot from LVM."
    fi
}

###############################################################################
# Phase 6 — post-check + reboot
###############################################################################
finish_and_reboot() {
    banner "Phase 6 — verify & reboot"
    if command -v pve8to9 >/dev/null 2>&1; then
        if (( DRY_RUN )); then echo "  [dry-run] pve8to9 --full"; else
            set +e; pve8to9 --full 2>&1 | tee -a "$LOG_FILE"; set -e
        fi
    fi
    info "Version now: $(pveversion 2>/dev/null | head -n1 || echo '?')"

    if (( NO_REBOOT )); then
        warn "Skipping reboot (--no-reboot). Reboot soon to load the PVE 9 kernel."
        return 0
    fi
    countdown 10 "Rebooting into the new PVE 9 kernel."
    if (( DRY_RUN )); then echo "  [dry-run] systemctl reboot"; else
        info "Rebooting now. Log: $LOG_FILE"; sync; systemctl reboot
    fi
}

###############################################################################
# Main
###############################################################################
main() {
    : >>"$LOG_FILE" || true
    banner "Proxmox VE 8 -> 9 UNATTENDED upgrade"
    info "Log: $LOG_FILE"
    (( DRY_RUN ))    && warn "DRY-RUN: no changes will be made."
    (( RESUME ))     && info "Resume mode on."
    (( ENTERPRISE )) && info "Using ENTERPRISE repositories." || info "Using NO-SUBSCRIPTION repositories."
    echo

    run_phase preflight     preflight
    run_phase update8       update_latest_8
    run_phase ceph          upgrade_ceph
    run_phase repos         switch_repos_trixie
    run_phase audit         quiet_audit
    run_phase distupgrade   dist_upgrade_9
    run_phase finish        finish_and_reboot

    banner "Done."
    info "If --no-reboot was used, reboot to boot the PVE 9 kernel."
    info "Repo backup: $APT_BACKUP_DIR   Log: $LOG_FILE"
}

main "$@"
