import AppKit
import EditorCore

/// Typewriter mode: the line with the cursor stays at the window's center
/// while you type and move the cursor. Pulling the end of the text up to
/// the center with a trackpad turns it on, and scrolling turns it off.
///
/// While you pull, a mark at the center fades in and a mark beside the
/// last line follows it up. Once the pull latches, the last line springs
/// to the center and the two are one red mark, which stays beside the
/// cursor's line while the mode is on.
@MainActor
final class Typewriter {
    enum State {
        /// `room` is blank space below the text that typewriter mode left
        /// when it ended. It goes as it scrolls out of view, so the text
        /// doesn't jump.
        case off(room: CGFloat)
        case pulling(Pulling)
        case on
    }

    struct Pulling {
        var pull: TypewriterPull
        /// The room below the text when the pull started.
        var base: CGFloat
        /// How far up the end of the text shows, and how fast it moves.
        var shown: Double = 0
        var velocity: Double = 0
        /// Moves `shown` when it doesn't follow the fingers: once the pull
        /// latches, unlatches or ends.
        var spring: SmoothSpring?
        var followsFingers: Bool { spring == nil }
        /// The fingers let go. It goes on springing to where the pull ends.
        var released = false
        /// When the last scroll event came, to tell the fingers' speed.
        var lastEvent: TimeInterval?

        /// Where the end of the text goes: up to the center once latched,
        /// back down once let go, and with the fingers otherwise.
        var target: Double {
            pull.isLatched ? pull.distance : released ? 0 : pull.offset
        }
    }

    /// Seconds since the pull latched, while the mark swells.
    private(set) var snapAge: Double?
    /// How long the mark swells for.
    static let snapDuration = 0.35

    private(set) var state: State = .off(room: 0)
    private unowned let view: EditorTextView
    private let guide = TypewriterGuideView()
    private var displayLink: CADisplayLink?
    /// Render mode steps the springs itself, a frame at a time.
    static var usesDisplayLink = true
    /// The rest of the gesture that pulled goes nowhere else, its momentum
    /// included.
    private var ownsGesture = false
    /// The gesture scrolled the text before it pulled, so the scroll view
    /// has to hear it end.
    private var scrollViewSawGesture = false

    /// The end of the text has to be at least this far below the center
    /// to pull it there.
    private static let shortestPull: CGFloat = 40
    /// Room for a snap that swings past the middle.
    private static let swingRoom: CGFloat = 60
    /// How long each of the two springs takes to settle, in seconds. One
    /// after the other they take about half a second, about as long as
    /// AppKit's rubber band takes to come back.
    private static let response = 0.2
    /// The snap into the middle has a quicker, springier first spring, so
    /// the line reaches the middle at speed. There a stiff, loose spring
    /// takes over, so it swings past the middle and back a couple of times
    /// as it stops.
    private static let snapResponse = 0.2
    private static let snapDamping = 0.3
    private static let snapRinging = (response: 0.1, damping: 0.25)

    init(view: EditorTextView) {
        self.view = view
        guide.typewriter = self
    }

    var isOn: Bool {
        if case .on = state { true } else { false }
    }

    /// The blank space below the text.
    var room: CGFloat {
        switch state {
        case .off(let room): room
        // As much as the pull can use, all along, so the text view's
        // height doesn't change with every frame.
        case .pulling(let pulling): pulling.base + CGFloat(pulling.pull.distance) + Self.swingRoom
        // Enough for the end of the text to reach the center.
        case .on: view.visibleHeight / 2
        }
    }

    /// Puts the marks over the scroll view, which doesn't scroll them.
    func attach(to scrollView: NSScrollView) {
        if guide.superview !== scrollView {
            scrollView.addSubview(guide, positioned: .above, relativeTo: nil)
        }
        sizeGuide()
    }

    /// Covers the scroll view, which doesn't resize views of its own.
    func sizeGuide() {
        guard let scrollView = guide.superview else { return }
        guide.frame = scrollView.bounds
    }

    func turnOff() {
        guard isOn else { return }
        state = .off(room: room)
        guide.fadeOut()
    }

    /// The text scrolled. Room left below the text that is out of view goes.
    func didScroll() {
        guide.needsDisplay = true
        guard case .off(let room) = state, room > 0 else { return }
        let hidden = max(view.frame.height - view.visibleRect.maxY, 0)
        guard hidden > 0 else { return }
        state = .off(room: room - min(room, hidden))
        view.typewriterRoomChanged()
    }

