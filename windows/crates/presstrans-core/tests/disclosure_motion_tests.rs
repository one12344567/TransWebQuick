use presstrans_core::DisclosureMotion;

#[test]
fn disclosure_motion_checks() {
    let mut motion = DisclosureMotion::new(0.0);
    motion.retarget(1.0);
    let mut previous = 0.0;
    for _ in 0..120 {
        motion.advance(1.0 / 120.0);
        assert!(
            motion.value() >= previous && motion.value() <= 1.0,
            "Expansion must not bounce past its endpoint"
        );
        previous = motion.value();
    }
    assert!(motion.settled() && motion.value() == 1.0 && motion.velocity() == 0.0);

    let mut slow = DisclosureMotion::new(154.0);
    let mut fast = slow;
    slow.retarget(500.0);
    fast.retarget(500.0);
    for _ in 0..12 {
        slow.advance(1.0 / 60.0);
    }
    for _ in 0..24 {
        fast.advance(1.0 / 120.0);
    }
    assert!(
        (slow.value() - fast.value()).abs() < 0.00001,
        "Motion must not change with display refresh rate"
    );
    assert!(slow.value() > 480.0 && slow.value() < 500.0);

    let position = slow.value();
    let velocity = slow.velocity();
    slow.retarget(154.0);
    assert_eq!(slow.value(), position);
    assert_eq!(slow.velocity(), velocity);
    for _ in 0..120 {
        slow.advance(1.0 / 120.0);
    }
    assert!(slow.settled() && slow.value() == 154.0);

    fast.snap(154.0);
    assert!(fast.settled() && fast.velocity() == 0.0);
    fast.advance(f64::NAN);
    fast.advance(-1.0);
    assert_eq!(fast.value(), 154.0);
}
