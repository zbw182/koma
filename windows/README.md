# Koma for Windows (Pure Rust)

Standalone native Windows build of **Koma (コマ)** written in pure Rust (`eframe`/`egui`, `zune-jpeg`, `rayon`), with zero external runtime dependencies.

## Features
- **Instant RAW browsing & 100% zoom:** Extracts embedded full-size & preview JPEGs directly from Canon `.CR3`, Sony `.ARW`, Nikon `.NEF`, Pentax `.PEF`, Fujifilm `.RAF`, Olympus `.ORF`, Panasonic `.RW2`, `.DNG`, plus `.JPG`/`.PNG`/`.TIFF`/`.WEBP`, decoded in parallel with `zune-jpeg` + `rayon`.
- **Washi & Sumi UI:** Warm *washi*-paper gallery surface, *sumi*-ink typography, `「」` viewfinder brackets, and `B` toggle for dark ink loupe.
- **Film Look & `.cube` 3D LUTs (`L`):** All 9 skin-preserving built-in 33×33×33 3D LUT stocks (**90s Cinema**, **Kowloon Red**, **Tokyo Night**, **Jade Cinema**, **Editorial Slide**, **Tungsten 800**, **Sunburst Gold**, **Velvet 400**, **Sumi B&W**), custom `.cube` loading, **Strength**, **35mm Grain**, and **Bloom** sliders, plus **Export Camera JPEGs** with Film Look baked in.
- **Loupe tools:** Camera EXIF HUD (`I`), Focus Peaking (`F`), Highlight/Shadow Clipping (`J`), and 2–4 photo side-by-side Compare (`C`) with linked zoom.
- **Non-destructive culling:** Photo Mechanic / Lightroom-compatible `.xmp` sidecars (`T` tag, `1`–`5` stars, `6`–`9` color labels, `Ctrl+Z` / `Ctrl+Shift+Z` undo/redo), Copy Selection to Folder (`Ctrl+Y`), and Move to Recycle Bin (`Ctrl+Backspace`).

## Build from Source

On Windows (MSVC):
```powershell
cd windows
cargo build --release
# Output: windows\target\release\Koma.exe
```

Cross-compile from Linux (WSL / Ubuntu):
```sh
rustup target add x86_64-pc-windows-gnu
cd windows
cargo build --release --target x86_64-pc-windows-gnu
# Output: windows/target/x86_64-pc-windows-gnu/release/Koma.exe
```
