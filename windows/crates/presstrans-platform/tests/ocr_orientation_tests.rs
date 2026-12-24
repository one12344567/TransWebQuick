use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::time::Instant;

use presstrans_core::{
    RegionLayoutSolver, RgbaImage, Size, SurfaceTheme,
};
use presstrans_platform::{
    quick_infer_theme, recognize_region, resolve_ocr_model_dir, warmup_ocr_engine,
};
use windows::core::PCWSTR;
use windows::Foundation::Numerics::Matrix3x2;
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_RECT_F,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1CreateFactory, ID2D1DCRenderTarget, ID2D1Factory1, D2D1_DRAW_TEXT_OPTIONS_NONE,
    D2D1_FACTORY_TYPE_SINGLE_THREADED, D2D1_RENDER_TARGET_PROPERTIES,
    D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE,
};
use windows::Win32::Graphics::DirectWrite::{
    DWriteCreateFactory, IDWriteFactory, DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL,
    DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT_BOLD, DWRITE_FONT_WEIGHT_NORMAL,
    DWRITE_MEASURING_MODE_NATURAL, DWRITE_PARAGRAPH_ALIGNMENT_CENTER,
    DWRITE_TEXT_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GetDC, ReleaseDC, SelectObject,
    BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
};

struct LabelSpec<'a> {
    text: &'a str,
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    font_size: f32,
    bold: bool,
    angle_deg: f32,
    color: (f32, f32, f32),
    centered: bool,
}

fn rot_matrix(angle_deg: f32, cx: f32, cy: f32) -> Matrix3x2 {
    let rad = angle_deg.to_radians();
    let cos = rad.cos();
    let sin = rad.sin();
    Matrix3x2 {
        M11: cos,
        M12: sin,
        M21: -sin,
        M22: cos,
        M31: cx - cx * cos + cy * sin,
        M32: cy - cx * sin - cy * cos,
    }
}

const IDENTITY: Matrix3x2 = Matrix3x2 {
    M11: 1.0,
    M12: 0.0,
    M21: 0.0,
    M22: 1.0,
    M31: 0.0,
    M32: 0.0,
};

