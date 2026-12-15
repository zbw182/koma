//! Main Koma Windows application: Washi & Sumi Grid, Loupe (100% zoom), Compare (2-4 photos),
//! Film Look + .cube 3D LUTs, Focus Peaking, Clipping, EXIF HUD, XMP sidecars, Copy Selection,
//! Camera JPEG Export, and Recycle Bin with Undo.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use egui::{
    Align, Color32, Key, Layout, Modifiers, Pos2, Rect, RichText, Rounding, Sense, Stroke,
    TopBottomPanel, Ui, Vec2,
};

use crate::film::{apply_film_rgb, FilmPreset, FilmSettings};
use crate::pipeline::ImagePipeline;
use crate::raw::{decode_rgb, scan_folder, PhotoEntry};
use crate::theme::{
    self, chip_button, draw_brackets, ink_button, section_title, CARD, HAIRLINE, HANKO_RED,
    INK_MAT, LABEL_BLUE, LABEL_GREEN, LABEL_RED, LABEL_YELLOW, SELECTED_CARD, SUMI, SUMI_SOFT,
    WASHI, WASHI_DEEP,
};
use crate::xmp::{write_xmp, xmp_path};

#[derive(Clone, Copy, PartialEq, Eq)]
enum ViewMode {
    Grid,
    Loupe,
    Compare,
}

#[derive(Clone)]
struct UndoItem {
    index: usize,
    old_tagged: bool,
    old_rating: u8,
    old_label: u8,
    new_tagged: bool,
    new_rating: u8,
    new_label: u8,
}

#[derive(Clone)]
struct CopyReport {
    title: String,
    dest: PathBuf,
    copied: usize,
    skipped: usize,
    errors: usize,
}

pub struct KomaApp {
    folder: Option<PathBuf>,
    photos: Vec<PhotoEntry>,
    selected: HashSet<usize>,
    cursor: usize,

    view: ViewMode,
    dark_loupe: bool,
    show_panel: bool,
    show_exif: bool,
    focus_peaking: bool,
    clipping: bool,

    // Zoom & pan (shared between Loupe and Compare linked zoom)
    zoomed: bool,
    pan: Vec2,

    // Grid thumbnail size
    thumb_size: f32,

    // Filters
    filter_tagged: bool,
    filter_min_stars: u8,

    // Film Look
    film: FilmSettings,
    film_enabled: bool,
    last_film_preset: FilmPreset,

    // Undo / Redo
    undo_stack: Vec<UndoItem>,
    redo_stack: Vec<UndoItem>,

    // Pipeline & dialogs
    pipeline: ImagePipeline,
    status_toast: Option<(String, std::time::Instant)>,
    copy_report: Option<CopyReport>,
}

impl KomaApp {
    pub fn new(cc: &eframe::CreationContext<'_>, initial_folder: Option<PathBuf>) -> Self {
        theme::apply_washi_theme(&cc.egui_ctx);
        let mut app = Self {
            folder: None,
            photos: Vec::new(),
            selected: HashSet::new(),
            cursor: 0,
            view: ViewMode::Grid,
            dark_loupe: false,
            show_panel: true,
            show_exif: true,
            focus_peaking: false,
            clipping: false,
            zoomed: false,
            pan: Vec2::ZERO,
            thumb_size: 196.0,
            filter_tagged: false,
            filter_min_stars: 0,
            film: FilmSettings::default(),
            film_enabled: false,
            last_film_preset: FilmPreset::Cinema90s,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
            pipeline: ImagePipeline::new(),
            status_toast: None,
            copy_report: None,
        };
        if let Some(dir) = initial_folder {
            app.open_folder(dir);
        }
        app
    }

    fn toast(&mut self, msg: impl Into<String>) {
        self.status_toast = Some((msg.into(), std::time::Instant::now()));
    }

    fn open_folder(&mut self, dir: PathBuf) {
        self.pipeline.clear();
        self.photos = scan_folder(&dir);
        self.folder = Some(dir);
        self.selected.clear();
        self.cursor = 0;
        if !self.photos.is_empty() {
            self.selected.insert(0);
        }
        self.view = ViewMode::Grid;
        self.zoomed = false;
        self.pan = Vec2::ZERO;
        self.undo_stack.clear();
        self.redo_stack.clear();
        self.toast(format!("Loaded {} photos", self.photos.len()));
    }

    fn visible_indices(&self) -> Vec<usize> {
        self.photos
            .iter()
            .enumerate()
            .filter(|(_, p)| {
                if self.filter_tagged && !p.tagged {
                    return false;
                }
                if p.rating < self.filter_min_stars {
                    return false;
                }
                true
            })
            .map(|(i, _)| i)
            .collect()
    }

    fn active_targets(&self) -> Vec<usize> {
        let mut list: Vec<usize> = self
            .selected
            .iter()
            .copied()
            .filter(|&i| i < self.photos.len())
            .collect();
        list.sort_unstable();
        if list.is_empty() && self.cursor < self.photos.len() {
            list.push(self.cursor);
        }
        list
    }

