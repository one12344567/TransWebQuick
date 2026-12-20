use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use image::imageops::FilterType;
use image::RgbImage;
use paddle_ocr_rs::ocr_lite::OcrLite;
use presstrans_core::{
    NormalizedBox, Point, RawLine, Rect, RegionBlockMerger, RgbaImage, Size,
};

use crate::ocr_region::RegionOcrBackend;

pub const DET_MODEL_NAME: &str = "ch_PP-OCRv5_mobile_det.onnx";
pub const CLS_MODEL_NAME: &str = "ch_ppocr_mobile_v2.0_cls_infer.onnx";
pub const REC_MODEL_NAME: &str = "ch_PP-OCRv5_rec_mobile_infer.onnx";

static PADDLE_ENGINE: OnceLock<Mutex<Option<OcrLite>>> = OnceLock::new();

fn has_all_models(dir: &Path) -> bool {
    dir.join(DET_MODEL_NAME).is_file()
        && dir.join(CLS_MODEL_NAME).is_file()
        && dir.join(REC_MODEL_NAME).is_file()
}

/// Resolves the directory containing all three PP-OCRv5 ONNX models (`det`, `cls`, `rec`).
pub fn resolve_ocr_model_dir() -> Option<PathBuf> {
    if let Ok(env_dir) = std::env::var("PRESSTRANS_OCR_DIR") {
        let p = PathBuf::from(env_dir.trim());
        if has_all_models(&p) {
            return Some(p);
        }
    }

    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            for candidate in [exe_dir.join("ocr"), exe_dir.join("assets").join("ocr")] {
                if has_all_models(&candidate) {
                    return Some(candidate);
                }
            }
            roots.push(exe_dir.to_path_buf());
        }
    }

    let local_app_ocr = crate::AppPreferences::app_data_dir().join("ocr");
    if has_all_models(&local_app_ocr) {
        return Some(local_app_ocr);
    }

    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd);
    }

    for root in roots {
        let mut cursor: Option<&Path> = Some(root.as_path());
        for _ in 0..8 {
            let Some(dir) = cursor else {
                break;
            };
            for rel in [
                Path::new("assets").join("ocr"),
                Path::new("windows").join("assets").join("ocr"),
            ] {
                let candidate = dir.join(rel);
                if has_all_models(&candidate) {
                    return Some(candidate);
                }
            }
            cursor = dir.parent();
        }
    }

    None
}

fn with_paddle_engine<T>(f: impl FnOnce(&mut OcrLite) -> Option<T>) -> Option<T> {
    let mutex = PADDLE_ENGINE.get_or_init(|| {
        let dir = resolve_ocr_model_dir();
        let engine = dir.and_then(|d| {
            let det = d.join(DET_MODEL_NAME);
            let cls = d.join(CLS_MODEL_NAME);
            let rec = d.join(REC_MODEL_NAME);
            let det_s = det.to_str()?;
            let cls_s = cls.to_str()?;
            let rec_s = rec.to_str()?;
            let num_threads = std::thread::available_parallelism()
                .map(|n| n.get().clamp(2, 4))
                .unwrap_or(2);
            let mut ocr = OcrLite::new();
            match ocr.init_models(det_s, cls_s, rec_s, num_threads) {
                Ok(()) => Some(ocr),
                Err(_) => None,
            }
        });
        Mutex::new(engine)
    });

    let mut guard = mutex.lock().ok()?;
    let engine = guard.as_mut()?;
    f(engine)
}

fn rgba_to_rgb(image: &RgbaImage) -> Option<RgbImage> {
    if !image.is_valid() {
        return None;
    }
    let mut rgb = Vec::with_capacity((image.width as usize) * (image.height as usize) * 3);
    let (chunks, _) = image.data.as_chunks::<4>();
    for px in chunks {
        rgb.push(px[0]);
        rgb.push(px[1]);
        rgb.push(px[2]);
    }
    RgbImage::from_raw(image.width, image.height, rgb)
}

pub struct PaddleRegionOcr;

impl RegionOcrBackend for PaddleRegionOcr {
    fn extract_lines(&self, image: &RgbaImage, canvas_size: Size) -> Vec<RawLine> {
        extract_paddle_lines(image, canvas_size).unwrap_or_default()
    }
}

