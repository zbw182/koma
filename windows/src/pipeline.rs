//! Multi-threaded background image loader with thumbnail & full-res LRU caching,
//! plus off-thread Film Look / Focus Peaking / Clipping rendering.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;

use crossbeam_channel::{unbounded, Receiver, Sender};
use egui::{ColorImage, TextureHandle, TextureOptions};

use crate::film::{apply_film_rgb, FilmSettings};
use crate::overlays::apply_overlays;
use crate::raw::{decode_rgb, EmbeddedJpeg};

#[derive(Clone)]
pub struct DecodedImage {
    pub width: u32,
    pub height: u32,
    pub rgb: Arc<Vec<u8>>,
}

pub enum LoadResult {
    Thumb {
        path: PathBuf,
        image: ColorImage,
    },
    Full {
        path: PathBuf,
        decoded: DecodedImage,
    },
    Rendered {
        key: String,
        image: ColorImage,
    },
}

pub struct ImagePipeline {
    tx: Sender<LoadResult>,
    rx: Receiver<LoadResult>,

    thumbs: HashMap<PathBuf, TextureHandle>,
    thumbs_inflight: HashSet<PathBuf>,

    full_raw: HashMap<PathBuf, DecodedImage>,
    full_order: VecDeque<PathBuf>,
    full_inflight: HashSet<PathBuf>,

    rendered: HashMap<String, TextureHandle>,
    rendered_order: VecDeque<String>,
    rendered_inflight: HashSet<String>,
}

impl ImagePipeline {
    pub fn new() -> Self {
        let (tx, rx) = unbounded();
        Self {
            tx,
            rx,
            thumbs: HashMap::new(),
            thumbs_inflight: HashSet::new(),
            full_raw: HashMap::new(),
            full_order: VecDeque::new(),
            full_inflight: HashSet::new(),
            rendered: HashMap::new(),
            rendered_order: VecDeque::new(),
            rendered_inflight: HashSet::new(),
        }
    }

    pub fn clear(&mut self) {
        self.thumbs.clear();
        self.thumbs_inflight.clear();
        self.full_raw.clear();
        self.full_order.clear();
        self.full_inflight.clear();
        self.rendered.clear();
        self.rendered_order.clear();
        self.rendered_inflight.clear();
    }

    /// Drain completed background decodes into GPU textures. Returns true if anything updated.
    pub fn poll(&mut self, ctx: &egui::Context) -> bool {
        let mut updated = false;
        while let Ok(res) = self.rx.try_recv() {
            updated = true;
            match res {
                LoadResult::Thumb { path, image } => {
                    self.thumbs_inflight.remove(&path);
                    let tex = ctx.load_texture(
                        format!("thumb:{}", path.display()),
                        image,
                        TextureOptions::LINEAR,
                    );
                    self.thumbs.insert(path, tex);
                }
                LoadResult::Full { path, decoded } => {
                    self.full_inflight.remove(&path);
                    self.full_raw.insert(path.clone(), decoded);
                    self.full_order.retain(|p| p != &path);
                    self.full_order.push_back(path);
                    while self.full_order.len() > 14 {
                        if let Some(old) = self.full_order.pop_front() {
                            self.full_raw.remove(&old);
                        }
                    }
                }
                LoadResult::Rendered { key, image } => {
                    self.rendered_inflight.remove(&key);
                    let tex = ctx.load_texture(
                        format!("render:{key}"),
                        image,
                        TextureOptions::LINEAR,
                    );
                    self.rendered.insert(key.clone(), tex);
                    self.rendered_order.retain(|k| k != &key);
                    self.rendered_order.push_back(key);
                    while self.rendered_order.len() > 16 {
                        if let Some(old) = self.rendered_order.pop_front() {
                            self.rendered.remove(&old);
                        }
                    }
                }
            }
        }
        updated
    }

