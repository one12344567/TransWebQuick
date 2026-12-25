use presstrans_core::{GlyphHighlight, Point, Rect, RgbaImage};

fn render_synthetic_glyph_band(
    width: usize,
    height: usize,
    bg: [u8; 3],
    fg: [u8; 3],
    scale: usize,
) -> RgbaImage {
    let mut img = RgbaImage::new(width as u32, height as u32, [bg[0], bg[1], bg[2], 255]);
    // Draw a crisp glyph block (vertical stems + horizontal crossbar) surrounded by a 1px AA fringe.
    let gx0 = 36 * scale;
    let gy0 = 38 * scale;
    let gw = 100 * scale;
    let gh = 22 * scale;

    for y in gy0..(gy0 + gh) {
        for x in gx0..(gx0 + gw) {
            let is_stroke = (x - gx0) % (12 * scale) < (3 * scale)
                || (y >= gy0 + gh / 2 - scale && y <= gy0 + gh / 2 + scale);
            let is_aa_edge = !is_stroke
                && ((x - gx0) % (12 * scale) == (3 * scale)
                    || y == gy0 + gh / 2 - scale - 1
                    || y == gy0 + gh / 2 + scale + 1);
            let i = (y * width + x) * 4;
            if is_stroke {
                img.data[i] = fg[0];
                img.data[i + 1] = fg[1];
                img.data[i + 2] = fg[2];
            } else if is_aa_edge {
                img.data[i] = ((bg[0] as u16 + fg[0] as u16) / 2) as u8;
                img.data[i + 1] = ((bg[1] as u16 + fg[1] as u16) / 2) as u8;
                img.data[i + 2] = ((bg[2] as u16 + fg[2] as u16) / 2) as u8;
            }
        }
    }
    img
}

#[test]
fn glyph_highlight_raster_checks() {
    for (dark, bg, fg) in [
        (false, [255u8, 255, 255], [0u8, 0, 0]),
        (true, [31u8, 31, 31], [255u8, 255, 255]),
        (false, [255u8, 255, 255], [0u8, 122, 255]),
    ] {
        for scale in [1usize, 2] {
            let width = 320 * scale;
            let height = 100 * scale;
            let source = render_synthetic_glyph_band(width, height, bg, fg, scale);

            let region = Rect::new(-700.0, 130.0, 320.0, 100.0);
            let target = Rect::new(-678.0, 151.0, 230.0, 52.0);
            let result = GlyphHighlight::render(&source, region, &[target]).expect("highlight result");

            let strongest = (0..(width * height))
                .map(|p| {
                    let i = p * 4;
                    (source.data[i] as i32 - bg[0] as i32)
                        .abs()
                        .max((source.data[i + 1] as i32 - bg[1] as i32).abs())
                        .max((source.data[i + 2] as i32 - bg[2] as i32).abs())
                })
                .max()
                .unwrap();

            let mut protected = 0usize;
            let mut yellow = 0usize;
            let mut min_x = width;
            let mut max_x = 0usize;
            let mut min_y = height;
            let mut max_y = 0usize;
            let expected_alpha = if dark { 76 } else { 235 };

            for y in 0..height {
                for x in 0..width {
                    let i = (y * width + x) * 4;
                    let delta = (source.data[i] as i32 - bg[0] as i32)
                        .abs()
                        .max((source.data[i + 1] as i32 - bg[1] as i32).abs())
                        .max((source.data[i + 2] as i32 - bg[2] as i32).abs());
                    if delta > 18 {
                        if (delta as f64) / (strongest as f64) >= 0.98 {
                            assert_eq!(result.image.data[i + 3], 0, "Solid glyphs must remain transparent");
                        }
                        protected += 1;
                        min_x = min_x.min(x);
                        max_x = max_x.max(x);
                        min_y = min_y.min(y);
                        max_y = max_y.max(y);
                    }
                    if result.image.data[i + 3] > 0 {
                        yellow += 1;
                        assert!(result.bounds[0].contains_point(Point::new(x as f64, y as f64)));
                        assert_eq!(result.image.data[i + 3], expected_alpha);
                    }
                }
            }

            let ink = Rect::new(
                min_x as f64,
                min_y as f64,
                (max_x - min_x + 1) as f64,
                (max_y - min_y + 1) as f64,
            );
            let box_rect = result.bounds[0];
            assert!(protected > 50 && yellow > 50);
            assert!(box_rect.contains_rect(ink));
            assert!(
                box_rect.height < target.height * scale as f64 * 0.8,
                "Trim line leading, not just outer padding"
            );
            assert!(box_rect.width - ink.width <= (4 * scale) as f64);
            assert!(box_rect.height - ink.height <= (4 * scale) as f64);

            // Blank region must be rejected.
            let blank = Rect::new(region.min_x() + 260.0, region.min_y(), 50.0, 100.0);
            assert!(GlyphHighlight::render(&source, region, &[blank]).is_none());
        }
    }
}
