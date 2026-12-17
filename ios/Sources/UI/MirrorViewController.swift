import AVFoundation
import UIKit
import os

/// One live session: handshake, video, input and the controls drawn on top of the stream.
///
/// The controller is the only place that knows about all four pieces (`ControlClient`,
/// `VideoReceiver`, `VideoDecoder`, `MirrorSurfaceView`), which keeps each of them free of the
/// others: the receiver never talks to the decoder, the decoder never talks to the layer, and the
/// surface never talks to the socket.
final class MirrorViewController: UIViewController, ControlClientDelegate, VideoReceiverDelegate {

    /// The video codec to ask the phone for. Persisted, because the same phone is usually driven
    /// from the same device and re-picking it every session would be noise.
    private enum CodecChoice: String, CaseIterable {
        case h264
        case hevc

        var proto: Proto.Codec { self == .hevc ? .hevc : .h264 }

        var title: String {
            switch self {
            case .h264: return "H.264 — every phone"
            case .hevc: return "HEVC — ~35% less bandwidth"
            }
        }

        private static let defaultsKey = "f0n3.preferredCodec"

        static var saved: CodecChoice {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let choice = CodecChoice(rawValue: raw) else { return .h264 }
            return choice
        }

        func save() {
            UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
        }
    }

    private enum Quality: Int, CaseIterable {
        case dataSaver
        case balanced
        case sharp

        /// The server takes `max(maxWidth, maxHeight)` as the long edge, so both caps are set to
        /// the same square: rotation can then never invalidate the request.
        var longEdge: UInt16 {
            switch self {
            case .dataSaver: return 1280
            case .balanced: return 1920
            case .sharp: return 2560
            }
        }

        var bitrateKbps: UInt32 {
            switch self {
            case .dataSaver: return 1500
            case .balanced: return 4000
            case .sharp: return 8000
            }
        }

        var title: String {
            switch self {
            case .dataSaver: return "Data saver — 720p, 1.5 Mbps"
            case .balanced: return "Balanced — 1080p, 4 Mbps"
            case .sharp: return "Sharp — native, 8 Mbps"
            }
        }

        private static let defaultsKey = "f0n3.preferredQuality"

        static var saved: Quality {
            guard let raw = UserDefaults.standard.object(forKey: defaultsKey) as? Int,
                  let quality = Quality(rawValue: raw) else { return .balanced }
            return quality
        }

        func save() {
            UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
        }
    }

    /// How much of the stream telemetry to draw over the video. Tapping the readout cycles it.
    private enum StatsMode: String, CaseIterable {
        case full
        case compact
        case off

        private static let defaultsKey = "f0n3.statsMode"

        static var saved: StatsMode {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let mode = StatsMode(rawValue: raw) else { return .full }
            return mode
        }

        func save() {
            UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
        }
    }

    private let target: ServerTarget
    private let displayName: String

    // MARK: Session state

    private let decoder = VideoDecoder()
    private var control: ControlClient?
    private var receiver: VideoReceiver?
    private var hello: Proto.Hello?
    /// The last `CONFIG` the phone sent: the envelope a codec switch has to re-send inside.
    private var lastConfig: Proto.Config?
    /// What the phone is actually encoding with; nil until a `CONFIG` says.
    private var serverCodec: Proto.Codec?
    private var preferredCodec = CodecChoice.saved
    /// One shot per session: the phone answered with a different codec (no HEVC encoder), so it
    /// must not be asked again in a loop.
    private var codecRequestSent = false
    /// The congestion controller, folded once per second in `refreshStats`.
    private var bitrate = BitrateController(ceilingKbps: 4000)
    private var lastDroppedAccessUnits = 0
    private var lastRetransmitRequests = 0
    /// The PIN the user typed for the attempt in flight; promoted to `pin` once authenticated.
    private var pendingPIN: String?
    private var preferredQuality = Quality.saved
    private var statsMode = StatsMode.saved
    /// Latest telemetry, kept so the readout can be re-rendered when its mode changes.
    private var lastStatsParts: [String] = []
    private var pin: String?
    private var isSessionEnded = false
    private var serverFrameCostMs: UInt16 = 0
    private var roundTripMs: Double?

