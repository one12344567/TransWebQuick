use std::collections::HashMap;

use crate::geometry::{Point, Rect, RgbaImage, Size};
use super::{NormalizedBox, SurfaceTheme};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LineContrast {
    pub bg_luma: f64,
    pub contrast: f64,
}

/// Samples dominant background and ink colors from an RGBA image for 1:1 patch rendering.
#[derive(Debug, Clone)]
pub struct RegionColorSampler {
    width: usize,
    height: usize,
    pixels: Vec<u8>,
    pub overall_theme: SurfaceTheme,
    pub dominant_bg_hex: String,
    pub background_uniformity: f64,
    dominant_bg_rgb: (i32, i32, i32),
}

impl RegionColorSampler {
    pub fn pixel_width(&self) -> usize {
        self.width
    }

    pub fn pixel_height(&self) -> usize {
        self.height
    }

    pub fn from_image(image: &RgbaImage) -> Option<Self> {
        if !image.is_valid() {
            return None;
        }
        let max_dim = 1200.0;
        let src_w = image.width as usize;
        let src_h = image.height as usize;
        let scale = (max_dim / (src_w.max(src_h) as f64)).min(1.0);
        let w = ((src_w as f64) * scale).round().max(1.0) as usize;
        let h = ((src_h as f64) * scale).round().max(1.0) as usize;

        let pixels = if w == src_w && h == src_h {
            image.data.clone()
        } else {
            downsample_bilinear(&image.data, src_w, src_h, w, h)
        };

        let mut lum_sum = 0.0_f64;
        let mut count = 0usize;
        let mut bg_hist: HashMap<i32, usize> = HashMap::new();
        let mut bg_samples: HashMap<i32, (i64, i64, i64, usize)> = HashMap::new();
        let step = ((w * h) / 600).max(1);
        let mut idx = 0usize;
        while idx < w * h {
            let p = idx * 4;
            let r = pixels[p] as i32;
            let g = pixels[p + 1] as i32;
            let b = pixels[p + 2] as i32;
            let lum = 0.299 * r as f64 + 0.587 * g as f64 + 0.114 * b as f64;
            lum_sum += lum;
            count += 1;
            let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
            *bg_hist.entry(key).or_insert(0) += 1;
            let entry = bg_samples.entry(key).or_insert((0, 0, 0, 0));
            entry.0 += r as i64;
            entry.1 += g as i64;
            entry.2 += b as i64;
            entry.3 += 1;
            idx += step;
        }

        let overall_theme = if (lum_sum / count.max(1) as f64) < 128.0 {
            SurfaceTheme::Dark
        } else {
            SurfaceTheme::Light
        };

        let (dominant_bg_rgb, dominant_bg_hex, background_uniformity) =
            if let Some((&dom_key, _)) = bg_hist.iter().max_by_key(|(_, c)| *c) {
                if let Some(&(sr, sg, sb, n)) = bg_samples.get(&dom_key) {
                    if n > 0 {
                        let rgb = ((sr / n as i64) as i32, (sg / n as i64) as i32, (sb / n as i64) as i32);
                        let dr = (dom_key >> 8) & 0xF;
                        let dg = (dom_key >> 4) & 0xF;
                        let db = dom_key & 0xF;
                        let mut near_count = 0usize;
                        for (&k, &c) in &bg_hist {
                            let kr = (k >> 8) & 0xF;
                            let kg = (k >> 4) & 0xF;
                            let kb = k & 0xF;
                            if (kr - dr).abs() <= 1 && (kg - dg).abs() <= 1 && (db - kb).abs() <= 1 {
                                near_count += c;
                            }
                        }
                        let uni = if count > 0 {
                            near_count as f64 / count as f64
                        } else {
                            0.0
                        };
                        (rgb, Self::hex(rgb.0, rgb.1, rgb.2), uni)
                    } else {
                        let rgb = if overall_theme == SurfaceTheme::Dark {
                            (30, 31, 36)
                        } else {
                            (255, 255, 255)
                        };
                        (rgb, Self::hex(rgb.0, rgb.1, rgb.2), 0.0)
                    }
                } else {
                    let rgb = (255, 255, 255);
                    (rgb, Self::hex(rgb.0, rgb.1, rgb.2), 0.0)
                }
            } else {
                let rgb = if overall_theme == SurfaceTheme::Dark {
                    (30, 31, 36)
                } else {
                    (255, 255, 255)
                };
                (rgb, Self::hex(rgb.0, rgb.1, rgb.2), 0.0)
            };

        Some(Self {
            width: w,
            height: h,
            pixels,
            overall_theme,
            dominant_bg_hex,
            background_uniformity,
            dominant_bg_rgb,
        })
    }

    pub fn sample_colors_in_box(&self, box_rect: NormalizedBox) -> (String, String) {
        let (x0, y0, x1, y1) = self.pixel_rect_for_normalized_box(box_rect);
        self.sample_colors_px(x0, y0, x1, y1)
    }

    pub fn sample_colors_vision(&self, vision_rect: Rect) -> (String, String) {
        let (x0, y0, x1, y1) = self.pixel_rect_for_vision_rect(vision_rect);
        self.sample_colors_px(x0, y0, x1, y1)
    }

