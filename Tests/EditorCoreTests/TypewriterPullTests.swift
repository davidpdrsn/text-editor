@testable import EditorCore
import Testing

/// Scrolls outside #expect, which can't call a mutating method.
private func scroll(_ pull: inout TypewriterPull, by delta: Double) -> Bool {
    pull.scroll(by: delta)
}

@Test func thePullHasTheRubberBandsResistance() {
    var pull = TypewriterPull(distance: 300, viewport: 700)
    _ = pull.scroll(by: 10)
    // About 0.55 points per point at first.
    #expect(abs(pull.offset - 5.46) < 0.01)
    var last = pull.offset
    var step = last
    for _ in 0..<50 {
        _ = pull.scroll(by: 10)
        // Each step moves it less than the one before.
        #expect(pull.offset - last < step)
        step = pull.offset - last
        last = pull.offset
    }
    _ = pull.scroll(by: 100_000)
    #expect(pull.offset < 700)
}

@Test func thePullLatchesAtAFixedOffset() {
    var pull = TypewriterPull(distance: 300, viewport: 700)
    #expect(pull.latchesAt == 120)
    // 120 points of offset take 120 / (1 - 120/700) / 0.55 = 263.4 points.
    #expect(!scroll(&pull, by: 263))
    #expect(!pull.isLatched)
    #expect(scroll(&pull, by: 1))
    #expect(pull.isLatched)
    #expect(pull.progress == 1)
}

@Test func aShortPullLatchesHalfWay() {
    let pull = TypewriterPull(distance: 100, viewport: 700)
    #expect(pull.latchesAt == 50)
}

@Test func aPullUnlatchesOnlyBelowTheLowerMark() {
    var pull = TypewriterPull(distance: 300, viewport: 700)
    _ = pull.scroll(by: 264)
    // Between 96 and 120 points of offset it stays latched.
    #expect(!scroll(&pull, by: -40))
    #expect(pull.isLatched)
    #expect(scroll(&pull, by: -30))
    #expect(!pull.isLatched)
    // And latches again only at 120.
    #expect(!scroll(&pull, by: 60))
    #expect(scroll(&pull, by: 20))
}

@Test func aPullDoesntGoBelowTheEnd() {
    var pull = TypewriterPull(distance: 300, viewport: 700)
    _ = pull.scroll(by: 50)
    _ = pull.scroll(by: -200)
    #expect(pull.travel == 0)
    #expect(pull.offset == 0)
}

@Test func aSpringSettlesWithoutOvershooting() {
    var spring = Spring(position: 100, response: 0.35)
    var frames = 0
    while !spring.isSettled(at: 0) {
        spring.step(toward: 0, time: 1.0 / 120)
        #expect(spring.position >= 0)
        frames += 1
    }
    // Within a quarter of a point in about one and a half times its response.
    #expect(frames > 40 && frames < 80)
}

@Test func aSpringKeepsItsVelocity() {
    var spring = Spring(position: 0, response: 0.35)
    spring.velocity = 500
    spring.step(toward: 0, time: 1.0 / 120)
    // It goes on the way it was going before it turns back.
    #expect(spring.position > 0)
    #expect(spring.velocity < 500)
}

@Test func aSpringStepsTheSameInOneLongFrameAsInTwoShortOnes() {
    var one = Spring(position: 80, response: 0.35)
    one.velocity = -200
    var two = one
    one.step(toward: 10, time: 0.02)
    two.step(toward: 10, time: 0.01)
    two.step(toward: 10, time: 0.01)
    #expect(abs(one.position - two.position) < 1e-9)
    #expect(abs(one.velocity - two.velocity) < 1e-9)
}

@Test func aSpringThatKeepsUpWithItsTargetFeelsNoForce() {
    var spring = Spring(position: 10, response: 0.35)
    spring.velocity = 300
    spring.step(toward: 10, movingAt: 300, time: 1.0 / 60)
    #expect(abs(spring.velocity - 300) < 1e-9)
    #expect(abs(spring.position - 15) < 1e-9)
}

@Test func aSmoothSpringSpeedsUpGradually() {
    var smooth = SmoothSpring(position: 0, velocity: 0, response: 0.2)
    var single = Spring(position: 0, response: 0.2)
    smooth.step(toward: 200, time: 1.0 / 60)
    single.step(toward: 200, time: 1.0 / 60)
    // The single spring is already fast after one frame.
    #expect(smooth.velocity < single.velocity / 3)
    var frames = 1
    var lastVelocity = smooth.velocity
    var largestChange = smooth.velocity
    while !smooth.isSettled(at: 200) {
        smooth.step(toward: 200, time: 1.0 / 60)
        #expect(smooth.position <= 200.25)
        largestChange = max(largestChange, abs(smooth.velocity - lastVelocity))
        lastVelocity = smooth.velocity
        frames += 1
    }
    #expect(frames < 60)
    // Less than 4 points a second per frame, per point it travels.
    #expect(largestChange / 200 < 4)
}

@Test func aSmoothSpringKeepsTheSpeedItStartsWith() {
    var smooth = SmoothSpring(position: 0, velocity: 300, response: 0.2)
    smooth.step(toward: 200, time: 1.0 / 240)
    #expect(abs(smooth.velocity - 300) < 5)
}

@Test func anUnderdampedSpringOvershootsAndSettles() {
    var spring = Spring(position: 0, response: 0.3, damping: 0.5)
    var highest = 0.0
    var frames = 0
    while !spring.isSettled(at: 100) {
        spring.step(toward: 100, time: 1.0 / 120)
        highest = max(highest, spring.position)
        frames += 1
    }
    #expect(highest > 110 && highest < 125)
    #expect(frames < 200)
}

@Test func anUnderdampedSpringStepsTheSameInOneLongFrameAsInTwoShortOnes() {
    var one = Spring(position: 80, response: 0.3, damping: 0.5)
    one.velocity = -200
    var two = one
    one.step(toward: 10, movingAt: 30, time: 0.02)
    two.step(toward: 10, movingAt: 30, time: 0.01)
    two.step(toward: 10.3, movingAt: 30, time: 0.01)
    #expect(abs(one.position - two.position) < 1e-9)
    #expect(abs(one.velocity - two.velocity) < 1e-9)
}

@Test func aRingingSpringWobblesQuicklyAroundItsTarget() {
    var spring = SmoothSpring(
        position: 0, velocity: 0, response: 0.2, damping: 0.3, ringing: (response: 0.1, damping: 0.25))
    var crossings = 0
    var side = -1.0
    var frames = 0
    while !spring.isSettled(at: 200), frames < 600 {
        spring.step(toward: 200, time: 1.0 / 120)
        let now = spring.position < 200 ? -1.0 : 1.0
        if now != side, abs(spring.position - 200) > 0.5 {
            crossings += 1
            side = now
        }
        frames += 1
    }
    #expect(crossings >= 3)
    #expect(frames < 90)
}
