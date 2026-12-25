use super::Rect;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CoordinateOrigin {
    /// macOS AppKit screen coordinates (Y increases upward).
    BottomLeft,
    /// Windows desktop screen coordinates (Y increases downward).
    TopLeft,
}

/// Choose the side once so a streaming or expanding lookup keeps its pointer attached to the same word.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LookupPlacement {
    pub below: bool,
    pub maximum_body_height: f64,
    anchor: Rect,
    screen: Rect,
    tip: f64,
    origin: CoordinateOrigin,
}

impl LookupPlacement {
    pub const MINIMUM_BODY_HEIGHT: f64 = 154.0;
    pub const EXPANDED_BODY_LIMIT: f64 = 560.0;
    const MARGIN: f64 = 12.0;
    const WORD_GAP: f64 = 6.0;
    const WIDTH: f64 = 380.0;

    /// Native Windows top-left screen coordinates (Y increases downward).
    pub fn new_top_left(anchor: Rect, screen: Rect, tip: f64) -> Self {
        Self::with_origin(anchor, screen, tip, CoordinateOrigin::TopLeft)
    }

    /// AppKit bottom-left screen coordinates (Y increases upward), matching macOS reference geometry.
    pub fn new_bottom_left(anchor: Rect, screen: Rect, tip: f64) -> Self {
        Self::with_origin(anchor, screen, tip, CoordinateOrigin::BottomLeft)
    }

    pub fn with_origin(
        anchor: Rect,
        screen: Rect,
        tip: f64,
        origin: CoordinateOrigin,
    ) -> Self {
        let screen_limit = (screen.height - 40.0).max(1.0);
        if tip <= 0.0 {
            return Self {
                below: true,
                maximum_body_height: screen_limit,
                anchor,
                screen,
                tip,
                origin,
            };
        }

        let clearance = Self::MARGIN + Self::WORD_GAP + tip;
        let (lower, upper) = match origin {
            CoordinateOrigin::BottomLeft => (
                anchor.min_y() - screen.min_y() - clearance,
                screen.max_y() - anchor.max_y() - clearance,
            ),
            CoordinateOrigin::TopLeft => (
                screen.max_y() - anchor.max_y() - clearance,
                anchor.min_y() - screen.min_y() - clearance,
            ),
        };
        let below = lower >= Self::EXPANDED_BODY_LIMIT.min(screen_limit) || lower >= upper;
        let room = if below { lower } else { upper };
        // A selection can span nearly the entire screen. In that case keep the
        // controls usable, even if the panel must overlap part of the selection.
        let maximum_body_height = if room >= Self::MINIMUM_BODY_HEIGHT {
            room.min(screen_limit)
        } else {
            screen_limit
        };

        Self {
            below,
            maximum_body_height,
            anchor,
            screen,
            tip,
            origin,
        }
    }

    pub fn frame(&self, body_height: f64) -> Rect {
        let height = body_height.min(self.maximum_body_height) + self.tip;
        let raw_y = match self.origin {
            CoordinateOrigin::BottomLeft => {
                if self.below {
                    self.anchor.min_y() - Self::WORD_GAP - height
                } else {
                    self.anchor.max_y() + Self::WORD_GAP
                }
            }
            CoordinateOrigin::TopLeft => {
                if self.below {
                    self.anchor.max_y() + Self::WORD_GAP
                } else {
                    self.anchor.min_y() - Self::WORD_GAP - height
                }
            }
        };
        let x = (self.anchor.mid_x() - Self::WIDTH * 0.5)
            .max(self.screen.min_x() + Self::MARGIN)
            .min(self.screen.max_x() - Self::MARGIN - Self::WIDTH);
        let y = raw_y
            .max(self.screen.min_y() + Self::MARGIN)
            .min(self.screen.max_y() - Self::MARGIN - height);
        Rect::new(x, y, Self::WIDTH, height)
    }
}