    /// Samples background and foreground ink along a bilinear grid inside a 4-corner Vision quad (0...1 bottom-left).
    pub fn sample_oriented_colors(
        &self,
        tl: Point,
        tr: Point,
        bl: Point,
        br: Point,
    ) -> (String, String) {
        if self.width == 0 || self.height == 0 {
            return ("#FFFFFF".to_string(), "#18181B".to_string());
        }
        let mut hist: HashMap<i32, usize> = HashMap::new();
        let mut bg_samples: Vec<(i32, i32, i32, i32)> = Vec::new();
        let mut grid_rgb: Vec<(i32, i32, i32)> = Vec::with_capacity(20 * 7);
        let cols = 20usize;
        let rows = 7usize;

        for r_idx in 0..rows {
            let v = (r_idx as f64 + 0.5) / rows as f64;
            for c_idx in 0..cols {
                let u = (c_idx as f64 + 0.5) / cols as f64;
                let vx = (1.0 - v) * ((1.0 - u) * tl.x + u * tr.x)
                    + v * ((1.0 - u) * bl.x + u * br.x);
                let vy = (1.0 - v) * ((1.0 - u) * tl.y + u * tr.y)
                    + v * ((1.0 - u) * bl.y + u * br.y);
                let px = ((vx * self.width as f64).round() as isize)
                    .clamp(0, (self.width - 1) as isize) as usize;
                let py = (((1.0 - vy) * self.height as f64).round() as isize)
                    .clamp(0, (self.height - 1) as isize) as usize;
                let i = (py * self.width + px) * 4;
                let r = self.pixels[i] as i32;
                let g = self.pixels[i + 1] as i32;
                let b = self.pixels[i + 2] as i32;
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
                *hist.entry(key).or_insert(0) += 1;
                bg_samples.push((r, g, b, key));
                grid_rgb.push((r, g, b));
            }
        }

        let (bg_r, bg_g, bg_b) = if let Some((&top_key, _)) = hist.iter().max_by_key(|(_, c)| *c) {
            let matching: Vec<_> = bg_samples.iter().filter(|s| s.3 == top_key).collect();
            let denom = matching.len().max(1) as i32;
            (
                matching.iter().map(|s| s.0).sum::<i32>() / denom,
                matching.iter().map(|s| s.1).sum::<i32>() / denom,
                matching.iter().map(|s| s.2).sum::<i32>() / denom,
            )
        } else {
            self.dominant_bg_rgb
        };

        let bg_lum = 0.299 * bg_r as f64 + 0.587 * bg_g as f64 + 0.114 * bg_b as f64;
        let mut ink_samples: Vec<(i32, i32, i32, i32)> = Vec::new();
        for (r, g, b) in grid_rgb {
            let max_chan = (r - bg_r).abs().max((g - bg_g).abs()).max((b - bg_b).abs());
            if max_chan >= 36 {
                ink_samples.push((r, g, b, (r - bg_r).abs() + (g - bg_g).abs() + (b - bg_b).abs()));
            }
        }
        let fallback = if bg_lum < 132.0 {
            (244, 244, 245)
        } else {
            (24, 24, 27)
        };
        if ink_samples.is_empty() {
            return (
                Self::hex(bg_r, bg_g, bg_b),
                Self::hex(fallback.0, fallback.1, fallback.2),
            );
        }
        ink_samples.sort_by_key(|a| std::cmp::Reverse(a.3));
        let take_count = ink_samples
            .len()
            .min(((ink_samples.len() as f64 * 0.20).ceil() as usize).clamp(3, 30));
        let top = &ink_samples[..take_count];
        let mut rs: Vec<i32> = top.iter().map(|s| s.0).collect();
        let mut gs: Vec<i32> = top.iter().map(|s| s.1).collect();
        let mut bs: Vec<i32> = top.iter().map(|s| s.2).collect();
        rs.sort_unstable();
        gs.sort_unstable();
        bs.sort_unstable();
        let mid = take_count / 2;
        let (fg_r, fg_g, fg_b) = (rs[mid], gs[mid], bs[mid]);
        let fg_lum = 0.299 * fg_r as f64 + 0.587 * fg_g as f64 + 0.114 * fg_b as f64;
        if (fg_lum - bg_lum).abs() < 55.0 {
            return (
                Self::hex(bg_r, bg_g, bg_b),
                Self::hex(fallback.0, fallback.1, fallback.2),
            );
        }
        (Self::hex(bg_r, bg_g, bg_b), Self::hex(fg_r, fg_g, fg_b))
    }