fn render_canvas(
    width_px: u32,
    height_px: u32,
    scale: f32,
    bg: (f32, f32, f32),
    labels: &[LabelSpec<'_>],
) -> RgbaImage {
    unsafe {
        let d2d_factory: ID2D1Factory1 =
            D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None).expect("d2d factory");
        let dwrite: IDWriteFactory =
            DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED).expect("dwrite factory");

        let screen_dc = GetDC(HWND::default());
        let mem_dc = CreateCompatibleDC(screen_dc);
        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width_px as i32,
                biHeight: -(height_px as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let hbmp =
            CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0).expect("dib");
        let old = SelectObject(mem_dc, hbmp);

        let dpi = 96.0 * scale.max(1.0);
        let props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: dpi,
            dpiY: dpi,
            ..Default::default()
        };
        let target: ID2D1DCRenderTarget = d2d_factory
            .CreateDCRenderTarget(&props)
            .expect("dc render target");
        let rc = RECT {
            left: 0,
            top: 0,
            right: width_px as i32,
            bottom: height_px as i32,
        };
        target.BindDC(mem_dc, &rc).expect("bind dc");
        target.SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);

        let mut family: Vec<u16> = OsStr::new("Segoe UI").encode_wide().collect();
        family.push(0);
        let locale = [b'e' as u16, b'n' as u16, b'-' as u16, b'U' as u16, b'S' as u16, 0];

        target.BeginDraw();
        target.Clear(Some(&D2D1_COLOR_F {
            r: bg.0,
            g: bg.1,
            b: bg.2,
            a: 1.0,
        }));

        for lbl in labels {
            let weight = if lbl.bold {
                DWRITE_FONT_WEIGHT_BOLD
            } else {
                DWRITE_FONT_WEIGHT_NORMAL
            };
            let fmt = dwrite
                .CreateTextFormat(
                    PCWSTR(family.as_ptr()),
                    None,
                    weight,
                    DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    lbl.font_size,
                    PCWSTR(locale.as_ptr()),
                )
                .expect("text format");
            let _ = fmt.SetTextAlignment(if lbl.centered {
                DWRITE_TEXT_ALIGNMENT_CENTER
            } else {
                DWRITE_TEXT_ALIGNMENT_LEADING
            });
            let _ = fmt.SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
            let brush = target
                .CreateSolidColorBrush(
                    &D2D1_COLOR_F {
                        r: lbl.color.0,
                        g: lbl.color.1,
                        b: lbl.color.2,
                        a: 1.0,
                    },
                    None,
                )
                .expect("brush");
            if lbl.angle_deg.abs() > 0.01 {
                let m = rot_matrix(lbl.angle_deg, lbl.cx, lbl.cy);
                target.SetTransform(&m);
            }
            let wide: Vec<u16> = OsStr::new(lbl.text).encode_wide().collect();
            target.DrawText(
                &wide,
                &fmt,
                &D2D_RECT_F {
                    left: lbl.cx - lbl.w * 0.5,
                    top: lbl.cy - lbl.h * 0.5,
                    right: lbl.cx + lbl.w * 0.5,
                    bottom: lbl.cy + lbl.h * 0.5,
                },
                &brush,
                D2D1_DRAW_TEXT_OPTIONS_NONE,
                DWRITE_MEASURING_MODE_NATURAL,
            );
            if lbl.angle_deg.abs() > 0.01 {
                target.SetTransform(&IDENTITY);
            }
        }

        target.EndDraw(None, None).expect("end draw");

        let byte_len = (width_px as usize) * (height_px as usize) * 4;
        let bgra = std::slice::from_raw_parts(bits as *const u8, byte_len);
        let mut rgba = vec![0u8; byte_len];
        for (s, d) in bgra
            .as_chunks::<4>()
            .0
            .iter()
            .zip(rgba.as_chunks_mut::<4>().0.iter_mut())
        {
            d[0] = s[2];
            d[1] = s[1];
            d[2] = s[0];
            d[3] = 255;
        }

        SelectObject(mem_dc, old);
        let _ = DeleteObject(hbmp);
        let _ = DeleteDC(mem_dc);
        ReleaseDC(HWND::default(), screen_dc);

        RgbaImage::from_raw(width_px, height_px, rgba).expect("rgba image")
    }
}

fn norm_alpha(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect::<String>()
        .to_lowercase()
}

fn angle_diff_deg(a: f64, b: f64) -> f64 {
    let mut d = (a - b).abs();
    while d > 180.0 {
        d = (d - 360.0).abs();
    }
    d
}

fn parse_rgb_hex(hex: &str) -> (i32, i32, i32) {
    let h = hex.trim_start_matches('#');
    if h.len() != 6 {
        return (128, 128, 128);
    }
    (
        i32::from_str_radix(&h[0..2], 16).unwrap_or(128),
        i32::from_str_radix(&h[2..4], 16).unwrap_or(128),
        i32::from_str_radix(&h[4..6], 16).unwrap_or(128),
    )
}