    fn apply_meta(&mut self, idx: usize, tagged: bool, rating: u8, label: u8) {
        if idx >= self.photos.len() {
            return;
        }
        let p = &mut self.photos[idx];
        if p.tagged == tagged && p.rating == rating && p.label == label {
            return;
        }
        self.undo_stack.push(UndoItem {
            index: idx,
            old_tagged: p.tagged,
            old_rating: p.rating,
            old_label: p.label,
            new_tagged: tagged,
            new_rating: rating,
            new_label: label,
        });
        self.redo_stack.clear();
        p.tagged = tagged;
        p.rating = rating;
        p.label = label;
        write_xmp(&p.path, p.tagged, p.rating, p.label);
    }

    fn undo(&mut self) {
        if let Some(item) = self.undo_stack.pop() {
            if item.index < self.photos.len() {
                let p = &mut self.photos[item.index];
                p.tagged = item.old_tagged;
                p.rating = item.old_rating;
                p.label = item.old_label;
                write_xmp(&p.path, p.tagged, p.rating, p.label);
                self.redo_stack.push(item);
                self.toast("Undid change");
            }
        }
    }

    fn redo(&mut self) {
        if let Some(item) = self.redo_stack.pop() {
            if item.index < self.photos.len() {
                let p = &mut self.photos[item.index];
                p.tagged = item.new_tagged;
                p.rating = item.new_rating;
                p.label = item.new_label;
                write_xmp(&p.path, p.tagged, p.rating, p.label);
                self.undo_stack.push(item);
                self.toast("Redid change");
            }
        }
    }

    fn toggle_tag(&mut self) {
        let targets = self.active_targets();
        if targets.is_empty() {
            return;
        }
        let any_untagged = targets.iter().any(|&i| !self.photos[i].tagged);
        for i in targets {
            let p = &self.photos[i];
            let (r, l) = (p.rating, p.label);
            self.apply_meta(i, any_untagged, r, l);
        }
    }

    fn set_rating(&mut self, rating: u8) {
        for i in self.active_targets() {
            let p = &self.photos[i];
            let (t, l) = (p.tagged, p.label);
            self.apply_meta(i, t, rating, l);
        }
    }

    fn toggle_label(&mut self, label: u8) {
        for i in self.active_targets() {
            let p = &self.photos[i];
            let (t, r, cur) = (p.tagged, p.rating, p.label);
            let next = if cur == label { 0 } else { label };
            self.apply_meta(i, t, r, next);
        }
    }

    fn toggle_film(&mut self) {
        if self.film_enabled && self.film.preset != FilmPreset::None {
            self.film_enabled = false;
        } else {
            if self.film.preset == FilmPreset::None {
                self.film.preset = self.last_film_preset;
            }
            self.film_enabled = true;
        }
    }

    fn move_to_trash(&mut self) {
        let targets = self.active_targets();
        if targets.is_empty() {
            return;
        }
        let mut trashed = 0usize;
        let mut to_remove = HashSet::new();
        for &i in &targets {
            let p = &self.photos[i];
            let mut files = vec![p.path.clone()];
            if let Some(twin) = &p.jpg_twin {
                files.push(twin.clone());
            }
            let xmp = xmp_path(&p.path);
            if xmp.exists() {
                files.push(xmp);
            }
            if trash::delete_all(&files).is_ok() {
                trashed += 1;
                to_remove.insert(i);
            }
        }
        if !to_remove.is_empty() {
            let mut idx = 0usize;
            self.photos.retain(|_| {
                let keep = !to_remove.contains(&idx);
                idx += 1;
                keep
            });
            self.selected.clear();
            if !self.photos.is_empty() {
                self.cursor = self.cursor.min(self.photos.len() - 1);
                self.selected.insert(self.cursor);
            } else {
                self.cursor = 0;
            }
            self.toast(format!("Moved {trashed} photo(s) to Recycle Bin"));
        }
    }

    fn copy_selection_indices(&self) -> Vec<usize> {
        let tagged: Vec<usize> = self
            .photos
            .iter()
            .enumerate()
            .filter(|(_, p)| p.tagged)
            .map(|(i, _)| i)
            .collect();
        if !tagged.is_empty() {
            tagged
        } else {
            self.active_targets()
        }
    }

    fn copy_selection_to_folder(&mut self) {
        let indices = self.copy_selection_indices();
        if indices.is_empty() {
            self.toast("No photos tagged or selected");
            return;
        }
        let Some(dest) = rfd::FileDialog::new()
            .set_title("Copy Selection to Folder")
            .pick_folder()
        else {
            return;
        };
        let mut copied = 0usize;
        let mut skipped = 0usize;
        let mut errors = 0usize;

        for i in indices {
            let p = &self.photos[i];
            let mut files = vec![p.path.clone()];
            if let Some(twin) = &p.jpg_twin {
                files.push(twin.clone());
            }
            let xmp = xmp_path(&p.path);
            if xmp.exists() {
                files.push(xmp);
            }
            let mut photo_ok = false;
            for src in files {
                let Some(fname) = src.file_name() else { continue };
                let dst = dest.join(fname);
                if dst.exists() {
                    skipped += 1;
                    continue;
                }
                match std::fs::copy(&src, &dst) {
                    Ok(_) => photo_ok = true,
                    Err(_) => errors += 1,
                }
            }
            if photo_ok {
                copied += 1;
            }
        }
        self.copy_report = Some(CopyReport {
            title: "Copy Selection Complete".to_string(),
            dest,
            copied,
            skipped,
            errors,
        });
    }