    fn sample_colors_px(&self, x0: usize, y0: usize, x1: usize, y1: usize) -> (String, String) {
        let (bg_r, bg_g, bg_b) = self.dominant_background(x0, y0, x1, y1);
        let bg_lum = 0.299 * bg_r as f64 + 0.587 * bg_g as f64 + 0.114 * bg_b as f64;
        let mut ink_samples: Vec<(i32, i32, i32, i32)> = Vec::new();
        let ix_step = ((x1.saturating_sub(x0)) / 64).max(1);
        let iy_step = ((y1.saturating_sub(y0)) / 24).max(1);

        let mut iy = y0;
        while iy < y1 {
            let mut ix = x0;
            while ix < x1 {
                let i = (iy * self.width + ix) * 4;
                let r = self.pixels[i] as i32;
                let g = self.pixels[i + 1] as i32;
                let b = self.pixels[i + 2] as i32;
                let max_chan = (r - bg_r).abs().max((g - bg_g).abs()).max((b - bg_b).abs());
                if max_chan >= 36 {
                    ink_samples.push((
                        r,
                        g,
                        b,
                        (r - bg_r).abs() + (g - bg_g).abs() + (b - bg_b).abs(),
                    ));
                }
                ix += ix_step;
            }
            iy += iy_step;
        }

        let fallback = if bg_lum < 132.0 {
            (244, 244, 245)
        } else {
            (24, 24, 27)
        };
        if ink_samples.is_empty() {
            return (
                Self::hex(bg_r, bg_g, bg_b),
                Self::hex(fallback.0, fallback.1, fallback.2),
            );
        }

        ink_samples.sort_by_key(|a| std::cmp::Reverse(a.3));
        let take_count = ink_samples
            .len()
            .min(((ink_samples.len() as f64 * 0.15).ceil() as usize).clamp(3, 60));
        let top = &ink_samples[..take_count];
        let mut rs: Vec<i32> = top.iter().map(|s| s.0).collect();
        let mut gs: Vec<i32> = top.iter().map(|s| s.1).collect();
        let mut bs: Vec<i32> = top.iter().map(|s| s.2).collect();
        rs.sort_unstable();
        gs.sort_unstable();
        bs.sort_unstable();
        let mid = take_count / 2;
        let (fg_r, fg_g, fg_b) = (rs[mid], gs[mid], bs[mid]);
        let fg_lum = 0.299 * fg_r as f64 + 0.587 * fg_g as f64 + 0.114 * fg_b as f64;
        if (fg_lum - bg_lum).abs() < 55.0 {
            return (
                Self::hex(bg_r, bg_g, bg_b),
                Self::hex(fallback.0, fallback.1, fallback.2),
            );
        }
        (Self::hex(bg_r, bg_g, bg_b), Self::hex(fg_r, fg_g, fg_b))
    }

    pub fn estimate_font_pt_in_box(
        &self,
        box_rect: NormalizedBox,
        text: &str,
        canvas_height: f64,
        canvas_width: Option<f64>,
        lines: usize,
        is_vertical: bool,
    ) -> Option<f64> {
        let (x0, y0, x1, y1) = self.pixel_rect_for_normalized_box(box_rect);
        self.estimate_font_pt_px(
            x0,
            y0,
            x1,
            y1,
            text,
            canvas_height,
            canvas_width,
            lines,
            is_vertical,
        )
    }

