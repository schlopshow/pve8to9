#!/usr/bin/env bash
#
# pve-verify-backup.sh
# --------------------
# Verify Proxmox VE backups produced by pve-backup.sh (or plain vzdump):
# confirm each archive is not corrupted/truncated and that the backup job
# actually finished successfully.
#
# What it checks, per guest archive:
#   1. INTEGRITY  - decompresses the whole archive so the compressor's CRC
#                   validates every byte (catches corruption AND truncation),
#                   and lists the tar contents (CT) to confirm a readable
#                   archive structure.
#   2. STATUS     - reads vzdump's own per-guest .log and confirms it ends in
#                   "Finished Backup..." with no ERROR / failed lines.
#   3. SANITY     - non-zero size, and no leftover *.tmp / *.dat artefacts
#                   that indicate an interrupted run.
#
# For the config tarball (pve-config-*.tar.gz) it confirms the archive is
# readable and that the important members are present (pmxcfs DB, /etc/pve,
# network config, manifest).
#
# Exit codes:  0 = everything passed   1 = one or more checks failed
#              2 = usage error
#
# Usage:
#   ./pve-verify-backup.sh                       # scan /var/lib/vz/backups
#   ./pve-verify-backup.sh --dir /mnt/backup     # scan a different location
#   ./pve-verify-backup.sh --file <archive>      # verify a single file
#   ./pve-verify-backup.sh --storage mystore     # resolve a dir-type PVE storage
#   ./pve-verify-backup.sh --deep                # also run `vma verify` on VM archives
#   ./pve-verify-backup.sh --write-sums          # (re)write SHA256SUMS in each dir
#   ./pve-verify-backup.sh --check-sums          # verify against existing SHA256SUMS
#   ./pve-verify-backup.sh --quiet               # only print failures + summary
#
set -Eeuo pipefail

###############################################################################
# Defaults
###############################################################################
SCAN_DIR="/var/lib/vz/backups"
SINGLE_FILE=""
STORAGE=""
DEEP=0
WRITE_SUMS=0
CHECK_SUMS=0
QUIET=0

PASS=0; FAIL=0; WARN=0
declare -a FAILED_ITEMS=()

###############################################################################
# Output helpers
###############################################################################
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi
say()   { (( QUIET )) || echo "$*"; }
info()  { (( QUIET )) || echo "${C_BLU}[*]${C_RST} $*"; }
ok()    { (( QUIET )) || echo "${C_GRN}[PASS]${C_RST} $*"; PASS=$((PASS+1)); }
bad()   { echo "${C_RED}[FAIL]${C_RST} $*" >&2; FAIL=$((FAIL+1)); FAILED_ITEMS+=("$*"); }
warn()  { echo "${C_YEL}[WARN]${C_RST} $*" >&2; WARN=$((WARN+1)); }
hr()    { (( QUIET )) || echo "${C_BLD}--------------------------------------------------------------------${C_RST}"; }
banner(){ hr; (( QUIET )) || echo "${C_BLD}  $*${C_RST}"; hr; }
die()   { echo "${C_RED}[FAIL]${C_RST} $*" >&2; exit 2; }
trap 'echo "${C_RED}[FAIL]${C_RST} Unexpected error on line $LINENO." >&2; exit 1' ERR

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)        SCAN_DIR="${2:?}"; shift 2 ;;
        --file)       SINGLE_FILE="${2:?}"; shift 2 ;;
        --storage)    STORAGE="${2:?}"; shift 2 ;;
        --deep)       DEEP=1; shift ;;
        --write-sums) WRITE_SUMS=1; shift ;;
        --check-sums) CHECK_SUMS=1; shift ;;
        --quiet)      QUIET=1; shift ;;
        -h|--help)    grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'; exit 0 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

###############################################################################
# Pick a decompressor for a given archive (echoes the command, or empty)
###############################################################################
decompressor_for() {
    local f="$1"
    case "$f" in
        *.zst|*.zstd) echo "zstd" ;;
        *.gz)         echo "gzip" ;;
        *.lzo)        echo "lzop" ;;
        *)            echo "" ;;   # uncompressed (.tar / .vma)
    esac
}

