use presstrans_core::StreamedAnswer;
use unicode_segmentation::UnicodeSegmentation;

#[test]
fn streamed_answer_grapheme_limits() {
    let fragments = [
        "中", "e", "\u{301}", "🇨", "🇳", "👩", "\u{200D}", "💻", "\r", "\n", "!", "",
    ];
    for limit in 0..=8 {
        let mut actual = StreamedAnswer::new(limit);
        let mut expected = String::new();
        for fragment in fragments {
            let candidate = format!("{expected}{fragment}");
            let accepted = candidate.graphemes(true).count() <= limit;
            assert_eq!(actual.append(fragment), accepted);
            if accepted {
                expected = candidate;
            }
            assert_eq!(actual.text(), expected);
        }
    }
    let mut full = StreamedAnswer::default();
    let text = "译".repeat(12_000);
    assert!(full.append(&text));
    assert!(!full.append("。"));
    assert_eq!(full.text(), text);
}