    pub fn estimate_font_pt_vision(
        &self,
        vision_rect: Rect,
        text: &str,
        canvas_height: f64,
        canvas_width: Option<f64>,
        lines: usize,
        is_vertical: bool,
    ) -> Option<f64> {
        let (x0, y0, x1, y1) = self.pixel_rect_for_vision_rect(vision_rect);
        self.estimate_font_pt_px(
            x0,
            y0,
            x1,
            y1,
            text,
            canvas_height,
            canvas_width,
            lines,
            is_vertical,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn estimate_font_pt_px(
        &self,
        x0: usize,
        y0: usize,
        x1: usize,
        y1: usize,
        text: &str,
        canvas_height: f64,
        canvas_width: Option<f64>,
        lines: usize,
        is_vertical: bool,
    ) -> Option<f64> {
        if canvas_height <= 0.0 || self.height == 0 || self.width == 0 {
            return None;
        }
        let (bg_r, bg_g, bg_b) = self.dominant_background(x0, y0, x1, y1);

        if is_vertical {
            let scan_x0 = x0;
            let scan_x1 = (self.width - 1).min(x1.saturating_sub(1));
            let scan_y0 = y0;
            let scan_y1 = self.height.min(y1);
            if scan_x1 < scan_x0 || scan_y1 <= scan_y0 {
                return None;
            }
            let step_y = ((scan_y1 - scan_y0) / 300).max(1);
            let samples_per_col = (scan_y1 - scan_y0).div_ceil(step_y).max(1);

            let mut col_max_delta = Vec::new();
            for ix in scan_x0..=scan_x1 {
                let mut peak = 0;
                let mut iy = scan_y0;
                while iy < scan_y1 {
                    let i = (iy * self.width + ix) * 4;
                    let delta = (self.pixels[i] as i32 - bg_r)
                        .abs()
                        .max((self.pixels[i + 1] as i32 - bg_g).abs())
                        .max((self.pixels[i + 2] as i32 - bg_b).abs());
                    peak = peak.max(delta);
                    iy += step_y;
                }
                if peak >= 32 {
                    col_max_delta.push(peak);
                }
            }
            if col_max_delta.is_empty() {
                return None;
            }
            col_max_delta.sort_unstable();
            let p95 = col_max_delta
                [((col_max_delta.len() - 1) as f64 * 0.95) as usize];
            let ink_threshold = ((p95 as f64 * 0.42).round() as i32).max(52);
            let min_ink_rows = (samples_per_col / 80).max(2);

            let mut active_cols = Vec::new();
            for ix in scan_x0..=scan_x1 {
                let mut ink_count = 0usize;
                let mut iy = scan_y0;
                while iy < scan_y1 {
                    let i = (iy * self.width + ix) * 4;
                    let delta = (self.pixels[i] as i32 - bg_r)
                        .abs()
                        .max((self.pixels[i + 1] as i32 - bg_g).abs())
                        .max((self.pixels[i + 2] as i32 - bg_b).abs());
                    if delta >= ink_threshold {
                        ink_count += 1;
                    }
                    iy += step_y;
                }
                if ink_count >= min_ink_rows {
                    active_cols.push(ix);
                }
            }
            if active_cols.is_empty() {
                return None;
            }
            let mut bands: Vec<(usize, usize)> = Vec::new();
            let mut b_start = active_cols[0];
            let mut b_end = active_cols[0];
            for &col in &active_cols[1..] {
                if col - b_end <= 3 {
                    b_end = col;
                } else {
                    bands.push((b_start, b_end));
                    b_start = col;
                    b_end = col;
                }
            }
            bands.push((b_start, b_end));
            let main_band = bands.into_iter().max_by_key(|(s, e)| e - s)?;
            let ink_pixels = (main_band.1 - main_band.0 + 1) as f64 / lines.max(1) as f64;
            let effective_canvas_w =
                canvas_width.unwrap_or(canvas_height * self.width as f64 / self.height as f64);
            let ink_width_pt = ink_pixels * (effective_canvas_w / self.width as f64);
            let pt = ink_width_pt / Self::glyph_height_ratio(text);
            return (8.0..=48.0).contains(&pt).then_some(pt);
        }

        let scan_y0 = y0;
        let scan_y1 = (self.height - 1).min(y1);
        if scan_y1 < scan_y0 || x1 <= x0 {
            return None;
        }
        let step_x = ((x1 - x0) / 300).max(1);
        let samples_per_row = (x1 - x0).div_ceil(step_x).max(1);

        let mut row_max_delta = Vec::with_capacity(scan_y1 - scan_y0 + 1);
        for iy in scan_y0..=scan_y1 {
            let mut peak = 0;
            let mut ix = x0;
            while ix < x1 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                peak = peak.max(delta);
                ix += step_x;
            }
            if peak >= 32 {
                row_max_delta.push(peak);
            }
        }
        if row_max_delta.is_empty() {
            return None;
        }
        row_max_delta.sort_unstable();
        let p95 = row_max_delta[((row_max_delta.len() - 1) as f64 * 0.95) as usize];
        let ink_threshold = ((p95 as f64 * 0.42).round() as i32).max(52);
        let min_ink_cols = if text.chars().count() <= 2 {
            1
        } else {
            (samples_per_row / 80).max(2)
        };

        let mut active_rows = Vec::new();
        for iy in scan_y0..=scan_y1 {
            let mut ink_count = 0usize;
            let mut ix = x0;
            while ix < x1 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                if delta >= ink_threshold {
                    ink_count += 1;
                }
                ix += step_x;
            }
            let near_edge = (iy - scan_y0) < 3 || (scan_y1 - iy) < 3;
            let is_edge_rule = near_edge
                && samples_per_row >= 16
                && (ink_count as f64 / samples_per_row as f64) > 0.80;
            if ink_count >= min_ink_cols && !is_edge_rule {
                active_rows.push(iy);
            }
        }

        if active_rows.is_empty() {
            return None;
        }
        let mut bands: Vec<(usize, usize)> = Vec::new();
        let mut band_start = active_rows[0];
        let mut band_end = active_rows[0];
        for &row in &active_rows[1..] {
            if row - band_end <= 3 {
                band_end = row;
            } else {
                bands.push((band_start, band_end));
                band_start = row;
                band_end = row;
            }
        }
        bands.push((band_start, band_end));
        let main_band = bands.into_iter().max_by_key(|(s, e)| e - s)?;
        let ink_pixels = (main_band.1 - main_band.0 + 1) as f64 / lines.max(1) as f64;
        let ink_height_pt = ink_pixels * (canvas_height / self.height as f64);
        let pt = ink_height_pt / Self::glyph_height_ratio(text);
        (8.0..=48.0).contains(&pt).then_some(pt)
    }

