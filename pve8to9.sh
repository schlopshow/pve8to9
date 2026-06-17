#!/usr/bin/env bash
#
# pve8to9-upgrade.sh
# ------------------
# Guided, safety-first helper for the in-place upgrade of a single
# Proxmox VE 8.4 node to Proxmox VE 9.x (Debian Bookworm -> Trixie).
#
# This script automates the *mechanical* steps from the official wiki:
#   https://pve.proxmox.com/wiki/Upgrade_from_8_to_9
# but deliberately STOPS and asks for confirmation at every step that
# needs a human decision (backups, repo verification, the interactive
# dist-upgrade with its config-file prompts, and the reboot).
#
# It is meant to be run ON EACH NODE, one node at a time. In a cluster,
# finish one node completely (including reboot) before starting the next.
#
# IMPORTANT
#   * Run from a console / IPMI / iKVM, or inside tmux/screen over SSH.
#     Do NOT run it from the GUI's noVNC console (that gets killed).
#   * A valid, TESTED backup of every VM and CT is mandatory first.
#   * Read what it prints. It will not blindly delete or "fix" anything.
#
# Usage:
#   ./pve8to9-upgrade.sh            # full guided run (resumable)
#   ./pve8to9-upgrade.sh --check    # pre-flight + pve8to9 only, no changes
#   ./pve8to9-upgrade.sh --resume   # continue from the last completed phase
#   ./pve8to9-upgrade.sh --reset    # forget saved progress, start over
#
set -Eeuo pipefail

###############################################################################
# Globals & helpers
###############################################################################

SCRIPT_NAME="$(basename "$0")"
STATE_FILE="/root/.pve8to9-upgrade.state"
LOG_FILE="/var/log/pve8to9-upgrade-$(date +%Y%m%d-%H%M%S).log"
APT_BACKUP_DIR="/root/apt-backup-pve8to9-$(date +%Y%m%d-%H%M%S)"

CHECK_ONLY=0
RESUME=0

# Colours (disabled if not a TTY)
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi

log()   { echo "${C_BLU}[$(date +%H:%M:%S)]${C_RST} $*" | tee -a "$LOG_FILE"; }
info()  { echo "${C_GRN}[INFO]${C_RST} $*"  | tee -a "$LOG_FILE"; }
warn()  { echo "${C_YEL}[WARN]${C_RST} $*"  | tee -a "$LOG_FILE"; }
err()   { echo "${C_RED}[FAIL]${C_RST} $*"  | tee -a "$LOG_FILE" >&2; }
hr()    { echo "${C_BLD}--------------------------------------------------------------------${C_RST}"; }

banner() {
    hr
    echo "${C_BLD}  $*${C_RST}"
    hr
}

die() {
    err "$*"
    err "Aborting. Log saved to: $LOG_FILE"
    exit 1
}

trap 'err "Unexpected error on line $LINENO. See $LOG_FILE"; exit 1' ERR

# Yes/No prompt. Returns 0 for yes. Default is the second argument (Y or N).
confirm() {
    local prompt="$1" default="${2:-N}" reply
    local hint="[y/N]"
    [[ "$default" == "Y" ]] && hint="[Y/n]"
    while true; do
        read -r -p "${C_BLD}${prompt} ${hint} ${C_RST}" reply </dev/tty || true
        reply="${reply:-$default}"
        case "$reply" in
            [Yy]*) return 0 ;;
            [Nn]*) return 1 ;;
            *) echo "Please answer y or n." ;;
        esac
    done
}

pause_continue() {
    echo
    read -r -p "${C_BLD}Press ENTER to continue, or Ctrl-C to abort...${C_RST}" _ </dev/tty || true
    echo
}

