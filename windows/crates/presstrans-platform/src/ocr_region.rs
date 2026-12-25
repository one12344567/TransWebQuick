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
            let initialized = CoInitializeEx(None, COINIT_MULTITHREADED).is_ok();
            let lines = extract_winrt_lines(image, canvas_size).unwrap_or_default();
            if initialized { CoUninitialize(); }
            lines
        }
    }
}

pub(crate) fn sample_corner_rgb(image: &RgbaImage) -> [u8; 4] {
    if !image.is_valid() {
        return [255, 255, 255, 255];
    }
    let w = image.width as usize;
    let h = image.height as usize;
    let coords = [
        (0usize, 0usize),
        (w.saturating_sub(1), 0usize),
        (0usize, h.saturating_sub(1)),
        (w.saturating_sub(1), h.saturating_sub(1)),
    ];
    let mut rs = [0u8; 4];
    let mut gs = [0u8; 4];
    let mut bs = [0u8; 4];
    for (i, &(x, y)) in coords.iter().enumerate() {
        let p = (y * w + x) * 4;
        rs[i] = image.data[p];
        gs[i] = image.data[p + 1];
        bs[i] = image.data[p + 2];
    }
    rs.sort_unstable();
    gs.sort_unstable();
    bs.sort_unstable();
    [rs[2], gs[2], bs[2], 255]
}

/// Upscales small captures (`max(w,h) < min_long_side`) by 2x and adds a uniform border pad
/// so WinRT OCR handles small glyphs and edge-adjacent text reliably.
pub(crate) fn prepare_winrt_image(
    image: &RgbaImage,
    min_long_side: u32,
    pad: u32,
) -> Option<(RgbaImage, f64, f64)> {
    let raw = ImageRgba::from_raw(image.width, image.height, image.data.clone())?;
    let scale = if image.width.max(image.height) < min_long_side {
        2.0_f64
    } else {
        1.0_f64
    };
    let scaled = if scale > 1.5 {
        image::imageops::resize(
            &raw,
            image.width.saturating_mul(2),
            image.height.saturating_mul(2),
            FilterType::CatmullRom,
        )
    } else {
        raw
    };

    let sw = scaled.width() as usize;
    let sh = scaled.height() as usize;
    let pw = sw + (pad as usize) * 2;
    let ph = sh + (pad as usize) * 2;
    let bg = sample_corner_rgb(image);
    let mut out = vec![0u8; pw * ph * 4];
    let (chunks, _) = out.as_chunks_mut::<4>();
    for px in chunks {
        px.copy_from_slice(&bg);
    }
    let src_raw = scaled.as_raw();
    let p_off = pad as usize;
    for row in 0..sh {
        let dst_start = ((row + p_off) * pw + p_off) * 4;
        let src_start = row * sw * 4;
        out[dst_start..dst_start + sw * 4].copy_from_slice(&src_raw[src_start..src_start + sw * 4]);
    }

    let prepared = RgbaImage::from_raw(pw as u32, ph as u32, out)?;
    Some((prepared, scale, pad as f64))
}

fn extract_winrt_lines(image: &RgbaImage, canvas_size: Size) -> Option<Vec<RawLine>> {
    let (prepared, scale, pad) = prepare_winrt_image(image, 1200, 24)?;

    let writer = DataWriter::new().ok()?;
    writer.WriteBytes(&prepared.data).ok()?;
    let buffer = writer.DetachBuffer().ok()?;

    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(
        &buffer,
        BitmapPixelFormat::Rgba8,
        prepared.width as i32,
        prepared.height as i32,
    )
    .ok()?;

    let engine = Language::CreateLanguage(&HSTRING::from("en-US"))
        .ok()
        .and_then(|lang| {
            if OcrEngine::IsLanguageSupported(&lang).ok() == Some(true) {
                OcrEngine::TryCreateFromLanguage(&lang).ok()
            } else {
                None
            }
        })
        .or_else(|| OcrEngine::TryCreateFromUserProfileLanguages().ok())?;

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
            let x0 = ((rect.X as f64 - pad) / scale).clamp(0.0, img_w);
            let y0 = ((rect.Y as f64 - pad) / scale).clamp(0.0, img_h);
            let x1 = (((rect.X + rect.Width) as f64 - pad) / scale).clamp(0.0, img_w);
            let y1 = (((rect.Y + rect.Height) as f64 - pad) / scale).clamp(0.0, img_h);
            min_x = min_x.min(x0);
            min_y = min_y.min(y0);
            max_x = max_x.max(x1);
            max_y = max_y.max(y1);
        }
        if !min_x.is_finite() || max_x <= min_x || max_y <= min_y {
            continue;
        }

        let ux = (min_x / img_w).clamp(0.0, 1.0);
        let uy_top = (min_y / img_h).clamp(0.0, 1.0);
        let uw = ((max_x - min_x) / img_w).min(1.0 - ux);
        let uh = ((max_y - min_y) / img_h).min(1.0 - uy_top);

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
        if (75.0..=105.0).contains(&text_angle.abs())
            || (uh * canvas_size.height > uw * canvas_size.width * 1.8
                && trimmed.chars().count() >= 3)
        {
            raw.is_vertical = true;
        }
        out.push(raw);
    }

    Some(out)
}

