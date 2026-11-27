use std::collections::HashMap;

use super::{Rect, RgbaImage};

/// Builds a transient yellow overlay with transparent solid glyphs and color-matted edges.
pub struct GlyphHighlight;

#[derive(Debug, Clone, PartialEq)]
pub struct GlyphHighlightResult {
    pub image: RgbaImage,
    /// Tight visible highlight bounds, in image pixels (top-left origin).
    pub bounds: Vec<Rect>,
}

impl GlyphHighlight {
    pub fn render(
        image: &RgbaImage,
        region: Rect,
        targets: &[Rect],
    ) -> Option<GlyphHighlightResult> {
        if !image.is_valid() || region.width <= 0.0 || region.height <= 0.0 {
            return None;
        }
        let width = image.width as usize;
        let height = image.height as usize;
        if width * height > 1_000_000 {
            return None;
        }

        let source = &image.data;
        let sx = width as f64 / region.width;
        let sy = height as f64 / region.height;
        let mut output = vec![0u8; source.len()];
        let mut bounds: Vec<Rect> = Vec::new();
        let canvas_bounds = Rect::new(0.0, 0.0, width as f64, height as f64);

        for target in targets.iter().take(24) {
            let mapped = Rect::new(
                (target.min_x() - region.min_x()) * sx,
                (target.min_y() - region.min_y()) * sy,
                target.width * sx,
                target.height * sy,
            );
            let Some(rect) = mapped.intersection(canvas_bounds).map(Rect::integral) else {
                continue;
            };
            if rect.width <= 2.0 || rect.height <= 4.0 {
                continue;
            }
            let x0 = (rect.min_x() as usize).min(width);
            let x1 = (rect.max_x() as usize).min(width);
            let y0 = (rect.min_y() as usize).min(height);
            let y1 = (rect.max_y() as usize).min(height);
            if x1 <= x0 || y1 <= y0 {
                continue;
            }

            let area = (x1 - x0) * (y1 - y0);
            let mut histogram: HashMap<u16, usize> = HashMap::new();
            for y in y0..y1 {
                for x in x0..x1 {
                    let i = (y * width + x) * 4;
                    let key = (((source[i] as u16) >> 4) << 8)
                        | (((source[i + 1] as u16) >> 4) << 4)
                        | ((source[i + 2] as u16) >> 4);
                    *histogram.entry(key).or_insert(0) += 1;
                }
            }
            let Some((&dom_key, &dom_count)) = histogram.iter().max_by_key(|(_, c)| *c) else {
                continue;
            };
            if (dom_count as f64) / (area as f64) <= 0.30 {
                continue;
            }

            // Recover the actual background color, rather than the center of a quantization bin.
            let mut sums = [0i64; 3];
            let mut samples = 0i64;
            for y in y0..y1 {
                for x in x0..x1 {
                    let i = (y * width + x) * 4;
                    let key = (((source[i] as u16) >> 4) << 8)
                        | (((source[i + 1] as u16) >> 4) << 4)
                        | ((source[i + 2] as u16) >> 4);
                    if key == dom_key {
                        sums[0] += source[i] as i64;
                        sums[1] += source[i + 1] as i64;
                        sums[2] += source[i + 2] as i64;
                        samples += 1;
                    }
                }
            }
            let denom = samples.max(1);
            let background = [
                (sums[0] / denom) as i32,
                (sums[1] / denom) as i32,
                (sums[2] / denom) as i32,
            ];

            let difference = |x: usize, y: usize| -> i32 {
                let i = (y * width + x) * 4;
                let dr = (source[i] as i32 - background[0]).abs();
                let dg = (source[i + 1] as i32 - background[1]).abs();
                let db = (source[i + 2] as i32 - background[2]).abs();
                dr.max(dg).max(db)
            };

            let mut left = x1;
            let mut right = x0;
            let mut top = y1;
            let mut bottom = y0;
            let mut ink = 0usize;
            let mut flat = 0usize;
            let mut ink_contrast = 0i32;

            for y in y0..y1 {
                for x in x0..x1 {
                    let delta = difference(x, y);
                    ink_contrast = ink_contrast.max(delta);
                    if delta < 18 {
                        flat += 1;
                    }
                    if delta > 36 {
                        left = left.min(x);
                        right = right.max(x);
                        top = top.min(y);
                        bottom = bottom.max(y);
                        ink += 1;
                    }
                }
            }

            // Texture, an image background or a blank region cannot safely define a text mask.
            if ink < 4
                || (ink as f64) / (area as f64) >= 0.55
                || (flat as f64) / (area as f64) <= 0.50
                || right <= left
                || bottom <= top
                || ink_contrast <= 0
            {
                continue;
            }

            let pad_x = (sx * 0.65).ceil().max(1.0) as usize;
            let pad_y = (sy * 0.65).ceil().max(1.0) as usize;
            let bx = x0.max(left.saturating_sub(pad_x));
            let by = y0.max(top.saturating_sub(pad_y));
            let ex = x1.min(right + 1 + pad_x);
            let ey = y1.min(bottom + 1 + pad_y);

            let radius = (2.5 * sx).min((ey - by) as f64 * 0.14);
            let dark = (background[0] + background[1] + background[2]) < 3 * 128;
            let alpha: u8 = if dark { 76 } else { 235 };
            let color = [255.0_f64, 225.0, 46.0];

            for y in by..ey {
                for x in bx..ex {
                    let cx = (x as f64 + 0.5).clamp(bx as f64 + radius, ex as f64 - radius);
                    let cy = (y as f64 + 0.5).clamp(by as f64 + radius, ey as f64 - radius);
                    if (x as f64 + 0.5 - cx).hypot(y as f64 + 0.5 - cy) > radius {
                        continue;
                    }
                    // Solid strokes stay transparent. Edge pixels contain both ink and background;
                    // change only their estimated background contribution, avoiding a white halo.
                    let coverage = (difference(x, y) as f64 / ink_contrast as f64).min(1.0);
                    if coverage >= 0.98 {
                        continue;
                    }
                    let i = (y * width + x) * 4;
                    for c in 0..3 {
                        let matted = source[i + c] as f64
                            + (color[c] - background[c] as f64) * (1.0 - coverage);
                        let clamped = matted.clamp(0.0, 255.0);
                        output[i + c] = (clamped * (alpha as f64) / 255.0) as u8;
                    }
                    output[i + 3] = alpha;
                }
            }

            bounds.push(Rect::new(
                bx as f64,
                by as f64,
                (ex - bx) as f64,
                (ey - by) as f64,
            ));
        }

        if bounds.is_empty() {
            return None;
        }
        Some(GlyphHighlightResult {
            image: RgbaImage {
                width: image.width,
                height: image.height,
                data: output,
            },
            bounds,
        })
    }
}