# Phase tracking so an interrupted run can resume.
mark_done()      { echo "$1" >>"$STATE_FILE"; }
phase_done()     { [[ -f "$STATE_FILE" ]] && grep -qxF "$1" "$STATE_FILE"; }
run_phase() {
    # run_phase <id> <function>
    local id="$1" fn="$2"
    if (( RESUME )) && phase_done "$id"; then
        info "Phase '$id' already completed earlier — skipping (--resume)."
        return 0
    fi
    "$fn"
    mark_done "$id"
}

###############################################################################
# Argument parsing
###############################################################################
for arg in "$@"; do
    case "$arg" in
        --check|--check-only) CHECK_ONLY=1 ;;
        --resume)             RESUME=1 ;;
        --reset)              rm -f "$STATE_FILE"; echo "Progress reset."; exit 0 ;;
        -h|--help)
            grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'
            exit 0 ;;
        *) die "Unknown argument: $arg (try --help)" ;;
    esac
done

###############################################################################
# Phase 0 — Pre-flight checks
###############################################################################
preflight() {
    banner "Phase 0 — Pre-flight checks"

    [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root."

    # Confirm this is actually a Proxmox VE 8 / Bookworm system.
    if ! command -v pveversion >/dev/null 2>&1; then
        die "'pveversion' not found — this does not look like a Proxmox VE host."
    fi

    local debian_codename pve_ver
    debian_codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-unknown}")"
    pve_ver="$(pveversion 2>/dev/null | head -n1 || true)"

    info "Detected Debian codename: ${debian_codename}"
    info "Detected ${pve_ver}"

    if [[ "$debian_codename" == "trixie" ]]; then
        warn "System already appears to be on Debian Trixie."
        confirm "Continue anyway?" "N" || die "Stopped by user."
    elif [[ "$debian_codename" != "bookworm" ]]; then
        warn "Expected Debian 'bookworm', found '${debian_codename}'."
        confirm "Continue anyway?" "N" || die "Stopped by user."
    fi

    # Free space on the root filesystem (need >5 GB, ideally >10 GB).
    local free_mb
    free_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
    info "Free space on /: ${free_mb} MB"
    if (( free_mb < 5120 )); then
        die "Less than 5 GB free on /. Free up space before upgrading."
    elif (( free_mb < 10240 )); then
        warn "Less than 10 GB free on /. The upgrade can work but more is safer."
        confirm "Continue with limited free space?" "N" || die "Stopped by user."
    fi

    # Remote-access / multiplexer reminder.
    if [[ -n "${SSH_CONNECTION:-}" ]] && [[ -z "${TMUX:-}" ]] && [[ -z "${STY:-}" ]]; then
        warn "You appear to be on a plain SSH session (no tmux/screen detected)."
        warn "If the connection drops mid-upgrade you can break the system."
        warn "Strongly recommended: re-run inside 'tmux' or 'screen'."
        confirm "I understand the risk and want to continue on plain SSH" "N" \
            || die "Re-run inside tmux/screen, or from a console / IPMI."
    fi

    # Backup confirmation — non-negotiable.
    hr
    warn "A valid, TESTED backup of ALL VMs and CTs is REQUIRED before upgrading."
    warn "Also back up /etc/pve, /etc/network/interfaces, /etc/passwd, /etc/resolv.conf."
    hr
    if (( ! CHECK_ONLY )); then
        confirm "I have a tested backup of all guests and config" "N" \
            || die "Create and verify backups first, then re-run."
    fi

    info "Pre-flight checks passed."
}

