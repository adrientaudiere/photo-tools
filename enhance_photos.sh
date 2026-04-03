#!/usr/bin/env bash
# enhance_photos.sh — AI upscaling of photos using Upscayl
#
# Usage:
#   enhance_photos.sh [OPTIONS] INPUT_DIR
#
# Options:
#   -o DIR              Output directory (default: INPUT_DIR/enhanced_2x/ or enhanced_4x/)
#   -t TAG              Only process photos tagged with TAG (checks EXIF Keywords/Subject)
#   -n MODEL [MODEL…]   One or more model names (default: remacri-4x)
#   -4                  Use 4x output (default: 2x)
#   --recursive         Also process photos in subdirectories (default: root only)
#   --blur-only [N]     Only process blurry photos (Laplacian score < N, default: 20)
#   --blur-scan         Scan and print blur scores for all files (no upscaling)
#   --dry-run           Preview what would be processed, without writing
#   -h, --help          Show this help
#
# Blur detection: uses Laplacian std deviation via ImageMagick (scaled 0-255). Lower = blurrier.
# Run --blur-scan first to calibrate the threshold for your photo set.
#
# Available models in /opt/Upscayl/resources/models/:
#   remacri-4x (default), ultrasharp-4x, ultramix-balanced-4x,
#   high-fidelity-4x, upscayl-standard-4x, upscayl-lite-4x, digital-art-4x
#
set -euo pipefail

SCALE=2
OUTPUT_DIR=""
TAG_FILTER=""
MODELS=("remacri-4x")
DRY_RUN=false
BLUR_ONLY=false
BLUR_SCAN=false
BLUR_THRESHOLD=20
RECURSIVE=false
INPUT_DIR=""

UPSCAYL_BIN="/opt/Upscayl/resources/bin/upscayl-bin"
UPSCAYL_MODELS="/opt/Upscayl/resources/models"

