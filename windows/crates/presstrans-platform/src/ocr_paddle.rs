use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use image::imageops::FilterType;
use image::RgbImage;
use paddle_ocr_rs::angle_net::AngleNet;
use paddle_ocr_rs::base_net::BaseNet;
use paddle_ocr_rs::crnn_net::CrnnNet;
use paddle_ocr_rs::db_net::DbNet;
use paddle_ocr_rs::ocr_result::{Point as OcrPoint, TextLine};
use paddle_ocr_rs::ocr_utils::OcrUtils;
use paddle_ocr_rs::scale_param::ScaleParam;
use presstrans_core::{
    NormalizedBox, Point, RawLine, Rect, RegionBlockMerger, RgbaImage, Size,
};

use crate::ocr_region::RegionOcrBackend;

pub const DET_MODEL_NAME: &str = "ch_PP-OCRv5_mobile_det.onnx";
pub const CLS_MODEL_NAME: &str = "ch_ppocr_mobile_v2.0_cls_infer.onnx";
pub const REC_MODEL_NAME: &str = "ch_PP-OCRv5_rec_mobile_infer.onnx";

struct VerifiedBlock {
    box_points: Vec<OcrPoint>,
    text: String,
    text_score: f32,
    effective_flipped: bool,
}

struct PaddleEngine {
    db_net: DbNet,
    angle_net: AngleNet,
    crnn_net: CrnnNet,
}

impl PaddleEngine {
    fn init(det: &str, cls: &str, rec: &str) -> Option<Self> {
        let mut db_net = DbNet::new();
        let mut angle_net = AngleNet::new();
        let mut crnn_net = CrnnNet::new();
        db_net.init_model(det, 0, Some(configure_ort_session)).ok()?;
        angle_net.init_model(cls, 0, Some(configure_ort_session)).ok()?;
        crnn_net.init_model(rec, 0, Some(configure_ort_session)).ok()?;
        Some(Self {
            db_net,
            angle_net,
            crnn_net,
        })
    }

    fn recognize_one(&mut self, img: &RgbImage) -> Option<TextLine> {
        let empty: HashMap<usize, RgbImage> = HashMap::new();
        self.crnn_net
            .get_text_lines(std::slice::from_ref(img), &empty, 0.0)
            .ok()
            .and_then(|mut lines| lines.pop())
    }