    pub fn sample_line_contrast(&self, vision_rect: Rect) -> Option<LineContrast> {
        let (x0, y0, x1_ex, y1_ex) = self.pixel_rect_for_vision_rect(vision_rect);
        let x1 = x1_ex.saturating_sub(1);
        let y1 = y1_ex.saturating_sub(1);
        if x1 <= x0 + 2 || y1 <= y0 + 2 {
            return None;
        }
        let step_x = ((x1 - x0) / 64).max(1);
        let step_y = ((y1 - y0) / 16).max(1);
        let mut lumas = Vec::new();
        let mut iy = y0;
        while iy <= y1 {
            let mut ix = x0;
            while ix <= x1 {
                let i = (iy * self.width + ix) * 4;
                let lum = 0.299 * self.pixels[i] as f64
                    + 0.587 * self.pixels[i + 1] as f64
                    + 0.114 * self.pixels[i + 2] as f64;
                lumas.push(lum);
                ix += step_x;
            }
            iy += step_y;
        }
        if lumas.is_empty() {
            return None;
        }
        lumas.sort_by(f64::total_cmp);
        let p05 = lumas[((lumas.len() - 1) as f64 * 0.05) as usize];
        let p50 = lumas[lumas.len() / 2];
        let p95 = lumas[((lumas.len() - 1) as f64 * 0.95) as usize];
        let bg_luma = if (p50 - p95).abs() < (p50 - p05).abs() {
            p95
        } else {
            p05
        };
        let fg_luma = if (bg_luma - p05).abs() > (bg_luma - p95).abs() {
            p05
        } else {
            p95
        };
        let contrast = (bg_luma - fg_luma).abs();
        (contrast > 25.0).then_some(LineContrast { bg_luma, contrast })
    }

    pub fn measure_stroke_px(
        &self,
        vision_rect: Rect,
        line_contrast: Option<LineContrast>,
        is_vertical: bool,
    ) -> Option<f64> {
        let lc = line_contrast.or_else(|| self.sample_line_contrast(vision_rect))?;
        if lc.contrast <= 25.0 {
            return None;
        }
        let (x0, y0, x1_ex, y1_ex) = self.pixel_rect_for_vision_rect(vision_rect);
        let x1 = x1_ex.saturating_sub(1);
        let y1 = y1_ex.saturating_sub(1);
        if x1 <= x0 + 2 || y1 <= y0 + 2 {
            return None;
        }

        let thresh = lc.contrast * 0.42;
        let mut runs: Vec<f64> = Vec::with_capacity(64);
        if is_vertical {
            for ix in x0..=x1 {
                let mut run_alpha = 0.0;
                let mut run_len = 0usize;
                for iy in y0..=y1 {
                    let i = (iy * self.width + ix) * 4;
                    let lum = 0.299 * self.pixels[i] as f64
                        + 0.587 * self.pixels[i + 1] as f64
                        + 0.114 * self.pixels[i + 2] as f64;
                    let diff = (lum - lc.bg_luma).abs();
                    if diff >= thresh {
                        run_alpha += (diff / lc.contrast).min(1.0);
                        run_len += 1;
                    } else if run_len > 0 {
                        runs.push(run_alpha);
                        run_alpha = 0.0;
                        run_len = 0;
                    }
                }
                if run_len > 0 {
                    runs.push(run_alpha);
                }
            }
        } else {
            for iy in y0..=y1 {
                let mut run_alpha = 0.0;
                let mut run_len = 0usize;
                for ix in x0..=x1 {
                    let i = (iy * self.width + ix) * 4;
                    let lum = 0.299 * self.pixels[i] as f64
                        + 0.587 * self.pixels[i + 1] as f64
                        + 0.114 * self.pixels[i + 2] as f64;
                    let diff = (lum - lc.bg_luma).abs();
                    if diff >= thresh {
                        run_alpha += (diff / lc.contrast).min(1.0);
                        run_len += 1;
                    } else if run_len > 0 {
                        runs.push(run_alpha);
                        run_alpha = 0.0;
                        run_len = 0;
                    }
                }
                if run_len > 0 {
                    runs.push(run_alpha);
                }
            }
        }

        if runs.len() < 4 {
            return None;
        }
        runs.sort_by(f64::total_cmp);
        let lo = (runs.len() as f64 * 0.20) as usize;
        let hi = (lo + 1).max((runs.len() as f64 * 0.80) as usize);
        Some(runs[lo..hi].iter().sum::<f64>() / (hi - lo) as f64)
    }