    fn export_camera_jpegs(&mut self) {
        let indices = self.copy_selection_indices();
        if indices.is_empty() {
            self.toast("No photos tagged or selected");
            return;
        }
        let Some(dest) = rfd::FileDialog::new()
            .set_title("Export Camera JPEGs to Folder")
            .pick_folder()
        else {
            return;
        };

        let mut exported = 0usize;
        let mut skipped = 0usize;
        let mut errors = 0usize;
        let apply_film = self.film_enabled && self.film.is_active();

        for i in indices {
            let p = &self.photos[i];
            let stem = p
                .path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("photo");
            let dst = dest.join(format!("{stem}.jpg"));
            if dst.exists() {
                skipped += 1;
                continue;
            }
            if let Some((w, h, rgb)) = decode_rgb(&p.path, p.embedded.as_ref(), false, p.exif.orientation, None) {
                let final_rgb = if apply_film {
                    apply_film_rgb(&rgb, w, h, &self.film)
                } else {
                    rgb
                };
                if let Some(img) = image::RgbImage::from_raw(w, h, final_rgb) {
                    let mut out_file = match std::fs::File::create(&dst) {
                        Ok(f) => f,
                        Err(_) => {
                            errors += 1;
                            continue;
                        }
                    };
                    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out_file, 92);
                    if enc.encode(&img, w, h, image::ExtendedColorType::Rgb8).is_ok() {
                        exported += 1;
                    } else {
                        errors += 1;
                    }
                } else {
                    errors += 1;
                }
            } else {
                errors += 1;
            }
        }

