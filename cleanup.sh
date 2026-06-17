#!/usr/bin/env bash
#
# pve-cleanup-backup.sh
# ---------------------
# Safely reclaim storage by pruning Proxmox VE backups produced by
# pve-backup.sh (or plain vzdump), plus the pve-config-*.tar.gz bundles.
#
# SAFETY MODEL (read this):
#   * DRY-RUN BY DEFAULT. Nothing is deleted until you pass --apply.
#   * A retention policy is REQUIRED (--older-than / --keep-last / --free-up).
#     With no policy the script refuses to run, so it can never "delete all".
#   * The MOST RECENT backup of every guest (and the newest config bundle) is
#     always kept, unless you explicitly pass --allow-last.
#   * It only ever touches the backup directory you point it at (default
#     /var/lib/vz/backups with its dump/ and config/ subdirs), and refuses
#     obviously dangerous roots like "/".
#   * Each archive is removed together with its sidecars (.log, .notes) and
#     its line in SHA256SUMS, so the directory stays self-consistent.
#
# Retention policies (combine as you like):
#   --older-than DAYS   prune backups older than DAYS days
#   --keep-last N       keep the N newest backups PER GUEST, prune older ones
#   --free-up SIZE      keep pruning oldest-first until SIZE is free on the FS
#                       (e.g. 50G, 500M). Runs after the rules above.
#
# Usage:
#   ./pve-cleanup-backup.sh --older-than 30                 # preview only
#   ./pve-cleanup-backup.sh --keep-last 3 --apply           # keep 3 per guest
#   ./pve-cleanup-backup.sh --older-than 30 --keep-last 2 --apply
#   ./pve-cleanup-backup.sh --free-up 50G --apply           # free until 50G free
#   ./pve-cleanup-backup.sh --guest "100 101" --keep-last 1 --apply
#   ./pve-cleanup-backup.sh --dir /mnt/backup --older-than 14 --apply
#   ./pve-cleanup-backup.sh --storage mystore --keep-last 5 --apply
#   ./pve-cleanup-backup.sh --keep-last 3 --apply --yes      # no prompt (cron)
#
set -Eeuo pipefail

###############################################################################
# Defaults
###############################################################################
SCAN_DIR="/var/lib/vz/backups"
STORAGE=""
OLDER_THAN=""        # days
KEEP_LAST=""         # per guest
FREE_UP=""           # human size string
GUEST_FILTER=""      # space-separated VMIDs to restrict to
INCLUDE_GUESTS=1
INCLUDE_CONFIG=1
ALLOW_LAST=0
APPLY=0
ASSUME_YES=0
QUIET=0

NOW_EPOCH="$(date +%s)"
LOG_FILE=""

###############################################################################
# Output helpers
###############################################################################
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi
_log()  { [[ -n "$LOG_FILE" ]] && echo "$(date '+%F %T') $*" >>"$LOG_FILE" || true; }
say()   { (( QUIET )) || echo "$*"; _log "$*"; }
info()  { (( QUIET )) || echo "${C_BLU}[*]${C_RST} $*"; _log "$*"; }
warn()  { echo "${C_YEL}[WARN]${C_RST} $*" >&2; _log "WARN: $*"; }
err()   { echo "${C_RED}[FAIL]${C_RST} $*" >&2; _log "FAIL: $*"; }
hr()    { (( QUIET )) || echo "${C_BLD}--------------------------------------------------------------------${C_RST}"; }
banner(){ hr; (( QUIET )) || echo "${C_BLD}  $*${C_RST}"; hr; }
die()   { err "$*"; exit 2; }
trap 'err "Unexpected error on line $LINENO."; exit 1' ERR

# bytes -> human
human() {
    local b="${1:-0}"
    awk -v b="$b" 'BEGIN{
        split("B KB MB GB TB PB",u," "); i=1;
        while (b>=1024 && i<6){ b/=1024; i++ }
        printf (i==1 ? "%d %s" : "%.1f %s"), b, u[i]
    }'
}