    // MARK: Scrolling

    /// Handles a scroll event, or returns false to let the scroll view
    /// scroll.
    func scrollWheel(_ event: NSEvent) -> Bool {
        if event.phase == .began {
            settle()
            ownsGesture = false
            scrollViewSawGesture = false
        }
        let isMomentum = !event.momentumPhase.isEmpty
        if ownsGesture {
            guard case .pulling(var pulling) = state, !isMomentum else { return true }
            let handled = pull(&pulling, with: event)
            if case .pulling = state {
                state = .pulling(pulling)
                show(pulling)
            }
            return handled
        }
        switch state {
        case .on:
            // A new gesture, or a mouse wheel, which has no phases.
            if event.phase == .began || (event.phase.isEmpty && !isMomentum) {
                turnOff()
            }
            return false
        case .off(let room):
            guard event.hasPreciseScrollingDeltas, !isMomentum, event.phase == .began || event.phase == .changed,
                event.scrollingDeltaY < 0, view.visibleRect.minY >= view.scrollBottom - 1,
                let end = view.lastLineRect(), end.midY - view.visibleMiddle > Self.shortestPull
            else {
                if event.phase == .began || event.phase == .changed { scrollViewSawGesture = true }
                return false
            }
            var pulling = Pulling(
                pull: TypewriterPull(distance: end.midY - view.visibleMiddle, viewport: view.visibleHeight), base: room)
            state = .pulling(pulling)
            view.typewriterRoomChanged()
            ownsGesture = true
            let handled = pull(&pulling, with: event)
            if case .pulling = state {
                state = .pulling(pulling)
                show(pulling)
            }
            return handled
        case .pulling:
            return true
        }
    }