usage() { head -24 "$0" | tail -20; exit 0; }

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o)
            [[ $# -ge 2 ]] || { echo "Error: -o requires a directory argument" >&2; exit 1; }
            OUTPUT_DIR="$2"; shift 2 ;;
        -t)
            [[ $# -ge 2 ]] || { echo "Error: -t requires a tag argument" >&2; exit 1; }
            TAG_FILTER="$2"; shift 2 ;;
        -n)
            shift
            MODELS=()
            # Collect all following args that look like model names (letters/digits/hyphens, no slash)
            while [[ $# -gt 0 && "$1" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]]; do
                MODELS+=("$1"); shift
            done
            [[ ${#MODELS[@]} -gt 0 ]] || { echo "Error: -n requires at least one model name" >&2; exit 1; } ;;
        -4)
            SCALE=4; shift ;;
        --recursive)
            RECURSIVE=true; shift ;;
        --blur-only)
            BLUR_ONLY=true
            if [[ $# -ge 2 && "$2" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                BLUR_THRESHOLD="$2"; shift 2
            else
                shift
            fi ;;
        --blur-scan)
            BLUR_SCAN=true; shift ;;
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

# ── Check Upscayl binary and models (not needed for --blur-scan or --dry-run) ─

if [[ "$BLUR_SCAN" != true && "$DRY_RUN" != true ]]; then
    if [[ ! -x "$UPSCAYL_BIN" ]]; then
        echo "Error: upscayl-bin not found at $UPSCAYL_BIN" >&2
        exit 1
    fi
    for m in "${MODELS[@]}"; do
        if [[ ! -f "$UPSCAYL_MODELS/${m}.bin" ]]; then
            echo "Error: model '$m' not found in $UPSCAYL_MODELS" >&2
            echo "Available models:" >&2
            ls "$UPSCAYL_MODELS"/*.bin 2>/dev/null | xargs -n1 basename | sed 's/\.bin$//' >&2
            exit 1
        fi
    done
fi

# ── Blur score (Laplacian standard deviation via ImageMagick) ─────────────────
# Lower score = blurrier. Typical ranges (scaled 0-255):
#   < 5    : very blurry
#   5-20   : moderately blurry
#   > 20   : sharp
blur_score() {
    local f="$1"
    convert "$f" -colorspace Gray \
        -define convolve:scale=1 \
        -morphology Convolve Laplacian:0 \
        -format "%[fx:standard_deviation*255]" info: 2>/dev/null || echo "0"
}

# ── Setup ─────────────────────────────────────────────────────────────────────

if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="${INPUT_DIR%/}/enhanced_${SCALE}x"
fi

# ── Collect matching files ────────────────────────────────────────────────────

echo "Scanning $INPUT_DIR..."

depth_flag=()
[[ "$RECURSIVE" == false ]] && depth_flag=(--max-depth 1)

files=()
if [[ -n "$TAG_FILTER" ]]; then
    # Batch exiftool scan — much faster than per-file checks
    # -r only if recursive; uses Perl \Q\E for literal tag match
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

# ── Blur scan mode ────────────────────────────────────────────────────────────

if [[ "$BLUR_SCAN" == true ]]; then
    echo "Blur scores for $count_total file(s) (lower = blurrier):"
    echo ""
    printf "  %-10s  %s\n" "SCORE" "FILE"
    printf "  %-10s  %s\n" "----------" "----"
    for f in "${files[@]}"; do
        base="$(basename "$f")"
        score="$(blur_score "$f")"
        score_int=$(awk "BEGIN { printf \"%.0f\", $score }")
        printf "%s\t%s\n" "$score_int" "$base"
    done | sort -t$'\t' -k1,1n | awk -F'\t' '{ printf "  %-10s  %s\n", $1, $2 }'
    echo ""
    echo "Tip: re-run with --blur-only THRESHOLD to process only blurry ones"
    exit 0
fi

# ── Summary ───────────────────────────────────────────────────────────────────

count_ops=$(( count_total * ${#MODELS[@]} ))
echo "Found $count_total file(s)  |  scale: ${SCALE}x  |  models: ${MODELS[*]}"
[[ -n "$TAG_FILTER" ]]     && echo "Tag filter: $TAG_FILTER"
[[ "$RECURSIVE" == true ]] && echo "Recursive: yes"
[[ "$BLUR_ONLY" == true ]] && echo "Blur filter: score < $BLUR_THRESHOLD"
[[ "$DRY_RUN" == true ]]   && echo "(dry-run — no files will be written)"
echo "Output: $OUTPUT_DIR"
[[ ${#MODELS[@]} -gt 1 ]]  && echo "Total operations: $count_ops (${count_total} files × ${#MODELS[@]} models)"
echo ""

# ── Process ───────────────────────────────────────────────────────────────────

if [[ "$DRY_RUN" != true ]]; then
    mkdir -p "$OUTPUT_DIR"
fi

count_done=0
count_ok=0
count_skip=0
count_err=0

for f in "${files[@]}"; do
    base="$(basename "$f")"
    name_noext="${base%.*}"
    ext="${base##*.}"
    fmt="${ext,,}"
    [[ "$fmt" == "jpeg" ]] && fmt="jpg"

    # Blur filter: compute once per file, applied to all models
    if [[ "$BLUR_ONLY" == true ]]; then
        score="$(blur_score "$f")"
        score_int=$(awk "BEGIN { printf \"%.0f\", $score }")
        if awk "BEGIN { exit ($score >= $BLUR_THRESHOLD) ? 0 : 1 }"; then
            if [[ "$DRY_RUN" == true ]]; then
                printf "  SKIP (sharp, score=%s): %s\n" "$score_int" "$base"
            fi
            count_skip=$((count_skip + ${#MODELS[@]}))
            count_done=$((count_done + ${#MODELS[@]}))
            continue
        fi
    fi

    for model in "${MODELS[@]}"; do
        dest="$OUTPUT_DIR/${name_noext}_${model}.${fmt}"

        if [[ "$DRY_RUN" == true ]]; then
            if [[ "$BLUR_ONLY" == true ]]; then
                printf "  DRY-RUN (blurry, score=%s): %s → %s\n" \
                    "$score_int" "$base" "$(basename "$dest")"
            else
                printf "  DRY-RUN: %s → %s\n" "$base" "$(basename "$dest")"
            fi
            count_ok=$((count_ok + 1))
            count_done=$((count_done + 1))
            continue
        fi

        "$UPSCAYL_BIN" \
                -i "$f" \
                -o "$dest" \
                -s "$SCALE" \
                -n "$model" \
                -m "$UPSCAYL_MODELS" \
                -f "$fmt" \
                2>/dev/null &
        upscayl_pid=$!

        label="${base} [${model}]"
        spinner='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
        start_time=$(date +%s)
        spin_i=0
        while kill -0 "$upscayl_pid" 2>/dev/null; do
            elapsed=$(( $(date +%s) - start_time ))
            printf "\r  [%d/%d] %-52s %s %ds  " \
                "$((count_done + 1))" "$count_ops" "$label" \
                "${spinner:$(( spin_i % ${#spinner} )):1}" "$elapsed"
            sleep 0.1
            spin_i=$((spin_i + 1))
        done

        ok=true
        wait "$upscayl_pid" || ok=false
        elapsed=$(( $(date +%s) - start_time ))

        if [[ "$ok" == true ]]; then
            printf "\r  [%d/%d] %-52s ✓ %ds%-10s\n" \
                "$((count_done + 1))" "$count_ops" "$label" "$elapsed" ""
            count_ok=$((count_ok + 1))
        else
            printf "\r  [%d/%d] %-52s ✗ ERROR%-6s\n" \
                "$((count_done + 1))" "$count_ops" "$label" "" >&2
            count_err=$((count_err + 1))
        fi
        count_done=$((count_done + 1))
    done
done

if [[ "$BLUR_ONLY" == true ]]; then
    echo "Done: $count_ok enhanced, $count_skip skipped (sharp), $count_err errors"
else
    echo "Done: $count_ok enhanced, $count_err errors"
fi
