#!/usr/bin/env bash
# import_missing.sh — One-shot: import archive photos not covered by the light library.
#
# Workflow:
#   1. Find archive files with no name match in light library
#   2. Filter out photos visually close to an existing light photo (dHash)
#   3. Convert remaining files to light versions (same settings as photolib.sh)
#
# Usage:
#   import_missing.sh [--dry-run] [--threshold N] [--limit N] [--jobs N]
#
# Options:
#   --dry-run       Preview only, no files written
#   --threshold N   Max Hamming distance (0-64) to consider "close" (default: 8)
#   --limit N       Import at most N files
#   --jobs N        Parallel workers for hash computation (default: 4)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/photolib.conf"
source "$SCRIPT_DIR/photolib_functions.sh"

# ── Defaults ──────────────────────────────────────────────────────────────────

DRY_RUN=false
THRESHOLD=8
LIMIT=0
JOBS=4

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)    DRY_RUN=true; shift ;;
        --threshold)  THRESHOLD="$2"; shift 2 ;;
        --limit)      LIMIT="$2"; shift 2 ;;
        --jobs)       JOBS="$2"; shift 2 ;;
        -h|--help)    sed -n '2,12p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *)            echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

# Variables required by process_photo/video/gif
COUNT_DEDUP=0
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/import_missing_$(date +%Y%m%d_%H%M%S).log"

HASH_CACHE="$SCRIPT_DIR/.hash_cache"
mkdir -p "$HASH_CACHE"

# ── dHash helpers ─────────────────────────────────────────────────────────────

# Compute a 64-bit dHash string for an image (horizontal differences on 9x8 thumbnail)
_compute_dhash() {
    local img="$1"
    convert "$img" -thumbnail 9x8! -colorspace Gray -depth 8 txt:- 2>/dev/null \
    | awk '
        NR == 1 { next }
        { match($0, /\([0-9]+\)/); v[NR-1] = substr($0, RSTART+1, RLENGTH-2) + 0 }
        END {
            h = ""
            for (i = 1; i <= NR-1; i++)
                if ((i % 9) != 0) h = h (v[i] >= v[i+1] ? "1" : "0")
            print h
        }
    '
}

# Write cached dHash to stdout, computing it if needed
get_dhash() {
    local img="$1"
    local key="$HASH_CACHE/$(printf '%s' "$img" | md5sum | cut -c1-16).dhash"
    if [[ ! -s "$key" ]]; then
        local h
        h=$(_compute_dhash "$img")
        [[ -n "$h" ]] && printf '%s\n' "$h" > "$key"
    fi
    [[ -f "$key" ]] && cat "$key" || printf ''
}

export -f _compute_dhash get_dhash
export HASH_CACHE

# ── Step 1: build light library index ─────────────────────────────────────────

log_print "Step 1/4 — Scanning light library..."

declare -A light_by_name
light_photo_paths=()

while IFS= read -r f; do
    base="$(basename "$f")"
    [[ "$base" == *_old.* ]] && continue
    ext="$(normalize_ext "$base")"
    name_noext="${base%.*}"
    light_by_name["${name_noext}.${ext}"]="$f"
    is_photo "$f" && light_photo_paths+=("$f")
done < <(fdfind -t f $FD_EXT . "$DEST_LIGHT" 2>/dev/null)

log_print "  ${#light_by_name[@]} files indexed (${#light_photo_paths[@]} photos for visual comparison)"

# ── Step 2: find unmatched archive files ──────────────────────────────────────

log_print "Step 2/4 — Scanning archive for name-unmatched files..."

unmatched_photos=()
unmatched_other=()

while IFS= read -r f; do
    base="$(basename "$f")"
    ext="$(normalize_ext "$base")"
    name_noext="${base%.*}"
    key="${name_noext}.${ext}"
    if [[ -z "${light_by_name[$key]+x}" ]]; then
        if is_photo "$f"; then
            unmatched_photos+=("$f")
        else
            unmatched_other+=("$f")
        fi
    fi
done < <(fdfind -t f $FD_EXT . "$DEST_ARCHIVE" 2>/dev/null)

log_print "  ${#unmatched_photos[@]} unmatched photos, ${#unmatched_other[@]} unmatched videos/gifs"