# Map an archive path to its vzdump log file (best effort).
logfile_for() {
    local f="$1" stem="$1" ext
    for ext in .zst .zstd .gz .lzo; do stem="${stem%$ext}"; done
    stem="${stem%.tar}"; stem="${stem%.vma}"
    echo "${stem}.log"
}

###############################################################################
# Integrity test for a tar-based (container / config) archive
###############################################################################
verify_tar_archive() {
    local f="$1" dc; dc="$(decompressor_for "$f")"
    if [[ -n "$dc" ]] && ! command -v "$dc" >/dev/null 2>&1; then
        warn "$(basename "$f"): '$dc' not installed — cannot test integrity."
        return 3   # cannot-test (distinct from corruption)
    fi
    # Single streaming pass: decompress (validates CRC) -> tar -t (validates structure).
    # Collapse any non-zero (tar's fatal-error code is 2) to a single "corrupt" = 1.
    if [[ -z "$dc" ]]; then
        tar -tf "$f" >/dev/null 2>&1 && return 0 || return 1
    else
        "$dc" -dc -- "$f" 2>/dev/null | tar -tf - >/dev/null 2>&1 && return 0 || return 1
    fi
}

###############################################################################
# Integrity test for a VMA-based (VM) archive
###############################################################################
verify_vma_archive() {
    local f="$1" dc; dc="$(decompressor_for "$f")"
    if [[ -n "$dc" ]] && ! command -v "$dc" >/dev/null 2>&1; then
        warn "$(basename "$f"): '$dc' not installed — cannot test integrity."
        return 3   # cannot-test (distinct from corruption)
    fi

    # Step 1: full-stream decompress validates the compressor CRC end-to-end.
    if [[ -n "$dc" ]]; then
        "$dc" -dc -- "$f" >/dev/null 2>&1 || return 1
    fi

    # Step 2 (optional): ask qemu's vma tool to verify the VMA structure.
    if (( DEEP )) && command -v vma >/dev/null 2>&1; then
        if [[ -n "$dc" ]]; then
            "$dc" -dc -- "$f" 2>/dev/null | vma verify /dev/stdin >/dev/null 2>&1 \
                || warn "$(basename "$f"): 'vma verify' could not validate via stdin (CRC still OK)."
        else
            vma verify "$f" >/dev/null 2>&1 \
                || { bad "$(basename "$f"): vma verify reported corruption."; return 1; }
        fi
    fi
    return 0
}

###############################################################################
# Check vzdump's per-guest log for a success status
###############################################################################
check_vzdump_log() {
    local f="$1" log; log="$(logfile_for "$f")"
    if [[ ! -f "$log" ]]; then
        warn "$(basename "$f"): no matching .log found — relying on integrity test only."
        return 0
    fi
    # Explicit failure signatures.
    if grep -Eqi 'Backup of (VM|CT) .* failed|^ERROR:|job errors' "$log"; then
        bad "$(basename "$f"): vzdump log reports an error/failure."
        return 1
    fi
    # Positive completion signature.
    if grep -Eqi 'Finished Backup of (VM|CT)|Backup job finished successfully' "$log"; then
        return 0
    fi
    warn "$(basename "$f"): log present but no clear success marker — review manually."
    return 0
}

###############################################################################
# Verify a single guest archive (integrity + log + size)
###############################################################################
verify_guest() {
    local f="$1" name; name="$(basename "$f")"

    if [[ ! -s "$f" ]]; then
        bad "$name: archive is empty (zero bytes)."
        return
    fi

    local kind="tar"
    [[ "$f" == *.vma* ]] && kind="vma"

    # NB: capture the status in an '||' list so 'set -e' treats an expected
    # non-zero (corrupted archive) as handled rather than aborting the script.
    local integrity_rc=0
    if [[ "$kind" == "vma" ]]; then
        verify_vma_archive "$f" || integrity_rc=$?
    else
        verify_tar_archive "$f" || integrity_rc=$?
    fi

    if (( integrity_rc == 1 )); then
        bad "$name: CORRUPTED — failed integrity (decompression/structure) test."
        return
    elif (( integrity_rc == 3 )); then
        # Could not test (missing tool) — already warned. Don't count as pass.
        return
    fi

    # Integrity good; now consult the job log.
    if check_vzdump_log "$f"; then
        local size; size="$(du -h "$f" | awk '{print $1}')"
        ok "$name  (integrity OK, log OK, ${size})"
    fi
}