###############################################################################
# Phase 1 — Bring the node fully up to date on Proxmox VE 8.4
###############################################################################
update_to_latest_8() {
    banner "Phase 1 — Update to the latest Proxmox VE 8.4"

    log "Running: apt update"
    apt update | tee -a "$LOG_FILE"

    log "Running: apt dist-upgrade  (latest 8.4 packages)"
    if (( CHECK_ONLY )); then
        info "[--check] Skipping dist-upgrade."
    else
        confirm "Run 'apt dist-upgrade' now to reach the latest 8.4?" "Y" \
            && DEBIAN_FRONTEND=noninteractive apt dist-upgrade -y | tee -a "$LOG_FILE" \
            || warn "Skipped — you MUST be on >= 8.4.1 before proceeding."
    fi

    # Verify version is at least 8.4.1
    local ver
    ver="$(pveversion | sed -n 's/.*pve-manager\/\([0-9.]*\).*/\1/p' | head -n1)"
    info "pve-manager version: ${ver:-unknown}"
    if [[ -n "$ver" ]]; then
        # crude semver compare against 8.4.1
        if ! printf '%s\n8.4.1\n' "$ver" | sort -V | tail -n1 | grep -qx "$ver"; then
            die "pve-manager $ver is older than required 8.4.1. Fix repos/upgrade first."
        fi
    fi

    # Ceph reminder.
    if command -v ceph >/dev/null 2>&1; then
        local ceph_ver
        ceph_ver="$(ceph --version 2>/dev/null | awk '{print $3}' || true)"
        info "Ceph detected: version ${ceph_ver:-unknown}"
        warn "Hyper-converged Ceph MUST be on Squid (19.x) BEFORE this upgrade."
        if [[ -n "$ceph_ver" && ! "$ceph_ver" =~ ^19\. ]]; then
            die "Ceph $ceph_ver is not Squid (19.x). Upgrade Ceph first, then re-run."
        fi
    fi

    info "Node is on the latest 8.4 line."
}

###############################################################################
# Phase 2 — Run the official pve8to9 checklist (full)
###############################################################################
run_checklist() {
    banner "Phase 2 — pve8to9 checklist (full)"

    if ! command -v pve8to9 >/dev/null 2>&1; then
        warn "'pve8to9' not found. It ships with recent 8.4 packages."
        warn "Make sure Phase 1 completed; then re-run."
        confirm "Continue without the checklist?" "N" || die "Stopped by user."
        return 0
    fi

    log "Running: pve8to9 --full"
    # Don't let a non-zero exit (warnings) kill the script.
    set +e
    pve8to9 --full 2>&1 | tee -a "$LOG_FILE"
    local rc=${PIPESTATUS[0]}
    set -e
    info "pve8to9 exited with status $rc (warnings are expected)."

    hr
    warn "Review the FAILURES and WARNINGS above. Common ones to handle now:"
    warn "  * LVM/LVM-thin guest volumes with autoactivation enabled"
    warn "    -> /usr/share/pve-manager/migrations/pve-lvm-disable-autoactivation"
    warn "  * systemd-boot meta-package suggested for removal"
    warn "  * proxmox-ve too old (means repos/upgrade not finished)"
    hr

    # Offer to run the LVM autoactivation migration if the script exists.
    local mig="/usr/share/pve-manager/migrations/pve-lvm-disable-autoactivation"
    if [[ -x "$mig" ]] && (( ! CHECK_ONLY )); then
        warn "An LVM autoactivation migration script is available."
        warn "Strongly recommended if you use SHARED LVM (iSCSI/FC); optional for local."
        if confirm "Run the LVM autoactivation migration now?" "N"; then
            "$mig" 2>&1 | tee -a "$LOG_FILE" || warn "Migration script reported an issue."
        fi
    fi

    if (( CHECK_ONLY )); then
        info "[--check] Done. No changes were made."
        exit 0
    fi

    confirm "Have you reviewed the checklist output and want to proceed?" "N" \
        || die "Resolve the reported issues, then re-run (you can use --resume)."
}

###############################################################################
# Phase 3 — Repository changes (Bookworm -> Trixie, PVE 8 -> 9)
###############################################################################

