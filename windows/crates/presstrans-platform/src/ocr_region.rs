use std::io::Cursor;

use base64::Engine;
use image::codecs::jpeg::JpegEncoder;
use image::imageops::FilterType;
use image::{DynamicImage, RgbaImage as ImageRgba};
use presstrans_core::{
    CanvasSize, NormalizedBox, Point, RawLine, Rect, RegionBlockMerger, RegionColorSampler,
    RegionTranslationDocument, RgbaImage, Size, SourceMode, SurfaceTheme,
};
use windows::core::HSTRING;
use windows::Globalization::Language;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

pub trait RegionOcrBackend {
    fn extract_lines(&self, image: &RgbaImage, canvas_size: Size) -> Vec<RawLine>;
}

pub struct WinRtRegionOcr;

impl RegionOcrBackend for WinRtRegionOcr {
    fn extract_lines(&self, image: &RgbaImage, canvas_size: Size) -> Vec<RawLine> {
        if !image.is_valid() {
            return Vec::new();
        }
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let lines = extract_winrt_lines(image, canvas_size).unwrap_or_default();
            CoUninitialize();
            lines
        }
    }
}

fn extract_winrt_lines(image: &RgbaImage, canvas_size: Size) -> Option<Vec<RawLine>> {
    let writer = DataWriter::new().ok()?;
    writer.WriteBytes(&image.data).ok()?;
    let buffer = writer.DetachBuffer().ok()?;

    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(
        &buffer,
        BitmapPixelFormat::Rgba8,
        image.width as i32,
        image.height as i32,
    )
    .ok()?;

    let engine = OcrEngine::TryCreateFromUserProfileLanguages()
        .ok()
        .or_else(|| {
            Language::CreateLanguage(&HSTRING::from("en-US"))
                .ok()
                .and_then(|lang| OcrEngine::TryCreateFromLanguage(&lang).ok())
        })?;

    let result = engine.RecognizeAsync(&bitmap).ok()?.get().ok()?;
    let text_angle: f64 = result
        .TextAngle()
        .ok()
        .and_then(|v| v.Value().ok())
        .unwrap_or(0.0);
    let ocr_lines = result.Lines().ok()?;

    let img_w = image.width.max(1) as f64;
    let img_h = image.height.max(1) as f64;
    let mut out = Vec::new();

    for idx in 0..ocr_lines.Size().ok()? {
        let line = ocr_lines.GetAt(idx).ok()?;
        let text = line.Text().ok()?.to_string();
        let trimmed = text.trim();
        if trimmed.is_empty() {
            continue;
        }
        let words = line.Words().ok()?;
        let word_count = words.Size().ok()?;
        if word_count == 0 {
            continue;
        }

        let mut min_x = f64::INFINITY;
        let mut min_y = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_y = f64::NEG_INFINITY;

        for w_idx in 0..word_count {
            let Ok(word) = words.GetAt(w_idx) else {
                continue;
            };
            let Ok(rect) = word.BoundingRect() else {
                continue;
            };
            min_x = min_x.min(rect.X as f64);
            min_y = min_y.min(rect.Y as f64);
            max_x = max_x.max(rect.X as f64 + rect.Width as f64);
            max_y = max_y.max(rect.Y as f64 + rect.Height as f64);
        }
        if !min_x.is_finite() || max_x <= min_x || max_y <= min_y {
            continue;
        }

        let ux = (min_x / img_w).clamp(0.0, 1.0);
        let uy_top = (min_y / img_h).clamp(0.0, 1.0);
        let uw = ((max_x - min_x) / img_w).clamp(0.001, 1.0 - ux);
        let uh = ((max_y - min_y) / img_h).clamp(0.001, 1.0 - uy_top);

        let top_left_unit = Rect::new(ux, uy_top, uw, uh);
        let vision_bottom_left = Rect::new(ux, (1.0 - uy_top - uh).clamp(0.0, 1.0), uw, uh);
        let box_rect = NormalizedBox::from_top_left_unit(top_left_unit);

        let mut raw = RawLine::new(box_rect, trimmed);
        raw.vision_rect = Some(vision_bottom_left);
        raw.is_code_identifier = RegionBlockMerger::is_code_identifier(trimmed);
        if text_angle.abs() > 4.0 {
            raw.angle_deg = text_angle;
            raw.oriented_width_pt = Some((uw * canvas_size.width).max(1.0));
            raw.oriented_height_pt = Some((uh * canvas_size.height).max(1.0));
        }
        if text_angle.abs() > 75.0 || (box_rect.h as f64 > box_rect.w as f64 * 1.8 && trimmed.chars().count() >= 3) {
            raw.is_vertical = true;
        }
        out.push(raw);
    }

    Some(out)
}