    /// Runs DBNet + AngleNet + CRNN with verified orientation rollback so stale
    /// `AngleNet` flags never flip upright horizontal/UI text upside-down by 180 degrees.
    fn detect_verified(
        &mut self,
        img_src: &RgbImage,
        max_side_len: u32,
        box_score_thresh: f32,
        box_thresh: f32,
        un_clip_ratio: f32,
    ) -> Option<Vec<VerifiedBlock>> {
        let origin_max_side = img_src.width().max(img_src.height());
        let resize = if max_side_len == 0 || max_side_len > origin_max_side {
            origin_max_side
        } else {
            max_side_len
        };
        let scale = ScaleParam::get_scale_param(img_src, resize);
        let text_boxes = self
            .db_net
            .get_text_boxes(img_src, &scale, box_score_thresh, box_thresh, un_clip_ratio)
            .ok()?;
        let part_images = OcrUtils::get_part_images(img_src, &text_boxes);
        let angles = self.angle_net.get_angles(&part_images, true, false).ok()?;

        let mut out = Vec::with_capacity(text_boxes.len());
        for ((text_box, part_img), angle) in text_boxes
            .into_iter()
            .zip(part_images)
            .zip(angles)
        {
            let is_vertical_box = if text_box.points.len() >= 4 {
                let p0 = text_box.points[0];
                let p1 = text_box.points[1];
                let p3 = text_box.points[3];
                let top_len = (p1.x as f64 - p0.x as f64).hypot(p1.y as f64 - p0.y as f64);
                let left_len = (p3.x as f64 - p0.x as f64).hypot(p3.y as f64 - p0.y as f64);
                left_len >= top_len * 1.5
            } else {
                false
            };

            let (chosen, effective_flipped) = if angle.index == 1 {
                let upright = self.recognize_one(&part_img);
                let s0 = upright.as_ref().map(|l| safe_score(l.text_score)).unwrap_or(0.0);
                let mut rotated = part_img;
                OcrUtils::mat_rotate_clock_wise_180(&mut rotated);
                let flipped = self.recognize_one(&rotated);
                let s180 = flipped.as_ref().map(|l| safe_score(l.text_score)).unwrap_or(0.0);
                let flipped_non_empty = flipped
                    .as_ref()
                    .is_some_and(|l| !l.text.trim().is_empty());

                let accept_flip = if is_vertical_box {
                    flipped_non_empty && s180 > s0 + 0.03
                } else {
                    flipped_non_empty && s180 >= 0.72 && s180 > s0 + 0.12
                };
                if accept_flip {
                    (flipped, true)
                } else {
                    (upright, false)
                }
            } else {
                let upright = self.recognize_one(&part_img);
                let s0 = upright.as_ref().map(|l| safe_score(l.text_score)).unwrap_or(0.0);
                if is_vertical_box && s0 < 0.78 {
                    let mut rotated = part_img;
                    OcrUtils::mat_rotate_clock_wise_180(&mut rotated);
                    let flipped = self.recognize_one(&rotated);
                    let s180 = flipped.as_ref().map(|l| safe_score(l.text_score)).unwrap_or(0.0);
                    let flipped_non_empty = flipped
                        .as_ref()
                        .is_some_and(|l| !l.text.trim().is_empty());
                    if flipped_non_empty && s180 > s0 + 0.05 {
                        (flipped, true)
                    } else {
                        (upright, false)
                    }
                } else {
                    (upright, false)
                }
            };

            let Some(line) = chosen else {
                continue;
            };
            out.push(VerifiedBlock {
                box_points: text_box.points,
                text: line.text,
                text_score: line.text_score,
                effective_flipped,
            });
        }
        Some(out)
    }
}

fn safe_score(s: f32) -> f32 {
    if s.is_finite() {
        s
    } else {
        0.0
    }
}

static PADDLE_ENGINE: OnceLock<Mutex<Option<PaddleEngine>>> = OnceLock::new();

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

fn configure_ort_session(
    builder: ort::session::builder::SessionBuilder,
) -> Result<ort::session::builder::SessionBuilder, ort::Error> {
    let intra = std::thread::available_parallelism()
        .map(|n| n.get().clamp(2, 4))
        .unwrap_or(4);
    builder
        .with_optimization_level(ort::session::builder::GraphOptimizationLevel::Level3)?
        .with_intra_threads(intra)?
        .with_inter_threads(1)
}

fn with_paddle_engine<T>(f: impl FnOnce(&mut PaddleEngine) -> Option<T>) -> Option<T> {
    let mutex = PADDLE_ENGINE.get_or_init(|| {
        let dir = resolve_ocr_model_dir();
        let engine = dir.and_then(|d| {
            let det = d.join(DET_MODEL_NAME);
            let cls = d.join(CLS_MODEL_NAME);
            let rec = d.join(REC_MODEL_NAME);
            let det_s = det.to_str()?;
            let cls_s = cls.to_str()?;
            let rec_s = rec.to_str()?;
            PaddleEngine::init(det_s, cls_s, rec_s)
        });
        Mutex::new(engine)
    });

    let mut guard = mutex.lock().ok()?;
    let engine = guard.as_mut()?;
    f(engine)
}

/// Pre-initializes the PP-OCRv5 ONNX sessions on a background thread so the first capture is fast.
pub fn warmup_ocr_engine() -> bool {
    with_paddle_engine(|_| Some(())).is_some()
}