        self.copy_report = Some(CopyReport {
            title: if apply_film {
                format!("Exported Camera JPEGs ({})", self.film.preset.label())
            } else {
                "Exported Camera JPEGs".to_string()
            },
            dest,
            copied: exported,
            skipped,
            errors,
        });
    }

    fn handle_shortcuts(&mut self, ctx: &egui::Context) {
        if ctx.wants_keyboard_input() {
            return;
        }
        let visible = self.visible_indices();

        ctx.input(|i| {
            let ctrl = i.modifiers.ctrl || i.modifiers.command;
            let shift = i.modifiers.shift;

            if i.key_pressed(Key::Tab) {
                self.show_panel = !self.show_panel;
            }
            if ctrl && i.key_pressed(Key::O) {
                if let Some(dir) = rfd::FileDialog::new().pick_folder() {
                    self.open_folder(dir);
                }
            }
            if ctrl && i.key_pressed(Key::T) {
                self.filter_tagged = !self.filter_tagged;
            }
            if ctrl && i.key_pressed(Key::Y) {
                self.copy_selection_to_folder();
            }
            if ctrl && i.key_pressed(Key::A) {
                self.selected = visible.iter().copied().collect();
            }
            if ctrl && i.key_pressed(Key::Z) {
                if shift {
                    self.redo();
                } else {
                    self.undo();
                }
            }
            if ctrl && i.key_pressed(Key::Backspace) {
                self.move_to_trash();
            }
            if ctrl && (i.key_pressed(Key::Plus) || i.key_pressed(Key::Equals)) {
                self.thumb_size = (self.thumb_size + 28.0).min(360.0);
            }
            if ctrl && i.key_pressed(Key::Minus) {
                self.thumb_size = (self.thumb_size - 28.0).max(110.0);
            }

            if !ctrl {
                if i.key_pressed(Key::T) {
                    self.toggle_tag();
                }
                if i.key_pressed(Key::B) {
                    self.dark_loupe = !self.dark_loupe;
                }
                if i.key_pressed(Key::I) {
                    self.show_exif = !self.show_exif;
                }
                if i.key_pressed(Key::F) {
                    self.focus_peaking = !self.focus_peaking;
                }
                if i.key_pressed(Key::J) {
                    self.clipping = !self.clipping;
                }
                if i.key_pressed(Key::L) {
                    self.toggle_film();
                }
                if i.key_pressed(Key::C) {
                    self.view = if self.view == ViewMode::Compare {
                        ViewMode::Grid
                    } else {
                        ViewMode::Compare
                    };
                    self.zoomed = false;
                    self.pan = Vec2::ZERO;
                }
                if i.key_pressed(Key::Enter) && !visible.is_empty() {
                    self.view = if self.view == ViewMode::Grid {
                        ViewMode::Loupe
                    } else {
                        ViewMode::Grid
                    };
                    self.zoomed = false;
                    self.pan = Vec2::ZERO;
                }
                if (i.key_pressed(Key::Space) || i.key_pressed(Key::Z)) && self.view != ViewMode::Grid {
                    self.zoomed = !self.zoomed;
                    if !self.zoomed {
                        self.pan = Vec2::ZERO;
                    }
                }
                if i.key_pressed(Key::Escape) {
                    if self.zoomed {
                        self.zoomed = false;
                        self.pan = Vec2::ZERO;
                    } else if self.view != ViewMode::Grid {
                        self.view = ViewMode::Grid;
                    } else {
                        self.selected.clear();
                        if self.cursor < self.photos.len() {
                            self.selected.insert(self.cursor);
                        }
                    }
                }

                // Star ratings 0-5 and color labels 6-9
                let rating_keys = [
                    (Key::Num0, 0),
                    (Key::Num1, 1),
                    (Key::Num2, 2),
                    (Key::Num3, 3),
                    (Key::Num4, 4),
                    (Key::Num5, 5),
                ];
                for (k, r) in rating_keys {
                    if i.key_pressed(k) {
                        self.set_rating(r);
                    }
                }
                let label_keys = [
                    (Key::Num6, 1),
                    (Key::Num7, 2),
                    (Key::Num8, 3),
                    (Key::Num9, 4),
                ];
                for (k, l) in label_keys {
                    if i.key_pressed(k) {
                        self.toggle_label(l);
                    }
                }

                // Navigation arrows
                if !visible.is_empty() {
                    let pos = visible.iter().position(|&x| x == self.cursor).unwrap_or(0);
                    let mut next_pos = None;
                    if i.key_pressed(Key::ArrowRight) {
                        next_pos = Some((pos + 1).min(visible.len() - 1));
                    } else if i.key_pressed(Key::ArrowLeft) {
                        next_pos = Some(pos.saturating_sub(1));
                    } else if i.key_pressed(Key::ArrowDown) && self.view == ViewMode::Grid {
                        next_pos = Some((pos + 4).min(visible.len() - 1));
                    } else if i.key_pressed(Key::ArrowUp) && self.view == ViewMode::Grid {
                        next_pos = Some(pos.saturating_sub(4));
                    }
                    if let Some(np) = next_pos {
                        let new_idx = visible[np];
                        self.cursor = new_idx;
                        if !shift {
                            self.selected.clear();
                        }
                        self.selected.insert(new_idx);
                        self.pan = Vec2::ZERO;
                    }
                }
            }
        });
    }

    fn prefetch_neighbors(&mut self, ctx: &egui::Context, visible: &[usize]) {
        if visible.is_empty() {
            return;
        }
        let pos = visible.iter().position(|&x| x == self.cursor).unwrap_or(0);
        for offset in [0isize, 1, -1, 2, -2] {
            let idx_pos = pos as isize + offset;
            if idx_pos >= 0 && (idx_pos as usize) < visible.len() {
                let pi = visible[idx_pos as usize];
                let p = &self.photos[pi];
                self.pipeline
                    .prefetch_full(ctx, &p.path, p.embedded.as_ref(), p.exif.orientation);
            }
        }
    }

    fn draw_top_bar(&mut self, ctx: &egui::Context, visible_count: usize) {
        TopBottomPanel::top("koma_top_bar")
            .exact_height(42.0)
            .frame(
                egui::Frame::none()
                    .fill(WASHI_DEEP)
                    .inner_margin(egui::Margin::symmetric(12.0, 6.0))
                    .stroke(Stroke::new(1.0, HAIRLINE)),
            )
            .show(ctx, |ui| {
                ui.horizontal_centered(|ui| {
                    ui.label(RichText::new("「コマ」").size(15.0).strong().color(SUMI));
                    ui.label(RichText::new("KOMA").size(12.5).strong().color(SUMI_SOFT));
                    ui.separator();

                    if chip_button(ui, "Open Folder…", false).clicked() {
                        if let Some(dir) = rfd::FileDialog::new().pick_folder() {
                            self.open_folder(dir);
                        }
                    }

                    if let Some(dir) = &self.folder {
                        let name = dir
                            .file_name()
                            .and_then(|n| n.to_str())
                            .unwrap_or("Folder");
                        ui.label(RichText::new(name).size(12.0).strong().color(SUMI));
                        let tagged_cnt = self.photos.iter().filter(|p| p.tagged).count();
                        ui.label(
                            RichText::new(format!(
                                "{visible_count}/{} frames · {tagged_cnt} tagged",
                                self.photos.len()
                            ))
                            .size(11.0)
                            .color(SUMI_SOFT),
                        );
                    }

                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        if chip_button(ui, "Panel", self.show_panel).clicked() {
                            self.show_panel = !self.show_panel;
                        }
                        if chip_button(ui, "Compare (C)", self.view == ViewMode::Compare).clicked() {
                            self.view = ViewMode::Compare;
                            self.zoomed = false;
                            self.pan = Vec2::ZERO;
                        }
                        if chip_button(ui, "Loupe", self.view == ViewMode::Loupe).clicked() {
                            self.view = ViewMode::Loupe;
                            self.zoomed = false;
                            self.pan = Vec2::ZERO;
                        }
                        if chip_button(ui, "Grid", self.view == ViewMode::Grid).clicked() {
                            self.view = ViewMode::Grid;
                            self.zoomed = false;
                            self.pan = Vec2::ZERO;
                        }
                    });
                });
            });
    }

    fn draw_side_panel(&mut self, ctx: &egui::Context) {
        if !self.show_panel {
            return;
        }
        egui::SidePanel::right("koma_side_panel")
            .exact_width(256.0)
            .resizable(false)
            .frame(
                egui::Frame::none()
                    .fill(WASHI_DEEP)
                    .inner_margin(egui::Margin::symmetric(12.0, 10.0))
                    .stroke(Stroke::new(1.0, HAIRLINE)),
            )
            .show(ctx, |ui| {
                egui::ScrollArea::vertical().show(ui, |ui| {
                    // CULLING & FILTERS
                    section_title(ui, "Filter");
                    ui.horizontal(|ui| {
                        if chip_button(ui, "Tagged Only (Ctrl+T)", self.filter_tagged).clicked() {
                            self.filter_tagged = !self.filter_tagged;
                        }
                    });
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.label(RichText::new("Min ★").size(11.0).color(SUMI_SOFT));
                        for s in 0..=5u8 {
                            let lbl = if s == 0 { "All".to_string() } else { format!("{s}★") };
                            if chip_button(ui, &lbl, self.filter_min_stars == s).clicked() {
                                self.filter_min_stars = s;
                            }
                        }
                    });

                    // OVERLAYS
                    section_title(ui, "Loupe Tools");
                    ui.horizontal_wrapped(|ui| {
                        if chip_button(ui, "Info (I)", self.show_exif).clicked() {
                            self.show_exif = !self.show_exif;
                        }
                        if chip_button(ui, "Focus (F)", self.focus_peaking).clicked() {
                            self.focus_peaking = !self.focus_peaking;
                        }
                        if chip_button(ui, "Clip (J)", self.clipping).clicked() {
                            self.clipping = !self.clipping;
                        }
                        if chip_button(ui, "Dark (B)", self.dark_loupe).clicked() {
                            self.dark_loupe = !self.dark_loupe;
                        }
                    });

                    // FILM LOOK & .CUBE 3D LUTs
                    section_title(ui, "Film Look (L)");
                    ui.horizontal(|ui| {
                        if chip_button(ui, "Off", !self.film_enabled || self.film.preset == FilmPreset::None).clicked() {
                            self.film_enabled = false;
                        }
                        if chip_button(ui, "Custom .cube…", self.film_enabled && self.film.preset == FilmPreset::Custom).clicked() {
                            if let Some(p) = rfd::FileDialog::new()
                                .add_filter("3D LUT", &["cube"])
                                .pick_file()
                            {
                                self.film.custom_cube = Some(p);
                                self.film.preset = FilmPreset::Custom;
                                self.last_film_preset = FilmPreset::Custom;
                                self.film_enabled = true;
                            }
                        }
                    });
                    ui.add_space(4.0);
                    ui.horizontal_wrapped(|ui| {
                        ui.spacing_mut().item_spacing = Vec2::new(4.0, 4.0);
                        for preset in FilmPreset::BUILTINS {
                            let on = self.film_enabled && self.film.preset == preset;
                            if chip_button(ui, preset.label(), on).clicked() {
                                self.film.preset = preset;
                                self.last_film_preset = preset;
                                self.film_enabled = true;
                            }
                        }
                    });
                    if self.film_enabled && self.film.preset != FilmPreset::None {
                        ui.add_space(6.0);
                        ui.add(egui::Slider::new(&mut self.film.strength, 0.0..=1.0).text("Strength"));
                        ui.add(egui::Slider::new(&mut self.film.grain, 0.0..=1.0).text("35mm Grain"));
                        ui.add(egui::Slider::new(&mut self.film.bloom, 0.0..=1.0).text("Bloom"));
                    }

                    // COPY & EXPORT
                    section_title(ui, "Selection");
                    let count = self.copy_selection_indices().len();
                    ui.label(
                        RichText::new(format!("{count} photo(s) ready"))
                            .size(11.0)
                            .color(SUMI_SOFT),
                    );
                    ui.add_space(4.0);
                    if ink_button(ui, "Copy Selection to Folder… (Ctrl+Y)", true).clicked() {
                        self.copy_selection_to_folder();
                    }
                    ui.add_space(4.0);
                    let exp_lbl = if self.film_enabled && self.film.is_active() {
                        format!("Export JPEGs ({})…", self.film.preset.label())
                    } else {
                        "Export Camera JPEGs…".to_string()
                    };
                    if ink_button(ui, &exp_lbl, false).clicked() {
                        self.export_camera_jpegs();
                    }
                    ui.add_space(4.0);
                    if chip_button(ui, "Move to Recycle Bin (Ctrl+⌫)", false).clicked() {
                        self.move_to_trash();
                    }

                    // QUICK KEYS
                    section_title(ui, "Shortcuts");
                    ui.label(
                        RichText::new(
                            "T Tag · 1-5 Stars · 6-9 Color\n\
                             Enter Loupe · Space/Z 100% Zoom\n\
                             C Compare · B Dark · L Film Look\n\
                             F Focus · J Clip · I Camera Info\n\
                             Ctrl+Z Undo · Ctrl+Y Copy",
                        )
                        .size(10.5)
                        .color(SUMI_SOFT),
                    );
                });
            });
    }

    fn draw_grid(&mut self, ui: &mut Ui, ctx: &egui::Context, visible: &[usize]) {
        if visible.is_empty() {
            self.draw_empty_state(ui);
            return;
        }
        let avail_w = ui.available_width().max(200.0);
        let spacing = 12.0;
        let cols = ((avail_w / (self.thumb_size + spacing)).floor() as usize).max(1);
        let cell_w = ((avail_w - spacing * (cols as f32 + 1.0)) / cols as f32).max(100.0);
        let cell_h = cell_w * 0.82 + 26.0;

        egui::ScrollArea::vertical().show(ui, |ui| {
            ui.add_space(10.0);
            for row in visible.chunks(cols) {
                ui.horizontal(|ui| {
                    ui.add_space(spacing);
                    for &idx in row {
                        let (rect, resp) = ui.allocate_exact_size(Vec2::new(cell_w, cell_h), Sense::click());
                        let is_selected = self.selected.contains(&idx);
                        let is_cursor = self.cursor == idx;

                        let bg = if is_selected { SELECTED_CARD } else { CARD };
                        ui.painter().rect_filled(rect, Rounding::same(4.0), bg);
                        ui.painter().rect_stroke(
                            rect,
                            Rounding::same(4.0),
                            Stroke::new(if is_cursor { 1.5_f32 } else { 1.0_f32 }, if is_cursor { SUMI } else { HAIRLINE }),
                        );

                        let img_rect = Rect::from_min_max(
                            rect.min + Vec2::new(6.0, 6.0),
                            Pos2::new(rect.max.x - 6.0, rect.max.y - 24.0),
                        );

                        let p = &self.photos[idx];
                        if let Some(tex) = self.pipeline.thumb_texture(ctx, &p.path, p.embedded.as_ref(), p.exif.orientation) {
                            let sz = tex.size_vec2();
                            let fit = fit_rect(img_rect, sz);
                            ui.painter().image(
                                tex.id(),
                                fit,
                                Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)),
                                Color32::WHITE,
                            );
                        } else {
                            ui.painter().rect_filled(img_rect, Rounding::same(2.0), WASHI_DEEP);
                        }

                        if is_cursor {
                            draw_brackets(ui.painter(), rect.shrink(2.0), 10.0, 2.0, SUMI);
                        }

                        // Tag badge (top-right)
                        if p.tagged {
                            let badge = Rect::from_min_size(
                                Pos2::new(rect.max.x - 24.0, rect.min.y + 8.0),
                                Vec2::new(16.0, 16.0),
                            );
                            ui.painter().rect_filled(badge, Rounding::same(3.0), HANKO_RED);
                            ui.painter().text(
                                badge.center(),
                                egui::Align2::CENTER_CENTER,
                                "✓",
                                egui::FontId::proportional(11.0),
                                WASHI,
                            );
                        }

                        // Color label dot (top-left)
                        if let Some(col) = label_color(p.label) {
                            ui.painter().circle_filled(
                                Pos2::new(rect.min.x + 14.0, rect.min.y + 14.0),
                                5.0,
                                col,
                            );
                        }

                        // Filename & stars footer
                        let footer_pos = Pos2::new(rect.min.x + 8.0, rect.max.y - 13.0);
                        ui.painter().text(
                            footer_pos,
                            egui::Align2::LEFT_CENTER,
                            &p.name,
                            egui::FontId::proportional(10.5),
                            SUMI,
                        );
                        if p.rating > 0 {
                            let stars = "★".repeat(p.rating as usize);
                            ui.painter().text(
                                Pos2::new(rect.max.x - 8.0, rect.max.y - 13.0),
                                egui::Align2::RIGHT_CENTER,
                                stars,
                                egui::FontId::proportional(10.5),
                                SUMI,
                            );
                        }

                        if resp.clicked() {
                            let mods: Modifiers = ctx.input(|i| i.modifiers);
                            if mods.ctrl || mods.command {
                                if !self.selected.insert(idx) {
                                    self.selected.remove(&idx);
                                }
                            } else if mods.shift {
                                let a = visible.iter().position(|&x| x == self.cursor).unwrap_or(0);
                                let b = visible.iter().position(|&x| x == idx).unwrap_or(0);
                                let (lo, hi) = if a < b { (a, b) } else { (b, a) };
                                for &vi in &visible[lo..=hi] {
                                    self.selected.insert(vi);
                                }
                            } else {
                                self.selected.clear();
                                self.selected.insert(idx);
                            }
                            self.cursor = idx;
                        }
                        if resp.double_clicked() {
                            self.cursor = idx;
                            self.selected.clear();
                            self.selected.insert(idx);
                            self.view = ViewMode::Loupe;
                            self.zoomed = false;
                            self.pan = Vec2::ZERO;
                        }
                    }
                });
                ui.add_space(spacing);
            }
        });
    }

    fn draw_loupe(&mut self, ui: &mut Ui, ctx: &egui::Context, visible: &[usize]) {
        if visible.is_empty() || self.cursor >= self.photos.len() {
            self.draw_empty_state(ui);
            return;
        }
        self.prefetch_neighbors(ctx, visible);

        let bg = if self.dark_loupe { INK_MAT } else { WASHI };
        let fg = if self.dark_loupe { WASHI } else { SUMI };
        let soft = if self.dark_loupe {
            Color32::from_rgb(170, 165, 155)
        } else {
            SUMI_SOFT
        };

        let full_rect = ui.available_rect_before_wrap();
        ui.painter().rect_filled(full_rect, 0.0, bg);

        let hud_h = if self.show_exif { 34.0 } else { 0.0 };
        let photo_area = Rect::from_min_max(
            full_rect.min + Vec2::new(16.0, 14.0),
            Pos2::new(full_rect.max.x - 16.0, full_rect.max.y - hud_h - 10.0),
        );

        let resp = ui.allocate_rect(photo_area, Sense::click_and_drag());
        if resp.clicked() {
            self.zoomed = !self.zoomed;
            if !self.zoomed {
                self.pan = Vec2::ZERO;
            }
        }
        if self.zoomed && resp.dragged() {
            self.pan += resp.drag_delta();
        }

        let p = &self.photos[self.cursor];
        let tex_opt = self.pipeline.rendered_texture(
            ctx,
            &p.path,
            p.embedded.as_ref(),
            p.exif.orientation,
            &self.film,
            self.film_enabled,
            self.focus_peaking,
            self.clipping,
        );

        if let Some(tex) = tex_opt {
            draw_photo_in_rect(ui.painter(), photo_area, tex, self.zoomed, self.pan);
        } else {
            ui.painter().text(
                photo_area.center(),
                egui::Align2::CENTER_CENTER,
                "Decoding…",
                egui::FontId::proportional(14.0),
                soft,
            );
        }

        // Camera info HUD bar
        if self.show_exif {
            let hud_rect = Rect::from_min_max(
                Pos2::new(full_rect.min.x + 16.0, full_rect.max.y - hud_h),
                Pos2::new(full_rect.max.x - 16.0, full_rect.max.y - 4.0),
            );
            let mut left = p.name.clone();
            if p.tagged {
                left.push_str("  [TAGGED]");
            }
            if p.rating > 0 {
                left.push_str(&format!("  {}", "★".repeat(p.rating as usize)));
            }
            if self.film_enabled && self.film.preset != FilmPreset::None {
                left.push_str(&format!("  ·  {}", self.film.preset.label()));
            }
            ui.painter().text(
                Pos2::new(hud_rect.min.x, hud_rect.center().y),
                egui::Align2::LEFT_CENTER,
                left,
                egui::FontId::proportional(12.0),
                fg,
            );

            let exif_str = p.exif.hud_line();
            if !exif_str.is_empty() {
                ui.painter().text(
                    Pos2::new(hud_rect.max.x, hud_rect.center().y),
                    egui::Align2::RIGHT_CENTER,
                    exif_str,
                    egui::FontId::proportional(11.5),
                    soft,
                );
            }
        }
    }

    fn draw_compare(&mut self, ui: &mut Ui, ctx: &egui::Context, visible: &[usize]) {
        if visible.is_empty() {
            self.draw_empty_state(ui);
            return;
        }
        // Pick up to 4 selected photos, or cursor + next photo
        let mut picks = self.active_targets();
        if picks.len() < 2 {
            let pos = visible.iter().position(|&x| x == self.cursor).unwrap_or(0);
            picks = visible.iter().skip(pos).take(2).copied().collect();
        }
        picks.truncate(4);

        let bg = if self.dark_loupe { INK_MAT } else { WASHI };
        let fg = if self.dark_loupe { WASHI } else { SUMI };
        let full_rect = ui.available_rect_before_wrap();
        ui.painter().rect_filled(full_rect, 0.0, bg);

        let n = picks.len();
        let cols = if n <= 2 { n } else { 2 };
        let rows = if n <= 2 { 1 } else { 2 };
        let gap = 8.0;
        let tile_w = (full_rect.width() - gap * (cols as f32 + 1.0)) / cols as f32;
        let tile_h = (full_rect.height() - gap * (rows as f32 + 1.0)) / rows as f32;

        for (slot, &idx) in picks.iter().enumerate() {
            let r = slot / cols;
            let c = slot % cols;
            let min = Pos2::new(
                full_rect.min.x + gap + c as f32 * (tile_w + gap),
                full_rect.min.y + gap + r as f32 * (tile_h + gap),
            );
            let tile = Rect::from_min_size(min, Vec2::new(tile_w, tile_h));
            let resp = ui.allocate_rect(tile, Sense::click_and_drag());
            if resp.clicked() {
                self.zoomed = !self.zoomed;
                if !self.zoomed {
                    self.pan = Vec2::ZERO;
                }
            }
            if self.zoomed && resp.dragged() {
                self.pan += resp.drag_delta();
            }

            let img_area = Rect::from_min_max(tile.min, Pos2::new(tile.max.x, tile.max.y - 24.0));
            let p = &self.photos[idx];
            if let Some(tex) = self.pipeline.rendered_texture(
                ctx,
                &p.path,
                p.embedded.as_ref(),
                p.exif.orientation,
                &self.film,
                self.film_enabled,
                self.focus_peaking,
                self.clipping,
            ) {
                draw_photo_in_rect(ui.painter(), img_area, tex, self.zoomed, self.pan);
            }
            let caption = format!(
                "{}{}  {}",
                p.name,
                if p.tagged { "  ✓" } else { "" },
                p.exif.hud_line()
            );
            ui.painter().text(
                Pos2::new(tile.min.x + 6.0, tile.max.y - 12.0),
                egui::Align2::LEFT_CENTER,
                caption,
                egui::FontId::proportional(11.0),
                fg,
            );
        }
    }

    fn draw_empty_state(&mut self, ui: &mut Ui) {
        let rect = ui.available_rect_before_wrap();
        ui.painter().rect_filled(rect, 0.0, WASHI);
        ui.allocate_ui_at_rect(rect, |ui| {
            ui.centered_and_justified(|ui| {
                ui.vertical_centered(|ui| {
                    ui.add_space(rect.height() * 0.30);
                    ui.label(RichText::new("「コマ」").size(38.0).strong().color(SUMI));
                    ui.add_space(6.0);
                    ui.label(
                        RichText::new("Fast RAW photo culling & film emulation for Windows")
                            .size(14.0)
                            .color(SUMI_SOFT),
                    );
                    ui.add_space(16.0);
                    if ink_button(ui, "Open Photo Folder… (Ctrl+O)", true).clicked() {
                        if let Some(dir) = rfd::FileDialog::new().pick_folder() {
                            self.open_folder(dir);
                        }
                    }
                    ui.add_space(10.0);
                    ui.label(
                        RichText::new("Or drag & drop a folder of CR3 / ARW / NEF / RAF / DNG / JPG files here")
                            .size(11.5)
                            .color(SUMI_SOFT),
                    );
                });
            });
        });
    }
}