/// Runs local PP-OCRv5 ONNX inference when models are present; returns `None` if engine unavailable.
pub fn extract_paddle_lines(image: &RgbaImage, canvas_size: Size) -> Option<Vec<RawLine>> {
    if !image.is_valid() || image.width < 4 || image.height < 4 {
        return None;
    }
    let base_rgb = rgba_to_rgb(image)?;
    let should_upscale = (image.width.min(image.height) < 180 || image.width.max(image.height) < 520)
        && image.width.max(image.height) <= 1024;
    let (scale, work_rgb) = if should_upscale {
        (
            2.0_f64,
            image::imageops::resize(
                &base_rgb,
                image.width.saturating_mul(2),
                image.height.saturating_mul(2),
                FilterType::CatmullRom,
            ),
        )
    } else {
        (1.0_f64, base_rgb)
    };

    let max_side_len = work_rgb.width().max(work_rgb.height()).clamp(960, 2048);
    let result = with_paddle_engine(|ocr| {
        ocr.detect(&work_rgb, 50, max_side_len, 0.5, 0.3, 1.6, false, false)
            .ok()
    })?;

    let img_w = image.width.max(1) as f64;
    let img_h = image.height.max(1) as f64;
    let mut out = Vec::with_capacity(result.text_blocks.len());

    for block in result.text_blocks {
        let trimmed = block.text.trim();
        if trimmed.is_empty()
            || block.text_score.is_nan()
            || block.text_score < 0.45
            || block.box_points.len() < 4
        {
            continue;
        }

        let mut pts = [(0.0_f64, 0.0_f64); 4];
        let mut min_x = f64::INFINITY;
        let mut min_y = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_y = f64::NEG_INFINITY;

        for (i, pt) in block.box_points.iter().take(4).enumerate() {
            let ox = ((pt.x as f64) / scale).clamp(0.0, img_w);
            let oy = ((pt.y as f64) / scale).clamp(0.0, img_h);
            pts[i] = (ox, oy);
            min_x = min_x.min(ox);
            min_y = min_y.min(oy);
            max_x = max_x.max(ox);
            max_y = max_y.max(oy);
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

        let dx = (pts[1].0 - pts[0].0) * canvas_size.width / img_w;
        let dy = (pts[1].1 - pts[0].1) * canvas_size.height / img_h;
        let top_len = dx.hypot(dy);
        let left_len = ((pts[3].0 - pts[0].0) * canvas_size.width / img_w)
            .hypot((pts[3].1 - pts[0].1) * canvas_size.height / img_h);
        let angle_deg = dy.atan2(dx).to_degrees();
        if angle_deg.abs() > 4.0 && angle_deg.abs() < 176.0 {
            raw.angle_deg = angle_deg;
            raw.oriented_width_pt = Some(top_len.max(1.0));
            raw.oriented_height_pt = Some(left_len.max(1.0));
        }
        if (75.0..=105.0).contains(&angle_deg.abs())
            || (uh * canvas_size.height > uw * canvas_size.width * 1.8 && trimmed.chars().count() >= 3)
        {
            raw.is_vertical = true;
        }
        out.push(raw);
    }

    Some(out)
}

use presstrans_core::lookup::ocr_target::pick_word_at_ratio;

/// Uses PP-OCRv5 to recognize the word and surrounding line under `point` inside `region`.
/// Returns `None` if PP-OCRv5 models are unavailable or no text was detected.
pub fn recognize_word_at_point_paddle(
    image: &RgbaImage,
    region: Rect,
    point: Point,
) -> Option<(String, String, Rect)> {
    if !image.is_valid() || region.width <= 0.0 || region.height <= 0.0 {
        return None;
    }
    let base_rgb = rgba_to_rgb(image)?;
    let (scale, work_rgb) = if image.width.max(image.height) <= 1024 {
        (
            2.0_f64,
            image::imageops::resize(
                &base_rgb,
                image.width.saturating_mul(2),
                image.height.saturating_mul(2),
                FilterType::CatmullRom,
            ),
        )
    } else {
        (1.0_f64, base_rgb)
    };

    let max_side_len = work_rgb.width().max(work_rgb.height()).clamp(960, 2048);
    let result = with_paddle_engine(|ocr| {
        ocr.detect(&work_rgb, 40, max_side_len, 0.45, 0.3, 1.6, false, false)
            .ok()
    })?;

    let scale_x = image.width as f64 / region.width;
    let scale_y = image.height as f64 / region.height;
    let img_pt = Point::new(
        (point.x - region.min_x()) * scale_x,
        (point.y - region.min_y()) * scale_y,
    );

    let mut best = None;
    let mut best_score = f64::NEG_INFINITY;
    for block in result.text_blocks {
        let trimmed = block.text.trim();
        if trimmed.is_empty()
            || block.text_score.is_nan()
            || block.text_score < 0.45
            || block.box_points.len() < 4
        {
            continue;
        }
        let mut min_x = f64::INFINITY;
        let mut min_y = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_y = f64::NEG_INFINITY;
        for pt in block.box_points.iter().take(4) {
            min_x = min_x.min((pt.x as f64) / scale);
            min_y = min_y.min((pt.y as f64) / scale);
            max_x = max_x.max((pt.x as f64) / scale);
            max_y = max_y.max((pt.y as f64) / scale);
        }
        if !min_x.is_finite() || max_x <= min_x || max_y <= min_y {
            continue;
        }

        let box_rect = Rect::new(min_x, min_y, max_x - min_x, max_y - min_y);
        if box_rect.contains_point(img_pt) {
            let rel_x = ((img_pt.x - min_x) / (max_x - min_x).max(1.0)).clamp(0.0, 0.9999);
            if let Some((word, u0, u1)) = pick_word_at_ratio(trimmed, rel_x) {
                let wx = min_x + u0 * (max_x - min_x);
                let ww = (u1 - u0) * (max_x - min_x);
                let screen_rect = Rect::new(
                    region.min_x() + wx / scale_x,
                    region.min_y() + min_y / scale_y,
                    ww / scale_x,
                    (max_y - min_y) / scale_y,
                );
                let score = block.text_score as f64 - (img_pt.y - box_rect.mid_y()).abs() / box_rect.height;
                if score > best_score {
                    best_score = score;
                    best = Some((word, trimmed.to_string(), screen_rect));
                }
            }
        }
    }

    best
}
