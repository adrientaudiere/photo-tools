#!/usr/bin/env bash
# photolib.sh — Photo library management orchestrator
#
# Usage:
#   photolib.sh [OPTIONS]
#
# Options:
#   --dry-run            Preview what would be processed, without writing
#   --limit N            Process only the first N new files (archives first)
#   --include-archives   Also process SRC_ARCHIVES as source
#   --init-manifest      Bootstrap manifest from existing destination files
#   --cleanup-dest       Normalize extensions in destination (one-time)
#   --reconvert          Reconvert DEST_LIGHT files using originals from sources
#   --finalize-sources   Archive source originals + delete them (after --reconvert)
#   --archive-orphans    Copy light versions with no original into DEST_ARCHIVE
#   --force FILE         Reprocess a specific source file
#   --no-delete          Keep source files after processing
#   --src DIR            Override SRC_TELEPHONE from conf
#   --src-archives DIR   Override SRC_ARCHIVES from conf
#   --dest DIR           Override DEST_LIGHT from conf
#   --dest-archive DIR   Override DEST_ARCHIVE from conf
#   -h, --help           Show this help
#
set -euo pipefail

# ── Load config and functions ────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/photolib.conf"
source "$SCRIPT_DIR/photolib_functions.sh"

# ── Parse arguments ──────────────────────────────────────────────────────────