# Detect whether the enterprise or no-subscription PVE repo is in use.
detect_pve_repo_flavour() {
    local flavour="unknown"
    if grep -Rqs --include='*.list'   '^[[:space:]]*deb .*enterprise.proxmox.com/debian/pve' /etc/apt 2>/dev/null \
    || grep -Rqs --include='*.sources' 'enterprise.proxmox.com/debian/pve' /etc/apt 2>/dev/null; then
        flavour="enterprise"
    fi
    if grep -Rqs --include='*.list'   '^[[:space:]]*deb .*download.proxmox.com/debian/pve' /etc/apt 2>/dev/null \
    || grep -Rqs --include='*.sources' 'download.proxmox.com/debian/pve' /etc/apt 2>/dev/null; then
        # If both exist, prefer enterprise but note it.
        [[ "$flavour" == "enterprise" ]] && flavour="both" || flavour="no-subscription"
    fi
    echo "$flavour"
}

# Disable an old single-purpose .list file by renaming it to .bak (apt ignores it).
disable_list_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        mv -v "$f" "${f}.bak" | tee -a "$LOG_FILE"
        info "Disabled old repo file: $f (kept as ${f}.bak)"
    fi
}

update_repositories() {
    banner "Phase 3 — Update APT repositories to Trixie / PVE 9"

    # 3.0 Full backup of /etc/apt
    mkdir -p "$APT_BACKUP_DIR"
    cp -a /etc/apt/. "$APT_BACKUP_DIR/"
    info "Backed up /etc/apt to: $APT_BACKUP_DIR"

    # 3.1 Debian base repos: bookworm -> trixie (old-style and deb822 base files).
    log "Rewriting Debian base repositories bookworm -> trixie"
    if [[ -f /etc/apt/sources.list ]]; then
        sed -i.bak 's/bookworm/trixie/g' /etc/apt/sources.list
        info "Updated /etc/apt/sources.list (backup: .bak)"
    fi
    # Newer installs may ship Debian base as deb822 (debian.sources).
    if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
        sed -i.bak 's/bookworm/trixie/g' /etc/apt/sources.list.d/debian.sources
        info "Updated /etc/apt/sources.list.d/debian.sources (backup: .bak)"
    fi

    # 3.2 Choose / confirm the PVE repo flavour.
    local flavour
    flavour="$(detect_pve_repo_flavour)"
    info "Detected PVE repository flavour: $flavour"

    if [[ "$flavour" == "both" || "$flavour" == "unknown" ]]; then
        warn "Could not unambiguously detect your PVE repo type."
        echo "  1) enterprise       (needs a valid subscription)"
        echo "  2) no-subscription  (free, no support contract)"
        local choice
        read -r -p "${C_BLD}Select PVE repo to configure for v9 [1/2]: ${C_RST}" choice </dev/tty
        case "$choice" in
            1) flavour="enterprise" ;;
            2) flavour="no-subscription" ;;
            *) die "Invalid choice." ;;
        esac
    fi

    # 3.3 Write the new deb822 .sources file for PVE 9, then disable old .list.
    if [[ "$flavour" == "enterprise" ]]; then
        log "Configuring PVE 9 ENTERPRISE repository (deb822)"
        cat > /etc/apt/sources.list.d/pve-enterprise.sources <<'EOF'
Types: deb
URIs: https://enterprise.proxmox.com/debian/pve
Suites: trixie
Components: pve-enterprise
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        disable_list_file /etc/apt/sources.list.d/pve-enterprise.list
    else
        log "Configuring PVE 9 NO-SUBSCRIPTION repository (deb822)"
        cat > /etc/apt/sources.list.d/proxmox.sources <<'EOF'
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        # Old no-sub repo may live in a few possible files.
        disable_list_file /etc/apt/sources.list.d/pve-install-repo.list
        disable_list_file /etc/apt/sources.list.d/pve-no-subscription.list
        # Also comment any no-sub line that ended up in sources.list itself.
        if grep -q 'download.proxmox.com/debian/pve' /etc/apt/sources.list 2>/dev/null; then
            sed -i '/download.proxmox.com\/debian\/pve/s/^/#/' /etc/apt/sources.list
            warn "Commented an old PVE no-sub line found in /etc/apt/sources.list"
        fi
    fi

    # 3.4 Ceph repositories (only if Ceph is present).
    if command -v ceph >/dev/null 2>&1 || [[ -f /etc/ceph/ceph.conf ]]; then
        banner "Phase 3b — Ceph repository (Squid, Trixie)"
        warn "Hyper-converged Ceph must already be on Squid (19.x)."
        local ceph_flavour="no-subscription"
        if confirm "Use the Ceph ENTERPRISE repo (needs subscription)?" "N"; then
            ceph_flavour="enterprise"
        fi
        if [[ "$ceph_flavour" == "enterprise" ]]; then
            cat > /etc/apt/sources.list.d/ceph.sources <<'EOF'
