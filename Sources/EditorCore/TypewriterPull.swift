import Foundation

/// Pulling the end of the text up past the bottom of the window with a
/// trackpad, toward the window's center, which turns on typewriter mode.
///
/// The end follows the fingers with the resistance of AppKit's rubber band
/// until it latches. Typewriter mode then takes it the rest of the way to
/// the center, and letting go while latched turns the mode on. Going back
/// below a lower mark unlatches it, so it doesn't flicker between the two.
public struct TypewriterPull: Sendable {
    /// How far up the end of the text has to go to reach the center.
    public let distance: Double
    /// The height of the visible text, which sets the rubber band's
    /// resistance as AppKit's does.
    public let viewport: Double
    /// How far the fingers have scrolled past the end of the text.
    public private(set) var travel: Double = 0
    public private(set) var isLatched = false

    /// The offset where the pull latches: a fixed distance, so it takes
    /// about the same pull in every window, or less when the center is
    /// close.
    public var latchesAt: Double {
        min(120, distance / 2)
    }

    /// A latched pull unlatches below this fraction of `latchesAt`.
    static let unlatchesAt = 0.8

    public init(distance: Double, viewport: Double) {
        self.distance = distance
        self.viewport = viewport
    }

    /// How far up the fingers have pulled the end of the text.
    public var offset: Double {
        Self.rubberBand(travel, viewport: viewport)
    }

    /// How far the pull is from latching, from 0 to 1.
    public var progress: Double {
        min(offset / latchesAt, 1)
    }

    /// Moves the fingers by `delta` points, up past the end when positive.
    /// Returns whether the pull latched or unlatched.
    public mutating func scroll(by delta: Double) -> Bool {
        travel = max(travel + delta, 0)
        let latched = isLatched ? offset >= latchesAt * Self.unlatchesAt : offset >= latchesAt
        defer { isLatched = latched }
        return latched != isLatched
    }

    /// The rubber band of UIScrollView and NSScrollView: the content moves
    /// 0.55 points per point at first, and ever less, and never further
    /// than the viewport.
    static func rubberBand(_ travel: Double, viewport: Double) -> Double {
        (1 - 1 / (travel * 0.55 / viewport + 1)) * viewport
    }
}

/// A critically damped spring: it moves a value to its target as fast as it
/// can without overshooting, keeping its velocity, so a moving value
/// changes course without a jump.
public struct Spring: Sendable {
    public var position: Double
    /// Points per second.
    public var velocity: Double = 0
    /// Its natural frequency, in radians per second. The higher, the faster
    /// it settles.
    public let stiffness: Double
    /// 1 settles without overshooting. Below 1 it overshoots and swings
    /// back, the more the lower.
    public let damping: Double

    /// `response` is about how long it takes to settle, in seconds.
    public init(position: Double, response: Double, damping: Double = 1) {
        self.position = position
        stiffness = 2 * Double.pi / response
        self.damping = min(damping, 1)
    }

    /// Advances the spring by `time` seconds toward `target`, which moves
    /// at `targetVelocity`. It damps the difference of the velocities, so
    /// a spring that keeps up with its target feels no force. It's the
    /// exact solution, so a long frame doesn't make it unstable.
    public mutating func step(toward target: Double, movingAt targetVelocity: Double = 0, time: Double) {
        let x = position - target
        let v = velocity - targetVelocity
        let w = stiffness
        let moved: Double
        let speed: Double
        if damping < 1 {
            let decay = exp(-damping * w * time)
            let wd = w * (1 - damping * damping).squareRoot()
            let (sine, cosine) = (sin(wd * time), cos(wd * time))
            moved = decay * (x * cosine + (v + damping * w * x) / wd * sine)
            speed = decay * (v * cosine - (w * w * x + damping * w * v) / wd * sine)
        } else {
            let decay = exp(-w * time)
            let b = v + w * x
            moved = (x + b * time) * decay
            speed = (v - w * b * time) * decay
        }
        position = target + targetVelocity * time + moved
        velocity = targetVelocity + speed
    }

    public func isSettled(at target: Double) -> Bool {
        abs(position - target) < 0.25 && abs(velocity) < 2
    }
}

/// Two springs in a row: the first moves toward the target and the second
/// follows the first. A single spring pulls hardest at the start, so it
/// changes speed at once. This one speeds up gradually, and from rest it
/// settles without overshooting.
///
/// With `ringing`, a stiff spring takes over where the value first crosses
/// the target, at the speed it has there, so it rings around the target
/// quicker than the two springs could without making the approach faster.
public struct SmoothSpring: Sendable {
    public private(set) var leader: Spring
    public private(set) var follower: Spring
    private let ringing: (response: Double, damping: Double)?
    /// The stiff spring, once the value crossed the target.
    public private(set) var ringer: Spring?

    /// Starts at `position`, moving at `velocity` points per second. With
    /// `damping` below 1 the first spring overshoots, and the second
    /// smooths its swing. `ringing` is the stiff spring's response and
    /// damping.
    public init(
        position: Double, velocity: Double, response: Double, damping: Double = 1,
        ringing: (response: Double, damping: Double)? = nil
    ) {
        self.ringing = ringing
        follower = Spring(position: position, response: response)
        follower.velocity = velocity
        // Ahead by as much as keeps the follower from speeding up or
        // slowing down in the first instant.
        leader = Spring(position: position + 2 * velocity / follower.stiffness, response: response, damping: damping)
        leader.velocity = velocity
    }

    public var position: Double { ringer?.position ?? follower.position }
    public var velocity: Double { ringer?.velocity ?? follower.velocity }

    public mutating func step(toward target: Double, time: Double) {
        if var ringer {
            ringer.step(toward: target, time: time)
            self.ringer = ringer
            return
        }
        let before = follower.position - target
        let start = leader.position
        leader.step(toward: target, time: time)
        // The follower damps its own velocity, not the difference, so it
        // doesn't overshoot. Chasing a target that moves at a steady speed
        // that way is the same as damping the difference while chasing a
        // point 2v/w behind it.
        let speed = (leader.position - start) / time
        follower.step(toward: start - 2 * speed / follower.stiffness, movingAt: speed, time: time)
        if let ringing, before * (follower.position - target) < 0 {
            var ringer = Spring(position: follower.position, response: ringing.response, damping: ringing.damping)
            ringer.velocity = follower.velocity
            self.ringer = ringer
        }
    }

    public func isSettled(at target: Double) -> Bool {
        if let ringer { return ringer.isSettled(at: target) }
        return leader.isSettled(at: target) && follower.isSettled(at: target)
    }
}
