//! Washi & Sumi visual theme ported 1:1 from Koma's macOS Theme.swift.
//! Warm washi paper for surfaces, sumi ink for type and marks, and 「」 viewfinder corner brackets.

use egui::{Color32, Pos2, Rect, Rounding, Stroke, Ui, Vec2, Visuals};

pub const WASHI: Color32 = Color32::from_rgb(244, 241, 234); // #F4F1EA
pub const WASHI_DEEP: Color32 = Color32::from_rgb(236, 232, 224); // #ECE8E0
pub const CARD: Color32 = Color32::from_rgb(251, 250, 245); // #FBFAF5
pub const SELECTED_CARD: Color32 = Color32::from_rgb(228, 224, 215);
pub const HAIRLINE: Color32 = Color32::from_rgb(213, 208, 198); // #D5D0C6
pub const SUMI: Color32 = Color32::from_rgb(20, 20, 22); // #141416
pub const SUMI_SOFT: Color32 = Color32::from_rgb(107, 102, 94); // #6B665E
pub const INK_MAT: Color32 = Color32::from_rgb(19, 19, 18); // dark loupe background
pub const HANKO_RED: Color32 = Color32::from_rgb(194, 59, 43); // tag / hanko accent

pub const LABEL_RED: Color32 = Color32::from_rgb(214, 64, 58);
pub const LABEL_YELLOW: Color32 = Color32::from_rgb(218, 168, 34);
pub const LABEL_GREEN: Color32 = Color32::from_rgb(66, 158, 92);
pub const LABEL_BLUE: Color32 = Color32::from_rgb(60, 128, 214);

pub fn apply_washi_theme(ctx: &egui::Context) {
    let mut visuals = Visuals::light();
    visuals.panel_fill = WASHI_DEEP;
    visuals.window_fill = WASHI;
    visuals.extreme_bg_color = CARD;
    visuals.faint_bg_color = WASHI;
    visuals.override_text_color = Some(SUMI);
    visuals.selection.bg_fill = SUMI;
    visuals.selection.stroke = Stroke::new(1.0_f32, WASHI);
    visuals.widgets.noninteractive.bg_fill = WASHI_DEEP;
    visuals.widgets.noninteractive.bg_stroke = Stroke::new(1.0_f32, HAIRLINE);
    visuals.widgets.noninteractive.fg_stroke = Stroke::new(1.0_f32, SUMI);
    visuals.widgets.inactive.bg_fill = CARD;
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, HAIRLINE);
    visuals.widgets.inactive.fg_stroke = Stroke::new(1.0_f32, SUMI);
    visuals.widgets.hovered.bg_fill = SELECTED_CARD;
    visuals.widgets.hovered.bg_stroke = Stroke::new(1.0_f32, SUMI_SOFT);
    visuals.widgets.hovered.fg_stroke = Stroke::new(1.0_f32, SUMI);
    visuals.widgets.active.bg_fill = SUMI;
    visuals.widgets.active.bg_stroke = Stroke::new(1.0_f32, SUMI);
    visuals.widgets.active.fg_stroke = Stroke::new(1.0_f32, WASHI);
    visuals.window_stroke = Stroke::new(1.0_f32, HAIRLINE);
    ctx.set_visuals(visuals);
}

/// Draw the icon's 「 (top-left) and 」 (bottom-right) viewfinder brackets inside `r`.
pub fn draw_brackets(painter: &egui::Painter, r: Rect, arm: f32, thickness: f32, color: Color32) {
    let tl_h = Rect::from_min_size(r.min, Vec2::new(arm, thickness));
    let tl_v = Rect::from_min_size(r.min, Vec2::new(thickness, arm));
    let br_h = Rect::from_min_size(
        Pos2::new(r.max.x - arm, r.max.y - thickness),
        Vec2::new(arm, thickness),
    );
    let br_v = Rect::from_min_size(
        Pos2::new(r.max.x - thickness, r.max.y - arm),
        Vec2::new(thickness, arm),
    );
    for rect in [tl_h, tl_v, br_h, br_v] {
        painter.rect_filled(rect, 0.0, color);
    }
}

/// Section header with a 「 mark, uppercase tracking title, and hairline rule.
pub fn section_title(ui: &mut Ui, text: &str) {
    ui.add_space(6.0);
    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = 4.0;
        ui.label(
            egui::RichText::new("「")
                .size(13.0)
                .strong()
                .color(SUMI),
        );
        ui.label(
            egui::RichText::new(text.to_uppercase())
                .size(10.5)
                .strong()
                .color(SUMI),
        );
        let avail = ui.available_width();
        if avail > 6.0 {
            let (rect, _) = ui.allocate_exact_size(Vec2::new(avail, 12.0), egui::Sense::hover());
            let y = rect.center().y;
            ui.painter().line_segment(
                [Pos2::new(rect.min.x + 2.0, y), Pos2::new(rect.max.x, y)],
                Stroke::new(1.0_f32, HAIRLINE),
            );
        }
    });
    ui.add_space(3.0);
}

/// Small selectable chip button matching Koma's sumi/washi chips.
pub fn chip_button(ui: &mut Ui, label: &str, active: bool) -> egui::Response {
    let fill = if active { SUMI } else { CARD };
    let text_color = if active { WASHI } else { SUMI };
    let stroke = if active {
        Stroke::new(1.0_f32, SUMI)
    } else {
        Stroke::new(1.0_f32, HAIRLINE)
    };
    let btn = egui::Button::new(egui::RichText::new(label).size(11.0).color(text_color))
        .fill(fill)
        .stroke(stroke)
        .rounding(Rounding::same(4.0));
    ui.add(btn)
}

/// Solid sumi-ink primary action button ("hanko stamp").
pub fn ink_button(ui: &mut Ui, label: &str, prominent: bool) -> egui::Response {
    let fill = if prominent { SUMI } else { CARD };
    let text_color = if prominent { WASHI } else { SUMI };
    let stroke = if prominent {
        Stroke::NONE
    } else {
        Stroke::new(1.0_f32, SUMI_SOFT)
    };
    let btn = egui::Button::new(
        egui::RichText::new(label)
            .size(12.0)
            .strong()
            .color(text_color),
    )
    .fill(fill)
    .stroke(stroke)
    .min_size(Vec2::new(0.0, 28.0))
    .rounding(Rounding::same(5.0));
    ui.add(btn)
}
