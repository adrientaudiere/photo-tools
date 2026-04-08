# photo-tools

A collection of bash scripts for managing, enhancing, and correcting a personal photo library.

## Scripts

| Script | Purpose |
|---|---|
| `photolib/photolib.sh` | Incremental photo library management (archive + resize) |
| `enhance_photos.sh` | AI upscaling via Upscayl CLI |
| `remove_redeye.sh` | Automated red-eye correction via ImageMagick |

---

## photolib.sh

Manages a photo library from a cloud-synced phone folder. For each new file it:
1. Archives the original flat into `archives_photos_originales/`
2. Creates a resized + auto-enhanced light version in `phototeque_adrien/`
3. Writes EXIF tags (source folder → Subject/Keywords, date from filename if missing)
4. Deletes the source from `Telephone/` after successful processing

Designed to be run incrementally: already-processed files are tracked in a manifest
and skipped on subsequent runs.

### Prerequisites

```bash
sudo apt install libimage-exiftool-perl fd-find imagemagick ffmpeg
```

### Setup

```bash
cp photolib/photolib.conf.example photolib/photolib.conf
# Edit photolib.conf and set KDRIVE to your cloud drive mount point
```

### Usage

```
photolib/photolib.sh [OPTIONS]

Options:
  --dry-run            Preview what would be processed, without writing
  --limit N            Process only the first N new files (for testing)
  --include-archives   Also process archives_photos_originales as source
  --init-manifest      Bootstrap manifest from existing destination files
  --cleanup-dest       Normalize extensions in destination (one-time)
  --reconvert          Reconvert phototeque_adrien files using originals from Telephone/
                       and archives_photos_originales/ (both sources searched automatically)
  --finalize-sources   Archive Telephone/ originals + delete them (after --reconvert)
  --archive-orphans    Copy light versions with no original into archives_photos_originales/
  --force FILE         Reprocess a specific source file
  --no-delete          Keep source files in Telephone/ after processing
```

### Typical first run

```bash
# 1. Preview
photolib/photolib.sh --dry-run --limit 10

# 2. Process a small batch to verify output quality
photolib/photolib.sh --limit 20

# 3. Full run
photolib/photolib.sh
```

### File types handled

| Type | Processing |
|---|---|
| JPG / JPEG / PNG | Resize to max 2000×2000, auto-level, quality 85 |
| MP4 / MOV | H.264 re-encode, CRF 23, AAC 128k |
| GIF | Copied as-is (no compression) |

### Safety guarantees

- **Never modifies source files** — only copies/converts into destination folders
- **No overwrite** — checks before writing; existing destination files are never overwritten
- **Atomic writes** — all files written to `.tmp` first, renamed on success
- **Manifest-based dedup** — byte-identical files are detected and skipped
- **Zero `rm` commands on source** — source deletion only after successful archive + convert

---

## enhance_photos.sh

AI upscaling of photos using the [Upscayl](https://upscayl.org/) CLI.

### Prerequisites

- [Upscayl](https://upscayl.org/) installed at `/opt/Upscayl/`
- `fdfind` (fd-find), `exiftool` (optional, for `-t` tag filter)

### Usage

```
enhance_photos.sh [OPTIONS] INPUT_DIR

Options:
  -o DIR              Output directory (default: INPUT_DIR/enhanced_2x/ or enhanced_4x/)
  -t TAG              Only process photos tagged with TAG (checks EXIF Keywords/Subject)
  -n MODEL [MODEL…]   One or more model names (default: remacri-4x)
  -4                  Use 4x output (default: 2x)
  --recursive         Also process photos in subdirectories (default: root only)
  --blur-only [N]     Only process blurry photos (Laplacian score < N, default: 20)
  --blur-scan         Scan and print blur scores for all files (no upscaling)
  --dry-run           Preview what would be processed, without writing
```

### Examples

```bash
# Scan blur scores to calibrate threshold
enhance_photos.sh --blur-scan /path/to/photos

# Upscale all blurry photos (score < 15) with two models for comparison
enhance_photos.sh --blur-only 15 -n remacri-4x ultrasharp-4x /path/to/photos

# Upscale photos tagged "portrait" at 4x
enhance_photos.sh -4 -t portrait /path/to/phototeque_adrien
```

### Available models (default Upscayl install)

`remacri-4x` (default), `ultrasharp-4x`, `ultramix-balanced-4x`, `high-fidelity-4x`,
`upscayl-standard-4x`, `upscayl-lite-4x`, `digital-art-4x`

The model name is appended to the output filename (`photo_remacri-4x.jpg`) so you can
run multiple models and compare results side-by-side.

---

## remove_redeye.sh

Removes red-eye from photos using ImageMagick's per-pixel channel correction.

### Prerequisites

```bash
sudo apt install imagemagick fdfind
```

### Usage

```
remove_redeye.sh [OPTIONS] INPUT_DIR

Options:
  -o DIR           Output directory (default: INPUT_DIR/redeye_fixed/)
  -t TAG           Only process photos tagged with TAG
  --threshold N    Red dominance ratio (default: 2.0)
                   Lower = more aggressive, higher = more selective
  --recursive      Also process subdirectories
  --dry-run        Preview without writing
```

### Algorithm

For each pixel: if `red > threshold × green` AND `red > threshold × blue`,
the red channel is replaced with `(green + blue) / 2`. This desaturates the
red-eye glow while preserving natural skin tones.

**Tuning the threshold:**
- Start with the default `2.0`
- Lower to `1.5` if red eyes are not fully corrected
- Raise to `2.5` if natural reds (lips, clothing) are being affected

### Example

```bash
# Preview
remove_redeye.sh --dry-run /path/to/photos

# Fix red-eye in photos tagged "family"
remove_redeye.sh -t family /path/to/phototeque_adrien

# More aggressive correction
remove_redeye.sh --threshold 1.5 /path/to/photos
```

---

## Digikam integration

All scripts preserve and write standard EXIF/IPTC fields (`Subject`, `Keywords`,
`DateTimeOriginal`) that Digikam reads natively. The `.db` database files created
by Digikam are excluded from all processing.

After running any script, trigger a rescan in Digikam:
**Album > Rescan for new items**