# human size -> bytes (accepts K/M/G/T suffix, default bytes)
to_bytes() {
    local s="${1^^}" num unit
    num="${s%[KMGT]}"; unit="${s:${#num}}"
    case "$unit" in
        K) echo "$(( ${num%.*} * 1024 ))" ;;
        M) echo "$(( ${num%.*} * 1024 * 1024 ))" ;;
        G) echo "$(( ${num%.*} * 1024 * 1024 * 1024 ))" ;;
        T) echo "$(( ${num%.*} * 1024 * 1024 * 1024 * 1024 ))" ;;
        *) echo "${num%.*}" ;;
    esac
}

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)         SCAN_DIR="${2:?}"; shift 2 ;;
        --storage)     STORAGE="${2:?}"; shift 2 ;;
        --older-than)  OLDER_THAN="${2:?}"; shift 2 ;;
        --keep-last)   KEEP_LAST="${2:?}"; shift 2 ;;
        --free-up)     FREE_UP="${2:?}"; shift 2 ;;
        --guest)       GUEST_FILTER="${2:?}"; shift 2 ;;
        --guests-only) INCLUDE_CONFIG=0; shift ;;
        --config-only) INCLUDE_GUESTS=0; shift ;;
        --allow-last)  ALLOW_LAST=1; shift ;;
        --apply)       APPLY=1; shift ;;
        --yes|-y)      ASSUME_YES=1; shift ;;
        --quiet)       QUIET=1; shift ;;
        -h|--help)     grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'; exit 0 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

# Validate numeric inputs.
[[ -z "$OLDER_THAN" || "$OLDER_THAN" =~ ^[0-9]+$ ]] || die "--older-than must be an integer (days)."
[[ -z "$KEEP_LAST"  || "$KEEP_LAST"  =~ ^[0-9]+$ ]] || die "--keep-last must be an integer."
[[ -z "$FREE_UP"    || "$FREE_UP" =~ ^[0-9]+([KkMmGgTt])?$ ]] || die "--free-up must look like 50G / 500M / 10240."

# A policy is mandatory — never allow an unbounded "delete everything".
if [[ -z "$OLDER_THAN" && -z "$KEEP_LAST" && -z "$FREE_UP" ]]; then
    die "Refusing to run without a retention policy. Specify at least one of
       --older-than DAYS, --keep-last N, or --free-up SIZE.  (try --help)"
fi

###############################################################################
# Resolve a dir-type PVE storage to a filesystem path (refuse PBS)
###############################################################################
resolve_storage_dir() {
    local name="$1" type path
    [[ -f /etc/pve/storage.cfg ]] || die "storage.cfg not found; cannot resolve --storage."
    type="$(awk -v s="$name" '$1 ~ /:$/ && $2==s {print substr($1,1,length($1)-1)}' /etc/pve/storage.cfg | head -n1)"
    path="$(grep -A20 -E "^[a-z]+: ${name}\$" /etc/pve/storage.cfg | awk '/^[[:space:]]*path /{print $2; exit}' || true)"
    if [[ "$type" == "pbs" ]]; then
        die "Storage '$name' is a Proxmox Backup Server. Prune it via PBS instead
       (Datastore -> Prune & GC jobs, or 'proxmox-backup-client prune')."
    fi
    [[ -n "$path" ]] || die "Could not determine a local path for storage '$name' (type='${type:-?}'). Use --dir."
    echo "$path"
}

###############################################################################
# Map an archive to its sidecar files (.log / .notes)
###############################################################################
sidecars_for() {
    local f="$1" stem="$1" ext
    for ext in .zst .zstd .gz .lzo; do stem="${stem%$ext}"; done
    stem="${stem%.tar}"; stem="${stem%.vma}"
    # vzdump writes <stem>.log and (optionally) <archive>.notes / <stem>.notes
    for s in "${stem}.log" "${f}.notes" "${stem}.notes"; do
        [[ -e "$s" ]] && echo "$s"
    done
}

# Parse "type-vmid" group and a sortable timestamp key from a vzdump filename.
group_of()  { basename "$1" | sed -nE 's/^vzdump-(lxc|qemu)-([0-9]+)-.*/\1-\2/p'; }
vmid_of()   { basename "$1" | sed -nE 's/^vzdump-(lxc|qemu)-([0-9]+)-.*/\2/p'; }
tskey_of()  {
    local k; k="$(basename "$1" | sed -nE 's/.*-([0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}).*/\1/p')"
    if [[ -n "$k" ]]; then echo "$k"; else printf 'mtime_%s' "$(stat -c %Y "$1" 2>/dev/null || echo 0)"; fi
}

