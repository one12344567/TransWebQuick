use unicode_segmentation::UnicodeSegmentation;

/// Accumulates provider deltas while enforcing the answer limit in extended grapheme clusters.
#[derive(Debug, Clone)]
pub struct StreamedAnswer {
    text: String,
    character_limit: usize,
    character_upper_bound: usize,
}

impl Default for StreamedAnswer {
    fn default() -> Self {
        Self::new(12_000)
    }
}

impl StreamedAnswer {
    pub fn new(character_limit: usize) -> Self {
        Self {
            text: String::new(),
            character_limit,
            character_upper_bound: 0,
        }
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    /// Rejects an oversized delta without discarding the last valid answer.
    pub fn append(&mut self, delta: &str) -> bool {
        // Each new byte adds at most one character. Most fragments therefore don't require
        // a Unicode segmentation pass over the text already on screen.
        let bytes = delta.len();
        if bytes <= self.character_limit.saturating_sub(self.character_upper_bound) {
            self.text.push_str(delta);
            self.character_upper_bound += bytes;
            return true;
        }

        // Count after joining: a fragment can complete an emoji, accent or flag from the last one.
        let mut candidate = String::with_capacity(self.text.len() + delta.len());
        candidate.push_str(&self.text);
        candidate.push_str(delta);
        let count = candidate.graphemes(true).count();
        if count > self.character_limit {
            return false;
        }
        self.text = candidate;
        self.character_upper_bound = count;
        true
    }
}