impl eframe::App for KomaApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if self.pipeline.poll(ctx) {
            ctx.request_repaint();
        }

        // Drag & drop folder onto window
        let dropped: Option<PathBuf> = ctx.input(|i| {
            i.raw
                .dropped_files
                .first()
                .and_then(|f| f.path.clone())
                .map(|p| if p.is_dir() { p } else { p.parent().unwrap_or(Path::new(".")).to_path_buf() })
        });
        if let Some(dir) = dropped {
            self.open_folder(dir);
        }

        self.handle_shortcuts(ctx);

        let visible = self.visible_indices();
        if !visible.is_empty() && !visible.contains(&self.cursor) {
            self.cursor = visible[0];
        }

        self.draw_top_bar(ctx, visible.len());
        self.draw_side_panel(ctx);

        egui::CentralPanel::default()
            .frame(egui::Frame::none().fill(WASHI))
            .show(ctx, |ui| match self.view {
                ViewMode::Grid => self.draw_grid(ui, ctx, &visible),
                ViewMode::Loupe => self.draw_loupe(ui, ctx, &visible),
                ViewMode::Compare => self.draw_compare(ui, ctx, &visible),
            });

        // Toast notification
        if let Some((msg, at)) = &self.status_toast {
            if at.elapsed().as_secs_f32() < 3.0 {
                egui::Area::new(egui::Id::new("koma_toast"))
                    .anchor(egui::Align2::CENTER_BOTTOM, Vec2::new(0.0, -44.0))
                    .show(ctx, |ui| {
                        egui::Frame::none()
                            .fill(SUMI)
                            .inner_margin(egui::Margin::symmetric(14.0, 7.0))
                            .rounding(Rounding::same(6.0))
                            .show(ui, |ui| {
                                ui.label(RichText::new(msg).size(12.0).color(WASHI));
                            });
                    });
                ctx.request_repaint_after(std::time::Duration::from_millis(250));
            } else {
                self.status_toast = None;
            }
        }

        // Copy / Export completion dialog
        if let Some(report) = self.copy_report.clone() {
            let mut open = true;
            egui::Window::new(&report.title)
                .collapsible(false)
                .resizable(false)
                .anchor(egui::Align2::CENTER_CENTER, Vec2::ZERO)
                .open(&mut open)
                .show(ctx, |ui| {
                    ui.label(format!("Destination: {}", report.dest.display()));
                    ui.add_space(6.0);
                    ui.label(format!(
                        "Completed: {}  ·  Skipped (existing): {}  ·  Errors: {}",
                        report.copied, report.skipped, report.errors
                    ));
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        if ink_button(ui, "Show in Explorer", true).clicked() {
                            #[cfg(target_os = "windows")]
                            let _ = std::process::Command::new("explorer").arg(&report.dest).spawn();
                            #[cfg(not(target_os = "windows"))]
                            let _ = std::process::Command::new("xdg-open").arg(&report.dest).spawn();
                        }
                        if chip_button(ui, "Done", false).clicked() {
                            self.copy_report = None;
                        }
                    });
                });
            if !open {
                self.copy_report = None;
            }
        }
    }
}