    /// Detects a horizontal divider or booktabs rule strictly between two vertically adjacent Vision rects.
    pub fn has_horizontal_rule(&self, top_vision_rect: Rect, bottom_vision_rect: Rect) -> bool {
        let a = self.pixel_rect_for_vision_rect(top_vision_rect);
        let b = self.pixel_rect_for_vision_rect(bottom_vision_rect);
        if b.1 <= a.3 + 1 {
            return false;
        }
        let rx0 = a.0.min(b.0);
        let rx1 = self.width.min(a.2.max(b.2));
        if rx1.saturating_sub(rx0) < 12 {
            return false;
        }
        let scan_y0 = a.3;
        let scan_y1 = (self.height - 1).min(b.1);
        if scan_y1 < scan_y0 {
            return false;
        }

        let (bg_r, bg_g, bg_b) = self.dominant_bg_rgb;
        let step_x = ((rx1 - rx0) / 80).max(1);
        for iy in scan_y0..=scan_y1 {
            let mut total = 0usize;
            let mut dark_count = 0usize;
            let mut ix = rx0;
            while ix < rx1 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                if delta >= 48 {
                    dark_count += 1;
                }
                total += 1;
                ix += step_x;
            }
            if total > 0 && (dark_count as f64 / total as f64) >= 0.72 {
                return true;
            }
        }
        false
    }

    pub fn has_visual_row_companion(&self, vision_rect: Rect, canvas_size: Size) -> bool {
        if canvas_size.width <= 0.0 || self.width == 0 || self.height == 0 {
            return false;
        }
        let px = self.pixel_rect_for_vision_rect(vision_rect);
        let box_h = px.3.saturating_sub(px.1);
        if box_h < 4 {
            return false;
        }
        let core_y0 = px.1 + box_h / 5;
        let core_y1 = (self.height - 1).min(px.3.saturating_sub(box_h / 5));
        if core_y1 < core_y0 + 1 {
            return false;
        }
        let px_per_pt = self.width as f64 / canvas_size.width;
        let margin_px = ((14.0 * px_per_pt).round() as usize).max(6);
        let (bg_r, bg_g, bg_b) = self.dominant_bg_rgb;

        let scan_span = |start_x: usize, end_x: usize| -> bool {
            if end_x.saturating_sub(start_x) < 6 {
                return false;
            }
            let step_x = ((2.0 * px_per_pt).round() as usize).max(1);
            let mut ix = start_x;
            while ix < end_x {
                let mut hit_rows = 0usize;
                for iy in core_y0..=core_y1 {
                    let i = (iy * self.width + ix) * 4;
                    let delta = (self.pixels[i] as i32 - bg_r)
                        .abs()
                        .max((self.pixels[i + 1] as i32 - bg_g).abs())
                        .max((self.pixels[i + 2] as i32 - bg_b).abs());
                    if delta >= 55 {
                        hit_rows += 1;
                    }
                }
                if hit_rows >= 2 {
                    let span_rows = core_y1 - core_y0 + 1;
                    let probe_offset = box_h.max(4);
                    let above_y = core_y0.saturating_sub(probe_offset);
                    let below_y = (self.height - 1).min(core_y1 + probe_offset);
                    let above_i = (above_y * self.width + ix) * 4;
                    let below_i = (below_y * self.width + ix) * 4;
                    let above_delta = (self.pixels[above_i] as i32 - bg_r)
                        .abs()
                        .max((self.pixels[above_i + 1] as i32 - bg_g).abs())
                        .max((self.pixels[above_i + 2] as i32 - bg_b).abs());
                    let below_delta = (self.pixels[below_i] as i32 - bg_r)
                        .abs()
                        .max((self.pixels[below_i + 1] as i32 - bg_g).abs())
                        .max((self.pixels[below_i + 2] as i32 - bg_b).abs());
                    let continuous_border =
                        hit_rows >= span_rows && above_delta >= 48 && below_delta >= 48;
                    if !continuous_border {
                        return true;
                    }
                }
                ix += step_x;
            }
            false
        };

        if px.2 + margin_px < self.width.saturating_sub(4)
            && scan_span(px.2 + margin_px, self.width - 4)
        {
            return true;
        }
        if px.0 > margin_px + 4 && scan_span(4, px.0 - margin_px) {
            return true;
        }
        false
    }

    pub fn has_left_graphic_icon(&self, vision_rect: Rect, canvas_size: Size) -> bool {
        if canvas_size.width <= 0.0 || self.width == 0 || self.height == 0 {
            return false;
        }
        let px = self.pixel_rect_for_vision_rect(vision_rect);
        let box_h = px.3.saturating_sub(px.1);
        if box_h < 5 {
            return false;
        }
        let px_per_pt = self.width as f64 / canvas_size.width;
        let min_offset = ((3.0 * px_per_pt).round() as usize).max(2);
        let max_offset = ((32.0 * px_per_pt).round() as usize).max(min_offset + 6);
        let scan_x0 = px.0.saturating_sub(max_offset).max(2);
        let scan_x1 = px.0.saturating_sub(min_offset).max(scan_x0);
        if scan_x1.saturating_sub(scan_x0) < 4 {
            return false;
        }

        let (bg_r, bg_g, bg_b) = self.dominant_background(px.0, px.1, px.2, px.3);
        let min_span_rows = ((box_h as f64 * 0.35).round() as usize).max(3);
        let mut hit_cols = 0usize;
        let step_x = ((1.5 * px_per_pt).round() as usize).max(1);
        let mut ix = scan_x0;
        while ix <= scan_x1 {
            let mut hit_rows = 0usize;
            for iy in px.1..px.3 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                if delta >= 42 {
                    hit_rows += 1;
                }
            }
            if hit_rows >= min_span_rows {
                let probe_offset = box_h.max(4);
                let above_y = px.1.saturating_sub(probe_offset);
                let below_y = (self.height - 1).min(px.3 + probe_offset);
                let above_i = (above_y * self.width + ix) * 4;
                let below_i = (below_y * self.width + ix) * 4;
                let above_delta = (self.pixels[above_i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[above_i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[above_i + 2] as i32 - bg_b).abs());
                let below_delta = (self.pixels[below_i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[below_i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[below_i + 2] as i32 - bg_b).abs());
                if !(above_delta >= 48 && below_delta >= 48) {
                    hit_cols += 1;
                    if hit_cols >= 2 {
                        return true;
                    }
                }
            }
            ix += step_x;
        }
        false
    }

    pub fn obstacle_free_clearance(&self, vision_rect: Rect, canvas_size: Size) -> NormalizedBox {
        if canvas_size.width <= 0.0 || canvas_size.height <= 0.0 {
            return NormalizedBox::from_vision(vision_rect);
        }
        let px = self.pixel_rect_for_vision_rect(vision_rect);
        let box_h = px.3.saturating_sub(px.1).max(1);
        let core_y0 = px.1 + (box_h as f64 * 0.18) as usize;
        let core_y1 = (self.height - 1).min(px.3.saturating_sub((box_h as f64 * 0.18) as usize));
        let px_per_pt_x = self.width as f64 / canvas_size.width;
        let px_per_pt_y = self.height as f64 / canvas_size.height;
        let start_pad = ((4.0 * px_per_pt_x).round() as usize).max(3);
        let stop_gap_x = ((3.0 * px_per_pt_x).round() as usize).max(2);
        let stop_gap_y = ((2.0 * px_per_pt_y).round() as usize).max(2);
        let (bg_r, bg_g, bg_b) = self.dominant_background(px.0, px.1, px.2, px.3);

        let is_obstacle_col = |ix: usize| -> bool {
            if core_y1 < core_y0 {
                return false;
            }
            let mut moderate_hits = 0usize;
            for iy in core_y0..=core_y1 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                if delta >= 75 {
                    return true;
                }
                if delta >= 48 {
                    moderate_hits += 1;
                    if moderate_hits >= 2 {
                        return true;
                    }
                }
            }
            false
        };

        let mut clear_right = self.width;
        if px.2 + start_pad < self.width {
            for ix in (px.2 + start_pad)..self.width {
                if is_obstacle_col(ix) {
                    clear_right = px.2.max(ix.saturating_sub(stop_gap_x));
                    break;
                }
            }
        }

        let mut clear_left = 0usize;
        if px.0 >= start_pad {
            for ix in (0..=(px.0 - start_pad)).rev() {
                if is_obstacle_col(ix) {
                    clear_left = px.0.min(ix + stop_gap_x + 1);
                    break;
                }
            }
        }

        let probe_span = (px.2.saturating_sub(px.0) / 40).max(1);
        let max_rule_search = ((16.0 * px_per_pt_y).round() as usize).max(6);
        let is_horizontal_rule_row = |iy: usize| -> bool {
            let mut hits = 0usize;
            let mut total = 0usize;
            let mut ix = px.0;
            while ix < px.2 {
                let i = (iy * self.width + ix) * 4;
                let delta = (self.pixels[i] as i32 - bg_r)
                    .abs()
                    .max((self.pixels[i + 1] as i32 - bg_g).abs())
                    .max((self.pixels[i + 2] as i32 - bg_b).abs());
                if delta >= 48 {
                    hits += 1;
                }
                total += 1;
                ix += probe_span;
            }
            total >= 6 && (hits as f64 / total as f64) >= 0.70
        };

        let mut clear_top = 0usize;
        let top_limit = px.1.saturating_sub(max_rule_search);
        if px.1 > top_limit {
            for iy in (top_limit..px.1).rev() {
                if is_horizontal_rule_row(iy) {
                    clear_top = px.1.min(iy + stop_gap_y + 1);
                    break;
                }
            }
        }

        let mut clear_bottom = self.height;
        let bottom_limit = (self.height - 1).min(px.3 + max_rule_search);
        if px.3 <= bottom_limit {
            for iy in px.3..=bottom_limit {
                if is_horizontal_rule_row(iy) {
                    clear_bottom = px.3.max(iy.saturating_sub(stop_gap_y));
                    break;
                }
            }
        }

        let nx = (clear_left as f64 / self.width as f64 * 1000.0).round() as i32;
        let ny = (clear_top as f64 / self.height as f64 * 1000.0).round() as i32;
        let nr = (clear_right as f64 / self.width as f64 * 1000.0).round() as i32;
        let nb = (clear_bottom as f64 / self.height as f64 * 1000.0).round() as i32;
        NormalizedBox::new(nx, ny, (nr - nx).max(1), (nb - ny).max(1))
    }

    fn pixel_rect_for_vision_rect(&self, rect: Rect) -> (usize, usize, usize, usize) {
        let Some(clamped) = rect.intersection(Rect::new(0.0, 0.0, 1.0, 1.0)) else {
            return (0, 0, self.width.min(1), self.height.min(1));
        };
        let x0 = ((clamped.min_x() * self.width as f64).floor() as isize)
            .clamp(0, (self.width - 1) as isize) as usize;
        let y0 = (((1.0 - clamped.max_y()) * self.height as f64).floor() as isize)
            .clamp(0, (self.height - 1) as isize) as usize;
        let x1 = ((clamped.max_x() * self.width as f64).ceil() as isize)
            .clamp((x0 + 1) as isize, self.width as isize) as usize;
        let y1 = (((1.0 - clamped.min_y()) * self.height as f64).ceil() as isize)
            .clamp((y0 + 1) as isize, self.height as isize) as usize;
        (x0, y0, x1, y1)
    }

    fn pixel_rect_for_normalized_box(&self, box_rect: NormalizedBox) -> (usize, usize, usize, usize) {
        let x0 = ((box_rect.x as usize * self.width) / 1000).min(self.width - 1);
        let y0 = ((box_rect.y as usize * self.height) / 1000).min(self.height - 1);
        let x1 = ((box_rect.right() as usize * self.width) / 1000)
            .max(x0 + 1)
            .min(self.width);
        let y1 = ((box_rect.bottom() as usize * self.height) / 1000)
            .max(y0 + 1)
            .min(self.height);
        (x0, y0, x1, y1)
    }

    fn dominant_background(&self, x0: usize, y0: usize, x1: usize, y1: usize) -> (i32, i32, i32) {
        let mut hist: HashMap<i32, usize> = HashMap::new();
        let mut samples: Vec<(i32, i32, i32, i32)> = Vec::new();

        let ix0 = x0.min(self.width - 1);
        let ix1 = (self.width - 1).min(ix0.max(x1.saturating_sub(1)));
        let y_span = y1.saturating_sub(y0);
        let iy0 = (self.height - 1).min(y0 + if y_span > 6 { 1 } else { 0 });
        let iy1 = iy0.max((self.height - 1).min(y1.saturating_sub(if y_span > 6 { 2 } else { 1 })));
        let step_x = (ix1.saturating_sub(ix0) / 18).max(1);
        let step_y = (iy1.saturating_sub(iy0) / 7).max(1);

        let mut y = iy0;
        while y <= iy1 {
            let mut x = ix0;
            while x <= ix1 {
                let i = (y * self.width + x) * 4;
                let r = self.pixels[i] as i32;
                let g = self.pixels[i + 1] as i32;
                let b = self.pixels[i + 2] as i32;
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
                *hist.entry(key).or_insert(0) += 1;
                samples.push((r, g, b, key));
                x += step_x;
            }
            y += step_y;
        }

        let Some((&top_key, _)) = hist.iter().max_by_key(|(_, c)| *c) else {
            return self.dominant_bg_rgb;
        };
        let matching: Vec<_> = samples.iter().filter(|s| s.3 == top_key).collect();
        let denom = matching.len().max(1) as i32;
        (
            matching.iter().map(|s| s.0).sum::<i32>() / denom,
            matching.iter().map(|s| s.1).sum::<i32>() / denom,
            matching.iter().map(|s| s.2).sum::<i32>() / denom,
        )
    }

    fn glyph_height_ratio(text: &str) -> f64 {
        let has_cjk = text.chars().any(|c| {
            let v = c as u32;
            (0x4E00..=0x9FFF).contains(&v)
                || (0x3040..=0x30FF).contains(&v)
                || (0xAC00..=0xD7AF).contains(&v)
        });
        if has_cjk {
            return 0.95;
        }
        if text.chars().any(|c| "[](){}/|".contains(c)) {
            return 0.98;
        }
        let has_descender = text.chars().any(|c| "gjpqy".contains(c));
        let has_ascender_or_cap = text
            .chars()
            .any(|c| c.is_uppercase() || c.is_ascii_digit() || "bdfhklt".contains(c));
        if has_ascender_or_cap && has_descender {
            0.96
        } else if has_ascender_or_cap {
            0.78
        } else {
            0.56
        }
    }

    fn hex(r: i32, g: i32, b: i32) -> String {
        format!("#{:02X}{:02X}{:02X}", r.clamp(0, 255), g.clamp(0, 255), b.clamp(0, 255))
    }
}