DRY_RUN=false
LIMIT=0
INCLUDE_ARCHIVES=false
INIT_MANIFEST=false
CLEANUP_DEST=false
RECONVERT=false
FINALIZE_SOURCES=false
ARCHIVE_ORPHANS=false
FORCE_FILE=""
CLI_SRC_TELEPHONE=""
CLI_SRC_ARCHIVES=""
CLI_DEST_LIGHT=""
CLI_DEST_ARCHIVE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)          DRY_RUN=true; shift ;;
        --limit)
            [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || { echo "Error: --limit requires a positive integer" >&2; exit 1; }
            LIMIT="$2"; shift 2 ;;
        --include-archives) INCLUDE_ARCHIVES=true; shift ;;
        --init-manifest)    INIT_MANIFEST=true; shift ;;
        --cleanup-dest)     CLEANUP_DEST=true; shift ;;
        --reconvert)        RECONVERT=true; shift ;;
        --finalize-sources) FINALIZE_SOURCES=true; shift ;;
        --archive-orphans)  ARCHIVE_ORPHANS=true; shift ;;
        --no-delete)        DELETE_SOURCE=false; shift ;;
        --force)
            [[ $# -ge 2 ]] || { echo "Error: --force requires a file path" >&2; exit 1; }
            FORCE_FILE="$2"; shift 2 ;;
        --src)
            [[ $# -ge 2 ]] || { echo "Error: --src requires a directory path" >&2; exit 1; }
            CLI_SRC_TELEPHONE="$2"; shift 2 ;;
        --src-archives)
            [[ $# -ge 2 ]] || { echo "Error: --src-archives requires a directory path" >&2; exit 1; }
            CLI_SRC_ARCHIVES="$2"; shift 2 ;;
        --dest)
            [[ $# -ge 2 ]] || { echo "Error: --dest requires a directory path" >&2; exit 1; }
            CLI_DEST_LIGHT="$2"; shift 2 ;;
        --dest-archive)
            [[ $# -ge 2 ]] || { echo "Error: --dest-archive requires a directory path" >&2; exit 1; }
            CLI_DEST_ARCHIVE="$2"; shift 2 ;;
        -h|--help)
            head -27 "$0" | tail -21
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

# Apply CLI path overrides (take precedence over conf)
[[ -n "$CLI_SRC_TELEPHONE" ]]  && SRC_TELEPHONE="$CLI_SRC_TELEPHONE"
[[ -n "$CLI_SRC_ARCHIVES" ]]   && SRC_ARCHIVES="$CLI_SRC_ARCHIVES"
[[ -n "$CLI_DEST_LIGHT" ]]     && DEST_LIGHT="$CLI_DEST_LIGHT"
[[ -n "$CLI_DEST_ARCHIVE" ]]   && DEST_ARCHIVE="$CLI_DEST_ARCHIVE"

# ── Setup logging ────────────────────────────────────────────────────────────

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/photolib_$(date +%Y%m%d_%H%M%S).log"

log_info "photolib.sh started — DRY_RUN=$DRY_RUN LIMIT=$LIMIT INCLUDE_ARCHIVES=$INCLUDE_ARCHIVES DELETE_SOURCE=$DELETE_SOURCE"

# ── Prerequisites ────────────────────────────────────────────────────────────

if ! check_prerequisites; then
    exit 1
fi

# ── Special modes ────────────────────────────────────────────────────────────

if [[ "$INIT_MANIFEST" == true ]]; then
    init_manifest
    exit $?
fi

if [[ "$CLEANUP_DEST" == true ]]; then
    cleanup_dest
    exit $?
fi

if [[ "$RECONVERT" == true ]]; then
    reconvert_from_archive
    exit $?
fi

if [[ "$FINALIZE_SOURCES" == true ]]; then
    finalize_sources
    exit $?
fi

if [[ "$ARCHIVE_ORPHANS" == true ]]; then
    archive_orphans
    exit $?
fi

# ── Force mode ───────────────────────────────────────────────────────────────

if [[ -n "$FORCE_FILE" ]]; then
    if [[ ! -f "$FORCE_FILE" ]]; then
        log_err "File not found: $FORCE_FILE"
        exit 1
    fi
    if is_photo "$FORCE_FILE"; then
        process_photo "$FORCE_FILE"
    elif is_video "$FORCE_FILE"; then
        process_video "$FORCE_FILE"
    else
        log_err "Unsupported file type: $FORCE_FILE"
        exit 1
    fi
    exit $?
fi

# ── Build list of source files ───────────────────────────────────────────────

echo -n "Scanning source folders..."

all_files=()

# Archives first so --limit applies to archives before Telephone files
if [[ "$INCLUDE_ARCHIVES" == true ]]; then
    if [[ -d "$SRC_ARCHIVES" ]]; then
        while IFS= read -r f; do
            all_files+=("$f")
        done < <(fdfind -t f $FD_EXT . "$SRC_ARCHIVES" 2>/dev/null)
        log_info "Archives: ${#all_files[@]} files"
    else
        log_warn "Archives folder not found: $SRC_ARCHIVES"
    fi
fi

local_before=${#all_files[@]}
while IFS= read -r f; do
    all_files+=("$f")
done < <(fdfind -t f $FD_EXT . "$SRC_TELEPHONE" 2>/dev/null)
log_info "$(basename "$SRC_TELEPHONE"): $((${#all_files[@]} - local_before)) files — Total: ${#all_files[@]}"

# ── Load manifest ────────────────────────────────────────────────────────────

declare -A processed
PROCESSED_COUNT=0
if [[ -f "$MANIFEST" ]]; then
    while IFS= read -r line; do
        processed["$line"]=1
        PROCESSED_COUNT=$((PROCESSED_COUNT + 1))
    done < "$MANIFEST"
fi

# ── Count files that actually need processing ────────────────────────────────

COUNT_TOTAL=0
for f in "${all_files[@]}"; do
    [[ -z "${processed[$f]+x}" ]] && COUNT_TOTAL=$((COUNT_TOTAL + 1))
done

# Apply limit to reported total
if [[ $LIMIT -gt 0 && $COUNT_TOTAL -gt $LIMIT ]]; then
    COUNT_TOTAL=$LIMIT
fi

echo " ${#all_files[@]} found, $COUNT_TOTAL to process ($PROCESSED_COUNT already done)"
[[ "$DRY_RUN" == true ]] && echo "  (dry-run — no changes will be written)"
log_info "COUNT_TOTAL=$COUNT_TOTAL already_done=$PROCESSED_COUNT"

# ── Process files ────────────────────────────────────────────────────────────

COUNT_NEW=0
COUNT_SKIP=0
COUNT_ERR=0
COUNT_DEDUP=0
COUNT_DONE=0
prev_dedup=0

for src in "${all_files[@]}"; do
    # Skip if already processed
    if [[ -n "${processed[$src]+x}" ]]; then
        COUNT_SKIP=$((COUNT_SKIP + 1))
        continue
    fi

    # Validate source path
    if [[ "$src" != "$SRC_TELEPHONE"/* && "$src" != "$SRC_ARCHIVES"/* ]]; then
        log_warn "Skipping unexpected path: $src"
        continue
    fi

    # Skip .db files
    if [[ "$src" == *.db ]]; then
        continue
    fi

    # Check limit
    if [[ $LIMIT -gt 0 && $COUNT_NEW -ge $LIMIT ]]; then
        log_info "Limit of $LIMIT files reached, stopping"
        break
    fi

    prev_dedup=$COUNT_DEDUP
    if is_photo "$src"; then
        if process_photo "$src"; then
            if [[ $COUNT_DEDUP -eq $prev_dedup ]]; then
                COUNT_NEW=$((COUNT_NEW + 1))
            fi
        else
            COUNT_ERR=$((COUNT_ERR + 1))
        fi
    elif is_video "$src"; then
        if process_video "$src"; then
            if [[ $COUNT_DEDUP -eq $prev_dedup ]]; then
                COUNT_NEW=$((COUNT_NEW + 1))
            fi
        else
            COUNT_ERR=$((COUNT_ERR + 1))
        fi
    elif is_gif "$src"; then
        if process_gif "$src"; then
            if [[ $COUNT_DEDUP -eq $prev_dedup ]]; then
                COUNT_NEW=$((COUNT_NEW + 1))
            fi
        else
            COUNT_ERR=$((COUNT_ERR + 1))
        fi
    else
        log_warn "Unknown type, skipping: $src"
    fi

    COUNT_DONE=$((COUNT_DONE + 1))
    progress_update "$COUNT_DONE" "$COUNT_TOTAL" "$COUNT_NEW" "$COUNT_DEDUP" "$COUNT_ERR" "$src"
done

# ── Summary ──────────────────────────────────────────────────────────────────

log_summary "$COUNT_NEW" "$COUNT_SKIP" "$COUNT_ERR" "$COUNT_DEDUP"
echo "  Log: $LOG_FILE"