struct AutoRegionOcr;

impl RegionOcrBackend for AutoRegionOcr {
    fn extract_lines(&self, image: &RgbaImage, canvas_size: Size) -> Vec<RawLine> {
        if let Some(lines) = crate::ocr_paddle::extract_paddle_lines(image, canvas_size).filter(|lines| !lines.is_empty()) {
            return lines;
        }
        WinRtRegionOcr.extract_lines(image, canvas_size)
    }
}

/// Runs local OCR (PP-OCRv5 ONNX when models exist, else WinRT fallback) + color sampling + block merging for 1:1 region reconstruction.
pub fn recognize_region(image: &RgbaImage, canvas_size: Size) -> RegionTranslationDocument {
    recognize_region_with_backend(&AutoRegionOcr, image, canvas_size)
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
        let px_to_pt = if image.height > 0 {
            canvas_size.height / image.height as f64
        } else {
            1.0
        };
        let mut strokes: Vec<(usize, f64, f64)> = Vec::new();
        for (idx, line) in raw_lines.iter_mut().enumerate() {
            let is_oriented = line.angle_deg.abs() > 4.0;
            if is_oriented {
                if let Some(q) = line.vision_quad {
                    let (bg, fg) = sampler.sample_oriented_colors(q[0], q[1], q[2], q[3]);
                    line.bg_hex = Some(bg);
                    line.fg_hex = Some(fg);
                } else if let Some(vr) = line.vision_rect {
                    let (bg, fg) = sampler.sample_colors_vision(vr);
                    line.bg_hex = Some(bg);
                    line.fg_hex = Some(fg);
                } else {
                    let (bg, fg) = sampler.sample_colors_in_box(line.box_rect);
                    line.bg_hex = Some(bg);
                    line.fg_hex = Some(fg);
                }
                if line.is_vertical {
                    line.font_pt = line
                        .vision_rect
                        .and_then(|vr| {
                            sampler.estimate_font_pt_vision(
                                vr,
                                &line.text,
                                canvas_size.height,
                                Some(canvas_size.width),
                                1,
                                true,
                            )
                        })
                        .or_else(|| line.oriented_height_pt.map(|h| (h * 0.72).max(6.5)));
                } else {
                    line.font_pt = line
                        .oriented_height_pt
                        .map(|h| (h * 0.72).max(6.5))
                        .or_else(|| {
                            line.vision_rect.and_then(|vr| {
                                sampler.estimate_font_pt_vision(
                                    vr,
                                    &line.text,
                                    canvas_size.height,
                                    Some(canvas_size.width),
                                    1,
                                    false,
                                )
                            })
                        });
                }
                line.clearance = None;
                line.has_visual_companion = false;
                line.has_left_icon = false;
            } else if let Some(vr) = line.vision_rect {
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
                if !line.is_vertical && !RegionBlockMerger::is_numeric_or_symbolic(&line.text) {
                    let contrast = sampler.sample_line_contrast(vr);
                    if let Some(s_px) = sampler.measure_stroke_px(vr, contrast, false) {
                        if let Some(fp) = line.font_pt.filter(|&p| p >= 6.0) {
                            let sn = (s_px * px_to_pt) / fp;
                            strokes.push((idx, s_px, sn));
                        }
                    }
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

        // Font-size-normalized 40th-percentile baseline stroke width (1:1 parity with macOS).
        if !strokes.is_empty() {
            let mut weighted_norms: Vec<f64> = Vec::with_capacity(strokes.len() * 2);
            for &(idx, _s_px, sn) in &strokes {
                let words = raw_lines[idx].text.split_whitespace().count();
                let rep = words.div_ceil(2).clamp(1, 6);
                for _ in 0..rep {
                    weighted_norms.push(sn);
                }
            }
            weighted_norms.sort_by(f64::total_cmp);
            let p40_idx = ((weighted_norms.len() - 1) as f64 * 0.40) as usize;
            let baseline_stroke_norm = weighted_norms[p40_idx];

            for &(idx, s_px, sn) in &strokes {
                let mut same_size_px: Vec<f64> = strokes
                    .iter()
                    .filter_map(|&(j, other_s_px, _)| {
                        let matches_size = match (raw_lines[idx].font_pt, raw_lines[j].font_pt) {
                            (Some(p_a), Some(p_b)) => p_a.max(p_b) <= p_a.min(p_b) * 1.22,
                            _ => {
                                let ha = raw_lines[idx].box_rect.h;
                                let hb = raw_lines[j].box_rect.h;
                                let min_h = ha.min(hb).max(1);
                                ha.max(hb) <= (min_h as f64 * 1.22) as i32 + 1
                            }
                        };
                        matches_size.then_some(other_s_px)
                    })
                    .collect();

                if same_size_px.len() >= 4 {
                    same_size_px.sort_by(f64::total_cmp);
                    let base_idx = ((same_size_px.len() - 1) as f64 * 0.40) as usize;
                    let same_size_base_px = same_size_px[base_idx];
                    if same_size_base_px > 0.0 {
                        let rel = s_px / same_size_base_px;
                        raw_lines[idx].relative_stroke = Some(rel);
                        if rel >= 1.26 {
                            raw_lines[idx].is_bold_line = true;
                        }
                    }
                } else if baseline_stroke_norm > 0.0 {
                    let rel = sn / baseline_stroke_norm;
                    raw_lines[idx].relative_stroke = Some(rel);
                    if raw_lines.len() >= 2 {
                        if rel >= 1.30 {
                            raw_lines[idx].is_bold_line = true;
                        }
                    } else if sn >= 0.165 {
                        raw_lines[idx].is_bold_line = true;
                    }
                }
            }
        }
    }

    // UI Command Column Heuristic: when >= 3 left-icon single-word slugs align in one column
    // and >= half are snake_case/kebab-case identifiers, keep all single-word ASCII slugs intact.
    let icon_slug_indices: Vec<usize> = raw_lines
        .iter()
        .enumerate()
        .filter_map(|(i, l)| {
            (l.has_left_icon && !l.text.chars().any(char::is_whitespace)).then_some(i)
        })
        .collect();
    if icon_slug_indices.len() >= 3 {
        let mut xs: Vec<i32> = icon_slug_indices
            .iter()
            .map(|&i| raw_lines[i].box_rect.x)
            .collect();
        xs.sort_unstable();
        let anchor_x = xs[xs.len() / 2];
        let col_indices: Vec<usize> = icon_slug_indices
            .into_iter()
            .filter(|&i| (raw_lines[i].box_rect.x - anchor_x).abs() <= 18)
            .collect();
        let code_hits = col_indices
            .iter()
            .filter(|&&i| raw_lines[i].is_code_identifier)
            .count();
        if col_indices.len() >= 3 && code_hits * 2 >= col_indices.len() {
            for line in &mut raw_lines {
                if (line.box_rect.x - anchor_x).abs() <= 18
                    && !line.text.chars().any(char::is_whitespace)
                    && line.text.is_ascii()
                {
                    line.is_code_identifier = true;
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

/// Fast zero-allocation light/dark theme estimate sampling a 6x6 grid across the image.
pub fn quick_infer_theme(image: &RgbaImage) -> SurfaceTheme {
    if !image.is_valid() || image.width == 0 || image.height == 0 {
        return SurfaceTheme::Light;
    }
    let w = image.width as usize;
    let h = image.height as usize;
    let mut dark_votes = 0usize;
    let mut total = 0usize;
    for ry in 0..6usize {
        let y = ((ry * 2 + 1) * h) / 12;
        let y = y.min(h - 1);
        for rx in 0..6usize {
            let x = ((rx * 2 + 1) * w) / 12;
            let x = x.min(w - 1);
            let idx = (y * w + x) * 4;
            let luma = 0.2126 * image.data[idx] as f64
                + 0.7152 * image.data[idx + 1] as f64
                + 0.0722 * image.data[idx + 2] as f64;
            if luma < 128.0 {
                dark_votes += 1;
            }
            total += 1;
        }
    }
    if dark_votes * 2 > total {
        SurfaceTheme::Dark
    } else {
        SurfaceTheme::Light
    }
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
