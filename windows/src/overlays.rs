//! Focus peaking (F) and highlight/shadow clipping (J) overlays computed in parallel with rayon.

use rayon::prelude::*;

/// Blend focus peaking (bright green on sharp Sobel edges) and/or clipping (red highlights, blue shadows)
/// directly onto an RGB8 buffer.
pub fn apply_overlays(rgb: &mut [u8], w: u32, h: u32, focus_peaking: bool, clipping: bool) {
    if !focus_peaking && !clipping {
        return;
    }
    let wi = w as usize;
    let hi = h as usize;
    if wi < 3 || hi < 3 {
        return;
    }

    // Precompute luminance if focus peaking is active
    let luma: Vec<u8> = if focus_peaking {
        let mut l = vec![0u8; wi * hi];
        l.par_chunks_mut(wi).enumerate().for_each(|(y, row)| {
            let base = y * wi * 3;
            for x in 0..wi {
                let i = base + x * 3;
                let r = rgb[i] as u32;
                let g = rgb[i + 1] as u32;
                let b = rgb[i + 2] as u32;
                row[x] = ((r * 54 + g * 183 + b * 19) >> 8) as u8;
            }
        });
        l
    } else {
        Vec::new()
    };

    let row_bytes = wi * 3;
    rgb.par_chunks_mut(row_bytes).enumerate().for_each(|(y, row)| {
        for x in 0..wi {
            let i = x * 3;
            let r = row[i];
            let g = row[i + 1];
            let b = row[i + 2];

            if clipping {
                if r >= 252 && g >= 252 && b >= 252 {
                    row[i] = 240;
                    row[i + 1] = 32;
                    row[i + 2] = 32;
                    continue;
                } else if r <= 3 && g <= 3 && b <= 3 {
                    row[i] = 32;
                    row[i + 1] = 110;
                    row[i + 2] = 245;
                    continue;
                }
            }

            if focus_peaking && y > 0 && y + 1 < hi && x > 0 && x + 1 < wi {
                let tl = luma[(y - 1) * wi + (x - 1)] as i32;
                let tc = luma[(y - 1) * wi + x] as i32;
                let tr = luma[(y - 1) * wi + (x + 1)] as i32;
                let ml = luma[y * wi + (x - 1)] as i32;
                let mr = luma[y * wi + (x + 1)] as i32;
                let bl = luma[(y + 1) * wi + (x - 1)] as i32;
                let bc = luma[(y + 1) * wi + x] as i32;
                let br = luma[(y + 1) * wi + (x + 1)] as i32;

                let gx = -tl + tr - 2 * ml + 2 * mr - bl + br;
                let gy = -tl - 2 * tc - tr + bl + 2 * bc + br;
                let mag = gx.abs() + gy.abs();
                if mag > 165 {
                    row[i] = 48;
                    row[i + 1] = 240;
                    row[i + 2] = 88;
                }
            }
        }
    });
}