fn pad_rgb_with_bg(rgb: &RgbImage, pad: u32) -> RgbImage {
    if pad == 0 {
        return rgb.clone();
    }
    let w = rgb.width();
    let h = rgb.height();
    if w == 0 || h == 0 {
        return rgb.clone();
    }
    let corners = [
        rgb.get_pixel(0, 0),
        rgb.get_pixel(w - 1, 0),
        rgb.get_pixel(0, h - 1),
        rgb.get_pixel(w - 1, h - 1),
    ];
    let mut rs = [corners[0][0], corners[1][0], corners[2][0], corners[3][0]];
    let mut gs = [corners[0][1], corners[1][1], corners[2][1], corners[3][1]];
    let mut bs = [corners[0][2], corners[1][2], corners[2][2], corners[3][2]];
    rs.sort_unstable();
    gs.sort_unstable();
    bs.sort_unstable();
    let bg = image::Rgb([rs[2], gs[2], bs[2]]);

    let pw = w + pad * 2;
    let ph = h + pad * 2;
    let mut out = RgbImage::from_pixel(pw, ph, bg);
    let src_raw = rgb.as_raw();
    let dst_raw = out.as_mut();
    let row_bytes = (w as usize) * 3;
    let dst_stride = (pw as usize) * 3;
    let pad_bytes = (pad as usize) * 3;
    for row in 0..h as usize {
        let src_start = row * row_bytes;
        let dst_start = (row + pad as usize) * dst_stride + pad_bytes;
        dst_raw[dst_start..dst_start + row_bytes]
            .copy_from_slice(&src_raw[src_start..src_start + row_bytes]);
    }
    out
}

fn normalize_angle_deg(mut angle: f64) -> f64 {
    while angle <= -180.0 {
        angle += 360.0;
    }
    while angle > 180.0 {
        angle -= 360.0;
    }
    angle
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
    let min_side = image.width.min(image.height);
    let max_side = image.width.max(image.height);
    let should_upscale = (min_side < 140 || max_side < 480) && max_side <= 960;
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

    let pad = 24u32;
    let padded_rgb = pad_rgb_with_bg(&work_rgb, pad);
    let max_side_len = padded_rgb.width().max(padded_rgb.height()).clamp(960, 1600);
    let blocks = with_paddle_engine(|ocr| {
        ocr.detect_verified(&padded_rgb, max_side_len, 0.45, 0.3, 1.5)
    })?;

    let img_w = image.width.max(1) as f64;
    let img_h = image.height.max(1) as f64;
    let cw = canvas_size.width.max(1.0);
    let ch = canvas_size.height.max(1.0);
    let pad_f = pad as f64;
    let mut out = Vec::with_capacity(blocks.len());

    for block in blocks {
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
            let ox = (((pt.x as f64) - pad_f) / scale).clamp(0.0, img_w);
            let oy = (((pt.y as f64) - pad_f) / scale).clamp(0.0, img_h);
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
        let uw = ((max_x - min_x) / img_w).clamp(0.001, 1.0 - ux);
        let uh = ((max_y - min_y) / img_h).clamp(0.001, 1.0 - uy_top);

        let top_left_unit = Rect::new(ux, uy_top, uw, uh);
        let vision_bottom_left = Rect::new(ux, (1.0 - uy_top - uh).clamp(0.0, 1.0), uw, uh);
        let box_rect = NormalizedBox::from_top_left_unit(top_left_unit);

        // Compute raw edge lengths in canvas point space so aspect ratio never skews angle/size.
        let to_pt = |p: (f64, f64)| (p.0 / img_w * cw, p.1 / img_h * ch);
        let p0_pt = to_pt(pts[0]);
        let p1_pt = to_pt(pts[1]);
        let p3_pt = to_pt(pts[3]);
        let raw_top_len = (p1_pt.0 - p0_pt.0).hypot(p1_pt.1 - p0_pt.1);
        let raw_left_len = (p3_pt.0 - p0_pt.0).hypot(p3_pt.1 - p0_pt.1);
        let flipped_180 = block.effective_flipped;

        // Canonicalize 4-corner ordering (tl, tr, bl, br) for vertical & upside-down boxes.
        // Note: paddle-ocr-rs rotates vertical crops (h >= 1.5*w) 90 deg CCW before angle_net,
        // so angle_index==0 corresponds to reading top-to-bottom (p1 -> p2, ~+90 deg) and
        // angle_index==1 corresponds to reading bottom-to-top (p3 -> p0, ~-90 deg).
        let (tl, tr, bl, br) = if raw_left_len >= raw_top_len * 1.5 {
            if flipped_180 {
                (pts[3], pts[0], pts[2], pts[1])
            } else {
                (pts[1], pts[2], pts[0], pts[3])
            }
        } else if flipped_180 {
            (pts[2], pts[3], pts[1], pts[0])
        } else {
            (pts[0], pts[1], pts[3], pts[2])
        };

        let tl_pt = to_pt(tl);
        let tr_pt = to_pt(tr);
        let bl_pt = to_pt(bl);
        let dx = tr_pt.0 - tl_pt.0;
        let dy = tr_pt.1 - tl_pt.1;
        let raw_angle_deg = normalize_angle_deg(dy.atan2(dx).to_degrees());
        let true_w_pt = dx.hypot(dy).max(4.0);
        let true_h_pt = (bl_pt.0 - tl_pt.0).hypot(bl_pt.1 - tl_pt.1).max(4.0);

        let is_vertical_aspect = (box_rect.h as f64) > (box_rect.w as f64) * 2.2
            && trimmed.chars().count() >= 4
            && !RegionBlockMerger::is_numeric_or_symbolic(trimmed);
        let is_vertical_angle = raw_angle_deg.abs() >= 75.0 && raw_angle_deg.abs() <= 105.0;
        let is_vertical = is_vertical_aspect
            || (is_vertical_angle
                && trimmed.chars().count() >= 3
                && !RegionBlockMerger::is_numeric_or_symbolic(trimmed));
        let angle_deg = if is_vertical {
            if is_vertical_angle {
                raw_angle_deg
            } else {
                -90.0
            }
        } else if raw_angle_deg.abs() >= 8.0
            && true_w_pt >= 24.0
            && !RegionBlockMerger::is_formula_or_fraction_line(trimmed)
        {
            raw_angle_deg
        } else {
            0.0
        };

        let to_vision = |p: (f64, f64)| {
            Point::new(
                (p.0 / img_w).clamp(0.0, 1.0),
                (1.0 - p.1 / img_h).clamp(0.0, 1.0),
            )
        };

        let mut raw = RawLine::new(box_rect, trimmed);
        raw.vision_rect = Some(vision_bottom_left);
        raw.vision_quad = Some([to_vision(tl), to_vision(tr), to_vision(bl), to_vision(br)]);
        raw.is_code_identifier = RegionBlockMerger::is_code_identifier(trimmed);
        raw.is_vertical = is_vertical;
        raw.angle_deg = angle_deg;
        if angle_deg.abs() > 4.0 {
            raw.oriented_width_pt = Some(true_w_pt);
            raw.oriented_height_pt = Some(true_h_pt);
        }
        out.push(raw);
    }

    Some(out)
}