/// Runs local OCR + background/ink color sampling + block merging for 1:1 region reconstruction.
pub fn recognize_region(image: &RgbaImage, canvas_size: Size) -> RegionTranslationDocument {
    recognize_region_with_backend(&WinRtRegionOcr, image, canvas_size)
}

pub fn recognize_region_with_backend(
    backend: &dyn RegionOcrBackend,
    image: &RgbaImage,
    canvas_size: Size,
) -> RegionTranslationDocument {
    let sampler = RegionColorSampler::from_image(image);
    let theme = sampler
        .as_ref()
        .map(|s| s.overall_theme)
        .unwrap_or(SurfaceTheme::Light);

    let mut raw_lines = backend.extract_lines(image, canvas_size);
    if raw_lines.is_empty() {
        let mut doc = RegionTranslationDocument::new(
            SourceMode::LocalOCRPreview,
            CanvasSize::from_size(canvas_size),
            theme,
            Vec::new(),
        );
        if let Some(s) = sampler {
            doc.canvas_bg_hex = Some(s.dominant_bg_hex);
            doc.bg_uniformity = Some(s.background_uniformity);
        }
        return doc;
    }

    if let Some(ref sampler) = sampler {
        let mut strokes: Vec<(usize, f64)> = Vec::new();
        for (idx, line) in raw_lines.iter_mut().enumerate() {
            if let Some(vr) = line.vision_rect {
                let (bg, fg) = sampler.sample_colors_vision(vr);
                line.bg_hex = Some(bg);
                line.fg_hex = Some(fg);
                line.font_pt = sampler.estimate_font_pt_vision(
                    vr,
                    &line.text,
                    canvas_size.height,
                    Some(canvas_size.width),
                    1,
                    line.is_vertical,
                );
                line.clearance = Some(sampler.obstacle_free_clearance(vr, canvas_size));
                line.has_visual_companion = sampler.has_visual_row_companion(vr, canvas_size);
                line.has_left_icon = sampler.has_left_graphic_icon(vr, canvas_size);
                let contrast = sampler.sample_line_contrast(vr);
                if let Some(s_px) = sampler.measure_stroke_px(vr, contrast, line.is_vertical) {
                    strokes.push((idx, s_px));
                }
            } else {
                let (bg, fg) = sampler.sample_colors_in_box(line.box_rect);
                line.bg_hex = Some(bg);
                line.fg_hex = Some(fg);
                line.font_pt = sampler.estimate_font_pt_in_box(
                    line.box_rect,
                    &line.text,
                    canvas_size.height,
                    Some(canvas_size.width),
                    1,
                    line.is_vertical,
                );
            }
        }

        if strokes.len() >= 2 {
            let mut vals: Vec<f64> = strokes.iter().map(|&(_, s)| s).collect();
            vals.sort_by(f64::total_cmp);
            let median_stroke = vals[vals.len() / 2].max(0.4);
            for (idx, stroke) in strokes {
                let rel = stroke / median_stroke;
                raw_lines[idx].relative_stroke = Some(rel);
                if rel >= 1.24 {
                    raw_lines[idx].is_bold_line = true;
                }
            }
        }
    }

    let canvas_bg_hex = sampler.as_ref().map(|s| s.dominant_bg_hex.clone());
    let bg_uniformity = sampler.as_ref().map(|s| s.background_uniformity);

    let blocks = if let Some(ref s) = sampler {
        let divider = |a: &RawLine, b: &RawLine| -> bool {
            if let (Some(va), Some(vb)) = (a.vision_rect, b.vision_rect) {
                s.has_horizontal_rule(va, vb)
            } else {
                false
            }
        };
        RegionBlockMerger::merge(
            &raw_lines,
            canvas_bg_hex.as_deref(),
            Some(canvas_size.height),
            Some(&divider),
        )
    } else {
        RegionBlockMerger::merge(&raw_lines, None, Some(canvas_size.height), None)
    };

    let mut doc = RegionTranslationDocument::new(
        SourceMode::LocalOCRPreview,
        CanvasSize::from_size(canvas_size),
        theme,
        blocks,
    );
    doc.canvas_bg_hex = canvas_bg_hex;
    doc.bg_uniformity = bg_uniformity;
    doc
}

