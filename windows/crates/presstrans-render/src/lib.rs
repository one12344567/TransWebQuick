//! Direct2D / DirectWrite / Layered Window rendering layer for PressTrans.

pub mod d2d;
pub mod lookup_panel;
pub mod word_highlight;

pub use d2d::{D2DResources, RenderError};
pub use lookup_panel::{
    BubbleGeometry, LookupAction, LookupAppearanceConfig, LookupPanelWindow, LookupViewModel,
};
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
}
