/// Exact critically damped motion: no overshoot from rest, and continuous velocity on reversal.
/// omega=24 reaches ~95% in 200 ms; the small remaining tail settles without a hard stop.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DisclosureMotion {
    value: f64,
    velocity: f64,
    target: f64,
}

impl DisclosureMotion {
    pub fn new(value: f64) -> Self {
        Self {
            value,
            velocity: 0.0,
            target: value,
        }
    }

    pub fn value(&self) -> f64 {
        self.value
    }

    pub fn velocity(&self) -> f64 {
        self.velocity
    }

    pub fn target(&self) -> f64 {
        self.target
    }

    pub fn retarget(&mut self, target: f64) {
        self.target = target;
    }

    pub fn snap(&mut self, value: f64) {
        self.value = value;
        self.target = value;
        self.velocity = 0.0;
    }

    pub fn settled(&self) -> bool {
        (self.value - self.target).abs() < 0.001 && self.velocity.abs() < 0.02
    }

    pub fn advance(&mut self, seconds: f64) {
        if !seconds.is_finite() || seconds <= 0.0 {
            return;
        }
        let omega = 24.0;
        let offset = self.value - self.target;
        let c = self.velocity + omega * offset;
        let decay = (-omega * seconds).exp();
        self.value = self.target + (offset + c * seconds) * decay;
        self.velocity = (self.velocity - omega * c * seconds) * decay;
        if self.settled() {
            self.snap(self.target);
        }
    }
}
