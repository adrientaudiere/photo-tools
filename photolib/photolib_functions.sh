#!/usr/bin/env bash
# photolib_functions.sh — Worker functions for photo library management
# Sourced by photolib.sh, not executed directly.

# ── Logging ──────────────────────────────────────────────────────────────────

# log_info: file only (not printed to terminal during processing)
log_info()  { echo "[INFO]  $(date +%H:%M:%S) $*" >> "$LOG_FILE"; }
# log_print: terminal + file (for startup/summary messages)
log_print() { echo "$*" | tee -a "$LOG_FILE"; }
# log_warn/log_err: stderr + file (always visible, print on new line to not corrupt progress bar)
log_warn()  { printf "\n[WARN]  %s\n" "$*" >&2; echo "[WARN]  $(date +%H:%M:%S) $*" >> "$LOG_FILE"; }
log_err()   { printf "\n[ERROR] %s\n" "$*" >&2; echo "[ERROR] $(date +%H:%M:%S) $*" >> "$LOG_FILE"; }

log_summary() {
    local new=$1 skip=$2 err=$3 dedup=$4
    printf "\n"
    echo "══════════════════════════════════════"
    echo " Processed: $new new files"
    echo " Skipped:   $skip (already done)"
    echo " Dedup:     $dedup (byte-identical)"
    echo " Errors:    $err"
    echo "══════════════════════════════════════"
    log_info "Summary: new=$new skip=$skip dedup=$dedup errors=$err"
}

# ── Progress bar ──────────────────────────────────────────────────────────────

progress_update() {
    local current=$1 total=$2 new=$3 dedup=$4 err=$5 fname=$6

    [[ $total -eq 0 ]] && return

    local pct=$(( current * 100 / total ))
    local bar_width=28
    local filled=$(( current * bar_width / total ))

    local bar="" i
    for (( i=0; i<bar_width; i++ )); do
        if [[ $i -lt $filled ]]; then
            bar="${bar}█"
        else
            bar="${bar}░"
        fi
    done

    fname="$(basename "$fname")"
    [[ ${#fname} -gt 32 ]] && fname="${fname:0:29}..."

    printf "\r  [%s] %3d%% (%d/%d)  +%-4d  ✗%-2d  %s   " \
        "$bar" "$pct" "$current" "$total" "$new" "$err" "$fname"
}

# ── Prerequisites ────────────────────────────────────────────────────────────

check_prerequisites() {
    local missing=()
    command -v convert  >/dev/null || missing+=("convert (ImageMagick)")
    command -v ffmpeg   >/dev/null || missing+=("ffmpeg")
    command -v fdfind   >/dev/null || missing+=("fdfind (fd-find)")
    command -v exiftool >/dev/null || missing+=("exiftool (libimage-exiftool-perl)")

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_err "Missing required tools: ${missing[*]}"
        log_err "Install with: sudo apt install libimage-exiftool-perl fd-find imagemagick ffmpeg"
        return 1
    fi

    if [[ ! -d "$KDRIVE" ]]; then
        log_err "kdrive not mounted at $KDRIVE"
        return 1
    fi

    if [[ ! -d "$DEST_LIGHT" ]]; then
        log_err "Destination folder does not exist: $DEST_LIGHT"
        return 1
    fi

    # Create archive destination if it doesn't exist
    if [[ ! -d "$DEST_ARCHIVE" ]]; then
        mkdir -p "$DEST_ARCHIVE" || { log_err "Cannot create $DEST_ARCHIVE"; return 1; }
        log_print "Created archive folder: $DEST_ARCHIVE"
    fi

    return 0
}

# ── Extension helpers ────────────────────────────────────────────────────────

is_photo() {
    local ext="${1##*.}"
    ext="${ext,,}"  # lowercase
    [[ "$ext" =~ ^(jpg|jpeg|png)$ ]]
}

is_video() {
    local ext="${1##*.}"
    ext="${ext,,}"
    [[ "$ext" =~ ^(mp4|mov)$ ]]
}

is_gif() {
    local ext="${1##*.}"
    ext="${ext,,}"
    [[ "$ext" == "gif" ]]
}

normalize_ext() {
    # Returns normalized extension for output filename
    local ext="${1##*.}"
    ext="${ext,,}"
    case "$ext" in
        jpg|jpeg) echo "jpg" ;;
        png)      echo "png" ;;
        mp4|mov)  echo "mp4" ;;
        *)        echo "$ext" ;;
    esac
}