###############################################################################
# Collect candidate archives into parallel arrays
###############################################################################
declare -a A_PATH A_GROUP A_TSKEY A_AGE A_SIZE A_KIND
collect() {
    local d="$1" f
    [[ -d "$d" ]] || return 0

    if (( INCLUDE_GUESTS )); then
        while IFS= read -r -d '' f; do
            local grp; grp="$(group_of "$f")"
            # Apply guest filter early.
            if [[ -n "$GUEST_FILTER" ]]; then
                local vmid; vmid="$(vmid_of "$f")"
                [[ " $GUEST_FILTER " == *" $vmid "* ]] || continue
            fi
            A_PATH+=("$f")
            A_GROUP+=("${grp:-unknown}")
            A_TSKEY+=("$(tskey_of "$f")")
            A_AGE+=("$(( NOW_EPOCH - $(stat -c %Y "$f" 2>/dev/null || echo "$NOW_EPOCH") ))")
            A_SIZE+=("$(stat -c %s "$f" 2>/dev/null || echo 0)")
            A_KIND+=("guest")
        done < <(find "$d" -maxdepth 1 -type f \
                    \( -name 'vzdump-*.tar*' -o -name 'vzdump-*.vma*' \) \
                    ! -name '*.log' ! -name '*.notes' ! -name '*.tmp' ! -name '*.dat' \
                    -print0 2>/dev/null)
    fi

    if (( INCLUDE_CONFIG )) && [[ -z "$GUEST_FILTER" ]]; then
        while IFS= read -r -d '' f; do
            A_PATH+=("$f")
            A_GROUP+=("config")
            A_TSKEY+=("$(tskey_of "$f")")
            A_AGE+=("$(( NOW_EPOCH - $(stat -c %Y "$f" 2>/dev/null || echo "$NOW_EPOCH") ))")
            A_SIZE+=("$(stat -c %s "$f" 2>/dev/null || echo 0)")
            A_KIND+=("config")
        done < <(find "$d" -maxdepth 1 -type f -name 'pve-config-*.tar.gz' -print0 2>/dev/null)
    fi
    return 0
}

# Is record i the newest in its group? (protects the last copy)
is_newest_in_group() {
    local i="$1" g="${A_GROUP[$i]}" ts="${A_TSKEY[$i]}" j
    for j in "${!A_PATH[@]}"; do
        [[ "${A_GROUP[$j]}" == "$g" ]] || continue
        [[ "${A_TSKEY[$j]}" > "$ts" ]] && return 1
    done
    return 0
}

# How many backups in this group are NEWER than record i?
newer_count_in_group() {
    local i="$1" g="${A_GROUP[$i]}" ts="${A_TSKEY[$i]}" j n=0
    for j in "${!A_PATH[@]}"; do
        [[ "${A_GROUP[$j]}" == "$g" ]] || continue
        [[ "${A_TSKEY[$j]}" > "$ts" ]] && n=$((n+1))
    done
    echo "$n"
}

###############################################################################
# Deletion bookkeeping
###############################################################################
declare -a DEL_INDEX=()
declare -A IS_MARKED=()
mark_delete() { local i="$1"; [[ -n "${IS_MARKED[$i]:-}" ]] && return 0; IS_MARKED[$i]=1; DEL_INDEX+=("$i"); }

###############################################################################
# Apply rule-based retention (older-than / keep-last)
###############################################################################
apply_rules() {
    local i
    for i in "${!A_PATH[@]}"; do
        # Last-copy guard.
        if (( ! ALLOW_LAST )) && is_newest_in_group "$i"; then
            continue
        fi

        local matches=0 considered=0

        if [[ -n "$OLDER_THAN" ]]; then
            considered=1
            (( A_AGE[i] > OLDER_THAN * 86400 )) && matches=1 || matches=0
        fi

        if [[ -n "$KEEP_LAST" ]]; then
            # keep-last only applies to guests; config has no per-guest series.
            if [[ "${A_KIND[$i]}" == "guest" ]]; then
                considered=1
                local newer; newer="$(newer_count_in_group "$i")"
                if (( newer >= KEEP_LAST )); then
                    # beyond the keep window. If older-than also set, both must hold.
                    if [[ -n "$OLDER_THAN" ]]; then
                        (( A_AGE[i] > OLDER_THAN * 86400 )) && matches=1 || matches=0
                    else
                        matches=1
                    fi
                else
                    matches=0
                fi
            fi
        fi

        (( considered && matches )) && mark_delete "$i"
    done
    return 0
}

