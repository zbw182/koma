#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod app;
mod film;
mod overlays;
mod pipeline;
mod raw;
mod theme;
mod xmp;

use std::path::PathBuf;

fn load_app_icon() -> Option<egui::IconData> {
    let bytes = include_bytes!("../../docs/icon.png");
    let img = image::load_from_memory(bytes).ok()?.to_rgba8();
    let (w, h) = img.dimensions();
    Some(egui::IconData {
        rgba: img.into_raw(),
        width: w,
        height: h,
    })
}

fn main() -> eframe::Result<()> {
    let initial_folder = std::env::args().nth(1).map(PathBuf::from).filter(|p| p.is_dir());

    let mut viewport = egui::ViewportBuilder::default()
        .with_title("Koma (コマ)")
        .with_inner_size([1360.0, 860.0])
        .with_min_inner_size([800.0, 540.0])
        .with_drag_and_drop(true);

    if let Some(icon) = load_app_icon() {
        viewport = viewport.with_icon(icon);
    }

    let options = eframe::NativeOptions {
        viewport,
        ..Default::default()
    };

    eframe::run_native(
        "Koma",
        options,
        Box::new(move |cc| Ok(Box::new(app::KomaApp::new(cc, initial_folder)))),
    )
}
