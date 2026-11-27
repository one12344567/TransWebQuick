use crate::geometry::RgbaImage;
use super::color_sampler::downsample_bilinear;
use super::{LayoutTextBlock, RegionBlockMerger};

/// Renders Set-of-Mark (SoM) numbered bounding boxes onto a region screenshot for VLM alignment.
pub struct RegionSoMRenderer;

impl RegionSoMRenderer {
    pub fn annotate(image: &RgbaImage, blocks: &[LayoutTextBlock]) -> Option<RgbaImage> {
        if !image.is_valid() {
            return None;
        }
        let src_w = image.width as usize;
        let src_h = image.height as usize;
        let max_dim = 1600.0;
        let scale = (max_dim / src_w.max(src_h) as f64).min(1.0);
        let w = (src_w as f64 * scale).round().max(1.0) as usize;
        let h = (src_h as f64 * scale).round().max(1.0) as usize;

        let mut buf = if w == src_w && h == src_h {
            image.data.clone()
        } else {
            downsample_bilinear(&image.data, src_w, src_h, w, h)
        };

        let palette: [[u8; 3]; 4] = [
            [31, 115, 235], // Blue
            [15, 148, 97],  // Emerald
            [219, 107, 20], // Orange
            [140, 64, 217], // Violet
        ];

        for (index, block) in blocks.iter().enumerate() {
            if RegionBlockMerger::is_numeric_or_symbolic(&block.source) {
                continue;
            }
            let color = palette[index % palette.len()];
            let bx = ((block.box_rect.x as f64 / 1000.0 * w as f64).round() as isize)
                .clamp(0, (w - 1) as isize) as usize;
            let by = ((block.box_rect.y as f64 / 1000.0 * h as f64).round() as isize)
                .clamp(0, (h - 1) as isize) as usize;
            let bw = ((block.box_rect.w as f64 / 1000.0 * w as f64).round().max(4.0) as usize)
                .min(w - bx);
            let bh = ((block.box_rect.h as f64 / 1000.0 * h as f64).round().max(4.0) as usize)
                .min(h - by);

            stroke_rect(&mut buf, w, h, bx, by, bw, bh, color, 0.70, 2);

            let glyph_scale = if w.min(h) >= 600 { 2usize } else { 1usize };
            let text_w = block.id.len() * 6 * glyph_scale;
            let pad_x = 3 * glyph_scale;
            let pad_y = 2 * glyph_scale;
            let pill_w = text_w + pad_x * 2;
            let pill_h = 7 * glyph_scale + pad_y * 2;

            let mut pill_x = bx as isize - pill_w as isize - 1;
            if pill_x < 2 {
                pill_x = (bx as isize).min(w as isize - pill_w as isize - 2).max(2);
            }
            let mut pill_y = by as isize;
            if by >= pill_h + 2 && pill_x == bx as isize {
                pill_y = (by as isize) - pill_h as isize - 1;
            }
            let px = pill_x.clamp(0, (w.saturating_sub(pill_w)) as isize) as usize;
            let py = pill_y.clamp(0, (h.saturating_sub(pill_h)) as isize) as usize;

            fill_rect(&mut buf, w, h, px, py, pill_w, pill_h, color, 0.92);
            draw_ascii_label(
                &mut buf,
                w,
                h,
                px + pad_x,
                py + pad_y,
                &block.id,
                glyph_scale,
                [255, 255, 255],
            );
        }

        RgbaImage::from_raw(w as u32, h as u32, buf)
    }
}

fn blend_pixel(buf: &mut [u8], idx: usize, rgb: [u8; 3], alpha: f64) {
    let inv = 1.0 - alpha;
    buf[idx] = (buf[idx] as f64 * inv + rgb[0] as f64 * alpha).round().clamp(0.0, 255.0) as u8;
    buf[idx + 1] = (buf[idx + 1] as f64 * inv + rgb[1] as f64 * alpha).round().clamp(0.0, 255.0) as u8;
    buf[idx + 2] = (buf[idx + 2] as f64 * inv + rgb[2] as f64 * alpha).round().clamp(0.0, 255.0) as u8;
    buf[idx + 3] = 255;
}

#[allow(clippy::too_many_arguments)]
fn fill_rect(
    buf: &mut [u8],
    w: usize,
    h: usize,
    rx: usize,
    ry: usize,
    rw: usize,
    rh: usize,
    rgb: [u8; 3],
    alpha: f64,
) {
    let x1 = (rx + rw).min(w);
    let y1 = (ry + rh).min(h);
    for y in ry..y1 {
        for x in rx..x1 {
            blend_pixel(buf, (y * w + x) * 4, rgb, alpha);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn stroke_rect(
    buf: &mut [u8],
    w: usize,
    h: usize,
    rx: usize,
    ry: usize,
    rw: usize,
    rh: usize,
    rgb: [u8; 3],
    alpha: f64,
    thickness: usize,
) {
    let x1 = (rx + rw).min(w);
    let y1 = (ry + rh).min(h);
    for y in ry..y1 {
        for x in rx..x1 {
            let on_border = x < rx + thickness
                || x + thickness >= x1
                || y < ry + thickness
                || y + thickness >= y1;
            if on_border {
                blend_pixel(buf, (y * w + x) * 4, rgb, alpha);
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_ascii_label(
    buf: &mut [u8],
    w: usize,
    h: usize,
    x: usize,
    y: usize,
    text: &str,
    scale: usize,
    rgb: [u8; 3],
) {
    for (ci, ch) in text.bytes().enumerate() {
        let glyph = bitmap_5x7(ch);
        let gx = x + ci * 6 * scale;
        for (row, &bits) in glyph.iter().enumerate() {
            for col in 0..5 {
                if (bits >> (4 - col)) & 1 == 1 {
                    fill_rect(
                        buf,
                        w,
                        h,
                        gx + col * scale,
                        y + row * scale,
                        scale,
                        scale,
                        rgb,
                        1.0,
                    );
                }
            }
        }
    }
}

fn bitmap_5x7(ch: u8) -> [u8; 7] {
    match ch {
        b'0' => [0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110],
        b'1' => [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
        b'2' => [0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111],
        b'3' => [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
        b'4' => [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
        b'5' => [0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110],
        b'6' => [0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
        b'7' => [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
        b'8' => [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
        b'9' => [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100],
        b'b' | b'B' => [0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b11110],
        b'v' | b'V' => [0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b01010, 0b00100],
        _ => [0b11111, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11111],
    }
}
