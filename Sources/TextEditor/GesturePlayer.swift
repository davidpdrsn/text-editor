import AppKit
import EditorCore

/// Plays trackpad gestures into the text view for the typewriter
/// scenarios, a frame at a time at 60 frames a second. It steps typewriter
/// mode's springs as the display link would, checks that the text never
/// jumps between frames, and with `--frames <dir>` saves every frame as a
/// PNG and the last line's height on screen per frame in `positions.csv`.
@MainActor
final class GesturePlayer {
    private let scenario: Scenario
    private let textView: EditorTextView
    private let frames: URL?
    private var time: TimeInterval = 1000
    private var frame = 0
    /// Where the last line is in the window, per frame.
    private var positions: [CGFloat] = []

    private static let frameTime: TimeInterval = 1.0 / 60

    init?(scenario: Scenario, textView: EditorTextView, arguments: [String]) {
        let scenarios: [Scenario] = [
            .typewriterPull, .typewriterLatched, .typewriter, .typewriterOff, .typewriterBounce, .typewriterGesture,
        ]
        guard scenarios.contains(scenario) else { return nil }
        self.scenario = scenario
        self.textView = textView
        if let index = arguments.firstIndex(of: "--frames"), index + 1 < arguments.count {
            let directory = URL(fileURLWithPath: arguments[index + 1])
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            frames = directory
        } else {
            frames = nil
        }
        Typewriter.usesDisplayLink = false
    }

    func play() {
        let atRest = endOnScreen
        switch scenario {
        case .typewriterPull:
            // Part of the way to latching.
            pull(by: 150, release: false)
        case .typewriterBounce:
            pull(by: 150, release: true)
            settle()
            guard case .off = textView.typewriter.state, abs(endOnScreen - atRest) < 0.5 else {
                Render.fail("A pull let go early didn't spring back to where it started.")
            }
        case .typewriterLatched:
            pull(by: 350, release: false)
            settle()
            guard abs(endOnScreen - textView.visibleHeight / 2) < 0.5 else {
                Render.fail("A latched pull didn't take the last line to the center.")
            }
        case .typewriter, .typewriterOff:
            pull(by: 350, release: true)
            settle()
            guard textView.typewriter.isOn else { Render.fail("Letting go of a latched pull didn't turn typewriter mode on.") }
            Render.type("a, and the line stays in the middle of the window as I keep on typing more words after it.<CR>And a new line", into: textView)
            textView.waitForVim()
            guard let line = textView.cursorLineRect(), abs(line.midY - textView.visibleMiddle) < 1 else {
                Render.fail("Typewriter mode didn't keep the cursor's line in the middle.")
            }
            if scenario == .typewriterOff {
                // AppKit scrolls this gesture, so only typewriter mode's
                // frames count.
                checkSmoothness()
                positions = []
                // A new gesture scrolls up and ends the mode.
                send(phase: 1, dy: 0)
                for _ in 0..<5 { send(phase: 2, dy: 20) }
                send(phase: 4, dy: 0)
                guard !textView.typewriter.isOn else { Render.fail("Scrolling didn't turn typewriter mode off.") }
                positions = []
            }
        case .typewriterGesture:
            wait(frames: 10)
            pull(by: 150, release: true)
            settle()
            wait(frames: 10)
            pull(by: 350, release: false)
            wait(frames: 20)
            release()
            settle()
            wait(frames: 10)
        default:
            break
        }
        if let frames {
            let csv = positions.enumerated().map { "\($0.offset),\($0.element)" }.joined(separator: "\n")
            try? ("frame,end\n" + csv + "\n").write(to: frames.appendingPathComponent("positions.csv"), atomically: true, encoding: .utf8)
        }
        checkSmoothness()
    }

    /// The middle of the last line, from the top of the visible text.
    private var endOnScreen: CGFloat {
        (textView.lastLineRect()?.midY ?? 0) - textView.visibleRect.minY
    }

    /// A pull past the end of `distance` points of finger travel over 20
    /// frames, speeding up and slowing down as a swipe does.
    private func pull(by distance: Double, release: Bool) {
        send(phase: 1, dy: 0)
        let steps = 20
        var moved = 0.0
        for step in 1...steps {
            let fraction = Double(step) / Double(steps)
            let target = distance * fraction * fraction * (3 - 2 * fraction)
            send(phase: 2, dy: -(target - moved))
            moved = target
        }
        if release {
            self.release()
        }
    }

    private func release() {
        send(phase: 4, dy: 0)
    }

    /// Lets the spring run until the pull ends or the spring settles.
    private func settle() {
        for _ in 0..<120 {
            guard case .pulling(let pulling) = textView.typewriter.state, let spring = pulling.spring,
                !spring.isSettled(at: pulling.target) || pulling.released
            else { return }
            nextFrame()
        }
    }

    private func wait(frames count: Int) {
        for _ in 0..<count { nextFrame() }
    }

    /// A trackpad scroll event in its own frame. `phase` is CGScrollPhase's:
    /// 1 began, 2 changed, 4 ended. A positive `dy` scrolls toward the
    /// start of the text.
    private func send(phase: Int64, dy: Double) {
        if let cgEvent = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0)
        {
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cgEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            cgEvent.timestamp = CGEventTimestamp(time * 1e9)
            if let event = NSEvent(cgEvent: cgEvent) {
                textView.scrollWheel(with: event)
            }
        }
        nextFrame()
    }

    private func nextFrame() {
        textView.typewriter.advance(by: Self.frameTime)
        time += Self.frameTime
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        positions.append(endOnScreen)
        if let frames, let window = textView.window {
            textView.refresh()
            textView.display()
            let url = frames.appendingPathComponent(String(format: "frame-%04d.png", frame))
            Render.capture(window, to: url, framed: false)
        }
        frame += 1
    }

    /// The last line moves by less than 40 points a frame, and no frame
    /// moves much further than both frames beside it, which is what a jump
    /// looks like. A spring that wobbles changes speed quickly, but never
    /// in a single frame.
    private func checkSmoothness() {
        guard positions.count > 2 else { return }
        let moves = (1..<positions.count).map { positions[$0] - positions[$0 - 1] }
        let worstStep = moves.map(abs).max() ?? 0
        var worstSpike: CGFloat = 0
        for i in moves.indices {
            let before = i > 0 ? abs(moves[i - 1]) : 0
            let after = i + 1 < moves.count ? abs(moves[i + 1]) : 0
            worstSpike = max(worstSpike, abs(moves[i]) - 2 * max(before, after))
        }
        print(String(format: "frames %d, largest move %.1f pt, largest spike %.1f pt", positions.count, worstStep, worstSpike))
        guard worstStep < 40, worstSpike < 6 else {
            Render.fail("The text jumps between frames.")
        }
    }
}
