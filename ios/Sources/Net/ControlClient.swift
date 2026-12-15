import CryptoKit
import Foundation
import Network
import os

protocol ControlClientDelegate: AnyObject {
    func controlClient(_ client: ControlClient, didChange state: ControlClient.State)
    func controlClient(_ client: ControlClient, didReceive hello: Proto.Hello)
    /// The server wants a PIN before it will accept us. Answer with `authenticate(pin:)`.
    func controlClient(_ client: ControlClient, needsPINFor hello: Proto.Hello)
    func controlClient(_ client: ControlClient, didReceive config: Proto.Config)
    func controlClient(_ client: ControlClient, didReceive stats: Proto.Stats)
    func controlClient(_ client: ControlClient, didMeasureRoundTrip milliseconds: Double)
    func controlClient(_ client: ControlClient, didReceiveClipboard text: String)
    /// `ERROR 3`: the control we just used could not be delivered. Which controls are available at
    /// all comes from `CONFIG.capabilities`, so this is only a reason to show the user.
    func controlClient(_ client: ControlClient, didReportUnavailable reason: String)
}

extension ControlClientDelegate {
    func controlClient(_ client: ControlClient, didChange state: ControlClient.State) {}
    func controlClient(_ client: ControlClient, didReceive hello: Proto.Hello) {}
    func controlClient(_ client: ControlClient, needsPINFor hello: Proto.Hello) {}
    func controlClient(_ client: ControlClient, didReceive config: Proto.Config) {}
    func controlClient(_ client: ControlClient, didReceive stats: Proto.Stats) {}
    func controlClient(_ client: ControlClient, didMeasureRoundTrip milliseconds: Double) {}
    func controlClient(_ client: ControlClient, didReceiveClipboard text: String) {}
    func controlClient(_ client: ControlClient, didReportUnavailable reason: String) {}
}

/// The TCP half of a session: `HELLO` → `AUTH` → `AUTH_RESULT` → `CONFIG`, then input and stats.
///
/// All socket state lives on a private serial queue; every delegate call is hopped to the main
/// queue, and public senders are fire-and-forget so a 60 Hz touch stream never blocks the UI.
/// `docs/PROTOCOL.md` is normative, with `ControlServer.kt` as the tie-breaker where they differ.
final class ControlClient {

    enum State: Equatable {
        case connecting
        case handshaking
        case authenticating
        /// Authenticated and streaming: `CONFIG` has arrived at least once.
        case streaming
        case failed(String)
        case closed
    }

    weak var delegate: ControlClientDelegate?

    private enum Phase {
        case idle
        case awaitingHello
        /// `HELLO` has arrived and the server wants a PIN; `AUTH` has not been sent yet.
        case awaitingAuth
        case awaitingAuthResult
        /// Authenticated; waiting for the first `CONFIG`.
        case awaitingConfig
        case streaming
        case closed
    }

    /// Fatal handshake problems. `ERROR 3` never gets here: it is a per-control failure.
    private enum SessionError: Error, CustomStringConvertible {
        case version(UInt8)
        case authentication(String)
        case server(UInt8, String)
        case protocolViolation(String)

        var description: String {
            switch self {
            case .version(let version):
                return "server speaks F3P v\(version); this app needs v\(Proto.version)"
            case .authentication(let reason):
                return reason
            case .server(let code, let detail):
                return detail.isEmpty ? "server error \(code)" : detail
            case .protocolViolation(let detail):
                return detail
            }
        }
    }

    private let target: ServerTarget
    private let identity: ClientIdentity
    private let queue = DispatchQueue(label: "com.f0n3.control")

    private var connection: NWConnection?
    private var buffer = Data()
    private var phase: Phase = .idle
    private var hello: Proto.Hello?
    private var started = false
    private var pingTimer: DispatchSourceTimer?
    private var lastPingMs: UInt64 = 0
    private var handshakeTimeout: DispatchWorkItem?

    /// A handshake that has not produced a stream by now is a dead end; the server's own
    /// socket timeout is 10 s, so this only fires when the network itself is wedged.
    private let handshakeDeadline: TimeInterval = 15