    /// Moves the pull with the fingers. Returns false when the fingers went
    /// back below the end of the text, which ends the pull and gives the
    /// rest of the gesture to the scroll view.
    private func pull(_ pulling: inout Pulling, with event: NSEvent) -> Bool {
        switch event.phase {
        case .began, .changed:
            let delta = -event.scrollingDeltaY
            if pulling.pull.travel + delta < 0, !pulling.pull.isLatched {
                end(pulling, on: false)
                ownsGesture = false
                return false
            }
            if pulling.pull.scroll(by: delta) {
                // A new spring for the new target, from where the text is and
                // how fast it moves, so the course changes without a jump.
                pulling.spring = nil
                startSpring(&pulling)
                snapAge = pulling.pull.isLatched ? 0 : nil
                if pulling.pull.isLatched {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            if pulling.followsFingers {
                // Like the scroll view, the text moves with the event, and
                // the spring keeps the fingers' speed for when it lets go.
                let target = pulling.pull.offset
                if let last = pulling.lastEvent, event.timestamp > last {
                    let speed = (target - pulling.shown) / (event.timestamp - last)
                    pulling.velocity = (pulling.velocity + speed) / 2
                }
                pulling.shown = target
            }
            pulling.lastEvent = event.timestamp
            return true
        case .ended, .cancelled:
            pulling.released = true
            startSpring(&pulling)
            if pulling.pull.isLatched {
                view.moveCursorToLastLine()
            }
            return !scrollViewSawGesture
        default:
            return true
        }
    }

    private func startSpring(_ pulling: inout Pulling) {
        if pulling.spring == nil {
            let snaps = pulling.pull.isLatched && !pulling.released
            pulling.spring = SmoothSpring(
                position: pulling.shown, velocity: pulling.velocity,
                response: snaps ? Self.snapResponse : Self.response, damping: snaps ? Self.snapDamping : 1,
                ringing: snaps ? Self.snapRinging : nil)
        }
        startDisplayLink()
    }

    private func startDisplayLink() {
        guard Self.usesDisplayLink, displayLink == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        advance(by: link.targetTimestamp - link.timestamp)
    }

    /// Moves the springs on by `time` seconds, one frame.
    func advance(by time: TimeInterval) {
        if let age = snapAge {
            snapAge = age + time < Self.snapDuration ? age + time : nil
            guide.needsDisplay = true
        }
        guard case .pulling(var pulling) = state, var spring = pulling.spring else {
            if snapAge == nil {
                displayLink?.invalidate()
                displayLink = nil
            }
            return
        }
        let target = pulling.target
        spring.step(toward: target, time: time)
        pulling.shown = spring.position
        pulling.velocity = spring.velocity
        pulling.spring = spring
        if spring.isSettled(at: target) {
            pulling.shown = target
            pulling.velocity = 0
            if pulling.released {
                return end(pulling, on: pulling.pull.isLatched)
            }
            // Caught up with the fingers after unlatching.
            if !pulling.pull.isLatched {
                pulling.spring = nil
            }
        }
        state = .pulling(pulling)
        show(pulling)
    }

    /// Scrolls the end of the text to where the pull shows it.
    private func show(_ pulling: Pulling) {
        view.typewriterScroll(belowBottom: CGFloat(pulling.pull.distance - pulling.shown) + Self.swingRoom)
        guide.needsDisplay = true
    }

    /// Ends a pull that settles while a new gesture starts.
    private func settle() {
        guard case .pulling(let pulling) = state, pulling.released else { return }
        end(pulling, on: pulling.pull.isLatched)
    }

    private func end(_ pulling: Pulling, on: Bool) {
        if !on {
            snapAge = nil
        }
        if snapAge == nil {
            displayLink?.invalidate()
            displayLink = nil
        }
        state = on ? .on : .off(room: pulling.base)
        view.typewriterRoomChanged()
        if on {
            view.centerCursorLine()
        }
        guide.needsDisplay = true
    }

    // MARK: Marks

    struct Mark {
        /// The middle of the line it marks, in the text view.
        var y: CGFloat
        var color: NSColor
    }

    var marks: [Mark] {
        switch state {
        case .off:
            return []
        case .on:
            guard let line = view.cursorLineRect() else { return [] }
            return [Mark(y: line.midY, color: Theme.cursor)]
        case .pulling(let pulling):
            guard let end = view.lastLineRect() else { return [] }
            if pulling.pull.isLatched {
                return [Mark(y: end.midY, color: Theme.cursor)]
            }
            let progress = CGFloat(min(max(pulling.shown / pulling.pull.latchesAt, 0), 1))
            return [
                Mark(y: view.visibleMiddle, color: Theme.marker.withAlphaComponent(progress)),
                Mark(y: end.midY, color: Theme.secondary.withAlphaComponent(min(progress * 3, 1))),
            ]
        }
    }

    /// Where the marks go across, in the text view: in the margin, left of
    /// the text.
    var markSpan: ClosedRange<CGFloat> {
        let textStart = view.textContainerOrigin.x + (view.textContainer?.lineFragmentPadding ?? 0)
        return (textStart - 22)...(textStart - 10)
    }
}

/// Draws typewriter mode's marks over the text, where scrolling doesn't
/// move them, so they can stay at the window's center.
@MainActor
final class TypewriterGuideView: NSView {
    weak var typewriter: Typewriter?
    /// The marks of a mode that ended, which fade out where they were.
    private var fading: [(rect: NSRect, color: NSColor)]?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private var rects: [(rect: NSRect, color: NSColor)] {
        guard let typewriter, let textView = superview.flatMap({ ($0 as? NSScrollView)?.documentView }) else { return [] }
        let span = typewriter.markSpan
        // The mark swells as the line snaps to the middle.
        let grow = typewriter.snapAge.map(Self.swell) ?? 0
        return typewriter.marks.map { mark in
            let height = 3 + 3 * grow
            let width = span.upperBound - span.lowerBound + 8 * grow
            let rect = NSRect(x: span.upperBound - width, y: mark.y - height / 2, width: width, height: height)
            return (convert(rect, from: textView), mark.color)
        }
    }

    /// How much the mark has swollen, from 0 to 1, `age` seconds after
    /// the snap: it eases out to full size and back.
    private static func swell(_ age: Double) -> CGFloat {
        let peak = 0.12
        if age < peak {
            return CGFloat(1 - pow(1 - age / peak, 3))
        }
        let t = min((age - peak) / (Typewriter.snapDuration - peak), 1)
        return CGFloat(1 - t * t * (3 - 2 * t))
    }

    func fadeOut() {
        fading = rects
        needsDisplay = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.fading = nil
                self?.alphaValue = 1
                self?.needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        for (rect, color) in fading ?? rects {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        }
    }
}