Types: deb
URIs: https://enterprise.proxmox.com/debian/ceph-squid
Suites: trixie
Components: enterprise
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        else
            cat > /etc/apt/sources.list.d/ceph.sources <<'EOF'
Types: deb
URIs: http://download.proxmox.com/debian/ceph-squid
Suites: trixie
Components: no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        fi
        disable_list_file /etc/apt/sources.list.d/ceph.list
        info "Ceph repo set to ${ceph_flavour} (squid/trixie)."
    else
        info "No Ceph detected — skipping Ceph repository step."
    fi

    # 3.5 Warn about leftover bookworm / backports entries.
    log "Scanning for leftover 'bookworm' or 'backports' entries..."
    local leftovers
    leftovers="$(grep -RIl --include='*.list' --include='*.sources' \
        -e 'bookworm' -e 'backports' /etc/apt 2>/dev/null \
        | grep -v '\.bak$' || true)"
    if [[ -n "$leftovers" ]]; then
        warn "These files still mention bookworm/backports — review them manually:"
        echo "$leftovers" | tee -a "$LOG_FILE"
        warn "Comment out (prefix with #) any bookworm-only or backports lines."
        pause_continue
    else
        info "No leftover bookworm/backports entries found."
    fi

    # 3.6 Refresh the index and show the resulting policy.
    log "Running: apt update"
    apt update 2>&1 | tee -a "$LOG_FILE" || warn "apt update reported issues — review above."
    log "Running: apt policy  (verify only trixie/PVE9 repos are active)"
    apt policy 2>&1 | tee -a "$LOG_FILE" || true

    hr
    warn "VERIFY the 'apt update' / 'apt policy' output above:"
    warn "  * no errors, no 401/403, no missing Release files"
    warn "  * only Trixie + PVE 9 repos listed"
    hr
    confirm "Do the repositories look correct?" "N" \
        || die "Fix repos (originals are in $APT_BACKUP_DIR), then --resume."
}

###############################################################################
# Phase 4 — Quiet the audit-socket noise (optional but recommended)
###############################################################################
quiet_audit_socket() {
    banner "Phase 4 — Optional: silence audit-log spam during upgrade"
    if systemctl is-enabled systemd-journald-audit.socket >/dev/null 2>&1; then
        if confirm "Disable systemd-journald-audit.socket to avoid log spam?" "Y"; then
            systemctl disable --now systemd-journald-audit.socket 2>&1 | tee -a "$LOG_FILE" || true
            info "Audit socket disabled (it stays disabled by default on Trixie)."
        fi
    else
        info "systemd-journald-audit.socket already not enabled — nothing to do."
    fi
}