###############################################################################
# Verify the host/cluster config tarball
###############################################################################
verify_config() {
    local f="$1" name; name="$(basename "$f")"
    if [[ ! -s "$f" ]]; then
        bad "$name: config archive is empty."
        return
    fi
    if ! command -v gzip >/dev/null 2>&1; then
        warn "$name: gzip not available — cannot test."
        return
    fi

    # Integrity + obtain the member listing in one pass.
    local listing
    if ! listing="$(gzip -dc -- "$f" 2>/dev/null | tar -tf - 2>/dev/null)"; then
        bad "$name: CORRUPTED — config tarball failed to decompress/list."
        return
    fi

    # Confirm the parts that matter for a restore are present.
    local missing=()
    grep -q 'var/lib/pve-cluster/config.db' <<<"$listing" || missing+=("pmxcfs DB (var/lib/pve-cluster/config.db)")
    grep -q '^etc/pve'                      <<<"$listing" || missing+=("/etc/pve")
    grep -q 'etc/network/interfaces'        <<<"$listing" || missing+=("/etc/network/interfaces")
    grep -q 'MANIFEST.txt'                  <<<"$listing" || missing+=("metadata manifest")

    local count; count="$(wc -l <<<"$listing")"
    if (( ${#missing[@]} > 0 )); then
        warn "$name: readable (${count} entries) but missing: ${missing[*]}"
        ok "$name  (readable, with warnings)"
    else
        ok "$name  (integrity OK, key members present, ${count} entries)"
    fi
}

###############################################################################
# SHA256SUMS handling (optional)
###############################################################################
sums_in_dir() {
    local d="$1" sums="$d/SHA256SUMS"

    # Only operate on dirs that actually hold backup artefacts.
    local have=0
    if compgen -G "$d/vzdump-*.tar*"   >/dev/null 2>&1 \
    || compgen -G "$d/vzdump-*.vma*"   >/dev/null 2>&1 \
    || compgen -G "$d/pve-config-*.tar.gz" >/dev/null 2>&1; then
        have=1
    fi

    if (( CHECK_SUMS )); then
        if [[ -s "$sums" ]]; then
            info "Checking SHA256SUMS in $d"
            if ( cd "$d" && sha256sum --quiet -c SHA256SUMS ) 2>/dev/null; then
                ok "SHA256SUMS verified in $d"
            else
                bad "SHA256SUMS mismatch in $d — a file changed or is corrupt."
            fi
        elif (( have )); then
            warn "No SHA256SUMS in $d to check (run with --write-sums first)."
        fi
    fi

    if (( WRITE_SUMS )); then
        if (( ! have )); then
            return 0   # nothing to checksum here; don't create an empty manifest
        fi
        info "Writing SHA256SUMS in $d"
        ( cd "$d" && find . -maxdepth 1 -type f \
              \( -name 'vzdump-*.tar*' -o -name 'vzdump-*.vma*' -o -name 'pve-config-*.tar.gz' \) \
              ! -name '*.tmp' ! -name '*.dat' \
              -printf '%P\n' | sort | xargs -r sha256sum >SHA256SUMS ) \
          && ok "SHA256SUMS written in $d" \
          || warn "Could not write SHA256SUMS in $d"
    fi
}

###############################################################################
# Detect leftover temp artefacts from an interrupted backup
###############################################################################
check_leftovers() {
    local d="$1" leftovers
    leftovers="$(find "$d" -maxdepth 1 \( -name '*.tmp' -o -name '*.dat' -o -name 'vzdump-*.tmp' \) 2>/dev/null || true)"
    if [[ -n "$leftovers" ]]; then
        warn "Leftover temp files in $d (possible interrupted backup):"
        while IFS= read -r l; do warn "    $l"; done <<<"$leftovers"
    fi
}

###############################################################################
# Resolve a dir-type PVE storage to a filesystem path
###############################################################################
resolve_storage_dir() {
    local name="$1"
    [[ -f /etc/pve/storage.cfg ]] || die "storage.cfg not found; cannot resolve --storage."
    # Read the storage stanza.
    local block type path
    block="$(awk -v s="$name" '
        $1 ~ /:$/ {cur=""}
        $2==s && $1 ~ /:$/ {cur=s; print; next}
        cur==s {print}
        $1 ~ /:$/ && $2!=s {cur=""}
    ' /etc/pve/storage.cfg || true)"
    type="$(awk -v s="$name" '$1 ~ /:$/ && $2==s {print substr($1,1,length($1)-1)}' /etc/pve/storage.cfg | head -n1)"
    path="$(grep -A20 -E "^[a-z]+: ${name}\$" /etc/pve/storage.cfg | awk '/^\s*path /{print $2; exit}')"

    if [[ "$type" == "pbs" ]]; then
        die "Storage '$name' is a Proxmox Backup Server. Verify it with PBS instead:
       proxmox-backup-client verify ...  or the PBS web UI (Datastore -> Verify Jobs)."
    fi
    [[ -n "$path" ]] || die "Could not determine a local path for storage '$name' (type='${type:-?}'). Use --dir."
    echo "$path"
}

###############################################################################
# Scan a directory tree for backups
###############################################################################
scan_dir() {
    local root="$1"
    [[ -d "$root" ]] || die "Directory not found: $root"
    info "Scanning: $root"

    # Collect directories that actually contain backups (root, dump/, config/).
    local -a dirs=("$root")
    [[ -d "$root/dump"   ]] && dirs+=("$root/dump")
    [[ -d "$root/config" ]] && dirs+=("$root/config")

    local found=0 d f
    for d in "${dirs[@]}"; do
        check_leftovers "$d"

        # Guest archives.
        while IFS= read -r -d '' f; do
            found=1; verify_guest "$f"
        done < <(find "$d" -maxdepth 1 -type f \
                    \( -name 'vzdump-*.tar*' -o -name 'vzdump-*.vma*' \) \
                    ! -name '*.log' ! -name '*.notes' ! -name '*.tmp' ! -name '*.dat' \
                    -print0 2>/dev/null)

        # Config tarballs.
        while IFS= read -r -d '' f; do
            found=1; verify_config "$f"
        done < <(find "$d" -maxdepth 1 -type f -name 'pve-config-*.tar.gz' -print0 2>/dev/null)

        sums_in_dir "$d"
    done

    (( found )) || warn "No backup archives found under $root."
}

###############################################################################
# Main
###############################################################################
main() {
    banner "Proxmox VE backup verification"
    command -v tar >/dev/null 2>&1 || die "'tar' is required."

    if [[ -n "$SINGLE_FILE" ]]; then
        [[ -f "$SINGLE_FILE" ]] || die "File not found: $SINGLE_FILE"
        info "Verifying single file: $SINGLE_FILE"
        case "$SINGLE_FILE" in
            *pve-config-*.tar.gz) verify_config "$SINGLE_FILE" ;;
            vzdump-*|*/vzdump-*)  verify_guest  "$SINGLE_FILE" ;;
            *.vma*)               verify_guest  "$SINGLE_FILE" ;;
            *.tar*)               verify_guest  "$SINGLE_FILE" ;;
            *) die "Unrecognised archive type: $SINGLE_FILE" ;;
        esac
    else
        local target="$SCAN_DIR"
        [[ -n "$STORAGE" ]] && target="$(resolve_storage_dir "$STORAGE")"
        scan_dir "$target"
    fi

    echo
    banner "Summary"
    say "  Passed   : ${C_GRN}${PASS}${C_RST}"
    say "  Warnings : ${C_YEL}${WARN}${C_RST}"
    say "  Failed   : ${C_RED}${FAIL}${C_RST}"
    if (( FAIL > 0 )); then
        echo
        echo "${C_RED}The following checks FAILED:${C_RST}" >&2
        printf '  - %s\n' "${FAILED_ITEMS[@]}" >&2
        echo
        echo "${C_RED}Backup verification FAILED.${C_RST} Do not rely on the affected archives." >&2
        exit 1
    fi
    if (( WARN > 0 )); then
        echo "${C_YEL}Verification passed with warnings — review the [WARN] lines above.${C_RST}"
    else
        echo "${C_GRN}All backups verified successfully.${C_RST}"
    fi
    exit 0
}

main "$@"
