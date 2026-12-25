fn char_display_weight(c: char) -> f64 {
    let cp = c as u32;
    if (0x2E80..=0x9FFF).contains(&cp)
        || (0x3040..=0x30FF).contains(&cp)
        || (0xAC00..=0xD7AF).contains(&cp)
    {
        1.8
    } else if matches!(
        c,
        'i' | 'l' | 't' | 'f' | 'r' | 'I' | '.' | ',' | ':' | ';' | '\'' | '!' | '|'
    ) {
        0.55
    } else if c.is_ascii_uppercase() || matches!(c, 'm' | 'w' | 'M' | 'W') {
        1.2
    } else if c.is_whitespace() {
        0.55
    } else {
        1.0
    }
}

/// Proportional fallback when the model supplies only a line quadrilateral.
/// Separators consume width but cannot capture a hit in a blank column.
pub fn pick_word_at_ratio(line: &str, ratio: f64) -> Option<(String, f64, f64)> {
    use unicode_segmentation::UnicodeSegmentation;
    if !(0.0..=1.0).contains(&ratio) {
        return None;
    }
    let total: f64 = line.chars().map(char_display_weight).sum();
    if total == 0.0 {
        return None;
    }
    let target = ratio * total;
    let mut start = 0.0;
    let mut spans = line.split_word_bounds().peekable();
    while let Some(token) = spans.next() {
        let mut end = start + token.chars().map(char_display_weight).sum::<f64>();
        if token.chars().any(char::is_alphanumeric) {
            let mut word = token.to_owned();
            while matches!(spans.peek(), Some(&"-" | &"‑" | &"‐")) {
                let Some(next) = spans.clone().nth(1) else {
                    break;
                };
                if !next.starts_with(char::is_alphanumeric) {
                    break;
                }
                for part in spans.by_ref().take(2) {
                    word.push_str(part);
                    end += part.chars().map(char_display_weight).sum::<f64>();
                }
            }
            if target >= start && (target < end || (ratio == 1.0 && spans.peek().is_none())) {
                return Some((word, start / total, (end / total).min(1.0)));
            }
        }
        start = end;
    }
    None
}

#[test]
fn mixed_scripts_and_column_gaps() {
    for (line, ratio, expected) in [
        ("take      off", 0.5, None),
        ("take      off", 0.92, Some("off")),
        ("résumé", 0.45, Some("résumé")),
        ("你好", 0.55, Some("好")),
        ("don’t", 0.8, Some("don’t")),
        ("state-of-the-art", 0.72, Some("state-of-the-art")),
        ("---", 0.2, None),
        ("word", -0.2, None),
    ] {
        assert_eq!(
            pick_word_at_ratio(line, ratio).map(|hit| hit.0).as_deref(),
            expected
        );
    }
}
