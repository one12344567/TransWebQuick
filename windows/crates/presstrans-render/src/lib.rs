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
    is_unchanged_block, tokenize_math_flow, ActiveRegionRoute, MathFlowToken, RegionOverlayAction,
    RegionOverlayState, RegionOverlayWindow, RegionPhase, RegionSurfaceMode,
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
}
