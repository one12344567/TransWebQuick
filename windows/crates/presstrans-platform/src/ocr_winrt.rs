use presstrans_core::{Point, Rect, RgbaImage};
use windows::core::HSTRING;
use windows::Globalization::Language;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

use crate::ocr_region::prepare_winrt_image;

/// Recognizes the word and surrounding line under `point` inside a local screen `region`.
/// Prefers PP-OCRv5 ONNX when models are available, falling back to upscaled WinRT OCR.
pub fn recognize_word_at_point(
    image: &RgbaImage,
    region: Rect,
    point: Point,
) -> Option<(String, String, Rect)> {
    if !image.is_valid() || region.width <= 0.0 || region.height <= 0.0 {
        return None;
    }

    if let Some(hit) = crate::ocr_paddle::recognize_word_at_point_paddle(image, region, point) {
        return Some(hit);
    }

    unsafe {
        let initialized = CoInitializeEx(None, COINIT_MULTITHREADED).is_ok();
        let res = recognize_inner(image, region, point);
        if initialized { CoUninitialize(); }
        res
    }
}

fn recognize_inner(
    image: &RgbaImage,
    region: Rect,
    point: Point,
) -> Option<(String, String, Rect)> {
    let (prepared, scale, pad) = prepare_winrt_image(image, 1024, 24)?;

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
    let lines = result.Lines().ok()?;

    let scale_x = image.width as f64 / region.width;
    let scale_y = image.height as f64 / region.height;
    let img_pt = Point::new(
        (point.x - region.min_x()) * scale_x,
        (point.y - region.min_y()) * scale_y,
    );

    let mut best = None;
    let mut best_distance = f64::INFINITY;
    for line_idx in 0..lines.Size().ok()? {
        let line = lines.GetAt(line_idx).ok()?;
        let line_text = line.Text().ok()?.to_string();
        let words = line.Words().ok()?;
        for word_idx in 0..words.Size().ok()? {
            let word = words.GetAt(word_idx).ok()?;
            let rect = word.BoundingRect().ok()?;
            let img_rect = Rect::new(
                (rect.X as f64 - pad) / scale,
                (rect.Y as f64 - pad) / scale,
                (rect.Width as f64) / scale,
                (rect.Height as f64) / scale,
            );
            if !img_rect.is_empty() && img_rect.inset_by(-1.0, -1.0).contains_point(img_pt) {
                let text = word.Text().ok()?.to_string();
                if text.trim().is_empty() {
                    continue;
                }
                let screen_rect = Rect::new(
                    region.min_x() + img_rect.min_x() / scale_x,
                    region.min_y() + img_rect.min_y() / scale_y,
                    img_rect.width / scale_x,
                    img_rect.height / scale_y,
                );
                let penalty = if img_rect.contains_point(img_pt) { 0.0 } else { 2.0 };
                let distance = penalty + (img_pt.y - img_rect.mid_y()).abs() / img_rect.height
                    + (img_pt.x - img_rect.mid_x()).abs() / img_rect.width;
                if distance < best_distance {
                    best_distance = distance;
                    best = Some((text, line_text.clone(), screen_rect));
                }
            }
        }
    }

    best
}