if [[ ${#unmatched_photos[@]} -eq 0 && ${#unmatched_other[@]} -eq 0 ]]; then
    log_print "Nothing to do — archive and light library are in sync by name."
    exit 0
fi

# ── Step 3: visual similarity filter ──────────────────────────────────────────
#
# Strategy: pre-compute ALL hashes in parallel first, then do ONE awk pass
# over the full (light × archive) matrix instead of one awk process per photo.

TMPWORK=$(mktemp -d)
trap 'rm -rf "$TMPWORK"' EXIT
export TMPWORK

# 3a — Pre-compute light photo hashes (parallel, cached)
log_print "Step 3/4 — Computing dHash for light photos (${#light_photo_paths[@]} files, cached)..."
if [[ ${#light_photo_paths[@]} -gt 0 ]]; then
    printf '%s\0' "${light_photo_paths[@]}" \
        | xargs -0 -P "$JOBS" -n 50 bash -c '
            for f; do get_dhash "$f" > /dev/null; done
        ' _
fi

# 3b — Pre-compute archive photo hashes (parallel, first run is slow)
log_print "Step 3/4 — Computing dHash for archive photos (${#unmatched_photos[@]} files)..."
if [[ ${#unmatched_photos[@]} -gt 0 ]]; then
    printf '%s\0' "${unmatched_photos[@]}" \
        | xargs -0 -P "$JOBS" -n 50 bash -c '
            for f; do get_dhash "$f" > /dev/null; done
        ' _
fi

# 3c — Write hash files using parallel batch reads (temp files to avoid concurrent writes)
log_print "Step 3/4 — Loading hash index..."

mkdir -p "$TMPWORK/lp" "$TMPWORK/ap"

if [[ ${#light_photo_paths[@]} -gt 0 ]]; then
    printf '%s\0' "${light_photo_paths[@]}" \
        | xargs -0 -P "$JOBS" -n 100 bash -c '
            out=$(mktemp "$TMPWORK/lp/XXXXX")
            for f; do
                k="$HASH_CACHE/$(printf "%s" "$f" | md5sum | cut -c1-16).dhash"
                [[ -f "$k" ]] && cat "$k"
            done > "$out"
        ' _
    find "$TMPWORK/lp" -type f -exec cat {} + > "$TMPWORK/light.hashes"
fi

if [[ ${#unmatched_photos[@]} -gt 0 ]]; then
    printf '%s\0' "${unmatched_photos[@]}" \
        | xargs -0 -P "$JOBS" -n 100 bash -c '
            out=$(mktemp "$TMPWORK/ap/XXXXX")
            for f; do
                k="$HASH_CACHE/$(printf "%s" "$f" | md5sum | cut -c1-16).dhash"
                h=$( [[ -f "$k" ]] && cat "$k" || printf "" )
                printf "%s\t%s\n" "$h" "$f"
            done > "$out"
        ' _
    find "$TMPWORK/ap" -type f -exec cat {} + > "$TMPWORK/archive.hashes"
fi

n_light_hashes=$(wc -l < "$TMPWORK/light.hashes" 2>/dev/null || echo 0)
n_arch_hashes=$(wc -l < "$TMPWORK/archive.hashes" 2>/dev/null || echo 0)
log_print "  $n_light_hashes light hashes, $n_arch_hashes archive hashes loaded"

# 3d — Single awk pass: all comparisons at once
log_print "Step 3/4 — Comparing all hashes (single pass — may take a few minutes)..."

awk -v threshold="$THRESHOLD" '
    FILENAME == ARGV[1] {
        light[++nl] = $0
        next
    }
    {
        sep  = index($0, "\t")
        ah   = sep > 1 ? substr($0, 1, sep - 1) : ""
        path = substr($0, sep + 1)

        if (length(ah) < 64) { print "IMPORT\t0\t" path; next }

        min_d = 999
        for (i = 1; i <= nl; i++) {
            d = 0
            for (j = 1; j <= 64; j++)
                if (substr(ah, j, 1) != substr(light[i], j, 1)) d++
            if (d < min_d) min_d = d
            if (min_d <= threshold) break
        }
        print (min_d <= threshold ? "SKIP" : "IMPORT") "\t" min_d "\t" path
    }
' "$TMPWORK/light.hashes" "$TMPWORK/archive.hashes" > "$TMPWORK/result.tsv"

log_print "  Comparison done."

# 3e — Parse results
to_import=()
count_close=0

while IFS=$'\t' read -r verdict dist path; do
    if [[ "$verdict" == "IMPORT" ]]; then
        to_import+=("$path")
    else
        count_close=$((count_close + 1))
        log_info "SKIP close match (dist=$dist): $(basename "$path")"
    fi
done < "$TMPWORK/result.tsv"

# Videos/gifs: no visual comparison, always include if name-unmatched
to_import+=("${unmatched_other[@]+"${unmatched_other[@]}"}")

log_print "  ${#to_import[@]} to import, $count_close skipped (visual match)"

# ── Step 4: convert and import ────────────────────────────────────────────────

total_import=${#to_import[@]}
log_print "Step 4/4 — Importing $total_import files..."
[[ "$DRY_RUN" == true ]] && log_print "  (dry-run — no files written)"

count_ok=0 count_err=0 count_done=0

for src in "${to_import[@]}"; do
    if [[ $LIMIT -gt 0 && $count_ok -ge $LIMIT ]]; then
        log_info "Limit of $LIMIT reached"
        break
    fi

    base="$(basename "$src")"
    count_done=$((count_done + 1))
    printf "\r  [%d/%d] %s   " "$count_done" "$total_import" "$base"

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY-RUN: $src"
        count_ok=$((count_ok + 1))
        continue
    fi

    ok=false
    if is_photo "$src";   then process_photo "$src" && ok=true
    elif is_video "$src"; then process_video "$src" && ok=true
    elif is_gif "$src";   then process_gif   "$src" && ok=true
    fi

    if [[ "$ok" == true ]]; then
        count_ok=$((count_ok + 1))
    else
        count_err=$((count_err + 1))
    fi
done

printf "\n"
log_print "Done: $count_ok imported, $count_err errors"
log_print "Log: $LOG_FILE"