    // MARK: UI

    private let surface = MirrorSurfaceView(frame: .zero)
    private let statusLabel = UILabel()
    private let statsLabel = UILabel()
    private let connectingView = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    private let connectingSpinner = UIActivityIndicatorView(style: .large)
    private let connectingLabel = UILabel()
    private var keyButtons: [Proto.KeyCode: UIButton] = [:]
    private var keyboardButton: UIButton?
    /// What the phone last said it can deliver; nil until the first `CONFIG`.
    private var capabilities: Proto.Capabilities?
    private static let inputWarning =
        "The phone has no input path. Enable f0n3's accessibility service on it."
    private var statsTimer: Timer?
    private var statusHideWorkItem: DispatchWorkItem?
    private var lastSample: (accessUnits: Int, bytes: Int, time: TimeInterval)?

    init(target: ServerTarget, name: String) {
        self.target = target
        self.displayName = name
        super.init(nibName: nil, bundle: nil)
        title = name
    }

    required init?(coder: NSCoder) {
        fatalError("MirrorViewController is created in code")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        statsTimer?.invalidate()
        statusHideWorkItem?.cancel()
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSurface()
        configureStatsLabel()
        configureTopBar()
        configureToolbar()
        configureStatusLabel()
        configureConnectingOverlay()
        configureDecoder()
        observeAppLifecycle()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
        // A mirror that dims or locks mid-session is useless while the user is holding the phone.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The window is attached here, so a PIN alert is guaranteed to be presentable.
        _ = becomeFirstResponder()
        startSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        UIApplication.shared.isIdleTimerDisabled = false
        stopSession()
    }

    override var prefersStatusBarHidden: Bool { true }

    override var prefersHomeIndicatorAutoHidden: Bool { true }

    /// An edge swipe is how Android goes back, and iOS would otherwise eat the first one as its
    /// own system gesture. Deferring hands the swipe to the mirror; the usual second swipe from
    /// the edge still escapes, so the phone is never trapped.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    /// Hardware keys arrive here (and bubble up from the surface while the keyboard is open).
    override var canBecomeFirstResponder: Bool { true }

    // MARK: - Session

    private func startSession() {
        guard control == nil, !isSessionEnded else { return }
        showConnecting("Connecting to \(target.label)…")

        let client = ControlClient(target: target)
        client.delegate = self
        control = client
        client.start()
    }

    private func stopSession() {
        // Delegate first: `stop()` reports `.closed` asynchronously and must not loop back into
        // the UI while the view is on its way out.
        control?.delegate = nil
        control?.stop()
        control = nil

        receiver?.delegate = nil
        receiver?.stop()
        receiver = nil

        decoder.reset()
        surface.flushVideo()
        // The next session fades its picture in again rather than flashing a stale frame.
        surface.alpha = 0
        if !connectingView.isHidden { hideConnecting() }
        statsTimer?.invalidate()
        statsTimer = nil
        lastSample = nil
        roundTripMs = nil
        hello = nil
        lastConfig = nil
        serverCodec = nil
        codecRequestSent = false
        lastDroppedAccessUnits = 0
        lastRetransmitRequests = 0
        bitrate.reset()
    }