###############################################################################
# Free-up pass: delete oldest-first until target free space reached
###############################################################################
freeup_pass() {
    [[ -n "$FREE_UP" ]] || return 0
    local target_bytes; target_bytes="$(to_bytes "$FREE_UP")"
    local fs_free; fs_free="$(df -PB1 "$RESOLVED_DIR" | awk 'NR==2{print $4}')"

    # Bytes already scheduled to be freed by the rule pass.
    local pending=0 i
    for i in "${DEL_INDEX[@]:-}"; do [[ -n "${i:-}" ]] && pending=$(( pending + A_SIZE[i] )); done

    local projected=$(( fs_free + pending ))
    if (( projected >= target_bytes )); then
        info "Free-up target $(human "$target_bytes") already met (projected free: $(human "$projected"))."
        return 0
    fi
    local need=$(( target_bytes - projected ))
    info "Free-up: need $(human "$need") more; selecting oldest remaining backups."

    # Build index list of not-yet-marked, deletable records, oldest first.
    local -a order=()
    for i in "${!A_PATH[@]}"; do
        [[ -n "${IS_MARKED[$i]:-}" ]] && continue
        (( ! ALLOW_LAST )) && is_newest_in_group "$i" && continue
        order+=("$i")
    done
    # Sort by tskey ascending (oldest first).
    mapfile -t order < <(
        for i in "${order[@]:-}"; do [[ -n "${i:-}" ]] && printf '%s\t%s\n' "${A_TSKEY[$i]}" "$i"; done \
        | sort | awk -F'\t' '{print $2}'
    )

    for i in "${order[@]:-}"; do
        [[ -n "${i:-}" ]] || continue
        (( need <= 0 )) && break
        mark_delete "$i"
        need=$(( need - A_SIZE[i] ))
    done
    (( need > 0 )) && warn "Could not reach the free-up target without deleting last-copy backups."
    return 0
}

###############################################################################
# Remove deleted basenames from a directory's SHA256SUMS (no rehash needed)
###############################################################################
prune_sums() {
    local dir="$1"; shift
    local sums="$dir/SHA256SUMS"
    [[ -f "$sums" ]] || return 0
    local tmp; tmp="$(mktemp)"
    printf '%s\n' "$@" >"$tmp.names"
    awk 'NR==FNR{del[$0]=1; next} !($2 in del)' "$tmp.names" "$sums" >"$tmp" || true
    mv "$tmp" "$sums"
    rm -f "$tmp.names"
}