###############################################################################
# Phase 5 — The big one: dist-upgrade to Trixie / PVE 9  (INTERACTIVE)
###############################################################################
do_dist_upgrade() {
    banner "Phase 5 — apt dist-upgrade to Debian Trixie / Proxmox VE 9"

    hr
    warn "This step is INTERACTIVE. You will be asked about config files."
    warn "Recommended answers from the official wiki:"
    warn "  /etc/issue            -> keep yours (No)         [cosmetic]"
    warn "  /etc/lvm/lvm.conf     -> package maintainer's (Yes) if unmodified"
    warn "  /etc/ssh/sshd_config  -> maintainer's (Yes) if unmodified"
    warn "  /etc/default/grub     -> keep yours (No) if unsure"
    warn "  /etc/chrony/chrony.conf -> maintainer's (Yes) if unmodified"
    warn "For 'restart services without asking?' the default is fine (reboot follows)."
    warn "apt-listchanges: press 'q' to exit the pager."
    hr

    confirm "Start the dist-upgrade now?" "N" || die "Stopped before dist-upgrade."

    # Run it FULLY interactively (do NOT force noninteractive here — the
    # config-file prompts genuinely need your judgement).
    log "Running: apt dist-upgrade  (interactive)"
    set +e
    apt dist-upgrade 2>&1 | tee -a "$LOG_FILE"
    local rc=${PIPESTATUS[0]}
    set -e

    if (( rc != 0 )); then
        err "dist-upgrade exited with status $rc."
        warn "If it was a partial/network failure, you can try:  apt -f install"
        warn "Then re-run this script with --resume."
        die "dist-upgrade did not complete cleanly."
    fi
    info "dist-upgrade completed."

    # Post-upgrade fix: GRUB on LVM root in UEFI mode needs grub-efi-amd64.
    if [[ -d /sys/firmware/efi ]]; then
        log "UEFI system detected — ensuring grub-efi-amd64 (LVM-root boot fix)"
        if confirm "Install/refresh grub-efi-amd64 (recommended for LVM root on UEFI)?" "Y"; then
            apt install -y grub-efi-amd64 2>&1 | tee -a "$LOG_FILE" || \
                warn "grub-efi-amd64 install reported an issue — review if you boot from LVM."
        fi
    fi
}

###############################################################################
# Phase 6 — Re-check, then reboot into the new kernel
###############################################################################
recheck_and_reboot() {
    banner "Phase 6 — Re-check and reboot into the PVE 9 kernel"

    if command -v pve8to9 >/dev/null 2>&1; then
        log "Running: pve8to9 --full  (post-upgrade)"
        set +e
        pve8to9 --full 2>&1 | tee -a "$LOG_FILE"
        set -e
    fi

    info "Upgrade phase complete. New version:"
    pveversion | head -n1 | tee -a "$LOG_FILE" || true

    hr
    warn "A reboot is REQUIRED to load the new Proxmox VE 9 kernel,"
    warn "even if you were already running a 6.14 kernel before."
    warn "After reboot: hard-refresh the Web UI (Ctrl+Shift+R)."
    warn "In a cluster: verify this node is healthy BEFORE upgrading the next one."
    hr

    if confirm "Reboot now?" "N"; then
        info "Rebooting... (log saved at $LOG_FILE)"
        sync
        systemctl reboot
    else
        warn "Reboot skipped. Remember to 'systemctl reboot' yourself soon."
    fi
}

###############################################################################
# Main
###############################################################################
main() {
    : >>"$LOG_FILE" || true
    banner "Proxmox VE 8 -> 9 guided upgrade   ($SCRIPT_NAME)"
    info "Log file: $LOG_FILE"
    (( RESUME ))     && info "Resume mode: completed phases will be skipped."
    (( CHECK_ONLY )) && info "Check-only mode: no changes will be made."
    echo

    run_phase preflight      preflight
    run_phase update8        update_to_latest_8
    run_phase checklist      run_checklist          # exits here if --check
    run_phase repos          update_repositories
    run_phase audit          quiet_audit_socket
    run_phase distupgrade    do_dist_upgrade
    run_phase reboot         recheck_and_reboot

    banner "All phases finished."
    info "If you did not reboot, do so to boot the new kernel."
    info "Repo backups: $APT_BACKUP_DIR    Log: $LOG_FILE"
}

main "$@"