pub(crate) fn downsample_bilinear(
    src: &[u8],
    src_w: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
) -> Vec<u8> {
    let mut out = vec![0u8; dst_w * dst_h * 4];
    for y in 0..dst_h {
        let sy = if dst_h > 1 {
            (y as f64) * ((src_h - 1) as f64) / ((dst_h - 1) as f64)
        } else {
            0.0
        };
        let y0 = (sy.floor() as usize).min(src_h - 1);
        let y1 = (y0 + 1).min(src_h - 1);
        let fy = sy - y0 as f64;
        for x in 0..dst_w {
            let sx = if dst_w > 1 {
                (x as f64) * ((src_w - 1) as f64) / ((dst_w - 1) as f64)
            } else {
                0.0
            };
            let x0 = (sx.floor() as usize).min(src_w - 1);
            let x1 = (x0 + 1).min(src_w - 1);
            let fx = sx - x0 as f64;

            let i00 = (y0 * src_w + x0) * 4;
            let i10 = (y0 * src_w + x1) * 4;
            let i01 = (y1 * src_w + x0) * 4;
            let i11 = (y1 * src_w + x1) * 4;
            let dst_i = (y * dst_w + x) * 4;

            for c in 0..4 {
                let top = src[i00 + c] as f64 * (1.0 - fx) + src[i10 + c] as f64 * fx;
                let bot = src[i01 + c] as f64 * (1.0 - fx) + src[i11 + c] as f64 * fx;
                out[dst_i + c] = (top * (1.0 - fy) + bot * fy).round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    out
}
