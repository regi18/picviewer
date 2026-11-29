import AppKit

/// Follows a sideways two-finger swipe on the trackpad, so the picture can be dragged along with the fingers and
/// flipped to the previous or next file, like Photos. Vertical scrolls and mouse wheels are left to the view, and so
/// is the momentum after the fingers lift.
@MainActor
final class SwipeTracker {
    /// Asked once the gesture is clearly sideways: may it become a swipe? The argument is true when the fingers
    /// are moving right. A zoomed-in picture says no, so the fingers pan it instead.
    var canStart: (_ fingersRight: Bool) -> Bool = { _ in true }
    /// Whether the first few events, before the gesture is clearly sideways or not, should be held back from the
    /// view. True when the view has nothing to scroll anyway.
    var holdsUndecided: () -> Bool = { true }
    /// How far the fingers have moved sideways since the gesture began, in points; positive is to the right.
    var onChange: ((CGFloat) -> Void)?
    /// The fingers lifted, moving at this speed in points per second (positive is to the right), or the swipe was
    /// called off (nil), say by a pinch.
    var onEnd: ((CGFloat?) -> Void)?

    private enum State { case idle, undecided, swiping, ignoring, finished }
    private var state = State.idle
    private var dx: CGFloat = 0
    private var dy: CGFloat = 0
    private var velocity: CGFloat = 0
    private var lastTime: TimeInterval = 0
    private var passedEarlyEvents = false
    private static let decideAfter: CGFloat = 6

    var isSwiping: Bool { state == .swiping }

    /// Returns true when the event belongs to a swipe, so the view must not scroll with it.
    func handle(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        if !event.momentumPhase.isEmpty { return state == .finished }

        let phase = event.phase
        if phase.contains(.mayBegin) || phase.contains(.began) {
            state = .undecided
            dx = 0; dy = 0; velocity = 0
            lastTime = event.timestamp
            passedEarlyEvents = false
        }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            guard state == .swiping else { return false }
            state = .finished
            onEnd?(phase.contains(.cancelled) ? nil : velocity)
            // A view that saw the start of the gesture should see its end, so it settles back.
            return !passedEarlyEvents
        }
        guard phase.contains(.began) || phase.contains(.changed) else { return state == .swiping || state == .finished }

        // With natural scrolling the deltas follow the fingers; without it they are reversed.
        let fingersX = event.scrollingDeltaX * (event.isDirectionInvertedFromDevice ? 1 : -1)
        dx += fingersX
        dy += event.scrollingDeltaY

        switch state {
        case .undecided:
            guard abs(dx) + abs(dy) > Self.decideAfter else {
                let hold = holdsUndecided()
                if !hold { passedEarlyEvents = true }
                return hold
            }
            guard abs(dx) > abs(dy), canStart(dx > 0) else {
                state = .ignoring
                return false
            }
            state = .swiping
        case .swiping:
            break
        case .idle, .ignoring, .finished:
            return false
        }

        let elapsed = event.timestamp - lastTime
        if elapsed > 0 { velocity = 0.6 * velocity + 0.4 * fingersX / CGFloat(elapsed) }
        lastTime = event.timestamp
        onChange?(dx)
        return true
    }

    /// Calls off a swipe under way, so the picture springs back. The rest of the gesture is ignored.
    func cancel() {
        guard state == .swiping else { return }
        state = .finished
        onEnd?(nil)
    }

    /// Sends the swipe to the model, which moves the picture and its neighbours and flips to the next file.
    func connect(to model: ViewerModel, in view: NSView) {
        onChange = { [weak model] distance in model?.swipeChanged(distance) }
        onEnd = { [weak model, weak view] velocity in model?.swipeEnded(velocity: velocity, width: view?.bounds.width ?? 0) }
    }
}
