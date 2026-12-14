import AVFoundation
import CoreMedia
import CoreVideo
import UIKit

/// The touch and text surface: it hosts the `VideoView`, turns raw multitouch into F3P `TOUCH`
/// messages and doubles as a `UIKeyInput` so the system keyboard types into the phone.
///
/// Three decisions shape this file:
///
///  * **Raw touches, not gesture recognisers.** A gesture recogniser would add its own
///    disambiguation delay and would refuse a third finger; the server wants exactly what the
///    digitizer saw.
///  * **60 Hz coalescing.** `touchesMoved` fires at the display's rate, which is 120 Hz on a
///    ProMotion phone. Messages are buffered and flushed once per display-link tick, so the wire
///    rate is bounded at the encoder's frame rate no matter which device is driving.
///  * **Two coordinate spaces.** The video rect is computed from the decoded buffer size (which
///    can be macroblock-padded), but touches are expressed in the *encoder* size announced by
///    `CONFIG`. Normalising inside the rect and multiplying into the encoder size keeps the
///    mapping exact even when the two differ or a quality change resizes the stream mid-gesture.
final class MirrorSurfaceView: UIView, UIKeyInput {

    /// Sends one coalesced touch message. Called on the main thread, at most 60 times a second.
    var onTouch: ((Proto.TouchAction, [Proto.TouchPointer]) -> Void)?

    /// Sends literal text typed on the system keyboard.
    var onText: ((String) -> Void)?

    /// `UIKeyInput` has no key channel, so the two non-text keys travel through these closures;
    /// the controller wires them to `KEY ENTER` and `KEY BACKSPACE`.
    var onKeyEnter: (() -> Void)?
    var onDeleteBackward: (() -> Void)?

    /// The video layer needs a keyframe (it was flushed after a stall).
    var onNeedsKeyframe: (() -> Void)? {
        get { videoView.onNeedsKeyframe }
        set { videoView.onNeedsKeyframe = newValue }
    }

    /// Encoder output size in pixels, from `CONFIG`. The coordinate space touches are sent in.
    var encoderSize: CGSize = .zero {
        didSet {
            guard encoderSize != oldValue else { return }
            setNeedsLayout()
        }
    }

    private struct Pointer {
        let id: UInt16
        /// Encoder pixels, captured when the touch was seen, so a mid-gesture relayout cannot
        /// shift a finger that has not moved.
        var point: CGPoint
    }

    private let videoView = VideoView(frame: .zero)
    private var activeTouches: [ObjectIdentifier: Pointer] = [:]
    private var nextPointerId: UInt16 = 1
    private var pendingAction: Proto.TouchAction?
    private var displayLink: CADisplayLink?

    /// Size of the decoded buffer, used only to compute the aspect-fit rect.
    private var contentSize: CGSize = .zero
    private var videoRect: CGRect = .zero

    // MARK: - Text input traits

    // The traits are declared explicitly rather than left to the system defaults: autocorrect
    // and smart punctuation would rewrite what the user typed into the *other* phone.
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    // MARK: - Lifecycle

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    deinit {
        displayLink?.invalidate()
    }