fn char_display_weight(c: char) -> f64 {
    let cp = c as u32;
    if (0x2E80..=0x9FFF).contains(&cp)
        || (0x3040..=0x30FF).contains(&cp)
        || (0xAC00..=0xD7AF).contains(&cp)
    {
        1.8
    } else if matches!(
        c,
        'i' | 'l' | 't' | 'f' | 'r' | 'I' | '.' | ',' | ':' | ';' | '\'' | '!' | '|'
    ) {
        0.55
    } else if c.is_ascii_uppercase() || matches!(c, 'm' | 'w' | 'M' | 'W') {
        1.2
    } else if c.is_whitespace() {
        0.55
    } else {
        1.0
    }
}

fn pick_word_at_ratio(line_text: &str, rel_x: f64) -> Option<(String, f64, f64)> {
    #[derive(Clone)]
    struct Span {
        text: String,
        start_w: f64,
        end_w: f64,
        is_token: bool,
    }

    let mut spans: Vec<Span> = Vec::new();
    let mut cur_w = 0.0_f64;
    let mut ascii_buf = String::new();
    let mut ascii_start = 0.0_f64;

    let flush_ascii = |buf: &mut String, start_w: f64, end_w: f64, spans: &mut Vec<Span>| {
        if !buf.is_empty() {
            spans.push(Span {
                text: std::mem::take(buf),
                start_w,
                end_w,
                is_token: true,
            });
        }
    };

    for ch in line_text.chars() {
        let w = char_display_weight(ch);
        let cp = ch as u32;
        let is_cjk = (0x2E80..=0x9FFF).contains(&cp)
            || (0x3040..=0x30FF).contains(&cp)
            || (0xAC00..=0xD7AF).contains(&cp);
        let is_word_ascii = ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '\'' | '’');

        if is_word_ascii {
            if ascii_buf.is_empty() {
                ascii_start = cur_w;
            }
            ascii_buf.push(ch);
        } else {
            flush_ascii(&mut ascii_buf, ascii_start, cur_w, &mut spans);
            if is_cjk {
                spans.push(Span {
                    text: ch.to_string(),
                    start_w: cur_w,
                    end_w: cur_w + w,
                    is_token: true,
                });
            } else {
                spans.push(Span {
                    text: ch.to_string(),
                    start_w: cur_w,
                    end_w: cur_w + w,
                    is_token: false,
                });
            }
        }
        cur_w += w;
    }
    flush_ascii(&mut ascii_buf, ascii_start, cur_w, &mut spans);

    let total_w = cur_w.max(0.1);
    let target_w = rel_x.clamp(0.0, 0.9999) * total_w;

    let tokens: Vec<Span> = spans.into_iter().filter(|s| s.is_token).collect();
    if tokens.is_empty() {
        return None;
    }

    if let Some(hit) = tokens
        .iter()
        .find(|s| target_w >= s.start_w - 0.6 && target_w <= s.end_w + 0.6)
    {
        return Some((
            hit.text.clone(),
            (hit.start_w / total_w).clamp(0.0, 1.0),
            (hit.end_w / total_w).clamp(0.0, 1.0),
        ));
    }

    let nearest = tokens
        .iter()
        .min_by(|a, b| {
            let da = ((a.start_w + a.end_w) * 0.5 - target_w).abs();
            let db = ((b.start_w + b.end_w) * 0.5 - target_w).abs();
            da.total_cmp(&db)
        })?;
    Some((
        nearest.text.clone(),
        (nearest.start_w / total_w).clamp(0.0, 1.0),
        (nearest.end_w / total_w).clamp(0.0, 1.0),
    ))
}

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

    let pad = 24u32;
    let padded_rgb = pad_rgb_with_bg(&work_rgb, pad);
    let max_side_len = padded_rgb.width().max(padded_rgb.height()).clamp(960, 1600);
    let blocks = with_paddle_engine(|ocr| {
        ocr.detect_verified(&padded_rgb, max_side_len, 0.45, 0.3, 1.5)
    })?;

    let scale_x = image.width as f64 / region.width;
    let scale_y = image.height as f64 / region.height;
    let img_pt = Point::new(
        (point.x - region.min_x()) * scale_x,
        (point.y - region.min_y()) * scale_y,
    );
    let pad_f = pad as f64;

    for block in blocks {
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
            min_x = min_x.min(((pt.x as f64) - pad_f) / scale);
            min_y = min_y.min(((pt.y as f64) - pad_f) / scale);
            max_x = max_x.max(((pt.x as f64) - pad_f) / scale);
            max_y = max_y.max(((pt.y as f64) - pad_f) / scale);
        }
        if !min_x.is_finite() || max_x <= min_x || max_y <= min_y {
            continue;
        }

        let box_rect = Rect::new(min_x, min_y, max_x - min_x, max_y - min_y);
        if box_rect.inset_by(-6.0, -6.0).contains_point(img_pt) {
            let rel_x = ((img_pt.x - min_x) / (max_x - min_x).max(1.0)).clamp(0.0, 0.9999);
            if let Some((word, u0, u1)) = pick_word_at_ratio(trimmed, rel_x) {
                let wx = min_x + u0 * (max_x - min_x);
                let ww = ((u1 - u0) * (max_x - min_x)).max(6.0);
                let screen_rect = Rect::new(
                    region.min_x() + wx / scale_x,
                    region.min_y() + min_y / scale_y,
                    ww / scale_x,
                    (max_y - min_y) / scale_y,
                );
                return Some((word, trimmed.to_string(), screen_rect));
            }
        }
    }

    None
}
