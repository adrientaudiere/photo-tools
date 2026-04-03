# AGENTS.md — Context for AI coding agents

This file provides context and conventions to help AI agents work on this codebase.

## Project overview

Three bash scripts for personal photo library management on Linux, designed around
a cloud-synced phone folder (Infomaniak kDrive). All scripts share the same style
and conventions.

## Repository layout

```
photo-tools/
├── photolib/
│   ├── photolib.sh              # Main orchestrator — argument parsing + main loop only
│   ├── photolib_functions.sh    # All worker functions (sourced by photolib.sh)
│   └── photolib.conf.example    # Config template (real conf is gitignored)
├── enhance_photos.sh            # Standalone AI upscaling script
├── remove_redeye.sh             # Standalone red-eye correction script
├── README.md
└── AGENTS.md
```

`photolib.conf` (gitignored) is the live config with real paths. It is sourced by
`photolib.sh` at startup. `photolib_functions.sh` is also sourced — it must not be
executed directly.

## Coding conventions

- `set -euo pipefail` in every script
- All `exiftool` calls end with `2>/dev/null || true` — exiftool exits 1 on minor
  tag warnings (non-writable tags, unknown fields), which kills the script under `set -e`
- Atomic writes everywhere: write to `$dest.tmp`, then `mv` to `$dest` on success
- `fdfind` (not `find`), `rg` (not `grep`) for searches
- Progress spinners: run process in background (`&`), poll with `kill -0 $pid`, then
  `wait $pid || ok=false` to capture exit code
- Locale-safe float rounding: use `awk "BEGIN { printf \"%.0f\", $val }"` not `printf "%.0f"`
  (bash printf inherits LC_NUMERIC and may reject `.` as decimal separator)

## photolib architecture

### Separation of concerns

`photolib.sh` contains only: argument parsing, logging setup, prerequisite checks,
mode dispatch (one `if` block per special mode), file collection, manifest loading,
and the main processing loop. All business logic lives in `photolib_functions.sh`.

### Key functions in photolib_functions.sh

| Function | Purpose |
|---|---|
| `is_photo / is_video / is_gif` | Extension type checks |
| `normalize_ext` | Normalises extension for output filename (jpeg→jpg, MOV→mp4) |
| `resolve_output_name` | Collision resolution; sets `RESOLVE_RESULT` and `RESOLVE_STATUS` globals |
| `set_exif_tags` | Writes Subject/Keywords from source path + date from filename |
| `get_relative_path` | Returns the subfolder path relative to source root |
| `process_photo` | Archive original + resize/enhance + EXIF + manifest |
| `process_video` | Archive original + ffmpeg re-encode + EXIF + manifest |
| `process_gif` | Archive original + copy as-is + EXIF + manifest |
| `reconvert_from_archive` | Reconverts existing light files from originals |
| `finalize_sources` | Archives + deletes Telephone/ originals after reconvert |
| `archive_orphans` | Copies light files with no archive original to DEST_ARCHIVE |
| `cleanup_dest` | One-time normalisation of extensions in destination |
| `init_manifest` | Bootstraps manifest from existing destination files |

### Globals used across functions

`DRY_RUN`, `LIMIT`, `DELETE_SOURCE` — set in photolib.sh, read in functions.
`COUNT_DEDUP` — incremented in process_* functions, read in main loop.
`LOG_FILE`, `MANIFEST` — set in photolib.conf / photolib.sh.

### Manifest

One absolute source path per line. Loaded into a bash associative array at startup
for O(1) lookup. Files are added only after successful processing. Failed files are
not added → they retry on next run.

### Collision resolution (`resolve_output_name`)

When a destination file already exists:
1. Check byte-identity with `cmp -s` (photos only — videos too slow)
2. If identical → `RESOLVE_STATUS=dedup`, skip
3. If different → try `name_2.ext`, `name_3.ext`, etc., checking identity at each step

Folder-based suffixes (e.g. `__evanne`, `__opencam`) were used in an earlier version
but were removed. The current approach uses numeric counters only; folder info is
stored exclusively in EXIF tags.

## enhance_photos.sh and remove_redeye.sh conventions

Both standalone scripts follow the same pattern:
1. Argument parsing with `while [[ $# -gt 0 ]]; do case "$1" in ...`
2. Prerequisite check (skip for `--dry-run`)
3. File collection: `fdfind` for untagged, `exiftool -if` batch for tagged
4. Summary print
5. Processing loop with spinner per file

**Tag filtering** uses a batch `exiftool` call (much faster than per-file):
```bash
exiftool -r -q -if "\$keywords =~ /\Q${TAG}\E/i or \$subject =~ /\Q${TAG}\E/i" \
    -p '$filepath' -ext jpg -ext jpeg -ext png "$INPUT_DIR"
```

**Spinner pattern** (shared across all three scripts):
```bash
some_command ... &
pid=$!
while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
wait "$pid" || ok=false
```

## Adding a new standalone script

Follow the structure of `remove_redeye.sh`:
- Header comment block with Usage and options (used by `usage()` via `head | tail`)
- `set -euo pipefail`
- Variables declared at top
- Standard options: `-o`, `-t`, `--recursive`, `--dry-run`, `-h/--help`
- Prerequisite check skipped when `DRY_RUN=true`
- File collection block (copy from existing script)
- Spinner per file

## Adding a new mode to photolib.sh

1. Add the flag to the argument parser in `photolib.sh` (new variable + case entry)
2. Add the dispatch block after the other special-mode blocks (before "Build list of source files")
3. Implement the function in `photolib_functions.sh`
4. Update the help comment at the top of `photolib.sh`
5. Update `README.md` and this file

## Known edge cases

- `fdfind --max-depth 1` scans root only by default; `--recursive` removes the limit
- GIF files are copied without resize (animation frames would break with convert resize)
- `exiftool` on MP4 files writes to XMP sidecar by default; `-P -overwrite_original`
  forces in-place write to the file itself
- `printf "%.0f"` is locale-dependent on French systems; always use `awk` for rounding
- The `reconvert_from_archive` function uses a bash associative array as a source index
  (normalized basename → path). SRC_TELEPHONE is indexed first so it takes priority
  over SRC_ARCHIVES on name collision.
