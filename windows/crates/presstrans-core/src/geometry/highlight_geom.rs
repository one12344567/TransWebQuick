use super::Rect;

pub struct HighlightGeometry;

impl HighlightGeometry {
    pub fn app_kit_rect(rect: Rect, primary_top: f64) -> Rect {
        Rect::new(
            rect.min_x(),
            primary_top - rect.max_y(),
            rect.width,
            rect.height,
        )
    }

    /// Expand only to the nearest physical pixel; a fixed 3 pt inset shifts short-word highlights.
    pub fn aligned(rect: Rect, scale: f64) -> Option<Rect> {
        if !rect.is_finite() || rect.is_empty() || !scale.is_finite() || scale <= 0.0 {
            return None;
        }
        let x = (rect.min_x() * scale).floor() / scale;
        let y = (rect.min_y() * scale).floor() / scale;
        Some(Rect::new(
            x,
            y,
            (rect.max_x() * scale).ceil() / scale - x,
            (rect.max_y() * scale).ceil() / scale - y,
        ))
    }

    /// Merge adjacent glyphs on one visual line, keeping wrapped lines separate.
    pub fn lines(rects: &[Rect]) -> Vec<Rect> {
        let mut result: Vec<Rect> = Vec::new();
        for &rect in rects {
            if !rect.is_finite() || rect.is_empty() {
                continue;
            }
            if let Some(existing) = result.iter_mut().find(|r| {
                (r.mid_y() - rect.mid_y()).abs() < r.height.min(rect.height) * 0.3
                    && rect.min_x() <= r.max_x() + 3.0
                    && rect.max_x() >= r.min_x() - 3.0
            }) {
                *existing = existing.union(rect);
            } else {
                result.push(rect);
            }
        }
        result
    }
}
