//! Direct2D / DirectWrite / Layered Window rendering layer for PressTrans.

pub mod d2d;
pub mod lookup_panel;
pub mod region_overlay;
pub mod region_selection;
pub mod word_highlight;

pub use d2d::{D2DResources, RenderError};
pub use lookup_panel::{
    BubbleGeometry, LookupAction, LookupAppearanceConfig, LookupPanelWindow, LookupViewModel,
};
pub use region_overlay::{
    collect_selected_text, extract_utf16_slice, is_unchanged_block, parse_bold_spans,
    select_word_bounds_utf16, tokenize_math_flow, ActiveRegionRoute, MathFlowToken,
    RegionOverlayAction, RegionOverlayState, RegionOverlayWindow, RegionPhase, RegionSurfaceMode,
    TextCaret,
};
pub use region_selection::RegionSelectionController;
pub use word_highlight::WordHighlightWindow;

#[cfg(test)]
mod tests {
    use super::*;
    use presstrans_core::Size;

    #[test]
    fn bubble_geometry_and_view_model_splits() {
        let g_up = BubbleGeometry {
            size: Size::new(380.0, 164.0),
            pointer_x: Some(190.0),
            points_up: true,
            tip: 10.0,
        };
        let b_up = g_up.body_rect();
        assert!((b_up.height - 153.0).abs() < 0.01);
        assert!((b_up.min_y() - 18.5).abs() < 0.01);

        let mut vm = LookupViewModel::default();
        vm.load_demo(false);
        let (meaning, exp) = vm.answer_parts();
        assert_eq!(meaning, "那是值得坚持到底的立场。");
        assert!(exp.contains("hill to die on"));
    }

    #[test]
    fn region_math_flow_tokenizer_and_unchanged_checks() {
        let tokens = tokenize_math_flow("Recall $\\frac{|R_{\\text{gold}}|}{|S|}$ **bold**");
        assert!(tokens.iter().any(|t| matches!(t, MathFlowToken::Fraction { .. })));
        assert!(tokens.iter().any(|t| matches!(t, MathFlowToken::Text { bold: true, .. })));

        let mut b = presstrans_core::LayoutTextBlock::new(
            "b1",
            presstrans_core::NormalizedBox::new(0, 0, 100, 30),
            "api_key_v2",
            "api_key_v2",
        );
        b.is_code_identifier = true;
        assert!(is_unchanged_block(&b));
    }

    #[test]
    fn text_selection_utf16_bold_word_and_multi_block_helpers() {
        let (plain, spans) = parse_bold_spans("前置 **骨干模型** 与 **API** 未闭合**尾注");
        assert_eq!(plain, "前置 骨干模型 与 API 未闭合**尾注");
        assert_eq!(spans.len(), 2);
        assert_eq!(extract_utf16_slice(&plain, spans[0].0, spans[0].0 + spans[0].1), "骨干模型");
        assert_eq!(extract_utf16_slice(&plain, spans[1].0, spans[1].0 + spans[1].1), "API");

        // Surrogate-pair emoji stays aligned with UTF-16 code units.
        let emoji = "A😀B";
        let (eb, ee) = select_word_bounds_utf16(emoji, 0);
        assert_eq!(extract_utf16_slice(emoji, eb, ee), "A");
        assert_eq!(extract_utf16_slice(emoji, 1, 3), "😀");
        assert_eq!(extract_utf16_slice(emoji, 3, 4), "B");

        let mixed = "hello_world 你好世界";
        let (w0, w1) = select_word_bounds_utf16(mixed, 3);
        assert_eq!(extract_utf16_slice(mixed, w0, w1), "hello_world");
        let (c0, c1) = select_word_bounds_utf16(mixed, 12);
        assert_eq!(extract_utf16_slice(mixed, c0, c1), "你");

        let texts = ["第一段 Hello", "第二段 World", "第三段 End"];
        // Collapsed caret returns None.
        assert_eq!(
            collect_selected_text(
                &texts,
                TextCaret { block_idx: 0, utf16_pos: 2 },
                TextCaret { block_idx: 0, utf16_pos: 2 },
            ),
            None
        );
        // Forward multi-block selection.
        let fwd = collect_selected_text(
            &texts,
            TextCaret { block_idx: 0, utf16_pos: 4 },
            TextCaret { block_idx: 2, utf16_pos: 3 },
        );
        assert_eq!(fwd.as_deref(), Some("Hello\n第二段 World\n第三段"));
        // Backward multi-block selection produces identical output.
        let bwd = collect_selected_text(
            &texts,
            TextCaret { block_idx: 2, utf16_pos: 3 },
            TextCaret { block_idx: 0, utf16_pos: 4 },
        );
        assert_eq!(bwd, fwd);
    }
}