    private func endSession(message: String) {
        guard !isSessionEnded else { return }
        isSessionEnded = true
        stopSession()

        let alert = UIAlertController(title: "Session ended", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }

    private func disconnect() {
        isSessionEnded = true
        stopSession()
        navigationController?.popViewController(animated: true)
    }

    private func observeAppLifecycle() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(applicationDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc private func applicationDidEnterBackground() {
        // A LAN session cannot survive suspension, and leaving fingers down on the other phone
        // would strand them there. Release them, then drop the sockets.
        surface.cancelAllTouches()
        stopSession()
    }

    @objc private func applicationWillEnterForeground() {
        guard !isSessionEnded else { return }
        startSession()
    }

    // MARK: - Decoder wiring

    private func configureDecoder() {
        decoder.onFrame = { [weak self] pixelBuffer in
            // `MirrorSurfaceView.present` hops to the main thread itself.
            self?.surface.present(pixelBuffer)
        }
        decoder.onNeedsKeyframe = { [weak self] reason in
            Log.video.debug("keyframe needed: \(reason, privacy: .public)")
            DispatchQueue.main.async {
                self?.receiver?.requestKeyframe()
            }
        }
    }

    // MARK: - ControlClientDelegate

    func controlClient(_ client: ControlClient, didChange state: ControlClient.State) {
        switch state {
        case .connecting, .handshaking:
            showConnecting("Connecting to \(target.label)…")
        case .authenticating:
            showConnecting("Pairing…")
        case .streaming:
            hideConnecting()
            hideStatus()
            if let pin = pendingPIN { self.pin = pin }
            startReceiverIfNeeded(signalling: client)
            startStatsTimer()
        case .failed(let message):
            endSession(message: message)
        case .closed:
            break
        }
    }

    func controlClient(_ client: ControlClient, didReceive hello: Proto.Hello) {
        self.hello = hello
    }

    func controlClient(_ client: ControlClient, needsPINFor hello: Proto.Hello) {
        if let pin = pin {
            // Reconnecting after a background round trip: the same PIN is still valid, and
            // making the user retype it every time the app is resumed would be hostile.
            pendingPIN = pin
            client.authenticate(pin: pin)
            return
        }
        presentPINPrompt(serverName: hello.serverName.isEmpty ? displayName : hello.serverName)
    }

    func controlClient(_ client: ControlClient, didReceive config: Proto.Config) {
        applyCapabilities(config.capabilities)
        let size = CGSize(width: CGFloat(config.width), height: CGFloat(config.height))
        serverFrameCostMs = 0
        lastConfig = config
        // The phone's ceiling already folds in our quality preset and its own clamping; the
        // controller only ever moves inside it.
        bitrate.setCeiling(Int(config.bitrateKbps))
        let codecChanged = serverCodec != config.codec
        serverCodec = config.codec
        decoder.setCodec(config.codec)
        guard size.width > 0, size.height > 0 else { return }
        // A quality change, a rotation or a codec switch moves the stream to a new format: it has
        // to be rebuilt from a keyframe, and the touch space moves with it.
        let changed = surface.encoderSize != size
        surface.encoderSize = size
        if changed || codecChanged {
            decoder.reset()
            surface.flushVideo()
            receiver?.requestKeyframe()
            Log.video.debug("encoder is now \(Int(size.width))x\(Int(size.height))")
        }
        // HEVC is opt-in, and the request is derived from the CONFIG that just arrived rather
        // than from a quality preset: asking at connect would force our preset onto every session,
        // and a phone with no HEVC encoder answers with H.264 and must not be asked again.
        if preferredCodec.proto != config.codec,
           config.capabilities.has(Proto.Capabilities.hevc),
           !codecRequestSent {
            requestCodec(preferredCodec, config: config, client: client)
        }
    }

    func controlClient(_ client: ControlClient, didReceive stats: Proto.Stats) {
        serverFrameCostMs = stats.frameCostMs
    }

    func controlClient(_ client: ControlClient, didMeasureRoundTrip milliseconds: Double) {
        roundTripMs = milliseconds
    }

    func controlClient(_ client: ControlClient, didReceiveClipboard text: String) {
        guard !text.isEmpty else {
            showStatus("The phone's clipboard is empty", autoHide: true)
            return
        }
        UIPasteboard.general.string = text
        showStatus("Copied \(text.count) characters from the phone", autoHide: true)
    }

    func controlClient(_ client: ControlClient, didReportUnavailable reason: String) {
        showStatus(reason, autoHide: true)
    }

    // MARK: - Capabilities

    /// Greys out what the phone said it cannot do.
    ///
    /// The mask is the whole answer to "is this control usable": the server re-sends `CONFIG`
    /// when accessibility or root arrives or an injector dies, so a control comes back the same
    /// way it went away and nothing here reads the text of an error.
    private func applyCapabilities(_ capabilities: Proto.Capabilities) {
        self.capabilities = capabilities
        for (code, button) in keyButtons {
            let supported = capabilities.supports(code)
            button.isEnabled = supported
            button.alpha = supported ? 1 : 0.3
        }
        let typing = capabilities.has(Proto.Capabilities.text)
        keyboardButton?.isEnabled = typing
        keyboardButton?.alpha = typing ? 1 : 0.3
        if !typing { hideKeyboard() }

        if capabilities.has(Proto.Capabilities.touch) {
            // Clear our own warning and nothing else: a status the user just triggered is theirs.
            if statusLabel.text == Self.inputWarning { hideStatus() }
        } else {
            showStatus(Self.inputWarning, autoHide: false)
        }
    }

    // MARK: - Video receiver

    /// Started on `.streaming`, never earlier: nominating a video destination is only accepted on
    /// an authenticated connection, and the receiver's first act is to nominate.
    private func startReceiverIfNeeded(signalling client: ControlClient) {
        guard receiver == nil, let hello = hello else { return }
        let receiver = VideoReceiver(target: target, port: hello.videoPort, signalling: client)
        receiver.delegate = self
        self.receiver = receiver
        receiver.start()
    }

    func videoReceiver(_ receiver: VideoReceiver, didReceive accessUnit: Data, keyframe: Bool, config: Bool) {
        // CONFIG access units carry the SPS/PPS the decoder needs to (re)build its session, so
        // they are passed through rather than skipped; the decoder knows they are not frames.
        decoder.decode(accessUnit, keyframe: keyframe, config: config)
    }

    func videoReceiver(_ receiver: VideoReceiver, didChange state: VideoReceiver.State) {
        guard case .failed(let message) = state else { return }
        DispatchQueue.main.async { [weak self] in
            self?.showStatus("Video stopped: \(message)", autoHide: true)
        }
    }

    // MARK: - Stats

    private func startStatsTimer() {
        guard statsTimer == nil else { return }
        statsLabel.isHidden = statsMode == .off
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshStats()
        }
        statsTimer = timer
        refreshStats()
    }

    private func refreshStats() {
        guard let receiver = receiver else { return }
        let snapshot = receiver.statisticsSnapshot()
        let now = ProcessInfo.processInfo.systemUptime

        var framesPerSecond = 0.0
        var megabitsPerSecond = 0.0
        if let last = lastSample {
            let elapsed = now - last.time
            if elapsed > 0 {
                framesPerSecond = Double(snapshot.accessUnits - last.accessUnits) / elapsed
                megabitsPerSecond = Double(snapshot.bytes - last.bytes) * 8 / elapsed / 1_000_000
            }
        }
        lastSample = (snapshot.accessUnits, snapshot.bytes, now)

        // The controller judges congestion on what happened since the previous tick.
        let dropped = snapshot.droppedAccessUnits - lastDroppedAccessUnits
        let retransmits = snapshot.retransmitRequests - lastRetransmitRequests
        lastDroppedAccessUnits = snapshot.droppedAccessUnits
        lastRetransmitRequests = snapshot.retransmitRequests
        if let rate = bitrate.update(BitrateController.Sample(
            droppedAccessUnits: dropped,
            retransmitRequests: retransmits,
            serverFrameCostMs: Int(serverFrameCostMs),
            roundTripMs: roundTripMs
        )) {
            control?.sendBitrate(kbps: UInt32(rate))
        }

        // The first three entries are the compact readout: transport, frame rate, throughput.
        // Everything after them is diagnostic detail that only earns screen space when asked for.
        var parts: [String] = []
        if let transport = snapshot.transport {
            parts.append(transport.rawValue.uppercased())
        }
        parts.append(String(format: "%.0f fps", framesPerSecond))
        parts.append(String(format: "%.1f Mbps", megabitsPerSecond))
        parts.append("\(bitrate.currentKbps) kbps")
        if let roundTrip = roundTripMs {
            parts.append(String(format: "RTT %.0f ms", roundTrip))
        }
        if serverFrameCostMs > 0 {
            parts.append("send \(serverFrameCostMs) ms")
        }
        if snapshot.keyframeRequests > 0 {
            parts.append("kf \(snapshot.keyframeRequests)")
        }
        if snapshot.retransmitRequests > 0 {
            // Healed-out-of-requested: how often a NACK actually saved the frame an IDR would have cost.
            parts.append("nack \(snapshot.recoveredAccessUnits)/\(snapshot.retransmitRequests)")
        }
        lastStatsParts = parts
        renderStats()
    }

    /// Draws `lastStatsParts` according to the current mode.
    private func renderStats() {
        switch statsMode {
        case .off:
            statsLabel.isHidden = true
        case .compact:
            statsLabel.text = " " + lastStatsParts.prefix(3).joined(separator: " · ") + " "
        case .full:
            statsLabel.text = " " + lastStatsParts.joined(separator: "  ·  ") + " "
        }
        if statsMode != .off, statsTimer != nil, !lastStatsParts.isEmpty {
            statsLabel.isHidden = false
        }
    }

    // MARK: - UI construction

    private func configureSurface() {
        surface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            surface.topAnchor.constraint(equalTo: view.topAnchor),
            surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        surface.onTouch = { [weak self] action, pointers in
            self?.control?.sendTouch(action: action, pointers: pointers)
        }
        surface.onText = { [weak self] text in
            self?.control?.sendText(text)
        }
        surface.onKeyEnter = { [weak self] in
            self?.control?.sendKey(.enter)
        }
        surface.onDeleteBackward = { [weak self] in
            self?.control?.sendKey(.backspace)
        }
        surface.onNeedsKeyframe = { [weak self] in
            self?.receiver?.requestKeyframe()
        }
    }

    private func configureStatsLabel() {
        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        statsLabel.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        statsLabel.layer.cornerRadius = 6
        statsLabel.layer.masksToBounds = true
        statsLabel.text = " waiting for video … "
        statsLabel.isHidden = true
        // The full readout is longer than an iPhone's width: shrink instead of truncating.
        statsLabel.adjustsFontSizeToFitWidth = true
        statsLabel.minimumScaleFactor = 0.7
        // The readout is the only telemetry control: tapping it cycles full → compact → off.
        statsLabel.isUserInteractionEnabled = true
        statsLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapStats)))
        view.addSubview(statsLabel)

        NSLayoutConstraint.activate([
            statsLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            statsLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor,
                // Keeps the text clear of the disconnect/menu pill in the same corner.
                constant: -110
            ),
            statsLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statsLabel.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    /// Blur pill in the top-right corner: disconnect, plus a menu for everything that does not
    /// deserve permanent screen space.
    private func configureTopBar() {
        let pill = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.layer.cornerRadius = 18
        pill.layer.masksToBounds = true

        let disconnect = makeIconButton(symbol: "xmark.circle", title: "Disconnect", action: #selector(tapDisconnect))
        let menu = makeIconButton(symbol: "ellipsis", title: "More", action: #selector(tapMenu))

        let stack = UIStackView(arrangedSubviews: [disconnect, menu])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .center

        pill.contentView.addSubview(stack)
        view.addSubview(pill)

        NSLayoutConstraint.activate([
            pill.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            pill.centerYAnchor.constraint(equalTo: statsLabel.centerYAnchor),
            pill.heightAnchor.constraint(equalToConstant: 36),
            stack.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: pill.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor),
            disconnect.widthAnchor.constraint(equalToConstant: 40),
            menu.widthAnchor.constraint(equalToConstant: 40),
        ])
    }

    private func configureToolbar() {
        let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        bar.translatesAutoresizingMaskIntoConstraints = false

        // Rotation and keyboard sit between the Android navigation keys and the menu: they are
        // pressed far less often than BACK/HOME, but often enough to earn a permanent slot.
        let specs: [(Proto.KeyCode, String, String)] = [
            (.back, "chevron.left", "Back"),
            (.home, "house", "Home"),
            (.recents, "square.stack", "Recents"),
            (.notifications, "bell", "Notifications"),
            (.rotate, "rotate.right", "Rotate"),
        ]
        var buttons: [UIButton] = []
        for (code, symbol, label) in specs {
            let button = makeIconButton(
                symbol: symbol,
                title: label,
                action: #selector(tapKey(_:))
            )
            // The tag carries the key code so one action can serve every button.
            button.tag = Int(code.rawValue)
            keyButtons[code] = button
            buttons.append(button)
        }

        let keyboard = makeIconButton(symbol: "keyboard", title: "Keyboard", action: #selector(tapKeyboard))
        keyboardButton = keyboard
        buttons.append(keyboard)

        let stack = UIStackView(arrangedSubviews: buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .center

        bar.contentView.addSubview(stack)
        view.addSubview(bar)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: bar.contentView.topAnchor, constant: 6),
            stack.heightAnchor.constraint(equalToConstant: 40),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
        ])

        // A CONFIG can arrive before the bar exists (the session starts while the view is still
        // laying out), so the mask stored then has to be applied to the buttons built now.
        if let capabilities { applyCapabilities(capabilities) }
    }

    private func configureStatusLabel() {
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 15, weight: .medium)
        statusLabel.textColor = .white
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 3
        // No background: the label sits on live video, and a shadow reads better than a box.
        statusLabel.layer.shadowColor = UIColor.black.cgColor
        statusLabel.layer.shadowOpacity = 0.9
        statusLabel.layer.shadowRadius = 4
        statusLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        statusLabel.isHidden = true
        view.addSubview(statusLabel)

        // Equal leading/trailing constraints fix the width, which is what makes a multi-line
        // label wrap instead of asking for a single endless line.
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
        ])
    }

    /// Full-screen blur shown while the session is being established, so the user sees a spinner
    /// rather than a black rectangle with a line of text on it. Hidden the instant video starts.
    private func configureConnectingOverlay() {
        connectingView.translatesAutoresizingMaskIntoConstraints = false
        connectingView.isHidden = true

        connectingSpinner.translatesAutoresizingMaskIntoConstraints = false
        connectingSpinner.color = .white
        connectingSpinner.hidesWhenStopped = true

        connectingLabel.translatesAutoresizingMaskIntoConstraints = false
        connectingLabel.font = .systemFont(ofSize: 16, weight: .medium)
        connectingLabel.textColor = .white
        connectingLabel.textAlignment = .center
        connectingLabel.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [connectingSpinner, connectingLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14

        connectingView.contentView.addSubview(stack)
        view.addSubview(connectingView)
        // Warnings (no input path, clipboard result) must stay legible over the blur.
        view.bringSubviewToFront(statusLabel)

        NSLayoutConstraint.activate([
            connectingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            connectingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            connectingView.topAnchor.constraint(equalTo: view.topAnchor),
            connectingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: connectingView.contentView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: connectingView.contentView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: connectingView.contentView.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: connectingView.contentView.trailingAnchor, constant: -24),
        ])
    }

    private func showConnecting(_ message: String) {
        connectingLabel.text = message
        connectingView.isHidden = false
        connectingSpinner.startAnimating()
        hideStatus()
        surface.alpha = 0
    }

    private func hideConnecting() {
        guard !connectingView.isHidden else { return }
        connectingSpinner.stopAnimating()
        UIView.animate(withDuration: 0.2, animations: { [weak self] in
            self?.connectingView.alpha = 0
            self?.surface.alpha = 1
        }, completion: { [weak self] _ in
            self?.connectingView.isHidden = true
            self?.connectingView.alpha = 1
        })
    }

    /// Icons are the primary affordance, but every button also carries a text fallback: an
    /// unknown SF Symbol yields `nil` and would otherwise leave an invisible, un-tappable gap.
    private func makeIconButton(symbol: String, title: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        if let image = UIImage(systemName: symbol) {
            button.setImage(image, for: .normal)
        } else {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 11, weight: .medium)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
        }
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
        button.accessibilityLabel = title
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    // MARK: - Status messages

    private func showStatus(_ message: String, autoHide: Bool) {
        statusHideWorkItem?.cancel()
        statusHideWorkItem = nil
        statusLabel.text = message
        statusLabel.isHidden = false
        guard autoHide else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.hideStatus()
        }
        statusHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func hideStatus() {
        statusHideWorkItem?.cancel()
        statusHideWorkItem = nil
        statusLabel.isHidden = true
    }

    // MARK: - PIN prompt

    private func presentPINPrompt(serverName: String) {
        let alert = UIAlertController(
            title: "Enter PIN",
            message: "\(serverName) is showing a 6-digit PIN. Type it here to start mirroring.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "000000"
            field.keyboardType = .numberPad
            field.textAlignment = .center
            // Lets iOS offer the code from an SMS if the phone also sent one.
            field.textContentType = .oneTimeCode
            field.font = UIFont.monospacedDigitSystemFont(ofSize: 22, weight: .medium)
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.isSessionEnded = true
            self?.navigationController?.popViewController(animated: true)
        })
        alert.addAction(UIAlertAction(title: "Connect", style: .default) { [weak self, weak alert] _ in
            let entered = alert?.textFields?.first?.text ?? ""
            self?.pendingPIN = entered
            self?.control?.authenticate(pin: entered)
        })
        present(alert, animated: true)
    }

    // MARK: - Actions

    @objc private func tapKey(_ sender: UIButton) {
        guard let code = Proto.KeyCode(rawValue: UInt8(truncatingIfNeeded: sender.tag)) else { return }
        // A remote button only feels like a button if it clicks.
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        control?.sendKey(code)
        // Navigating away from a text field on the phone should not leave our keyboard up over
        // a mirrored screen the user is no longer typing into.
        hideKeyboard()
    }

    @objc private func tapKeyboard() {
        if surface.isFirstResponder {
            hideKeyboard()
        } else {
            _ = surface.becomeFirstResponder()
        }
    }

    private func hideKeyboard() {
        guard surface.isFirstResponder else { return }
        _ = surface.resignFirstResponder()
        // Hardware keys only reach us while this controller is the first responder.
        _ = becomeFirstResponder()
    }

    @objc private func tapDisconnect() {
        disconnect()
    }

    @objc private func tapStats() {
        let modes = StatsMode.allCases
        let index = modes.firstIndex(of: statsMode) ?? 0
        statsMode = modes[(index + 1) % modes.count]
        statsMode.save()
        renderStats()
        // Not a touch on the phone, but a tap on the readout is still feedback-worthy.
        UISelectionFeedbackGenerator().selectionChanged()
    }

    @objc private func tapMenu(_ sender: UIButton) {
        let sheet = UIAlertController(title: displayName, message: target.label, preferredStyle: .actionSheet)
        for quality in Quality.allCases {
            let mark = quality == preferredQuality ? " ✓" : ""
            sheet.addAction(UIAlertAction(title: "Quality: \(quality.title)\(mark)", style: .default) { [weak self] _ in
                self?.applyQuality(quality)
            })
        }
        for codec in CodecChoice.allCases {
            let mark = codec == preferredCodec ? " ✓" : ""
            sheet.addAction(UIAlertAction(title: "Codec: \(codec.title)\(mark)", style: .default) { [weak self] _ in
                self?.applyCodec(codec)
            })
        }
        sheet.addAction(UIAlertAction(title: "Clipboard: pull from phone", style: .default) { [weak self] _ in
            self?.control?.requestClipboard()
        })
        sheet.addAction(UIAlertAction(title: "Clipboard: send my clipboard", style: .default) { [weak self] _ in
            let text = UIPasteboard.general.string ?? ""
            guard !text.isEmpty else {
                self?.showStatus("My clipboard is empty", autoHide: true)
                return
            }
            self?.control?.sendClipboard(text)
            self?.showStatus("Sent \(text.count) characters to the phone", autoHide: true)
        })
        // Volume and wake live on the phone, not on the iOS volume rocker, so they live here.
        for code in [Proto.KeyCode.volumeUp, .volumeDown, .wake] {
            let action = UIAlertAction(title: Self.label(for: code), style: .default) { [weak self] _ in
                self?.control?.sendKey(code)
            }
            action.isEnabled = capabilities?.supports(code) ?? true
            sheet.addAction(action)
        }
        let immersive = UIAlertAction(title: "Toggle immersive mode", style: .default) { [weak self] _ in
            self?.control?.sendKey(.immersive)
        }
        // Availability is declared, not discovered: before the first CONFIG we assume it works.
        immersive.isEnabled = capabilities?.supports(.immersive) ?? true
        sheet.addAction(immersive)
        sheet.addAction(UIAlertAction(title: "Hide keyboard", style: .default) { [weak self] _ in
            self?.hideKeyboard()
        })
        sheet.addAction(UIAlertAction(title: "Disconnect", style: .destructive) { [weak self] _ in
            self?.disconnect()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        // An action sheet without an anchor is a crash on iPad.
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sender
            popover.sourceRect = sender.bounds
        }
        present(sheet, animated: true)
    }

    private func applyQuality(_ quality: Quality) {
        preferredQuality = quality
        quality.save()
        control?.sendSettings(
            maxWidth: quality.longEdge,
            maxHeight: quality.longEdge,
            bitrateKbps: quality.bitrateKbps,
            maxFps: 60,
            codec: preferredCodec.proto
        )
        // That SETTINGS carried our codec preference too, so the auto-request in `didReceive
        // config:` must not fire a second time when the phone answers with H.264.
        codecRequestSent = true
        showStatus("Requested \(quality.title)", autoHide: true)
    }

    private func applyCodec(_ choice: CodecChoice) {
        guard choice != preferredCodec else { return }
        preferredCodec = choice
        choice.save()
        codecRequestSent = false
        guard let config = lastConfig, let client = control else {
            showStatus("Codec \(choice == .hevc ? "HEVC" : "H.264") — applied when the session connects", autoHide: true)
            return
        }
        guard choice == .h264 || config.capabilities.has(Proto.Capabilities.hevc) else {
            showStatus("This phone has no HEVC encoder", autoHide: true)
            return
        }
        requestCodec(choice, config: config, client: client)
        showStatus("Requested \(choice == .hevc ? "HEVC" : "H.264")", autoHide: true)
    }

    /// Re-sends `SETTINGS` for a codec, keeping the rest of the session's envelope: the long edge
    /// the phone is already running at as both caps, plus its bitrate ceiling and frame rate.
    private func requestCodec(_ choice: CodecChoice, config: Proto.Config, client: ControlClient) {
        codecRequestSent = true
        let edge = max(config.width, config.height)
        client.sendSettings(
            maxWidth: edge,
            maxHeight: edge,
            bitrateKbps: config.bitrateKbps,
            maxFps: config.maxFps == 0 ? 60 : config.maxFps,
            codec: choice.proto
        )
    }

    // MARK: - Hardware keys

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key, let code = Self.keyCode(for: key.keyCode) else { continue }
            control?.sendKey(code)
            handled = true
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    private static func keyCode(for usage: UIKeyboardHIDUsage) -> Proto.KeyCode? {
        switch usage {
        case .keyboardEscape: return .back
        case .keyboardTab: return .immersive
        case .keyboardReturnOrEnter, .keypadEnter: return .enter
        case .keyboardDeleteOrBackspace: return .backspace
        default: return nil
        }
    }

    private static func label(for code: Proto.KeyCode) -> String {
        switch code {
        case .back: return "Back"
        case .home: return "Home"
        case .recents: return "Recents"
        case .notifications: return "Notifications"
        case .enter: return "Enter"
        case .backspace: return "Backspace"
        case .volumeUp: return "Volume up"
        case .volumeDown: return "Volume down"
        case .wake: return "Wake"
        case .sleep: return "Sleep"
        case .rotate: return "Rotate"
        case .immersive: return "Immersive mode"
        }
    }
}