pub fn infer_theme(image: Option<&RgbaImage>) -> SurfaceTheme {
    image
        .and_then(RegionColorSampler::from_image)
        .map(|s| s.overall_theme)
        .unwrap_or(SurfaceTheme::Light)
}

pub fn apply_sampled_colors(
    blocks: &[presstrans_core::LayoutTextBlock],
    image: &RgbaImage,
    canvas_size: Size,
) -> (SurfaceTheme, Vec<presstrans_core::LayoutTextBlock>) {
    let Some(sampler) = RegionColorSampler::from_image(image) else {
        return (SurfaceTheme::Light, blocks.to_vec());
    };
    let styled = blocks
        .iter()
        .map(|block| {
            let mut b = block.clone();
            let (bg, fg) = sampler.sample_colors_in_box(b.box_rect);
            if b.bg_hex.is_none() {
                b.bg_hex = Some(bg);
            }
            if b.fg_hex.is_none() {
                b.fg_hex = Some(fg);
            }
            if b.font_pt.is_none() {
                b.font_pt = sampler.estimate_font_pt_in_box(
                    b.box_rect,
                    &b.source,
                    canvas_size.height,
                    Some(canvas_size.width),
                    b.lines,
                    b.is_vertical,
                );
            }
            b
        })
        .collect();
    (sampler.overall_theme, styled)
}

/// Crops a top-left pixel rectangle out of an `RgbaImage`.
pub fn crop_rgba(image: &RgbaImage, x: u32, y: u32, width: u32, height: u32) -> Option<RgbaImage> {
    if !image.is_valid() || x >= image.width || y >= image.height {
        return None;
    }
    let w = width.min(image.width - x).max(1);
    let h = height.min(image.height - y).max(1);
    let src_stride = image.width as usize * 4;
    let dst_stride = w as usize * 4;
    let mut out = Vec::with_capacity(h as usize * dst_stride);
    for row in 0..h as usize {
        let start = (y as usize + row) * src_stride + x as usize * 4;
        out.extend_from_slice(&image.data[start..start + dst_stride]);
    }
    Some(RgbaImage {
        width: w,
        height: h,
        data: out,
    })
}

/// Encodes an `RgbaImage` as a `data:image/jpeg;base64,...` string, scaled within `max_dimension`.
pub fn encode_jpeg_data_url(
    image: &RgbaImage,
    max_dimension: u32,
    quality: u8,
) -> Option<String> {
    if !image.is_valid() {
        return None;
    }
    let rgba = ImageRgba::from_raw(image.width, image.height, image.data.clone())?;
    let mut dyn_img = DynamicImage::ImageRgba8(rgba);
    if max_dimension > 0 && image.width.max(image.height) > max_dimension {
        dyn_img = dyn_img.resize(max_dimension, max_dimension, FilterType::Triangle);
    }
    let rgb = dyn_img.into_rgb8();
    let mut buf = Vec::new();
    {
        let mut cursor = Cursor::new(&mut buf);
        let encoder = JpegEncoder::new_with_quality(&mut cursor, quality.clamp(30, 98));
        rgb.write_with_encoder(encoder).ok()?;
    }
    let b64 = base64::engine::general_purpose::STANDARD.encode(&buf);
    Some(format!("data:image/jpeg;base64,{b64}"))
}

#[allow(dead_code)]
fn _point_unused(_: Point) {}