    init(target: ServerTarget, identity: ClientIdentity = ClientIdentity()) {
        self.target = target
        self.identity = identity
    }

    deinit {
        handshakeTimeout?.cancel()
        pingTimer?.cancel()
        connection?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.started else { return }
            self.started = true
            self.open()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self, self.phase != .closed else { return }
            self.phase = .closed
            self.teardown()
            self.publish(.closed)
        }
    }

    private func open() {
        guard let port = NWEndpoint.Port(rawValue: target.port) else {
            fail("invalid port \(target.port)")
            return
        }

        let tcp = NWProtocolTCP.Options()
        // Input messages are tiny and latency-critical, so Nagle has to go.
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        // The server pushes STATS once a second; a keepalive catches a phone that vanished
        // without sending a FIN (Wi-Fi drop, hotspot teardown).
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10

        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .responsiveData

        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            // Delivered on `queue` because that is the queue the connection was started on.
            self?.handle(connectionState: state)
        }
        connection.start(queue: queue)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.phase != .streaming, self.phase != .closed else { return }
            self.fail("no stream after \(Int(self.handshakeDeadline)) s")
        }
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + handshakeDeadline, execute: timeout)
    }

    private func handle(connectionState state: NWConnection.State) {
        switch state {
        case .setup:
            break
        case .waiting:
            // No route yet (wrong network, AP roaming). Network.framework retries on its own;
            // the handshake deadline decides when to give up.
            publish(.connecting)
        case .preparing:
            publish(.connecting)
        case .ready:
            phase = .awaitingHello
            publish(.handshaking)
            receive()
        case .failed(let error):
            fail("connection failed: \(error.localizedDescription)")
        case .cancelled:
            if phase != .closed { fail("connection cancelled") }
        @unknown default:
            break
        }
    }

    private func teardown() {
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        hello = nil
    }

    private func fail(_ message: String) {
        guard phase != .closed else { return }
        phase = .closed
        teardown()
        Log.net.error("control: \(message, privacy: .public)")
        publish(.failed(message))
    }

    // MARK: - Receiving

    private func receive() {
        guard let connection = connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
                guard self.drain() else { return }
            }
            if let error = error {
                self.fail("receive failed: \(error.localizedDescription)")
                return
            }
            if isComplete {
                self.fail("server closed the connection")
                return
            }
            self.receive()
        }
    }

    /// Parses as many whole messages as the buffer holds. F3P control messages carry no length
    /// prefix, so a partial message is diagnosed by `WireError.truncated` and retried once more
    /// bytes land. Returns false when the session is over.
    private func drain() -> Bool {
        while true {
            var reader = ByteReader(buffer)
            guard let id = try? reader.u8() else { return true }
            do {
                try handle(message: id, reader: &reader)
            } catch WireError.truncated {
                return true
            } catch let error as SessionError {
                fail(error.description)
                return false
            } catch {
                fail("\(error)")
                return false
            }
            buffer.removeFirst(reader.cursor)
        }
    }

    private func handle(message id: UInt8, reader: inout ByteReader) throws {
        guard let message = Proto.Message(rawValue: id) else {
            throw SessionError.protocolViolation("unexpected message 0x\(String(id, radix: 16))")
        }

        switch message {
        case .hello:
            guard phase == .awaitingHello else {
                throw SessionError.protocolViolation("HELLO outside the handshake")
            }
            let hello = try Proto.Hello(from: &reader)
            guard hello.version == Proto.version else { throw SessionError.version(hello.version) }
            self.hello = hello
            deliver { [weak self] delegate in
                guard let self = self else { return }
                delegate.controlClient(self, didReceive: hello)
            }
            if hello.pinRequired {
                phase = .awaitingAuth
                deliver { [weak self] delegate in
                    guard let self = self else { return }
                    delegate.controlClient(self, needsPINFor: hello)
                }
            } else {
                // The shipping server always requires a PIN, but the protocol allows it not to.
                // An empty PIN is then the correct key, not a mistake.
                sendAuth(pin: "", hello: hello)
            }

        case .authResult:
            let ok = try reader.u8()
            guard ok == 0x01 else {
                // Rejection is the only case that carries a reason string.
                let reason = try reader.string()
                throw SessionError.authentication(reason.isEmpty ? "wrong PIN" : reason)
            }
            guard phase == .awaitingAuthResult else {
                throw SessionError.protocolViolation("AUTH_RESULT outside the handshake")
            }
            phase = .awaitingConfig
            startPinging()

        case .config:
            let config = try Proto.Config(from: &reader)
            if phase == .awaitingConfig {
                phase = .streaming
                handshakeTimeout?.cancel()
                handshakeTimeout = nil
                publish(.streaming)
            }
            deliver { [weak self] delegate in
                guard let self = self else { return }
                delegate.controlClient(self, didReceive: config)
            }

        case .pong:
            let pong = try Proto.Pong(from: &reader)
            // A PONG for an older PING says nothing about the current network; ignore it.
            guard pong.clientTimeMs == lastPingMs else { return }
            let roundTrip = Double(Self.monotonicMs() - pong.clientTimeMs)
            deliver { [weak self] delegate in
                guard let self = self else { return }
                delegate.controlClient(self, didMeasureRoundTrip: roundTrip)
            }

        case .stats:
            let stats = try Proto.Stats(from: &reader)
            deliver { [weak self] delegate in
                guard let self = self else { return }
                delegate.controlClient(self, didReceive: stats)
            }

        case .clipboardData:
            let text = try reader.string()
            deliver { [weak self] delegate in
                guard let self = self else { return }
                delegate.controlClient(self, didReceiveClipboard: text)
            }

        case .error:
            let error = try Proto.ErrorMessage(from: &reader)
            // Unsupported is the server saying "not this control, everything else is fine".
            if error.code == Proto.ErrorCode.unsupported.rawValue {
                deliver { [weak self] delegate in
                    guard let self = self else { return }
                    delegate.controlClient(self, didReportUnavailable: error.detail)
                }
            } else {
                throw SessionError.server(error.code, error.detail)
            }

        case .auth, .touch, .scroll, .key, .text, .settings, .clipboardGet, .clipboardSet, .ping,
             .keyframe, .videoTarget, .nack, .bitrate:
            throw SessionError.protocolViolation("server sent client message 0x\(String(id, radix: 16))")
        }
    }

    // MARK: - Handshake

    /// Answers `needsPINFor:`. Safe to call from any queue; ignored unless a PIN is expected.
    func authenticate(pin: String) {
        queue.async { [weak self] in
            guard let self = self, let hello = self.hello, self.phase == .awaitingAuth else { return }
            self.sendAuth(pin: pin, hello: hello)
        }
    }

    private func sendAuth(pin: String, hello: Proto.Hello) {
        phase = .awaitingAuthResult
        publish(.authenticating)
        let proof = Self.proof(pin: pin, challenge: hello.challenge)
        let message = Proto.auth(clientName: identity.name, clientId: identity.id, proof: proof)
        send(message)
    }

    /// `HMAC_SHA256(PIN, challenge)` as 64 lowercase hex characters, exactly as
    /// `Proto.hmacSha256Hex` computes it: raw UTF-8 PIN as the key, no salt, no stretching.
    private static func proof(pin: String, challenge: Data) -> String {
        let key = SymmetricKey(data: Data(pin.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: challenge, using: key)
        return hexString(Data(code))
    }

    private static func hexString(_ data: Data) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                   "8", "9", "a", "b", "c", "d", "e", "f"]
        var characters = [Character]()
        characters.reserveCapacity(data.count * 2)
        for byte in data {
            characters.append(digits[Int(byte >> 4)])
            characters.append(digits[Int(byte & 0x0F)])
        }
        return String(characters)
    }

    // MARK: - Round-trip measurement

    private func startPinging() {
        guard pingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.phase != .closed else { return }
            let now = Self.monotonicMs()
            self.lastPingMs = now
            self.send(Proto.ping(clientTimeMs: now))
        }
        timer.resume()
        pingTimer = timer
    }

    /// Milliseconds on a clock that cannot jump when the wall clock is adjusted.
    private static func monotonicMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    // MARK: - Sending

    private func send(_ data: Data) {
        guard let connection = connection, phase != .closed else { return }
        connection.send(content: data, completion: .contentProcessed { error in
            if let error = error {
                Log.net.error("send failed: \(error.localizedDescription, privacy: .public)")
            }
        })
    }

    func sendTouch(action: Proto.TouchAction, pointers: [Proto.TouchPointer]) {
        let message = Proto.touch(action: action, pointers: pointers)
        queue.async { [weak self] in self?.send(message) }
    }

    func sendKey(_ code: Proto.KeyCode) {
        let message = Proto.key(code)
        queue.async { [weak self] in self?.send(message) }
    }

    func sendText(_ text: String) {
        let message = Proto.text(text)
        queue.async { [weak self] in self?.send(message) }
    }

    /// `SETTINGS` re-requests a quality; the server clamps and answers with a fresh `CONFIG`.
    func sendSettings(
        maxWidth: UInt16,
        maxHeight: UInt16,
        bitrateKbps: UInt32,
        maxFps: UInt8,
        codec: Proto.Codec
    ) {
        let message = Proto.settings(
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            bitrateKbps: bitrateKbps,
            maxFps: maxFps,
            codec: codec
        )
        queue.async { [weak self] in self?.send(message) }
    }

    /// `BITRATE`: the congestion controller asking the encoder to move its target rate. The phone
    /// clamps it to the session's own ceiling and applies it without restarting the encoder, so
    /// this costs no keyframe.
    func sendBitrate(kbps: UInt32) {
        let message = Proto.bitrate(kbps: kbps)
        queue.async { [weak self] in self?.send(message) }
    }

    func requestClipboard() {
        let message = Proto.clipboardGet
        queue.async { [weak self] in self?.send(message) }
    }

    func sendClipboard(_ text: String) {
        let message = Proto.clipboardSet(text)
        queue.async { [weak self] in self?.send(message) }
    }

    func requestKeyframe() {
        let message = Proto.keyframe
        queue.async { [weak self] in self?.send(message) }
    }

    /// Asks for specific fragments of one frame back. Sent on the same authenticated channel as
    /// the keyframe request: the video stream itself has no return path.
    func requestRetransmit(frameId: UInt32, indices: [UInt16]) {
        guard !indices.isEmpty else { return }
        let message = Proto.nack(frameId: frameId, indices: indices)
        queue.async { [weak self] in self?.send(message) }
    }

    /// `VIDEO_TARGET` names this device's UDP receive port so the phone can stream to it. Sent with
    /// an empty host — "the address this connection came from" — because that is the only address
    /// the server accepts from a non-loopback peer and the only one we can name without guessing.
    func nominateVideo(port: UInt16) {
        let message = Proto.videoTarget(port: port)
        queue.async { [weak self] in self?.send(message) }
    }

    // MARK: - Delegate delivery

    /// Every callback hops to the main queue. The delegate is captured strongly for exactly as
    /// long as the hop is in flight, so a controller cannot be deallocated mid-callback.
    private func deliver(_ body: @escaping (ControlClientDelegate) -> Void) {
        guard let delegate = self.delegate else { return }
        DispatchQueue.main.async {
            body(delegate)
        }
    }

    private func publish(_ state: State) {
        deliver { [weak self] delegate in
            guard let self = self else { return }
            delegate.controlClient(self, didChange: state)
        }
    }
}

// MARK: - Video signalling

/// Video has no channel of its own: an unauthenticated UDP greeting can be spoofed, so both the
/// destination nomination and every keyframe request travel down this authenticated connection.
/// `VideoReceiver` only sees this protocol, which is what keeps it unaware of the control session.
extension ControlClient: VideoSignalling {}
