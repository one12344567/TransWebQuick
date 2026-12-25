use presstrans_core::{LookupPlacement, Rect};

#[test]
fn lookup_placement_bottom_left_and_top_left_checks() {
    let screen = Rect::new(0.0, 0.0, 1440.0, 900.0);
    let verify_bottom_left = |word: Rect, screen: Rect, below: bool, full_height: bool| {
        let placement = LookupPlacement::new_bottom_left(word, screen, 10.0);
        assert_eq!(placement.below, below);
        for height in (154..=560).step_by(2) {
            let frame = placement.frame(height as f64);
            assert!(screen.inset_by(12.0, 12.0).contains_rect(frame));
            assert!(!frame.intersects(word));
            let gap = if below {
                word.min_y() - frame.max_y()
            } else {
                frame.min_y() - word.max_y()
            };
            assert!((gap - 6.0).abs() < 0.001);
        }
        let expanded = placement.frame(560.0);
        assert_eq!((expanded.height - 570.0).abs() < 0.001, full_height);
        assert!(expanded.height >= 164.0);
    };

    verify_bottom_left(Rect::new(100.0, 200.0, 40.0, 18.0), screen, false, true);
    verify_bottom_left(Rect::new(50.0, 600.0, 40.0, 18.0), screen, true, true);
    verify_bottom_left(Rect::new(100.0, 425.0, 40.0, 18.0), screen, false, false);

    let second = Rect::new(-1440.0, -250.0, 1440.0, 900.0);
    for x in [second.min_x(), second.max_x() - 36.0] {
        verify_bottom_left(Rect::new(x, second.min_y(), 36.0, 19.0), second, false, true);
        verify_bottom_left(
            Rect::new(x, second.max_y() - 19.0, 36.0, 19.0),
            second,
            true,
            true,
        );
    }

    let tall_selection = LookupPlacement::new_bottom_left(screen.inset_by(120.0, 64.0), screen, 10.0);
    assert!(screen
        .inset_by(12.0, 12.0)
        .contains_rect(tall_selection.frame(560.0)));
    assert_eq!(tall_selection.frame(154.0).height, 164.0);

    let manual = LookupPlacement::new_bottom_left(Rect::new(300.0, 200.0, 0.0, 0.0), screen, 0.0);
    assert!(manual.below);
    assert_eq!(manual.frame(560.0).height, 560.0);

    // Windows TopLeft coordinate checks (Y increases downward):
    // Word near top of screen (y=100) has ample space below -> below=true, frame.min_y() = word.max_y() + 6.
    let win_top_word = Rect::new(200.0, 100.0, 60.0, 20.0);
    let win_place_below = LookupPlacement::new_top_left(win_top_word, screen, 10.0);
    assert!(win_place_below.below);
    let win_frame = win_place_below.frame(200.0);
    assert!((win_frame.min_y() - 126.0).abs() < 0.001);
    assert!(!win_frame.intersects(win_top_word));

    // Word near bottom of screen (y=750) lacks space below -> below=false, frame.max_y() = word.min_y() - 6.
    let win_bot_word = Rect::new(200.0, 750.0, 60.0, 20.0);
    let win_place_above = LookupPlacement::new_top_left(win_bot_word, screen, 10.0);
    assert!(!win_place_above.below);
    let win_frame_above = win_place_above.frame(200.0);
    assert!((win_bot_word.min_y() - win_frame_above.max_y() - 6.0).abs() < 0.001);
    assert!(!win_frame_above.intersects(win_bot_word));
}
