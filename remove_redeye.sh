#!/usr/bin/env bash
# remove_redeye.sh — Automated red-eye correction using ImageMagick
#
# Usage:
#   remove_redeye.sh [OPTIONS] INPUT_DIR
#
# Options:
#   -o DIR           Output directory (default: INPUT_DIR/redeye_fixed/)
#   -t TAG           Only process photos tagged with TAG (checks EXIF Keywords/Subject)
#   --threshold N    Red dominance ratio to trigger correction (default: 2.0)
#                    Lower = more aggressive (more pixels corrected), higher = more selective
#   --recursive      Also process photos in subdirectories (default: root only)
#   --dry-run        Preview what would be processed, without writing
#   -h, --help       Show this help
#
# Algorithm: in each pixel, if red > THRESHOLD × green AND red > THRESHOLD × blue
# (classic red-eye pattern), the red channel is replaced with (green + blue) / 2.
# This desaturates red-eye while preserving natural skin tones.
#
# Start with the default threshold (2.0). Lower it (e.g. 1.5) if red eyes are not
# fully corrected; raise it (e.g. 2.5) if natural reds (lips, clothing) are affected.
#
# Prerequisites: ImageMagick (convert), fdfind (fd-find)
# Optional:      exiftool (only needed for -t tag filtering)
#
set -euo pipefail

OUTPUT_DIR=""
TAG_FILTER=""
THRESHOLD="2.0"
RECURSIVE=false
DRY_RUN=false
INPUT_DIR=""

usage() { head -27 "$0" | tail -25; exit 0; }

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o)
            [[ $# -ge 2 ]] || { echo "Error: -o requires a directory argument" >&2; exit 1; }
            OUTPUT_DIR="$2"; shift 2 ;;
        -t)
            [[ $# -ge 2 ]] || { echo "Error: -t requires a tag argument" >&2; exit 1; }
            TAG_FILTER="$2"; shift 2 ;;
        --threshold)
            [[ $# -ge 2 && "$2" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
                echo "Error: --threshold requires a positive number" >&2; exit 1; }
            THRESHOLD="$2"; shift 2 ;;
        --recursive)
            RECURSIVE=true; shift ;;
        --dry-run)
            DRY_RUN=true; shift ;;
        -h|--help)
            usage ;;
        -*)
            echo "Unknown option: $1" >&2; exit 1 ;;
        *)
            if [[ -z "$INPUT_DIR" ]]; then
                INPUT_DIR="$1"; shift
            else
                echo "Unexpected argument: $1" >&2; exit 1
            fi ;;
    esac
done

if [[ -z "$INPUT_DIR" ]]; then
    echo "Error: INPUT_DIR is required" >&2
    usage
fi

if [[ ! -d "$INPUT_DIR" ]]; then
    echo "Error: not a directory: $INPUT_DIR" >&2
    exit 1
fi

# ── Check prerequisites ───────────────────────────────────────────────────────

if [[ "$DRY_RUN" != true ]]; then
    if ! command -v convert >/dev/null 2>&1; then
        echo "Error: ImageMagick (convert) not found" >&2
        echo "Install with: sudo apt install imagemagick" >&2
        exit 1
    fi
fi

# ── Setup ─────────────────────────────────────────────────────────────────────

if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="${INPUT_DIR%/}/redeye_fixed"
fi

# ── Collect matching files ────────────────────────────────────────────────────

echo "Scanning $INPUT_DIR..."

depth_flag=()
[[ "$RECURSIVE" == false ]] && depth_flag=(--max-depth 1)

files=()
if [[ -n "$TAG_FILTER" ]]; then
    recurse_flag=()
    [[ "$RECURSIVE" == true ]] && recurse_flag=(-r)
    while IFS= read -r f; do
        [[ -n "$f" ]] && files+=("$f")
    done < <(
        exiftool "${recurse_flag[@]}" -q \
            -if "\$keywords =~ /\Q${TAG_FILTER}\E/i or \$subject =~ /\Q${TAG_FILTER}\E/i" \
            -p '$filepath' \
            -ext jpg -ext jpeg -ext png \
            "$INPUT_DIR" 2>/dev/null
    )
else
    while IFS= read -r f; do
        files+=("$f")
    done < <(fdfind -t f "${depth_flag[@]}" \
        -e jpg -e jpeg -e JPG -e JPEG -e png -e PNG \
        . "$INPUT_DIR" 2>/dev/null)
fi

count_total=${#files[@]}

if [[ $count_total -eq 0 ]]; then
    if [[ -n "$TAG_FILTER" ]]; then
        echo "No files found matching tag: $TAG_FILTER"
    else
        echo "No image files found in $INPUT_DIR"
    fi
    exit 0
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo "Found $count_total file(s)  |  threshold: ${THRESHOLD}x"
[[ -n "$TAG_FILTER" ]]     && echo "Tag filter: $TAG_FILTER"
[[ "$RECURSIVE" == true ]] && echo "Recursive: yes"
[[ "$DRY_RUN" == true ]]   && echo "(dry-run — no files will be written)"
echo "Output: $OUTPUT_DIR"
echo ""

# ── Process ───────────────────────────────────────────────────────────────────

if [[ "$DRY_RUN" != true ]]; then
    mkdir -p "$OUTPUT_DIR"
fi

count_done=0
count_ok=0
count_err=0

for f in "${files[@]}"; do
    base="$(basename "$f")"
    name_noext="${base%.*}"
    ext="${base##*.}"
    fmt="${ext,,}"
    [[ "$fmt" == "jpeg" ]] && fmt="jpg"

    dest="$OUTPUT_DIR/${name_noext}_redeye.${fmt}"

    if [[ "$DRY_RUN" == true ]]; then
        printf "  DRY-RUN: %s → %s\n" "$base" "$(basename "$dest")"
        count_ok=$((count_ok + 1))
        count_done=$((count_done + 1))
        continue
    fi

    # Red-eye correction: apply only to the red channel.
    # Where red > THRESHOLD * green AND red > THRESHOLD * blue,
    # replace red with (green + blue) / 2 to neutralise the red-eye glow.
    convert "$f" \
        -channel red \
        -fx "u.r > ${THRESHOLD}*u.g && u.r > ${THRESHOLD}*u.b ? (u.g+u.b)/2 : u.r" \
        "$dest" 2>/dev/null &
    convert_pid=$!

    spinner='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    start_time=$(date +%s)
    spin_i=0
    label="$base"
    [[ ${#label} -gt 52 ]] && label="${label:0:49}..."
    while kill -0 "$convert_pid" 2>/dev/null; do
        elapsed=$(( $(date +%s) - start_time ))
        printf "\r  [%d/%d] %-52s %s %ds  " \
            "$((count_done + 1))" "$count_total" "$label" \
            "${spinner:$(( spin_i % ${#spinner} )):1}" "$elapsed"
        sleep 0.1
        spin_i=$((spin_i + 1))
    done

    ok=true
    wait "$convert_pid" || ok=false
    elapsed=$(( $(date +%s) - start_time ))

    if [[ "$ok" == true ]]; then
        printf "\r  [%d/%d] %-52s ✓ %ds%-10s\n" \
            "$((count_done + 1))" "$count_total" "$label" "$elapsed" ""
        count_ok=$((count_ok + 1))
    else
        printf "\r  [%d/%d] %-52s ✗ ERROR%-6s\n" \
            "$((count_done + 1))" "$count_total" "$label" "" >&2
        count_err=$((count_err + 1))
    fi
    count_done=$((count_done + 1))
done

echo "Done: $count_ok corrected, $count_err errors"