fn label_color(code: u8) -> Option<Color32> {
    match code {
        1 => Some(LABEL_RED),
        2 => Some(LABEL_YELLOW),
        3 => Some(LABEL_GREEN),
        4 => Some(LABEL_BLUE),
        _ => None,
    }
}

fn fit_rect(bounds: Rect, img_size: Vec2) -> Rect {
    if img_size.x <= 0.0 || img_size.y <= 0.0 {
        return bounds;
    }
    let scale = (bounds.width() / img_size.x).min(bounds.height() / img_size.y);
    let size = img_size * scale;
    Rect::from_center_size(bounds.center(), size)
}

fn draw_photo_in_rect(
    painter: &egui::Painter,
    area: Rect,
    tex: &egui::TextureHandle,
    zoomed: bool,
    pan: Vec2,
) {
    let sz = tex.size_vec2();
    if !zoomed {
        let fit = fit_rect(area, sz);
        painter.image(
            tex.id(),
            fit,
            Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)),
            Color32::WHITE,
        );
    } else {
        // 100% 1:1 pixel zoom clipped to `area`, pannable via `pan`
        let clipped = painter.with_clip_rect(area);
        let draw_rect = Rect::from_center_size(area.center() + pan, sz);
        clipped.image(
            tex.id(),
            draw_rect,
            Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)),
            Color32::WHITE,
        );
    }
}
