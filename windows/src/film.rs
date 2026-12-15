//! Exact 1:1 Rust port of Koma's FilmLook.swift:
//! - 9 skin-preserving built-in 33x33x33 3D LUT film stocks
//! - Standard .cube 3D LUT parser (DaVinci Resolve, Photoshop, etc.)
//! - Strength blend, soft warm highlight bloom / halation, and 35mm luminance-weighted film grain
//! - Multi-core evaluation via rayon for instant live preview & Camera JPEG export.

use std::collections::HashMap;
use std::f32::consts::PI;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use rayon::prelude::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FilmPreset {
    None,
    Cinema90s,
    KowloonRed,
    TokyoNight,
    JadeCinema,
    EditorialSlide,
    Tungsten800,
    SunburstGold,
    Velvet400,
    SumiBW,
    Custom,
}

impl FilmPreset {
    pub const BUILTINS: [FilmPreset; 9] = [
        FilmPreset::Cinema90s,
        FilmPreset::KowloonRed,
        FilmPreset::TokyoNight,
        FilmPreset::JadeCinema,
        FilmPreset::EditorialSlide,
        FilmPreset::Tungsten800,
        FilmPreset::SunburstGold,
        FilmPreset::Velvet400,
        FilmPreset::SumiBW,
    ];

    pub fn label(self) -> &'static str {
        match self {
            FilmPreset::None => "Off",
            FilmPreset::Cinema90s => "90s Cinema",
            FilmPreset::KowloonRed => "Kowloon Red",
            FilmPreset::TokyoNight => "Tokyo Night",
            FilmPreset::JadeCinema => "Jade Cinema",
            FilmPreset::EditorialSlide => "Editorial Slide",
            FilmPreset::Tungsten800 => "Tungsten 800",
            FilmPreset::SunburstGold => "Sunburst Gold",
            FilmPreset::Velvet400 => "Velvet 400",
            FilmPreset::SumiBW => "Sumi B&W",
            FilmPreset::Custom => "Custom .cube",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct FilmSettings {
    pub preset: FilmPreset,
    pub custom_cube: Option<PathBuf>,
    pub strength: f32,
    pub grain: f32,
    pub bloom: f32,
}

impl Default for FilmSettings {
    fn default() -> Self {
        Self {
            preset: FilmPreset::None,
            custom_cube: None,
            strength: 0.85,
            grain: 0.15,
            bloom: 0.12,
        }
    }
}

impl FilmSettings {
    pub fn is_active(&self) -> bool {
        if self.preset == FilmPreset::None {
            return self.grain > 0.005 || self.bloom > 0.005;
        }
        if self.preset == FilmPreset::Custom && self.custom_cube.is_none() {
            return self.grain > 0.005 || self.bloom > 0.005;
        }
        self.strength > 0.005 || self.grain > 0.005 || self.bloom > 0.005
    }

    pub fn cache_key(&self) -> String {
        let s = (self.strength * 100.0).round() as i32;
        let g = (self.grain * 100.0).round() as i32;
        let b = (self.bloom * 100.0).round() as i32;
        let p = match self.preset {
            FilmPreset::Custom => self
                .custom_cube
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default(),
            other => other.label().to_string(),
        };
        format!("{p}-{s}-{g}-{b}")
    }
}

#[derive(Clone)]
pub struct CubeLut {
    pub dim: usize,
    /// RGB float triplets in standard .cube order (R fastest, then G, then B).
    pub data: Vec<[f32; 3]>,
}

impl CubeLut {
    #[inline]
    pub fn sample(&self, r: f32, g: f32, b: f32) -> (f32, f32, f32) {
        let max_i = (self.dim - 1) as f32;
        let rf = (r.clamp(0.0, 1.0)) * max_i;
        let gf = (g.clamp(0.0, 1.0)) * max_i;
        let bf = (b.clamp(0.0, 1.0)) * max_i;

        let r0 = (rf as usize).min(self.dim - 1);
        let g0 = (gf as usize).min(self.dim - 1);
        let b0 = (bf as usize).min(self.dim - 1);
        let r1 = (r0 + 1).min(self.dim - 1);
        let g1 = (g0 + 1).min(self.dim - 1);
        let b1 = (b0 + 1).min(self.dim - 1);

        let dr = rf - r0 as f32;
        let dg = gf - g0 as f32;
        let db = bf - b0 as f32;

        let d = self.dim;
        let d2 = d * d;
        let at = |ri: usize, gi: usize, bi: usize| self.data[bi * d2 + gi * d + ri];

        let c000 = at(r0, g0, b0);
        let c100 = at(r1, g0, b0);
        let c010 = at(r0, g1, b0);
        let c110 = at(r1, g1, b0);
        let c001 = at(r0, g0, b1);
        let c101 = at(r1, g0, b1);
        let c011 = at(r0, g1, b1);
        let c111 = at(r1, g1, b1);

        let lerp3 = |a: [f32; 3], b: [f32; 3], t: f32| -> [f32; 3] {
            [
                a[0] + (b[0] - a[0]) * t,
                a[1] + (b[1] - a[1]) * t,
                a[2] + (b[2] - a[2]) * t,
            ]
        };

        let c00 = lerp3(c000, c100, dr);
        let c10 = lerp3(c010, c110, dr);
        let c01 = lerp3(c001, c101, dr);
        let c11 = lerp3(c011, c111, dr);
        let c0 = lerp3(c00, c10, dg);
        let c1 = lerp3(c01, c11, dg);
        let c = lerp3(c0, c1, db);
        (c[0], c[1], c[2])
    }
}

static BUILTIN_CACHE: OnceLock<Mutex<HashMap<FilmPreset, Arc<CubeLut>>>> = OnceLock::new();
static CUSTOM_CACHE: OnceLock<Mutex<HashMap<PathBuf, Arc<CubeLut>>>> = OnceLock::new();

pub fn get_lut(settings: &FilmSettings) -> Option<Arc<CubeLut>> {
    match settings.preset {
        FilmPreset::None => None,
        FilmPreset::Custom => {
            let path = settings.custom_cube.as_ref()?;
            let cache = CUSTOM_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
            if let Some(lut) = cache.lock().unwrap().get(path) {
                return Some(Arc::clone(lut));
            }
            let text = std::fs::read_to_string(path).ok()?;
            let lut = Arc::new(parse_cube(&text)?);
            let mut guard = cache.lock().unwrap();
            if guard.len() > 16 {
                guard.clear();
            }
            guard.insert(path.clone(), Arc::clone(&lut));
            Some(lut)
        }
        preset => {
            let cache = BUILTIN_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
            if let Some(lut) = cache.lock().unwrap().get(&preset) {
                return Some(Arc::clone(lut));
            }
            let lut = Arc::new(build_builtin_lut(preset));
            cache.lock().unwrap().insert(preset, Arc::clone(&lut));
            Some(lut)
        }
    }
}

pub fn parse_cube(text: &str) -> Option<CubeLut> {
    let mut dim = 0usize;
    let mut dmin = [0.0f32; 3];
    let mut dmax = [1.0f32; 3];
    let mut vals: Vec<[f32; 3]> = Vec::new();

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        match parts[0].to_ascii_uppercase().as_str() {
            "LUT_3D_SIZE" if parts.len() >= 2 => {
                dim = parts[1].parse().ok()?;
            }
            "DOMAIN_MIN" if parts.len() >= 4 => {
                dmin = [
                    parts[1].parse().unwrap_or(0.0),
                    parts[2].parse().unwrap_or(0.0),
                    parts[3].parse().unwrap_or(0.0),
                ];
            }
            "DOMAIN_MAX" if parts.len() >= 4 => {
                dmax = [
                    parts[1].parse().unwrap_or(1.0),
                    parts[2].parse().unwrap_or(1.0),
                    parts[3].parse().unwrap_or(1.0),
                ];
            }
            "TITLE" | "LUT_1D_SIZE" => continue,
            _ if parts.len() >= 3 => {
                if let (Ok(r), Ok(g), Ok(b)) = (
                    parts[0].parse::<f32>(),
                    parts[1].parse::<f32>(),
                    parts[2].parse::<f32>(),
                ) {
                    let norm = |v: f32, lo: f32, hi: f32| {
                        let span = (hi - lo).max(1e-6);
                        ((v - lo) / span).clamp(0.0, 1.0)
                    };
                    vals.push([
                        norm(r, dmin[0], dmax[0]),
                        norm(g, dmin[1], dmax[1]),
                        norm(b, dmin[2], dmax[2]),
                    ]);
                }
            }
            _ => {}
        }
    }

    if (2..=65).contains(&dim) && vals.len() == dim * dim * dim {
        Some(CubeLut { dim, data: vals })
    } else {
        None
    }
}

/// Apply Film Look (Bloom + 3D LUT + Strength + 35mm Grain) to an RGB8 image in parallel.
pub fn apply_film_rgb(rgb: &[u8], w: u32, h: u32, settings: &FilmSettings) -> Vec<u8> {
    if !settings.is_active() {
        return rgb.to_vec();
    }

    let mut work = rgb.to_vec();

    // 1. Soft warm highlight bloom / halation (fast downsampled box blur blended into highlights)
    if settings.bloom > 0.005 {
        apply_bloom(&mut work, w, h, settings.bloom, settings.preset);
    }

    // 2. 3D LUT + Strength + 35mm luminance-weighted film grain (single parallel pass)
    let lut = if settings.strength > 0.005 {
        get_lut(settings)
    } else {
        None
    };
    let strength = settings.strength.clamp(0.0, 1.0);
    let grain = settings.grain.clamp(0.0, 1.0);
    let is_bw = settings.preset == FilmPreset::SumiBW;

    let row_bytes = (w as usize) * 3;
    work.par_chunks_mut(row_bytes).enumerate().for_each(|(y, row)| {
        for x in 0..(w as usize) {
            let idx = x * 3;
            let r0 = row[idx] as f32 / 255.0;
            let g0 = row[idx + 1] as f32 / 255.0;
            let b0 = row[idx + 2] as f32 / 255.0;

            let (mut r, mut g, mut b) = if let Some(ref l) = lut {
                let (lr, lg, lb) = l.sample(r0, g0, b0);
                (
                    r0 + (lr - r0) * strength,
                    g0 + (lg - g0) * strength,
                    b0 + (lb - b0) * strength,
                )
            } else {
                (r0, g0, b0)
            };

            if grain > 0.005 {
                // Fast deterministic hash noise weighted by midtone luminance (authentic 35mm grain)
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                let weight = 4.0 * lum * (1.0 - lum) + 0.25;
                let n = hash_noise(x as u32, y as u32) * grain * 0.085 * weight;
                if is_bw {
                    r += n;
                    g += n;
                    b += n;
                } else {
                    let n2 = hash_noise(x as u32 ^ 0x9E37_79B9, y as u32) * grain * 0.025 * weight;
                    r += n + n2;
                    g += n;
                    b += n - n2;
                }
            }

            row[idx] = (r.clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
            row[idx + 1] = (g.clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
            row[idx + 2] = (b.clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
        }
    });

    work
}

#[inline]
fn hash_noise(x: u32, y: u32) -> f32 {
    let mut h = x.wrapping_mul(374_761_393).wrapping_add(y.wrapping_mul(668_265_263));
    h = (h ^ (h >> 13)).wrapping_mul(1_274_126_177);
    h ^= h >> 16;
    // Map to [-1.0, 1.0]
    (h as f32 / u32::MAX as f32) * 2.0 - 1.0
}

fn apply_bloom(rgb: &mut [u8], w: u32, h: u32, bloom: f32, preset: FilmPreset) {
    // Downsample 4x for fast highlight glow
    let dw = (w / 4).max(1) as usize;
    let dh = (h / 4).max(1) as usize;
    let mut hi = vec![[0.0f32; 3]; dw * dh];

    for dy in 0..dh {
        let sy = ((dy * 4) as u32).min(h - 1) as usize;
        for dx in 0..dw {
            let sx = ((dx * 4) as u32).min(w - 1) as usize;
            let idx = (sy * w as usize + sx) * 3;
            let r = rgb[idx] as f32 / 255.0;
            let g = rgb[idx + 1] as f32 / 255.0;
            let b = rgb[idx + 2] as f32 / 255.0;
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            let mask = smoothstep(0.68, 0.98, lum);
            hi[dy * dw + dx] = [r * mask, g * mask, b * mask];
        }
    }

    // 2-pass separable box blur (radius 4 on quarter-res = ~16px full-res glow)
    let mut tmp = vec![[0.0f32; 3]; dw * dh];
    let rad = 4isize;
    for _ in 0..2 {
        for y in 0..dh {
            for x in 0..dw {
                let mut acc = [0.0f32; 3];
                let mut cnt = 0.0f32;
                for k in -rad..=rad {
                    let xx = (x as isize + k).clamp(0, dw as isize - 1) as usize;
                    let c = hi[y * dw + xx];
                    acc[0] += c[0];
                    acc[1] += c[1];
                    acc[2] += c[2];
                    cnt += 1.0;
                }
                tmp[y * dw + x] = [acc[0] / cnt, acc[1] / cnt, acc[2] / cnt];
            }
        }
        for y in 0..dh {
            for x in 0..dw {
                let mut acc = [0.0f32; 3];
                let mut cnt = 0.0f32;
                for k in -rad..=rad {
                    let yy = (y as isize + k).clamp(0, dh as isize - 1) as usize;
                    let c = tmp[yy * dw + x];
                    acc[0] += c[0];
                    acc[1] += c[1];
                    acc[2] += c[2];
                    cnt += 1.0;
                }
                hi[y * dw + x] = [acc[0] / cnt, acc[1] / cnt, acc[2] / cnt];
            }
        }
    }

    let warm = if preset == FilmPreset::SumiBW {
        0.0
    } else if preset == FilmPreset::Tungsten800 {
        0.22
    } else {
        0.10
    };
    let intensity = 0.42 * bloom;
    let row_bytes = (w as usize) * 3;
    rgb.par_chunks_mut(row_bytes).enumerate().for_each(|(y, row)| {
        let dy = (y / 4).min(dh - 1);
        for x in 0..(w as usize) {
            let dx = (x / 4).min(dw - 1);
            let glow = hi[dy * dw + dx];
            let idx = x * 3;
            let r = (row[idx] as f32 / 255.0 + glow[0] * intensity * (1.0 + warm)).min(1.0);
            let g = (row[idx + 1] as f32 / 255.0 + glow[1] * intensity * (1.0 - warm * 0.15)).min(1.0);
            let b = (row[idx + 2] as f32 / 255.0 + glow[2] * intensity * (1.0 - warm * 0.55)).min(1.0);
            row[idx] = (r * 255.0 + 0.5) as u8;
            row[idx + 1] = (g * 255.0 + 0.5) as u8;
            row[idx + 2] = (b * 255.0 + 0.5) as u8;
        }
    });
}

// MARK: - 33x33x33 Built-in LUT builder (exact math ported from FilmLook.swift)

#[inline]
fn clamp01(x: f32) -> f32 {
    x.clamp(0.0, 1.0)
}

#[inline]
fn smoothstep(edge0: f32, edge1: f32, x: f32) -> f32 {
    let t = clamp01((x - edge0) / (edge1 - edge0));
    t * t * (3.0 - 2.0 * t)
}

fn rgb_to_hsv(r: f32, g: f32, b: f32) -> (f32, f32, f32) {
    let mx = r.max(g.max(b));
    let mn = r.min(g.min(b));
    let d = mx - mn;
    let mut h = 0.0f32;
    if d > 1e-6 {
        if (mx - r).abs() < 1e-7 {
            h = 60.0 * (((g - b) / d) % 6.0);
        } else if (mx - g).abs() < 1e-7 {
            h = 60.0 * (((b - r) / d) + 2.0);
        } else {
            h = 60.0 * (((r - g) / d) + 4.0);
        }
        if h < 0.0 {
            h += 360.0;
        }
    }
    let s = if mx > 1e-6 { d / mx } else { 0.0 };
    (h, s, mx)
}

fn hsv_to_rgb(h: f32, s: f32, v: f32) -> (f32, f32, f32) {
    let hh = ((h % 360.0) + 360.0) % 360.0;
    let c = v * s;
    let x = c * (1.0 - (((hh / 60.0) % 2.0) - 1.0).abs());
    let m = v - c;
    let (r1, g1, b1) = if hh < 60.0 {
        (c, x, 0.0)
    } else if hh < 120.0 {
        (x, c, 0.0)
    } else if hh < 180.0 {
        (0.0, c, x)
    } else if hh < 240.0 {
        (0.0, x, c)
    } else if hh < 300.0 {
        (x, 0.0, c)
    } else {
        (c, 0.0, x)
    };
    (r1 + m, g1 + m, b1 + m)
}

fn hue_weight(h: f32, center: f32, width: f32) -> f32 {
    let mut d = (h - center).abs();
    if d > 180.0 {
        d = 360.0 - d;
    }
    if d >= width {
        return 0.0;
    }
    let t = 1.0 - d / width;
    t * t * (3.0 - 2.0 * t)
}

fn skin_mask(h: f32, s: f32, y: f32) -> f32 {
    let hw = hue_weight(h, 23.0, 25.0);
    let sw = smoothstep(0.08, 0.24, s) * (1.0 - 0.25 * smoothstep(0.74, 0.96, s));
    let yw = smoothstep(0.10, 0.28, y) * (1.0 - 0.20 * smoothstep(0.88, 0.99, y));
    clamp01(hw * sw * yw)
}

#[allow(clippy::too_many_arguments)]
fn apply_tone_curve(
    r0: f32,
    g0: f32,
    b0: f32,
    floor: f32,
    ceiling: f32,
    contrast: f32,
    knee: f32,
    shoulder_slope: f32,
    luma_blend: f32,
) -> (f32, f32, f32) {
    let curve = |x: f32| -> f32 {
        let s = x + contrast * (2.0 * PI * x - PI).sin() * (1.0 - 0.30 * x);
        let hi = if s > knee {
            knee + (s - knee) * (shoulder_slope - 0.10 * (s - knee))
        } else {
            s
        };
        floor + clamp01(hi) * (ceiling - floor)
    };
    let y0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0;
    let y1 = curve(y0);
    let ratio = if y0 > 1e-4 { y1 / y0 } else { 1.0 };
    let inv = 1.0 - luma_blend;
    (
        luma_blend * (r0 * ratio) + inv * curve(r0),
        luma_blend * (g0 * ratio) + inv * curve(g0),
        luma_blend * (b0 * ratio) + inv * curve(b0),
    )
}

fn build_builtin_lut(preset: FilmPreset) -> CubeLut {
    let dim = 33usize;
    let mut data = Vec::with_capacity(dim * dim * dim);
    for bi in 0..dim {
        let b_in = bi as f32 / (dim - 1) as f32;
        for gi in 0..dim {
            let g_in = gi as f32 / (dim - 1) as f32;
            for ri in 0..dim {
                let r_in = ri as f32 / (dim - 1) as f32;
                let (r, g, b) = match preset {
                    FilmPreset::Cinema90s => eval_cinema_90s(r_in, g_in, b_in),
                    FilmPreset::KowloonRed => eval_kowloon_red(r_in, g_in, b_in),
                    FilmPreset::TokyoNight => eval_tokyo_night(r_in, g_in, b_in),
                    FilmPreset::JadeCinema => eval_jade_cinema(r_in, g_in, b_in),
                    FilmPreset::EditorialSlide => eval_editorial_slide(r_in, g_in, b_in),
                    FilmPreset::Tungsten800 => eval_tungsten_800(r_in, g_in, b_in),
                    FilmPreset::SunburstGold => eval_sunburst_gold(r_in, g_in, b_in),
                    FilmPreset::Velvet400 => eval_velvet_400(r_in, g_in, b_in),
                    FilmPreset::SumiBW => eval_sumi_bw(r_in, g_in, b_in),
                    _ => (r_in, g_in, b_in),
                };
                data.push([clamp01(r), clamp01(g), clamp01(b)]);
            }
        }
    }
    CubeLut { dim, data }
}

fn eval_cinema_90s(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.048, 0.925, 0.072, 0.67, 0.74, 0.72);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 0.0, 24.0) * (1.0 - skin * 0.85);
    let w_green = hue_weight(h, 125.0, 52.0);
    let w_blue = hue_weight(h, 222.0, 50.0);

    let sat_scale = (0.86 - 0.08 * w_red - 0.26 * w_blue - 0.16 * w_green) * (1.0 - skin) + 0.99 * skin;
    s = clamp01(s * sat_scale);
    h += 4.0 * w_red - 1.5 * skin - 12.0 * w_blue + 12.0 * w_green;
    v = clamp01(v * (1.0 + 0.048 * skin - 0.10 * w_blue * s - 0.08 * w_green * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.56).powf(1.65) * (1.0 - 0.92 * skin);
    let hi_w = smoothstep(0.36, 0.94, y);
    let neutral = 1.0 - 0.48 * smoothstep(0.25, 0.78, s);
    let hi_b_scale = 1.0 - 0.65 * skin;

    r += -0.046 * sh_w * neutral + 0.028 * hi_w;
    g += 0.032 * sh_w * neutral + 0.016 * hi_w;
    b += 0.038 * sh_w * neutral - 0.098 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_kowloon_red(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.052, 0.930, 0.068, 0.68, 0.75, 0.74);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 2.0, 26.0) * (1.0 - skin * 0.75);
    let w_yellow = hue_weight(h, 48.0, 28.0);
    let w_green = hue_weight(h, 130.0, 50.0);
    let w_blue = hue_weight(h, 220.0, 48.0);

    let sat_scale = (0.92 + 0.12 * w_red - 0.24 * w_green - 0.30 * w_blue + 0.08 * w_yellow) * (1.0 - skin) + 1.00 * skin;
    s = clamp01(s * sat_scale);
    h += 5.5 * w_red - 2.0 * skin + 14.0 * w_green - 8.0 * w_blue;
    v = clamp01(v * (1.0 + 0.050 * skin - 0.15 * w_green * s - 0.08 * w_red * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.50).powf(1.75) * (1.0 - 0.88 * skin);
    let hi_w = smoothstep(0.38, 0.94, y);
    let hi_b_scale = 1.0 - 0.68 * skin;

    r += 0.032 * sh_w + 0.026 * hi_w;
    g += 0.014 * sh_w + 0.014 * hi_w;
    b += -0.008 * sh_w - 0.086 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_tokyo_night(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.040, 0.945, 0.082, 0.70, 0.76, 0.76);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 0.0, 24.0);
    let w_blue = hue_weight(h, 225.0, 50.0);
    let w_green = hue_weight(h, 120.0, 48.0);

    let sat_scale = (0.82 + 0.16 * w_red - 0.18 * w_blue - 0.28 * w_green) * (1.0 - skin) + 0.98 * skin;
    s = clamp01(s * sat_scale);
    h += -2.0 * skin - 8.0 * w_blue + 8.0 * w_green;
    v = clamp01(v * (1.0 + 0.058 * skin - 0.09 * w_blue * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.54).powf(1.70) * (1.0 - 0.94 * skin);
    let hi_w = smoothstep(0.42, 0.95, y);
    let neutral = 1.0 - 0.45 * smoothstep(0.24, 0.75, s);
    let hi_b_scale = 1.0 - 0.65 * skin;

    r += -0.024 * sh_w * neutral + 0.018 * hi_w;
    g += 0.004 * sh_w * neutral + 0.012 * hi_w;
    b += 0.044 * sh_w * neutral - 0.052 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_jade_cinema(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.044, 0.915, 0.076, 0.66, 0.74, 0.70);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 2.0, 24.0) * (1.0 - skin * 0.85);
    let w_green = hue_weight(h, 125.0, 58.0);
    let w_blue = hue_weight(h, 215.0, 52.0);

    let sat_scale = (0.84 - 0.04 * w_red - 0.14 * w_blue + 0.14 * w_green) * (1.0 - skin) + 1.00 * skin;
    s = clamp01(s * sat_scale);
    h += 3.0 * w_red - 1.8 * skin - 22.0 * w_blue + 16.0 * w_green;
    v = clamp01(v * (1.0 + 0.048 * skin - 0.08 * w_blue * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.62).powf(1.50) * (1.0 - 0.94 * skin);
    let hi_w = smoothstep(0.34, 0.92, y);
    let neutral = 1.0 - 0.42 * smoothstep(0.28, 0.80, s);
    let hi_b_scale = 1.0 - 0.70 * skin;

    r += -0.068 * sh_w * neutral + 0.034 * hi_w;
    g += 0.056 * sh_w * neutral + 0.022 * hi_w;
    b += 0.036 * sh_w * neutral - 0.118 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_editorial_slide(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.024, 0.955, 0.088, 0.72, 0.78, 0.78);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 2.0, 26.0) * (1.0 - skin * 0.75);
    let w_yellow = hue_weight(h, 54.0, 26.0);
    let w_green = hue_weight(h, 122.0, 52.0);
    let w_blue = hue_weight(h, 215.0, 52.0);

    let sat_scale = (0.78 - 0.06 * w_red - 0.22 * w_yellow - 0.34 * w_green - 0.24 * w_blue) * (1.0 - skin) + 0.94 * skin;
    s = clamp01(s * sat_scale);
    h += 5.0 * w_red - 1.2 * skin - 10.0 * w_blue - 8.0 * w_green;
    v = clamp01(v * (1.0 + 0.042 * skin - 0.14 * w_blue * s - 0.12 * w_green * s - 0.10 * w_red * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.48).powf(1.85) * (1.0 - 0.92 * skin);
    let hi_w = smoothstep(0.45, 0.96, y);
    let neutral = 1.0 - 0.50 * smoothstep(0.22, 0.74, s);
    let hi_b_scale = 1.0 - 0.65 * skin;

    r += -0.022 * sh_w * neutral + 0.014 * hi_w;
    g += 0.002 * sh_w * neutral + 0.010 * hi_w;
    b += 0.026 * sh_w * neutral - 0.044 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_tungsten_800(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.036, 0.945, 0.078, 0.68, 0.76, 0.72);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 2.0, 26.0) * (1.0 - skin * 0.70);
    let w_green = hue_weight(h, 125.0, 50.0);
    let w_blue = hue_weight(h, 215.0, 55.0);

    let sat_scale = (0.94 + 0.18 * w_red + 0.14 * w_blue - 0.12 * w_green) * (1.0 - skin) + 1.00 * skin;
    s = clamp01(s * sat_scale);
    h += 2.0 * w_red - 1.5 * skin - 16.0 * w_blue + 18.0 * w_green;
    v = clamp01(v * (1.0 + 0.045 * skin + 0.05 * w_red * s - 0.08 * w_green * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.58).powf(1.55) * (1.0 - 0.92 * skin);
    let hi_w = smoothstep(0.40, 0.95, y);
    let neutral = 1.0 - 0.38 * smoothstep(0.26, 0.78, s);
    let hi_b_scale = 1.0 - 0.58 * skin;

    r += -0.054 * sh_w * neutral + 0.036 * hi_w;
    g += 0.022 * sh_w * neutral + 0.012 * hi_w;
    b += 0.068 * sh_w * neutral - 0.082 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_sunburst_gold(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.038, 0.940, 0.064, 0.70, 0.78, 0.74);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_red = hue_weight(h, 4.0, 26.0) * (1.0 - skin * 0.70);
    let w_yellow = hue_weight(h, 48.0, 32.0);
    let w_green = hue_weight(h, 122.0, 50.0);
    let w_blue = hue_weight(h, 215.0, 48.0);

    let sat_scale = (0.96 + 0.12 * w_red + 0.16 * w_yellow - 0.14 * w_green - 0.16 * w_blue) * (1.0 - skin) + 1.02 * skin;
    s = clamp01(s * sat_scale);
    h += 4.0 * w_red + 0.5 * skin - 10.0 * w_green - 12.0 * w_blue;
    v = clamp01(v * (1.0 + 0.044 * skin + 0.04 * w_yellow * s - 0.08 * w_blue * s));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let sh_w = clamp01(1.0 - y / 0.52).powf(1.65) * (1.0 - 0.86 * skin);
    let hi_w = smoothstep(0.32, 0.94, y);
    let hi_b_scale = 1.0 - 0.55 * skin;

    r += 0.028 * sh_w + 0.036 * hi_w;
    g += 0.018 * sh_w + 0.022 * hi_w;
    b += -0.020 * sh_w - 0.115 * hi_w * hi_b_scale;
    (r, g, b)
}

fn eval_velvet_400(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let (mut r, mut g, mut b) = apply_tone_curve(r0, g0, b0, 0.056, 0.960, 0.036, 0.72, 0.80, 0.78);
    let (mut h, mut s, mut v) = rgb_to_hsv(clamp01(r), clamp01(g), clamp01(b));
    let y_pre = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let skin = skin_mask(h, s, y_pre);
    let w_green = hue_weight(h, 120.0, 52.0);
    let w_blue = hue_weight(h, 215.0, 50.0);
    let w_yellow = hue_weight(h, 54.0, 28.0);

    let sat_scale = (0.86 - 0.24 * w_green - 0.20 * w_blue - 0.12 * w_yellow) * (1.0 - skin) + 0.98 * skin;
    s = clamp01(s * sat_scale);
    h += 8.0 * w_green - 8.0 * w_blue - 1.2 * skin;
    v = clamp01(v * (1.0 + 0.062 * skin + 0.03 * (1.0 - y_pre)));
    (r, g, b) = hsv_to_rgb(h, s, v);

    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let hi_w = smoothstep(0.38, 0.96, y);
    let sh_w = clamp01(1.0 - y / 0.52).powf(1.75) * (1.0 - 0.85 * skin);
    let hi_b_scale = 1.0 - 0.62 * skin;
    r += 0.024 * hi_w + 0.012 * sh_w;
    g += 0.014 * hi_w + 0.014 * sh_w;
    b += -0.052 * hi_w * hi_b_scale + 0.018 * sh_w;
    (r, g, b)
}

fn eval_sumi_bw(r0: f32, g0: f32, b0: f32) -> (f32, f32, f32) {
    let mono = 0.38 * r0 + 0.54 * g0 + 0.08 * b0;
    let s = clamp01(mono + 0.115 * (2.0 * PI * mono - PI).sin());
    let hi = if s > 0.74 { 0.74 + (s - 0.74) * 0.82 } else { s };
    let y = 0.038 + clamp01(hi) * 0.910;
    (y * 1.022, y * 1.004, y * 0.960)
}
