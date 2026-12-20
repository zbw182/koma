<img src="docs/icon.png" width="128" alt="Koma app icon">

# Koma (コマ)

**Fast RAW photo culling and copying for macOS and Windows.**

Named after *koma* (コマ, a film/photo frame in Japanese), Koma is an open-source photo culler forked from [Pitpick](https://github.com/woutervellekooppixel/pitpick) by Wouter Vellekoop. It displays the camera's embedded JPEG straight out of RAW files (CR3, ARW, NEF, RAF, ORF, RW2, DNG, JPG, HEIC, TIFF) so you can browse, check 100% focus, tag picks, and copy selections without catalogs or slow RAW development.

- **macOS (`src/`):** Native Swift / SwiftUI / Core Image / Apple Vision app (macOS 14+).
- **Windows ([`windows/`](windows/)):** Standalone pure-Rust native GUI app (`eframe`/`egui`, `zune-jpeg`, `rayon`) with zero external runtime dependencies.

## What's different in Koma
- **Washi & sumi UI** — warm *washi*-paper gallery surface, *sumi*-ink typography and `「` `」` viewfinder brackets matching the app icon; press **`B`** to toggle the loupe and compare views between paper and dark ink.
- **Film Look & `.cube` 3D LUTs (`L`)** — GPU-accelerated Core Image film emulation with 9 skin-preserving built-in stocks (**90s Cinema**, **Kowloon Red**, **Tokyo Night**, **Jade Cinema**, **Editorial Slide**, **Tungsten 800**, **Sunburst Gold**, **Velvet 400**, **Sumi B&W**) plus custom **`.cube` 3D LUT** loading, **Strength**, **35mm Grain**, and warm halation **Bloom** sliders. Preview live in the Loupe (`L`) and bake directly into **Camera JPEG** exports without ever touching original RAWs. Matching native RAW presets for Adobe Lightroom are included in [`lightroom/`](lightroom/).
- **Local People Filtering (`P`)** — On-device face detection and people clustering powered entirely by Apple's built-in Vision framework (zero cloud uploads, zero bundled third-party ML weights).
- **Sony ARW fast path** — Sony `.ARW` (and Nikon `.NEF`, Pentax `.PEF`) get the same treatment as Canon `.CR3`: Koma reads the camera's full-size embedded JPEG (8640×5760 on an A1 II) straight out of the file and decodes it on several cores with libjpeg-turbo, so browsing stays sharp, 100% zoom is instant and **Camera JPEG** export works without developing the raw.
- **Camera info (`I`)** — shutter speed, aperture, ISO, exposure compensation, focal length and lens under every photo in the loupe and in compare.
- **Focus peaking (`F`) and clipping (`J`)** — sharp edges in green; clipped highlights in red and crushed shadows in blue. Computed in the background and drawn over the photo, also when zoomed.
- **Move to Trash (`⌘⌫`)** — sends the photo (or grid selection) with its JPG twin and XMP to the macOS Trash. `⌘Z` puts it back. Never deletes, and never touches memory cards or read-only folders.
- **Simple side panel (`⇧⌘P`)** — just culling, filters and copying by default; ingest, job metadata, renaming and the metadata template are one click away.
- **`⌘Y` Copy Selection to Folder…** — pick or create a destination folder and copy your tagged (or grid-selected) photos byte-for-byte with original filenames and intact camera EXIF, with no required IPTC metadata or naming templates.
- **Copy confirmation sheet** — every copy/export shows a clear completion dialog with copied/skipped/error counts and a one-click **Show in Finder** button.
- **Metadata-optional copying** — *Rename* and *Write metadata* default to off in the Copy Selection panel, and leaving the subfolder box blank copies directly into your chosen destination folder.
- **Command Line Tools compatible build** — builds cleanly with Xcode Command Line Tools alone (no full Xcode / SwiftUI macro plugin required).

## Key Features
- **Instant RAW browsing & 100% zoom:** Multi-core decoding on Apple Silicon via hardware JPEG decoding + [libjpeg-turbo](https://libjpeg-turbo.org), with directional preloading and side-by-side burst comparison (`C`).
- **Non-destructive:** Never modifies original RAW files, never overwrites existing files, and never deletes anything. Tags, stars, and colour labels are stored in Photo Mechanic / Lightroom-compatible `.xmp` sidecars (or kept in memory when viewing directly on a memory card).
- **Optional full ingest, IPTC metadata, renaming & Camera JPEG export:** All upstream Pitpick features remain available in the side panel (`Tab`).

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `T` | Tag / untag |
| `⌘Y` | Copy tagged (or selected) photos to a folder |
| `⌘⌫` | Move to Trash (undo with `⌘Z`) |
| `I` | Camera info (shutter, aperture, ISO, focal length, lens) |
| `F` | Focus peaking |
| `J` | Highlight and shadow clipping |
| `B` | Toggle loupe / compare background (washi paper or dark ink) |
| `L` | Toggle Film Look / `.cube` LUT preview |
| `1`–`5`, `0` | Star ratings / clear stars |
| `6` `7` `8` `9` | Red, yellow, green, blue colour label |
| `⌘Z`, `⇧⌘Z` | Undo / redo tag, stars, or label |
| `←` `→` (`↑` `↓` in grid) | Browse |
| Shift-click, `⌘`-click, Shift-arrows, `⌘A` | Select multiple photos in grid |
| Return or double-click | Toggle loupe / grid |
| Space, `Z`, or click | Toggle 100% zoom at cursor; drag to pan |
| Pinch, `+` / `-`, `⌘+` / `⌘-`, `⌘0`, or `⌘`/⌥+Scroll | Incremental zoom (Fit up to 400%) and Zoom to Fit in Loupe & Compare |
| `C` | Compare 2–4 photos side by side with linked zoom |
| `P` | Person shown in this photo |
| Esc | Exit 100% zoom, return to grid, or clear selection |
| `⌘T` | Toggle Tagged Only filter |
| `⌥⌘1`–`⌥⌘5`, `⌥⌘0` | Filter by minimum stars / show all |
| Caps Lock | Auto-advance to next photo after tagging/rating |
| `⌘+` / `⌘-` | Larger / smaller thumbnails |
| `Tab` | Show or hide the side panel |
| `⇧⌘P` | Simple / full side panel |

## Install

### macOS (14 or later, Apple Silicon or Intel)

In Terminal, in one line:

```sh
curl -fsSL https://github.com/zbw182/koma/releases/latest/download/Koma.zip -o /tmp/Koma.zip && ditto -x -k /tmp/Koma.zip /Applications && open /Applications/Koma.app
```

Or download `Koma.zip` from [Releases](../../releases/latest) and move `Koma.app` to Applications. The app is not notarized, so the first time macOS blocks it: open System Settings > Privacy & Security and click **Open Anyway**.

### Windows (x64)

Download `Koma-Windows.zip` from [Releases](../../releases/latest), extract it, and run `Koma.exe`. No installer or extra runtime is required.

Releases for both macOS and Windows are built automatically by GitHub Actions from every `v*` tag.

## Build from Source

### macOS

Requires macOS 14 (Sonoma) or later and Xcode Command Line Tools (`xcode-select --install`), plus `exiftool` from Homebrew if you want XMP writing bundled inside the app:

```sh
brew install exiftool
./build.sh            # universal app in build/Koma.app, zip in dist/Koma.zip
./build.sh quick      # Apple Silicon only, faster
```

Install locally:

```sh
ditto build/Koma.app /Applications/Koma.app && open /Applications/Koma.app
```

> Note: Local builds are ad-hoc signed (`codesign --sign -`). If you download a zip via browser on another Mac, use Terminal (`curl`/`ditto`) or System Settings > Privacy & Security > **Open Anyway**.

### Windows (Pure Rust)

Requires Rust stable (`rustup`):

```powershell
cd windows
cargo build --release
# Output: windows\target\release\Koma.exe
```

See [`windows/README.md`](windows/README.md) for cross-compiling from Linux/WSL.

## Credits & License

- Forked from [Pitpick](https://github.com/woutervellekooppixel/pitpick) by [Wouter Vellekoop](https://wouter.photo).
- Includes [ExifTool](https://exiftool.org) by Phil Harvey and, on Apple Silicon, [libjpeg-turbo](https://libjpeg-turbo.org). This software is based in part on the work of the Independent JPEG Group. See [THIRD-PARTY.md](THIRD-PARTY.md).
- Licensed under the **MIT License**. See [LICENSE](LICENSE).