#[test]
fn ocr_orientation_hidpi_and_latency_suite() {
    if resolve_ocr_model_dir().is_none() {
        eprintln!("[SKIP] PRESSTRANS_OCR_DIR not set and models not found; skipping orientation OCR test.");
        return;
    }

    let t_warm = Instant::now();
    assert!(warmup_ocr_engine(), "warmup_ocr_engine should succeed");
    println!("[TIMING] OCR warmup: {} ms", t_warm.elapsed().as_millis());

    // 1. Horizontal light & dark mode + theme inference.
    let light_img = render_canvas(
        640,
        220,
        1.0,
        (0.98, 0.98, 0.99),
        &[LabelSpec {
            text: "Hello Quarterly Report",
            cx: 320.0,
            cy: 110.0,
            w: 520.0,
            h: 60.0,
            font_size: 26.0,
            bold: false,
            angle_deg: 0.0,
            color: (0.09, 0.09, 0.11),
            centered: true,
        }],
    );
    assert_eq!(quick_infer_theme(&light_img), SurfaceTheme::Light);
    let t0 = Instant::now();
    let light_doc = recognize_region(&light_img, Size::new(640.0, 220.0));
    println!(
        "[TIMING] 0deg light: {} ms | blocks={:?}",
        t0.elapsed().as_millis(),
        light_doc.blocks.iter().map(|b| (&b.source, b.angle_deg, b.font_pt)).collect::<Vec<_>>()
    );
    assert!(
        light_doc
            .blocks
            .iter()
            .any(|b| norm_alpha(&b.source).contains("quarterlyreport")),
        "expected 'Hello Quarterly Report', got {:?}",
        light_doc.blocks.iter().map(|b| &b.source).collect::<Vec<_>>()
    );

    let dark_img = render_canvas(
        640,
        220,
        1.0,
        (0.11, 0.12, 0.14),
        &[LabelSpec {
            text: "Dark Mode Telemetry",
            cx: 320.0,
            cy: 110.0,
            w: 520.0,
            h: 60.0,
            font_size: 26.0,
            bold: false,
            angle_deg: 0.0,
            color: (0.94, 0.95, 0.97),
            centered: true,
        }],
    );
    assert_eq!(quick_infer_theme(&dark_img), SurfaceTheme::Dark);
    let t0 = Instant::now();
    let dark_doc = recognize_region(&dark_img, Size::new(640.0, 220.0));
    println!(
        "[TIMING] 0deg dark: {} ms | blocks={:?}",
        t0.elapsed().as_millis(),
        dark_doc.blocks.iter().map(|b| (&b.source, b.bg_hex.as_deref(), b.fg_hex.as_deref())).collect::<Vec<_>>()
    );
    let dark_blk = dark_doc
        .blocks
        .iter()
        .find(|b| norm_alpha(&b.source).contains("telemetry"))
        .expect("dark mode telemetry text");
    let (br, bg_c, bb) = parse_rgb_hex(dark_blk.bg_hex.as_deref().unwrap_or("#FFFFFF"));
    let (fr, fg_c, fb) = parse_rgb_hex(dark_blk.fg_hex.as_deref().unwrap_or("#000000"));
    assert!(br + bg_c + bb < 200, "dark bg should stay dark: {:?}", dark_blk.bg_hex);
    assert!(fr + fg_c + fb > 500, "dark fg should stay bright: {:?}", dark_blk.fg_hex);

    // 2. Rotated / tilted / vertical / upside-down cases.
    let cases: &[(f32, &str, bool)] = &[
        (-25.0, "Revenue Growth", false),
        (25.0, "Operating Margin", false),
        (-35.0, "Quarterly Sales", false),
        (35.0, "Customer Growth", false),
        (-45.0, "Forecast Model", false),
        (-90.0, "Latency Milliseconds", true),
        (90.0, "Throughput Requests", true),
        (180.0, "Upside Down Label", false),
    ];

    for &(angle, text, expect_vertical) in cases {
        let img = render_canvas(
            620,
            460,
            1.0,
            (0.98, 0.98, 0.99),
            &[LabelSpec {
                text,
                cx: 310.0,
                cy: 230.0,
                w: 380.0,
                h: 46.0,
                font_size: 24.0,
                bold: false,
                angle_deg: angle,
                color: (0.10, 0.12, 0.18),
                centered: true,
            }],
        );
        let t0 = Instant::now();
        let doc = recognize_region(&img, Size::new(620.0, 460.0));
        let elapsed = t0.elapsed().as_millis();
        println!(
            "[ORIENT] target={angle:>5.1}° | {elapsed:>4} ms | blocks={:?}",
            doc.blocks
                .iter()
                .map(|b| (&b.source, b.angle_deg, b.is_vertical, b.font_pt, b.bg_hex.as_deref(), b.fg_hex.as_deref()))
                .collect::<Vec<_>>()
        );
        let target_norm = norm_alpha(text);
        let matched = doc
            .blocks
            .iter()
            .find(|b| {
                let n = norm_alpha(&b.source);
                n == target_norm || n.contains(&target_norm[..target_norm.len().min(8)])
            })
            .unwrap_or_else(|| {
                panic!(
                    "angle {angle}° missed '{text}'; got {:?}",
                    doc.blocks.iter().map(|b| &b.source).collect::<Vec<_>>()
                )
            });

        assert_eq!(
            matched.is_vertical, expect_vertical,
            "angle {angle}° vertical mismatch: got {}",
            matched.is_vertical
        );
        let diff = angle_diff_deg(matched.angle_deg, angle as f64);
        assert!(
            diff <= 15.0,
            "angle {angle}° inaccuracy: detected {:.1}° (diff {:.1}°)",
            matched.angle_deg,
            diff
        );
        if let Some(fp) = matched.font_pt {
            assert!(
                (10.0..=36.0).contains(&fp),
                "angle {angle}° font_pt inflated or tiny: {fp:.1}"
            );
        }
        // Check oriented colors did not bleed background into ink.
        let (br, bg_c, bb) = parse_rgb_hex(matched.bg_hex.as_deref().unwrap_or("#FFFFFF"));
        let (fr, fg_c, fb) = parse_rgb_hex(matched.fg_hex.as_deref().unwrap_or("#000000"));
        let bg_luma = 0.2126 * br as f64 + 0.7152 * bg_c as f64 + 0.0722 * bb as f64;
        let fg_luma = 0.2126 * fr as f64 + 0.7152 * fg_c as f64 + 0.0722 * fb as f64;
        assert!(
            (bg_luma - fg_luma).abs() >= 60.0,
            "angle {angle}° low contrast bg={:?} fg={:?}",
            matched.bg_hex,
            matched.fg_hex
        );
    }

    // 3. Multi-DPI invariance (1.0x, 1.5x, 2.0x) over same logical 480x180 canvas.
    let mut dpi_font_pts = Vec::new();
    let mut dpi_centers = Vec::new();
    for scale in [1.0_f32, 1.5, 2.0] {
        let w_px = (480.0 * scale).round() as u32;
        let h_px = (180.0 * scale).round() as u32;
        let img = render_canvas(
            w_px,
            h_px,
            scale,
            (0.99, 0.99, 0.99),
            &[LabelSpec {
                text: "Scaling Verification",
                cx: 240.0,
                cy: 90.0,
                w: 380.0,
                h: 50.0,
                font_size: 22.0,
                bold: false,
                angle_deg: 0.0,
                color: (0.10, 0.10, 0.12),
                centered: true,
            }],
        );
        let doc = recognize_region(&img, Size::new(480.0, 180.0));
        let blk = doc
            .blocks
            .iter()
            .find(|b| norm_alpha(&b.source).contains("scaling"))
            .expect("DPI block");
        let fp = blk.font_pt.unwrap_or(0.0);
        let cx = blk.box_rect.x + blk.box_rect.w / 2;
        let cy = blk.box_rect.y + blk.box_rect.h / 2;
        println!("[DPI {scale:.1}x] font_pt={fp:.2}, center=({cx}, {cy})");
        dpi_font_pts.push(fp);
        dpi_centers.push((cx, cy));
    }
    let min_fp = dpi_font_pts.iter().copied().fold(f64::INFINITY, f64::min);
    let max_fp = dpi_font_pts.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    assert!(
        max_fp - min_fp <= 6.0,
        "font_pt drifted across DPIs: {dpi_font_pts:?}"
    );
    for (cx, cy) in &dpi_centers {
        assert!((*cx - 500).abs() <= 45 && (*cy - 500).abs() <= 45, "center drifted: {:?}", dpi_centers);
    }

    // 4. Mixed chart / prose / math / code layout check.
    let mixed = render_canvas(
        760,
        420,
        1.0,
        (0.99, 0.99, 0.99),
        &[
            LabelSpec {
                text: "Performance Overview",
                cx: 380.0,
                cy: 42.0,
                w: 500.0,
                h: 40.0,
                font_size: 24.0,
                bold: true,
                angle_deg: 0.0,
                color: (0.08, 0.08, 0.10),
                centered: true,
            },
            LabelSpec {
                text: "Latency ms",
                cx: 48.0,
                cy: 220.0,
                w: 180.0,
                h: 34.0,
                font_size: 16.0,
                bold: false,
                angle_deg: -90.0,
                color: (0.20, 0.22, 0.28),
                centered: true,
            },
            LabelSpec {
                text: "compute_attention_score",
                cx: 380.0,
                cy: 135.0,
                w: 440.0,
                h: 34.0,
                font_size: 16.0,
                bold: false,
                angle_deg: 0.0,
                color: (0.12, 0.28, 0.65),
                centered: true,
            },
            LabelSpec {
                text: "f(x) = softmax(W x + b)",
                cx: 380.0,
                cy: 205.0,
                w: 440.0,
                h: 36.0,
                font_size: 17.0,
                bold: false,
                angle_deg: 0.0,
                color: (0.10, 0.10, 0.12),
                centered: true,
            },
            LabelSpec {
                text: "Models respond faster under balanced batching.",
                cx: 380.0,
                cy: 295.0,
                w: 540.0,
                h: 40.0,
                font_size: 16.0,
                bold: false,
                angle_deg: 0.0,
                color: (0.15, 0.15, 0.18),
                centered: true,
            },
            LabelSpec {
                text: "Baseline A",
                cx: 260.0,
                cy: 365.0,
                w: 140.0,
                h: 30.0,
                font_size: 14.0,
                bold: false,
                angle_deg: -30.0,
                color: (0.18, 0.18, 0.20),
                centered: true,
            },
            LabelSpec {
                text: "Candidate B",
                cx: 500.0,
                cy: 365.0,
                w: 140.0,
                h: 30.0,
                font_size: 14.0,
                bold: false,
                angle_deg: -30.0,
                color: (0.18, 0.18, 0.20),
                centered: true,
            },
        ],
    );
    let t0 = Instant::now();
    let mixed_doc = recognize_region(&mixed, Size::new(760.0, 420.0));
    println!(
        "[TIMING] mixed scene: {} ms | blocks={}",
        t0.elapsed().as_millis(),
        mixed_doc.blocks.len()
    );
    assert!(mixed_doc.blocks.len() >= 5, "expected >=5 blocks, got {}", mixed_doc.blocks.len());
    let solved = RegionLayoutSolver::solve(&mixed_doc, Size::new(760.0, 420.0));
    for i in 0..solved.len() {
        for j in (i + 1)..solved.len() {
            if solved[i].angle_deg.abs() <= 4.0 && solved[j].angle_deg.abs() <= 4.0 {
                let ri = mixed_doc.blocks[i].box_rect.rect(Size::new(760.0, 420.0));
                let rj = mixed_doc.blocks[j].box_rect.rect(Size::new(760.0, 420.0));
                if !ri.intersects(rj) {
                    assert!(
                        !solved[i].frame.intersects(solved[j].frame),
                        "horizontal solved frames overlap: {} vs {}",
                        solved[i].block.source,
                        solved[j].block.source
                    );
                }
            }
        }
    }

    // 5. Regression: thin light-grey upright UI text must NEVER be falsely flipped 180 deg.
    let grey = (0x78 as f32 / 255.0, 0x82 as f32 / 255.0, 0x8E as f32 / 255.0);
    let grey_img = render_canvas(
        780,
        180,
        1.0,
        (1.0, 1.0, 1.0),
        &[
            LabelSpec {
                text: "16 total",
                cx: 690.0,
                cy: 45.0,
                w: 130.0,
                h: 32.0,
                font_size: 15.0,
                bold: false,
                angle_deg: 0.0,
                color: grey,
                centered: true,
            },
            LabelSpec {
                text: "Once your teacher publishes for your class, sessions will appear here immediately.",
                cx: 390.0,
                cy: 125.0,
                w: 720.0,
                h: 36.0,
                font_size: 16.0,
                bold: false,
                angle_deg: 0.0,
                color: grey,
                centered: true,
            },
        ],
    );
    let grey_doc = recognize_region(&grey_img, Size::new(780.0, 180.0));
    println!(
        "[REGRESSION grey upright] blocks={:?}",
        grey_doc
            .blocks
            .iter()
            .map(|b| (&b.source, b.angle_deg, b.is_vertical, b.font_pt))
            .collect::<Vec<_>>()
    );
    for needle in ["16total", "onceyourteacher"] {
        let blk = grey_doc
            .blocks
            .iter()
            .find(|b| norm_alpha(&b.source).contains(needle))
            .unwrap_or_else(|| {
                panic!(
                    "grey upright regression missed '{needle}'; got {:?}",
                    grey_doc.blocks.iter().map(|b| &b.source).collect::<Vec<_>>()
                )
            });
        assert!(
            blk.angle_deg.abs() <= 4.0,
            "grey upright text '{needle}' falsely rotated to {:.2}°",
            blk.angle_deg
        );
        assert!(!blk.is_vertical, "grey upright text '{needle}' falsely marked vertical");
    }
}