# ── Collision resolution ─────────────────────────────────────────────────────

resolve_output_name() {
    # Sets globals RESOLVE_RESULT (output path) and RESOLVE_STATUS ("ok" or "dedup").
    # Always returns 0 — callers check RESOLVE_STATUS instead.
    local src="$1"
    local dest_dir="$2"

    local base
    base="$(basename "$src")"
    local name_noext="${base%.*}"
    local ext
    ext="$(normalize_ext "$base")"

    local candidate="$dest_dir/${name_noext}.${ext}"

    if [[ ! -e "$candidate" ]]; then
        RESOLVE_RESULT="$candidate"
        RESOLVE_STATUS="ok"
        return 0
    fi

    # File exists — check if byte-identical (only for photos; videos are too slow)
    if is_photo "$src" && cmp -s "$src" "$candidate" 2>/dev/null; then
        RESOLVE_RESULT="$candidate"
        RESOLVE_STATUS="dedup"
        return 0
    fi

    # Not identical — different file with same name: use numeric counter only.
    # Folder info is stored in EXIF tags, never in the filename.
    local i=2
    while [[ -e "$dest_dir/${name_noext}_${i}.${ext}" ]]; do
        # Check identity at each counter too
        if is_photo "$src" && cmp -s "$src" "$dest_dir/${name_noext}_${i}.${ext}" 2>/dev/null; then
            RESOLVE_RESULT="$dest_dir/${name_noext}_${i}.${ext}"
            RESOLVE_STATUS="dedup"
            return 0
        fi
        i=$((i + 1))
    done
    RESOLVE_RESULT="$dest_dir/${name_noext}_${i}.${ext}"
    RESOLVE_STATUS="ok"
    return 0
}

# ── EXIF tagging ─────────────────────────────────────────────────────────────