    private func configure() {
        backgroundColor = .black
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        videoView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: trailingAnchor),
            videoView.topAnchor.constraint(equalTo: topAnchor),
            videoView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The display link retains its target; invalidating it when the view leaves the window is
        // what keeps the controller deallocatable.
        if window == nil {
            stopDisplayLink()
            cancelAllTouches()
        } else {
            startDisplayLink()
        }
    }

    // MARK: - Video

    /// Presents one decoded frame. Safe to call from any thread: the hop is inside.
    func present(_ pixelBuffer: CVPixelBuffer) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.present(pixelBuffer)
            }
            return
        }
        let size = CGSize(
            width: CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
            height: CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        )
        if size != contentSize {
            contentSize = size
            setNeedsLayout()
        }
        videoView.present(pixelBuffer)
    }

    /// Drops queued frames, e.g. when the stream is about to be rebuilt at a new resolution.
    func flushVideo() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.flushVideo() }
            return
        }
        videoView.flush()
    }

    // MARK: - Layout and coordinate mapping

    override func layoutSubviews() {
        super.layoutSubviews()
        recomputeVideoRect()
    }

    private func recomputeVideoRect() {
        // Before the first frame the surface is still connecting; the whole view is the rect so
        // that a stray early touch is not silently dropped by a zero-sized area.
        let aspect = contentSize.width > 0 && contentSize.height > 0 ? contentSize : bounds.size
        guard aspect.width > 0, aspect.height > 0, bounds.width > 0, bounds.height > 0 else {
            videoRect = bounds
            return
        }
        videoRect = AVMakeRect(aspectRatio: aspect, insideRect: bounds)
    }

    /// Maps a point in view space to encoder pixels. `clamped` decides what happens outside the
    /// video rect: a touch that *starts* there is not ours to forward (returns nil), while a
    /// finger that wanders off the edge mid-drag is pinned to the border instead of jumping.
    private func encoderPoint(for viewPoint: CGPoint, clamped: Bool) -> CGPoint? {
        guard videoRect.width > 0, videoRect.height > 0 else { return nil }
        var fx = (viewPoint.x - videoRect.minX) / videoRect.width
        var fy = (viewPoint.y - videoRect.minY) / videoRect.height
        if clamped {
            fx = min(max(fx, 0), 1)
            fy = min(max(fy, 0), 1)
        } else {
            guard fx >= 0, fx <= 1, fy >= 0, fy <= 1 else { return nil }
        }

        let space = encoderSize.width > 0 && encoderSize.height > 0 ? encoderSize : contentSize
        guard space.width > 0, space.height > 0 else { return nil }
        return CGPoint(x: fx * space.width, y: fy * space.height)
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        var added = false
        for touch in touches {
            guard let point = encoderPoint(for: touch.location(in: self), clamped: false) else {
                continue
            }
            activeTouches[ObjectIdentifier(touch)] = Pointer(id: allocatePointerId(), point: point)
            added = true
        }
        if added { record(.down) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var moved = false
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard var pointer = activeTouches[key] else { continue }
            guard let point = encoderPoint(for: touch.location(in: self), clamped: true) else {
                continue
            }
            pointer.point = point
            activeTouches[key] = pointer
            moved = true
        }
        if moved { record(.move) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        var removed = false
        for touch in touches where activeTouches.removeValue(forKey: ObjectIdentifier(touch)) != nil {
            removed = true
        }
        if removed { record(activeTouches.isEmpty ? .up : .move) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        var removed = false
        for touch in touches where activeTouches.removeValue(forKey: ObjectIdentifier(touch)) != nil {
            removed = true
        }
        if removed { record(activeTouches.isEmpty ? .up : .move) }
    }

    /// Lifts every finger on the server side, e.g. when the app is about to be suspended
    /// mid-drag. Sent immediately: there will not be another display-link tick.
    func cancelAllTouches() {
        guard !activeTouches.isEmpty else { return }
        let pointers = currentPointers()
        activeTouches.removeAll()
        pendingAction = nil
        onTouch?(.cancel, pointers)
    }

    private func allocatePointerId() -> UInt16 {
        let id = nextPointerId
        nextPointerId = nextPointerId == UInt16.max ? 1 : nextPointerId + 1
        return id
    }

    /// Keeps the strongest action seen since the last flush: a tap that both began and ended
    /// inside one tick still reaches the server as `UP` (which is harmless), and a drag never
    /// downgrades a `DOWN` that has not been sent yet.
    private func record(_ action: Proto.TouchAction) {
        guard let pending = pendingAction else {
            pendingAction = action
            return
        }
        if Self.priority(of: action) > Self.priority(of: pending) {
            pendingAction = action
        }
    }

    private static func priority(of action: Proto.TouchAction) -> Int {
        switch action {
        case .move: return 0
        case .down: return 1
        case .up: return 2
        case .cancel: return 3
        }
    }

    // MARK: - Flushing

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(flushTick))
        // Pin the rate: ProMotion phones would otherwise triple the message rate for no benefit,
        // because the encoder emits at most 60 frames per second anyway.
        link.preferredFramesPerSecond = 60
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func flushTick() {
        flush()
    }

    private func flush() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .down, .move:
            let pointers = currentPointers()
            guard !pointers.isEmpty else { return }
            onTouch?(action, pointers)
        case .up:
            // `InputRouter.kt` ignores the list on UP: the message means "all fingers are up".
            onTouch?(.up, [])
        case .cancel:
            onTouch?(.cancel, currentPointers())
        }
    }

    private func currentPointers() -> [Proto.TouchPointer] {
        activeTouches.values
            .sorted { $0.id < $1.id }
            .prefix(Proto.maxPointers)
            .map { pointer in
                Proto.TouchPointer(
                    id: pointer.id,
                    x: Proto.clampCoordinate(pointer.point.x),
                    y: Proto.clampCoordinate(pointer.point.y)
                )
            }
    }

    // MARK: - UIKeyInput

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        // A hardware Return arrives as "\n" and has no text meaning; the server's text path
        // cannot type a newline, so it becomes the ENTER key instead.
        if text == "\n" {
            onKeyEnter?()
            return
        }
        onText?(text)
    }

    /// The server's text path can only append, so a delete has to be the BACKSPACE key.
    func deleteBackward() {
        onDeleteBackward?()
    }

    override var canBecomeFirstResponder: Bool { true }
}
