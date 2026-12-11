<img src="docs/icon.png" width="128" alt="Koma app icon">

# Koma (コマ)

**Fast RAW photo culling and copying for macOS.**

Named after *koma* (コマ, a film/photo frame in Japanese), Koma is an open-source macOS app forked from [Pitpick](https://github.com/woutervellekooppixel/pitpick) by Wouter Vellekoop. It displays the camera's embedded JPEG straight out of RAW files (CR3, ARW, NEF, RAF, ORF, RW2, DNG, JPG, HEIC, TIFF) so you can browse, check 100% focus, tag picks, and copy selections without catalogs or slow RAW development.

## What's different in Koma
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
| `1`–`5`, `0` | Star ratings / clear stars |
| `6` `7` `8` `9` | Red, yellow, green, blue colour label |
| `⌘Z`, `⇧⌘Z` | Undo / redo tag, stars, or label |
| `←` `→` (`↑` `↓` in grid) | Browse |
| Shift-click, `⌘`-click, Shift-arrows, `⌘A` | Select multiple photos in grid |
| Return or double-click | Toggle loupe / grid |
| Space, `Z`, or click | 100% zoom at cursor; drag to pan |
| `C` | Compare 2–4 photos side by side with linked zoom |
| `P` | Person shown in this photo |
| Esc | Exit 100% zoom, return to grid, or clear selection |
| `⌘T` | Toggle Tagged Only filter |
| `⌥⌘1`–`⌥⌘5`, `⌥⌘0` | Filter by minimum stars / show all |
| Caps Lock | Auto-advance to next photo after tagging/rating |
| `⌘+` / `⌘-` | Larger / smaller thumbnails |
| `Tab` | Show or hide the side panel |

## Build from Source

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

## Credits & License

- Forked from [Pitpick](https://github.com/woutervellekooppixel/pitpick) by [Wouter Vellekoop](https://wouter.photo).
- Includes [ExifTool](https://exiftool.org) by Phil Harvey and, on Apple Silicon, [libjpeg-turbo](https://libjpeg-turbo.org). This software is based in part on the work of the Independent JPEG Group. See [THIRD-PARTY.md](THIRD-PARTY.md).
- Licensed under the **MIT License**. See [LICENSE](LICENSE).