###############################################################################
# Main
###############################################################################
main() {
    banner "Proxmox VE backup cleanup"

    RESOLVED_DIR="$SCAN_DIR"
    [[ -n "$STORAGE" ]] && RESOLVED_DIR="$(resolve_storage_dir "$STORAGE")"
    RESOLVED_DIR="$(realpath -m "$RESOLVED_DIR")"

    # Hard safety guards on the target directory.
    [[ -d "$RESOLVED_DIR" ]] || die "Directory not found: $RESOLVED_DIR"
    case "$RESOLVED_DIR" in
        /|/etc|/root|/home|/boot|/usr|/var|/bin|/sbin|/lib|/mnt|/dev|/proc|/sys)
            die "Refusing to operate on a system directory: $RESOLVED_DIR" ;;
    esac

    LOG_FILE="${RESOLVED_DIR%/}/pve-cleanup-$(date +%Y%m%d-%H%M%S).log"
    : >"$LOG_FILE" 2>/dev/null || LOG_FILE=""

    info "Target dir : $RESOLVED_DIR"
    info "Policy     : ${OLDER_THAN:+older-than=${OLDER_THAN}d } ${KEEP_LAST:+keep-last=${KEEP_LAST} } ${FREE_UP:+free-up=${FREE_UP}}"
    info "Scope      : ${GUEST_FILTER:+guests=[$GUEST_FILTER] }$([[ $INCLUDE_GUESTS == 1 ]] && echo guests )$([[ $INCLUDE_CONFIG == 1 ]] && echo config)"
    (( ALLOW_LAST )) && warn "--allow-last: the most-recent backup of a guest may be deleted!"
    (( APPLY )) || warn "DRY-RUN: nothing will be deleted. Re-run with --apply to act."
    echo

    # Gather from the dir itself plus dump/ and config/ subdirs.
    collect "$RESOLVED_DIR"
    collect "$RESOLVED_DIR/dump"
    collect "$RESOLVED_DIR/config"

    if (( ${#A_PATH[@]} == 0 )); then
        info "No matching backups found under $RESOLVED_DIR. Nothing to do."
        exit 0
    fi
    info "Found ${#A_PATH[@]} backup archive(s)."

    apply_rules
    freeup_pass

    if (( ${#DEL_INDEX[@]} == 0 )); then
        say "${C_GRN}Nothing matches the retention policy — no backups to prune.${C_RST}"
        exit 0
    fi

    # Report the deletion set.
    hr
    say "${C_BLD}The following backups would be pruned:${C_RST}"
    local total=0 i
    # Sort the deletion list by path for readable output.
    mapfile -t SORTED < <(for i in "${DEL_INDEX[@]}"; do printf '%s\n' "$i"; done | sort -n -u)
    for i in "${SORTED[@]}"; do
        printf '  %-10s %10s  %s\n' "${A_KIND[$i]}" "$(human "${A_SIZE[$i]}")" "${A_PATH[$i]}" | tee -a "${LOG_FILE:-/dev/null}"
        total=$(( total + A_SIZE[i] ))
    done
    hr
    say "Archives to prune : ${#SORTED[@]}"
    say "Space to reclaim  : ${C_BLD}$(human "$total")${C_RST}"
    echo

    if (( ! APPLY )); then
        say "${C_YEL}DRY-RUN complete. No files were deleted.${C_RST}"
        say "Re-run the same command with ${C_BLD}--apply${C_RST} to delete the above."
        exit 0
    fi

    # Confirmation (unless --yes).
    if (( ! ASSUME_YES )); then
        local reply
        read -r -p "${C_BLD}Permanently delete these ${#SORTED[@]} backups ($(human "$total"))? [y/N] ${C_RST}" reply </dev/tty || true
        case "${reply:-N}" in [Yy]*) ;; *) die "Aborted by user. Nothing deleted."; esac
    fi

    # Delete, grouping removed basenames per directory to fix up SHA256SUMS.
    declare -A removed_in_dir=()
    local freed=0
    for i in "${SORTED[@]}"; do
        local f="${A_PATH[$i]}" dir base
        dir="$(dirname "$f")"; base="$(basename "$f")"
        # Remove archive + sidecars.
        local victims=("$f")
        while IFS= read -r sc; do [[ -n "$sc" ]] && victims+=("$sc"); done < <(sidecars_for "$f")
        local v
        for v in "${victims[@]}"; do
            if rm -f -- "$v"; then
                _log "deleted $v"
            else
                warn "Could not delete $v"
            fi
        done
        freed=$(( freed + A_SIZE[i] ))
        removed_in_dir["$dir"]+="$base"$'\n'
    done

    # Fix up SHA256SUMS in each affected directory.
    local d
    for d in "${!removed_in_dir[@]}"; do
        mapfile -t names < <(printf '%s' "${removed_in_dir[$d]}" | sed '/^$/d')
        prune_sums "$d" "${names[@]}"
    done

    echo
    banner "Cleanup complete"
    say "Deleted ${#SORTED[@]} backups, reclaimed ${C_BLD}$(human "$freed")${C_RST}."
    [[ -n "$LOG_FILE" ]] && say "Log: $LOG_FILE"
    say "Free space now on target FS: $(human "$(df -PB1 "$RESOLVED_DIR" | awk 'NR==2{print $4}')")"
}

main "$@"