    pub fn thumb_texture(
        &mut self,
        ctx: &egui::Context,
        path: &PathBuf,
        embedded: Option<&EmbeddedJpeg>,
        orientation: u16,
    ) -> Option<&TextureHandle> {
        if self.thumbs.contains_key(path) {
            return self.thumbs.get(path);
        }
        if !self.thumbs_inflight.contains(path) && self.thumbs_inflight.len() < 24 {
            self.thumbs_inflight.insert(path.clone());
            let tx = self.tx.clone();
            let path = path.clone();
            let emb = embedded.cloned();
            let ctx = ctx.clone();
            rayon::spawn(move || {
                if let Some((w, h, rgb)) = decode_rgb(&path, emb.as_ref(), true, orientation, Some(420)) {
                    let img = ColorImage::from_rgb([w as usize, h as usize], &rgb);
                    let _ = tx.send(LoadResult::Thumb { path, image: img });
                    ctx.request_repaint();
                }
            });
        }
        None
    }

    /// Ensure full-resolution decoded RGB is in memory (or loading in the background).
    pub fn prefetch_full(
        &mut self,
        ctx: &egui::Context,
        path: &PathBuf,
        embedded: Option<&EmbeddedJpeg>,
        orientation: u16,
    ) {
        if self.full_raw.contains_key(path) || self.full_inflight.contains(path) {
            return;
        }
        self.full_inflight.insert(path.clone());
        let tx = self.tx.clone();
        let path = path.clone();
        let emb = embedded.cloned();
        let ctx = ctx.clone();
        rayon::spawn(move || {
            // Cap at 4096px on the long edge so OpenGL textures fit on every Windows GPU cleanly while preserving razor-sharp 100% inspection.
            if let Some((w, h, rgb)) = decode_rgb(&path, emb.as_ref(), false, orientation, Some(4096)) {
                let _ = tx.send(LoadResult::Full {
                    path,
                    decoded: DecodedImage {
                        width: w,
                        height: h,
                        rgb: Arc::new(rgb),
                    },
                });
                ctx.request_repaint();
            }
        });
    }

    /// Fetch (or render asynchronously) the full-resolution texture with Film Look & Overlays applied.
    pub fn rendered_texture(
        &mut self,
        ctx: &egui::Context,
        path: &PathBuf,
        embedded: Option<&EmbeddedJpeg>,
        orientation: u16,
        film: &FilmSettings,
        film_enabled: bool,
        focus_peaking: bool,
        clipping: bool,
    ) -> Option<&TextureHandle> {
        let film_key = if film_enabled && film.is_active() {
            film.cache_key()
        } else {
            "none".to_string()
        };
        let key = format!(
            "{}|{}|{}|{}",
            path.display(),
            film_key,
            focus_peaking as u8,
            clipping as u8
        );

        if self.rendered.contains_key(&key) {
            return self.rendered.get(&key);
        }

        let Some(decoded) = self.full_raw.get(path).cloned() else {
            self.prefetch_full(ctx, path, embedded, orientation);
            // Fall back to thumbnail texture immediately while full-res decodes!
            return self.thumbs.get(path);
        };

        if !self.rendered_inflight.contains(&key) {
            self.rendered_inflight.insert(key.clone());
            let tx = self.tx.clone();
            let film = film.clone();
            let ctx = ctx.clone();
            let key_c = key.clone();
            rayon::spawn(move || {
                let mut rgb = if film_enabled && film.is_active() {
                    apply_film_rgb(&decoded.rgb, decoded.width, decoded.height, &film)
                } else {
                    (*decoded.rgb).clone()
                };
                if focus_peaking || clipping {
                    apply_overlays(&mut rgb, decoded.width, decoded.height, focus_peaking, clipping);
                }
                let img = ColorImage::from_rgb([decoded.width as usize, decoded.height as usize], &rgb);
                let _ = tx.send(LoadResult::Rendered { key: key_c, image: img });
                ctx.request_repaint();
            });
        }

        // While rendering a new film/overlay variant, show the plain full-res or thumb so there's zero flicker.
        let base_key = format!("{}|none|0|0", path.display());
        self.rendered.get(&base_key).or_else(|| self.thumbs.get(path))
    }
}
