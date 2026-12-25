use super::Point;

/// A single stationary click may fire once. Dragging, multi-clicks and long holds never qualify.
#[derive(Debug, Clone)]
pub struct PressGesture {
    pub threshold: f32,
    origin: Option<Point>,
    began: f64,
    fired: f64,
}

impl Default for PressGesture {
    fn default() -> Self {
        Self::new()
    }
}

impl PressGesture {
    pub fn new() -> Self {
        Self {
            threshold: 350.0,
            origin: None,
            began: 0.0,
            fired: f64::NEG_INFINITY,
        }
    }

    pub fn down(&mut self, point: Point, clicks: i32, time: f64) {
        self.origin = if clicks == 1 { Some(point) } else { None };
        self.began = time;
    }

    pub fn up(&mut self) {
        self.origin = None;
    }

    pub fn move_to(&mut self, point: Point) {
        if let Some(origin) = self.origin {
            if (point.x - origin.x).hypot(point.y - origin.y) > 7.0 {
                self.origin = None;
            }
        }
    }

    pub fn pressure(&mut self, value: f32, time: f64) -> Option<Point> {
        let point = self.origin?;
        if time < self.began || time - self.began >= 0.65 {
            self.origin = None;
            return None;
        }
        if !value.is_finite() || value < self.threshold || value >= 10000.0 || time - self.fired <= 0.8 {
            return None;
        }
        self.origin = None;
        self.fired = time;
        Some(point)
    }
}