get_relative_path() {
    local src="$1"
    local rel
    if [[ "$src" == "$SRC_TELEPHONE"/* ]]; then
        rel="${src#"$SRC_TELEPHONE"/}"
    elif [[ "$src" == "$SRC_ARCHIVES"/* ]]; then
        rel="${src#"$SRC_ARCHIVES"/}"
    else
        rel="$(basename "$src")"
    fi
    # Return directory part only
    dirname "$rel"
}

set_exif_tags() {
    local dest="$1"
    local src="$2"

    local rel_path
    rel_path="$(get_relative_path "$src")"

    # Set date from filename only if DateTimeOriginal is missing
    exiftool -q -if 'not $datetimeoriginal' \
        "-datetimeoriginal<filename" \
        -P -overwrite_original "$dest" 2>/dev/null || true

    # Add source folder as Subject/Keywords tag
    if [[ "$rel_path" != "." ]]; then
        exiftool -q \
            "-subject+=${rel_path}" \
            "-keywords+=${rel_path}" \
            -P -overwrite_original "$dest" 2>/dev/null || true
    fi
}

# ── Photo processing ─────────────────────────────────────────────────────────

process_photo() {
    local src="$1"

    # Resolve output name for light version
    resolve_output_name "$src" "$DEST_LIGHT"
    local dest_light="$RESOLVE_RESULT"

    if [[ "$RESOLVE_STATUS" == "dedup" ]]; then
        log_info "DEDUP (identical): $(basename "$src")"
        if [[ "$DRY_RUN" != true ]]; then
            echo "$src" >> "$MANIFEST"
        fi
        COUNT_DEDUP=$((COUNT_DEDUP + 1))
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY-RUN photo: $src -> $dest_light"
        return 0
    fi

    # Archive original (only for Telephone sources)
    if [[ "$src" == "$SRC_TELEPHONE"/* ]]; then
        resolve_output_name "$src" "$DEST_ARCHIVE"
        local dest_arch="$RESOLVE_RESULT"

        if [[ "$RESOLVE_STATUS" == "ok" ]]; then
            if ! cp -- "$src" "${dest_arch}.tmp" 2>/dev/null; then
                log_err "Failed to archive: $src"
                return 1
            fi
            mv -- "${dest_arch}.tmp" "$dest_arch"
            log_info "ARCHIVED: $(basename "$dest_arch")"
        fi
    fi

    # Resize + auto-enhance to light destination (atomic write)
    if ! convert "$src" -resize "${RESIZE_MAX}>" -auto-level -quality "$QUALITY" "${dest_light}.tmp" 2>/dev/null; then
        log_err "convert failed: $src"
        rm -f "${dest_light}.tmp" 2>/dev/null
        return 1
    fi
    mv -- "${dest_light}.tmp" "$dest_light"

    # Set EXIF tags
    set_exif_tags "$dest_light" "$src"

    log_info "PHOTO: $(basename "$src") -> $(basename "$dest_light")"
    echo "$src" >> "$MANIFEST"

    # Remove source from Telephone/ now that it is safely archived and converted
    if [[ "$DELETE_SOURCE" == true && "$src" == "$SRC_TELEPHONE"/* ]]; then
        rm -- "$src"
        log_info "DELETED source: $src"
    fi

    return 0
}

# ── GIF processing ───────────────────────────────────────────────────────────

process_gif() {
    local src="$1"

    resolve_output_name "$src" "$DEST_LIGHT"
    local dest_light="$RESOLVE_RESULT"

    if [[ "$RESOLVE_STATUS" == "dedup" ]]; then
        log_info "DEDUP (identical): $(basename "$src")"
        if [[ "$DRY_RUN" != true ]]; then
            echo "$src" >> "$MANIFEST"
        fi
        COUNT_DEDUP=$((COUNT_DEDUP + 1))
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY-RUN gif: $src -> $dest_light"
        return 0
    fi

    # Archive original (only for Telephone sources)
    if [[ "$src" == "$SRC_TELEPHONE"/* ]]; then
        resolve_output_name "$src" "$DEST_ARCHIVE"
        local dest_arch="$RESOLVE_RESULT"

        if [[ "$RESOLVE_STATUS" == "ok" ]]; then
            if ! cp -- "$src" "${dest_arch}.tmp" 2>/dev/null; then
                log_err "Failed to archive: $src"
                return 1
            fi
            mv -- "${dest_arch}.tmp" "$dest_arch"
            log_info "ARCHIVED: $(basename "$dest_arch")"
        fi
    fi

    # Copy as-is (no compression for GIFs)
    if ! cp -- "$src" "${dest_light}.tmp" 2>/dev/null; then
        log_err "cp failed: $src"
        rm -f "${dest_light}.tmp" 2>/dev/null
        return 1
    fi
    mv -- "${dest_light}.tmp" "$dest_light"

    # Set EXIF tags
    set_exif_tags "$dest_light" "$src"

    log_info "GIF: $(basename "$src") -> $(basename "$dest_light")"
    echo "$src" >> "$MANIFEST"

    # Remove source from Telephone/ now that it is safely archived and copied
    if [[ "$DELETE_SOURCE" == true && "$src" == "$SRC_TELEPHONE"/* ]]; then
        rm -- "$src"
        log_info "DELETED source: $src"
    fi

    return 0
}

# ── Video processing ──────────────────────────────────────────────────────────

process_video() {
    local src="$1"

    resolve_output_name "$src" "$DEST_LIGHT"
    local dest_light="$RESOLVE_RESULT"

    if [[ "$RESOLVE_STATUS" == "dedup" ]]; then
        log_info "DEDUP (identical): $(basename "$src")"
        if [[ "$DRY_RUN" != true ]]; then
            echo "$src" >> "$MANIFEST"
        fi
        COUNT_DEDUP=$((COUNT_DEDUP + 1))
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY-RUN video: $src -> $dest_light"
        return 0
    fi

    # Archive original (only for Telephone sources)
    if [[ "$src" == "$SRC_TELEPHONE"/* ]]; then
        resolve_output_name "$src" "$DEST_ARCHIVE"
        local dest_arch="$RESOLVE_RESULT"

        if [[ "$RESOLVE_STATUS" == "ok" ]]; then
            if ! cp -- "$src" "${dest_arch}.tmp" 2>/dev/null; then
                log_err "Failed to archive: $src"
                return 1
            fi
            mv -- "${dest_arch}.tmp" "$dest_arch"
            log_info "ARCHIVED: $(basename "$dest_arch")"
        fi
    fi

    # Compress video (atomic write)
    if ! ffmpeg -nostdin -loglevel error -i "$src" \
        -c:v libx264 -crf "$VIDEO_CRF" \
        -c:a aac -b:a 128k \
        -movflags +faststart \
        -y "${dest_light}.tmp.mp4" 2>>"$LOG_FILE"; then
        log_err "ffmpeg failed: $src"
        rm -f "${dest_light}.tmp.mp4" 2>/dev/null
        return 1
    fi
    mv -- "${dest_light}.tmp.mp4" "$dest_light"

    # Set EXIF tags
    set_exif_tags "$dest_light" "$src"

    log_info "VIDEO: $(basename "$src") -> $(basename "$dest_light")"
    echo "$src" >> "$MANIFEST"

    # Remove source from Telephone/ now that it is safely archived and converted
    if [[ "$DELETE_SOURCE" == true && "$src" == "$SRC_TELEPHONE"/* ]]; then
        rm -- "$src"
        log_info "DELETED source: $src"
    fi

    return 0
}

# ── Reconvert ────────────────────────────────────────────────────────────────

reconvert_from_archive() {
    # For each file in DEST_LIGHT, search for a matching original in SRC_TELEPHONE
    # and SRC_ARCHIVES. If found, rename the light version to *_old.* and reconvert
    # from the original. EXIF tags (including digikam face data) are copied from
    # the _old file to the new one. On failure the _old file is restored.

    log_print "Building source index (Telephone + archives)..."

    # Build a lookup map: normalized_basename → source_path, scanning sources once.
    # SRC_TELEPHONE takes priority: scan it first, skip duplicates.
    declare -A source_map
    while IFS= read -r f; do
        local base ext name_noext
        base="$(basename "$f")"
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        local key="${name_noext}.${ext}"
        [[ -z "${source_map[$key]+x}" ]] && source_map["$key"]="$f"
    done < <(
        fdfind -t f $FD_EXT . "$SRC_TELEPHONE" 2>/dev/null
        fdfind -t f $FD_EXT . "$SRC_ARCHIVES"  2>/dev/null
    )

    log_print "Source index: ${#source_map[@]} files indexed"

    # List all light files, skipping *_old.* files
    local light_files=()
    while IFS= read -r f; do
        local base
        base="$(basename "$f")"
        [[ "$base" == *_old.* ]] && continue
        light_files+=("$f")
    done < <(fdfind -t f $FD_EXT . "$DEST_LIGHT" 2>/dev/null)

    local count_total=${#light_files[@]}
    log_print "Reconverting: $count_total light files to check"
    [[ "$DRY_RUN" == true ]] && log_print "  (dry-run — no changes will be written)"

    local count_done=0 count_ok=0 count_skip=0 count_err=0

    for light in "${light_files[@]}"; do
        if [[ $LIMIT -gt 0 && $count_ok -ge $LIMIT ]]; then
            log_info "Limit of $LIMIT files reached, stopping"
            break
        fi

        local base ext name_noext
        base="$(basename "$light")"
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        local key="${name_noext}.${ext}"

        # Look up original in source index
        local orig="${source_map[$key]+x}"
        if [[ -z "${source_map[$key]+x}" ]]; then
            log_info "SKIP (no original found): $base"
            count_skip=$((count_skip + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi
        local orig="${source_map[$key]}"

        local old="$DEST_LIGHT/${name_noext}_old.${ext}"
        if [[ -e "$old" ]]; then
            log_warn "$base: _old already exists — skipping (delete it manually to retry)"
            count_skip=$((count_skip + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        if [[ "$DRY_RUN" == true ]]; then
            log_info "DRY-RUN reconvert: $base (original: $orig)"
            count_ok=$((count_ok + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        # Rename existing light to _old (rollback point)
        mv -- "$light" "$old"

        local ok=true

        if is_photo "$orig"; then
            if ! convert "$orig" -resize "${RESIZE_MAX}>" -auto-level -quality "$QUALITY" "${light}.tmp" 2>/dev/null; then
                log_err "convert failed: $base — rolling back"
                ok=false
            else
                mv -- "${light}.tmp" "$light"
                # Copy all EXIF from _old (preserves digikam face tags, keywords, ratings)
                # || true: exiftool exits 1 on minor tag warnings (non-writable tags etc.)
                exiftool -q -TagsFromFile "$old" -all:all "$light" -P -overwrite_original 2>/dev/null || true
                # Re-set date from filename if still missing after tag copy
                exiftool -q -if 'not $datetimeoriginal' "-datetimeoriginal<filename" -P -overwrite_original "$light" 2>/dev/null || true
            fi
        elif is_video "$orig"; then
            if ! ffmpeg -nostdin -loglevel error -i "$orig" \
                -c:v libx264 -crf "$VIDEO_CRF" \
                -c:a aac -b:a 128k \
                -movflags +faststart \
                -y "${light}.tmp.mp4" 2>>"$LOG_FILE"; then
                log_err "ffmpeg failed: $base — rolling back"
                ok=false
            else
                mv -- "${light}.tmp.mp4" "$light"
            fi
        fi

        if [[ "$ok" == false ]]; then
            rm -f "${light}.tmp" "${light}.tmp.mp4" 2>/dev/null
            mv -- "$old" "$light"  # rollback
            count_err=$((count_err + 1))
        else
            log_info "RECONVERTED: $base (from $orig)"
            count_ok=$((count_ok + 1))
        fi

        count_done=$((count_done + 1))
        progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
    done

    printf "\n"
    log_print "Done: $count_ok reconverted, $count_skip skipped (no original), $count_err errors"
    if [[ $count_ok -gt 0 ]]; then
        log_print "Review results in digikam, then delete *_old.* files manually when satisfied"
    fi
}

# ── Finalize sources ─────────────────────────────────────────────────────────

finalize_sources() {
    # For each file in SRC_TELEPHONE whose light version already exists in DEST_LIGHT
    # (i.e. was reconverted in step 1): archive the original to DEST_ARCHIVE,
    # add to manifest, and delete from SRC_TELEPHONE.
    # Does NOT create new light files.

    log_print "Building light file index from phototeque_adrien..."

    declare -A in_light
    while IFS= read -r f; do
        local base ext name_noext
        base="$(basename "$f")"
        [[ "$base" == *_old.* ]] && continue
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        in_light["${name_noext}.${ext}"]=1
    done < <(fdfind -t f $FD_EXT . "$DEST_LIGHT" 2>/dev/null)

    log_print "Light index: ${#in_light[@]} files"

    # Load manifest to skip already-processed files
    declare -A already_done
    if [[ -f "$MANIFEST" ]]; then
        while IFS= read -r line; do
            already_done["$line"]=1
        done < "$MANIFEST"
    fi

    local src_files=()
    mapfile -t src_files < <(fdfind -t f $FD_EXT . "$SRC_TELEPHONE" 2>/dev/null)

    local count_total=${#src_files[@]}
    log_print "Telephone files to finalize: $count_total"
    [[ "$DRY_RUN" == true ]] && log_print "  (dry-run — no changes will be written)"

    local count_done=0 count_ok=0 count_skip=0 count_err=0

    for src in "${src_files[@]}"; do
        if [[ $LIMIT -gt 0 && $count_ok -ge $LIMIT ]]; then
            log_info "Limit of $LIMIT files reached, stopping"
            break
        fi

        local base ext name_noext
        base="$(basename "$src")"
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        local key="${name_noext}.${ext}"

        # Skip if already in manifest
        if [[ -n "${already_done[$src]+x}" ]]; then
            count_skip=$((count_skip + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        # Skip if light version does not exist (not yet reconverted)
        if [[ -z "${in_light[$key]+x}" ]]; then
            log_info "SKIP (no light version yet): $base"
            count_skip=$((count_skip + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        if [[ "$DRY_RUN" == true ]]; then
            log_info "DRY-RUN finalize: $base"
            count_ok=$((count_ok + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        # Archive original (atomic write)
        resolve_output_name "$src" "$DEST_ARCHIVE"
        local dest_arch="$RESOLVE_RESULT"

        if [[ "$RESOLVE_STATUS" == "ok" ]]; then
            if ! cp -- "$src" "${dest_arch}.tmp" 2>/dev/null; then
                log_err "Failed to archive: $base"
                count_err=$((count_err + 1))
                count_done=$((count_done + 1))
                progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
                continue
            fi
            mv -- "${dest_arch}.tmp" "$dest_arch"
        fi

        # Add to manifest and delete source
        echo "$src" >> "$MANIFEST"
        rm -- "$src"

        log_info "FINALIZED: $base"
        count_ok=$((count_ok + 1))
        count_done=$((count_done + 1))
        progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
    done

    printf "\n"
    log_print "Done: $count_ok finalized, $count_skip skipped, $count_err errors"
}

# ── Archive orphan light versions ─────────────────────────────────────────────

archive_orphans() {
    # Copy light versions that have no corresponding original in DEST_ARCHIVE.
    # These are photos from old sources (pre-kdrive cameras, old computers)
    # whose originals no longer exist — the light version is the best we have.

    log_print "Scanning for orphan light files (no original in archive)..."
    [[ "$DRY_RUN" == true ]] && log_print "  (dry-run — no changes will be written)"

    # Build a set of basenames already in the archive (normalised extension)
    declare -A in_archive
    while IFS= read -r f; do
        local base ext name_noext
        base="$(basename "$f")"
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        in_archive["${name_noext}.${ext}"]=1
    done < <(fdfind -t f $FD_EXT . "$DEST_ARCHIVE" 2>/dev/null)

    # Find light files not covered by the archive
    local orphans=()
    while IFS= read -r f; do
        local base ext name_noext
        base="$(basename "$f")"
        # Skip _old files
        [[ "$base" == *_old.* ]] && continue
        ext="$(normalize_ext "$base")"
        name_noext="${base%.*}"
        local key="${name_noext}.${ext}"
        [[ -z "${in_archive[$key]+x}" ]] && orphans+=("$f")
    done < <(fdfind -t f $FD_EXT . "$DEST_LIGHT" 2>/dev/null)

    local count_total=${#orphans[@]}
    log_print "Found $count_total orphan files to archive"

    local count_done=0 count_ok=0 count_skip=0 count_err=0

    for light in "${orphans[@]}"; do
        if [[ $LIMIT -gt 0 && $count_ok -ge $LIMIT ]]; then
            log_info "Limit of $LIMIT files reached, stopping"
            break
        fi

        local base
        base="$(basename "$light")"
        local dest="$DEST_ARCHIVE/$base"

        if [[ -e "$dest" ]]; then
            log_info "SKIP (already in archive): $base"
            count_skip=$((count_skip + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        if [[ "$DRY_RUN" == true ]]; then
            log_info "DRY-RUN archive-orphan: $base"
            count_ok=$((count_ok + 1))
            count_done=$((count_done + 1))
            progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
            continue
        fi

        if cp -- "$light" "${dest}.tmp" 2>/dev/null; then
            mv -- "${dest}.tmp" "$dest"
            log_info "ARCHIVED orphan: $base"
            count_ok=$((count_ok + 1))
        else
            log_err "Failed to archive orphan: $base"
            rm -f "${dest}.tmp" 2>/dev/null
            count_err=$((count_err + 1))
        fi

        count_done=$((count_done + 1))
        progress_update "$count_done" "$count_total" "$count_ok" "0" "$count_err" "$base"
    done

    printf "\n"
    log_print "Done: $count_ok archived, $count_skip skipped, $count_err errors"
}

# ── Cleanup existing destination ──────────────────────────────────────────────

cleanup_dest() {
    log_print "Cleaning up destination folder..."

    local count=0

    # Rename .JPG -> .jpg
    while IFS= read -r f; do
        local target="${f%.JPG}.jpg"
        if [[ -e "$target" ]]; then
            log_warn "SKIP rename, target already exists: $(basename "$target")"
            continue
        fi
        mv -- "$f" "$target"
        log_info "RENAMED: $(basename "$f") -> $(basename "$target")"
        count=$((count + 1))
    done < <(fdfind -t f -e JPG . "$DEST_LIGHT" 2>/dev/null)

    # Rename .JPG_light -> .jpg
    while IFS= read -r f; do
        local target="${f%.JPG_light}.jpg"
        if [[ -e "$target" ]]; then
            log_warn "SKIP rename, target already exists: $(basename "$target")"
            continue
        fi
        mv -- "$f" "$target"
        log_info "RENAMED: $(basename "$f") -> $(basename "$target")"
        count=$((count + 1))
    done < <(fdfind -t f -g "*.JPG_light" . "$DEST_LIGHT" 2>/dev/null)

    # Convert .MOV -> .mp4
    while IFS= read -r f; do
        local out="${f%.MOV}.mp4"
        if [[ -e "$out" ]]; then
            log_warn "SKIP MOV conversion, mp4 already exists: $(basename "$f")"
            continue
        fi
        if ffmpeg -nostdin -loglevel error -i "$f" \
            -c:v libx264 -crf "$VIDEO_CRF" \
            -c:a aac -b:a 128k \
            -movflags +faststart \
            -y "${out}.tmp" 2>>"$LOG_FILE"; then
            mv -- "${out}.tmp" "$out"
            log_info "CONVERTED MOV: $(basename "$f") -> $(basename "$out")"
            count=$((count + 1))
        else
            log_err "Failed to convert MOV: $f"
            rm -f "${out}.tmp" 2>/dev/null
        fi
    done < <(fdfind -t f -e MOV . "$DEST_LIGHT" 2>/dev/null)

    log_print "Cleanup done: $count files processed"
}

# ── Manifest bootstrap ───────────────────────────────────────────────────────

init_manifest() {
    if [[ -s "$MANIFEST" ]]; then
        log_warn "Manifest already exists with $(wc -l < "$MANIFEST") entries."
        log_warn "Delete or empty it first. Aborting init."
        return 1
    fi

    log_print "Initializing manifest from existing destination files..."

    # List all files in destination
    local dest_files
    mapfile -t dest_files < <(fdfind -t f $FD_EXT . "$DEST_LIGHT" 2>/dev/null)

    log_print "Found ${#dest_files[@]} files in destination"

    # For each dest file, try to find matching source by exact filename
    local matched=0 unmatched=0
    for dest in "${dest_files[@]}"; do
        local base
        base="$(basename "$dest")"
        # Strip collision suffixes to try to recover the original filename
        local clean_name
        clean_name="$(echo "$base" | sed -E 's/__(evanne|opencam|pictures|evanne_opencam|evanne_pictures)(_[0-9]+)?(\.[^.]+)$/\3/')"

        # Search in source folders using -g glob (not regex) to avoid dot matching any char
        local found=false
        while IFS= read -r candidate; do
            echo "$candidate" >> "$MANIFEST"
            matched=$((matched + 1))
            found=true
            break
        done < <(fdfind -t f -g "$clean_name" "$SRC_TELEPHONE" 2>/dev/null)

        if [[ "$found" != true ]]; then
            unmatched=$((unmatched + 1))
        fi
    done

    log_print "Manifest initialized: $matched matched, $unmatched unmatched (unmatched = pre-kdrive files, safe to ignore)"
}
