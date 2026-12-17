import Foundation
import Network
import os

/// What a video transport needs from the control channel: "stream here" and "give me an IDR".
///
/// Kept as a protocol instead of two closures so the receiver cannot accidentally reach the rest
/// of `ControlClient`, and so a test can stand in for it.
protocol VideoSignalling: AnyObject {
    /// Asks the phone to stream to this device's UDP `port`, on the address the control connection
    /// came from. The client never names its own address: a client behind NAT cannot know which
    /// of its addresses the phone can reach, and the server only accepts the peer anyway.
    func nominateVideo(port: UInt16)
    /// Asks for an IDR. Needed after loss, after a transport switch and after a rotation.
    func requestKeyframe()
    /// Asks for specific fragments of one frame back, by index. Loss recovery that costs one LAN
    /// round trip instead of a keyframe.
    func requestRetransmit(frameId: UInt32, indices: [UInt16])
}

protocol VideoReceiverDelegate: AnyObject {
    /// One complete access unit, still Annex-B framed. Delivered on the receiver's own queue —
    /// the decoder has its own serial queue and must not be bounced through the main queue.
    func videoReceiver(_ receiver: VideoReceiver, didReceive accessUnit: Data, keyframe: Bool, config: Bool)
    func videoReceiver(_ receiver: VideoReceiver, didChange state: VideoReceiver.State)
}

extension VideoReceiverDelegate {
    func videoReceiver(_ receiver: VideoReceiver, didReceive accessUnit: Data, keyframe: Bool, config: Bool) {}
    func videoReceiver(_ receiver: VideoReceiver, didChange state: VideoReceiver.State) {}
}

/// The video half of a session: H.264 or HEVC access units, reassembled from ≤1200-byte
/// fragments.
///
/// The framing is identical on every transport, so there is exactly one reassembler and one
/// parser; only the transport differs, and the transport is chosen by the target rather than by
/// the user:
///
///  * **UDP first** — a mirror over the LAN is latency-critical and TCP head-of-line blocking
///    turns one lost packet into a visible stall of a whole retransmit timer. The port is
///    announced with `VIDEO_TARGET` on the authenticated control channel; no datagram is ever
///    sent from this side.
///  * **TCP after 1.5 s of silence** — USB (where the phone has no route back to the host), and
///    networks that drop UDP. The receiver connects to the same port and the phone pushes frames
///    down the accepted socket.
///  * **The relay** — a WebSocket to `/f3p/<key>/video` behind an HTTPS tunnel. There is no UDP
///    to try (the phone only accepts datagrams from the address of its control peer, and that is
///    the relay) and no `VIDEO_TARGET` to send, so the stream starts on this transport at once.
///
/// A frame is never waited on. An incomplete frame is dropped the moment `frameId` advances and a
/// keyframe is requested, because a late frame is worthless to a live mirror.
final class VideoReceiver {

    enum Transport: String {
        case udp
        case tcp
        case relay
    }

    enum State: Equatable {
        /// Waiting for the first fragment on the transport in use.
        case connecting
        case ready
        case failed(String)
        case stopped
    }

    struct Statistics: Equatable {
        /// Nil until a transport has been chosen — i.e. before `start()`.
        var transport: Transport?
        var accessUnits = 0
        var bytes = 0
        var droppedAccessUnits = 0
        var keyframeRequests = 0
        var retransmitRequests = 0
        /// Frames that arrived incomplete, were NACKed, and still made it to the decoder.
        var recoveredAccessUnits = 0
    }

    weak var delegate: VideoReceiverDelegate?

    /// Weak: the control client owns the session, the session owns the receiver.
    private weak var signalling: VideoSignalling?

    private let target: ServerTarget
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.f0n3.video")

    private var started = false
    private var state: State = .stopped

    private var datagrams: DatagramReceiver?
    private var stream: ByteLink?
    private var streamBytes = ByteQueue()
    private var escalation: DispatchWorkItem?

    /// True once any fragment has arrived on the current transport; a switch only happens while
    /// this is still false.
    private var receiving = false

    // Reassembly: the frame being filled, and one frame stalled for a retransmit.
    private var pending: PartialFrame?
    private var stalled: PartialFrame?
    private var stallTimer: DispatchWorkItem?
    private var lastEmittedFrameId: UInt32?

    /// One frame's fragments while it is being reassembled.
    private struct PartialFrame {
        let frameId: UInt32
        let fragCount: Int
        var fragments: [Data?]
        var received = 0
        var flags: VideoDatagram.Flags = []
        var bytes = 0

        init(fragment: VideoDatagram) {
            frameId = fragment.header.frameId
            fragCount = fragment.header.fragCount
            fragments = [Data?](repeating: nil, count: fragment.header.fragCount)
        }

        var isComplete: Bool { received == fragCount }

        /// Indexes not yet received, for a NACK.
        var missing: [UInt16] {
            fragments.enumerated().compactMap { $0.element == nil ? UInt16($0.offset) : nil }
        }

        /// False for a duplicate, an out-of-range index, or a contradicting fragment count.
        mutating func insert(_ fragment: VideoDatagram) -> Bool {
            let index = fragment.header.fragIndex
            guard fragment.header.fragCount == fragCount,
                  index < fragCount,
                  fragments[index] == nil else { return false }
            fragments[index] = fragment.payload
            received += 1
            bytes += fragment.payload.count
            flags.formUnion(fragment.header.flags)
            return true
        }

        func assemble() -> Data {
            var data = Data()
            data.reserveCapacity(bytes)
            for slice in fragments {
                if let slice = slice { data.append(slice) }
            }
            return data
        }
    }

    private var statistics = Statistics()
    private var lastKeyframeRequestNanos: UInt64 = 0

    /// How long UDP may stay silent before the stream is moved to TCP.
    private let escalationDelay: TimeInterval

    /// At most one keyframe request per 200 ms: a burst of loss produces one request, not fifty.
    private let keyframeRequestInterval: UInt64 = 200_000_000

    /// How long an incomplete frame is held while its missing fragments are being resent. One LAN
    /// round trip is under 2 ms; 12 ms covers a Wi-Fi link doing one retry and still gives the
    /// frame a chance to be shown in the same refresh interval it was encoded for.
    private let nackGrace: TimeInterval

    /// Mirrors ControlServer.MAX_NACK_INDICES: a count above it is a protocol error on the phone
    /// and would cost the whole control session, so an over-sized miss list is dropped instead.
    private let maxNackIndices = 256

    /// `port` is the phone's video port from `HELLO`; a relay target ignores it, because the
    /// relay already knows which local port to open.
    init(target: ServerTarget, port: UInt16, signalling: VideoSignalling, escalationDelay: TimeInterval = 1.5,
         nackGrace: TimeInterval = 0.012) {
        self.target = target
        self.port = port
        self.signalling = signalling
        self.escalationDelay = escalationDelay
        self.nackGrace = nackGrace
    }

    deinit {
        escalation?.cancel()
        stallTimer?.cancel()
        datagrams?.stop()
        stream?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.started else { return }
            self.started = true
            if self.target.isRelay {
                // No UDP on this path, and nothing to nominate: open the tunnel route straight
                // away instead of waiting out the 1.5 s escalation.
                self.openStream()
            } else {
                self.openDatagrams()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.started = false
            self.escalation?.cancel()
            self.escalation = nil
            self.datagrams?.stop()
            self.datagrams = nil
            self.stream?.delegate = nil
            self.stream?.cancel()
            self.stream = nil
            self.streamBytes.removeAll()
            self.clearReassembly()
            self.update(state: .stopped)
        }
    }

    // MARK: - Transports

    private func openDatagrams() {
        guard let socket = DatagramReceiver(queue: queue) else {
            // No UDP socket at all: go straight to the transport that needs no announcement.
            openStream()
            return
        }
        socket.onDatagram = { [weak self] data in self?.handle(datagram: data) }
        datagrams = socket
        statistics.transport = .udp
        update(state: .connecting)
        signalling?.nominateVideo(port: socket.port)
        Log.video.info("udp video listening on \(socket.port)")

        let item = DispatchWorkItem { [weak self] in self?.escalate() }
        escalation = item
        queue.asyncAfter(deadline: .now() + escalationDelay, execute: item)
    }

    /// UDP produced nothing: move to TCP. A phone that can stream UDP would already have sent a
    /// fragment by now, and one that cannot never will.
    private func escalate() {
        escalation = nil
        guard started, !receiving, stream == nil else { return }
        Log.video.info("no video over udp after \(self.escalationDelay) s; falling back to tcp")
        datagrams?.stop()
        datagrams = nil
        openStream()
    }

    private func openStream() {
        let relay = target.isRelay
        guard let link = target.makeLink(
            route: .video,
            port: port,
            queue: queue,
            serviceClass: .interactiveVideo,
            connectionTimeout: 5,
            keepalive: false,
            maxReceiveLength: 64 * 1024
        ) else {
            fail("invalid video port \(port)")
            return
        }
        stream = link
        link.delegate = self
        statistics.transport = relay ? .relay : .tcp
        update(state: .connecting)
        link.start()
    }

    private func fail(_ message: String) {
        guard state != .stopped else { return }
        escalation?.cancel()
        escalation = nil
        datagrams?.stop()
        datagrams = nil
        stream?.delegate = nil
        stream?.cancel()
        stream = nil
        Log.video.error("\(message, privacy: .public)")
        update(state: .failed(message))
    }

    private func update(state newState: State) {
        state = newState
        deliver { [weak self] delegate in
            guard let self = self else { return }
            delegate.videoReceiver(self, didChange: newState)
        }
    }

    // MARK: - Receiving

    private func handle(datagram: Data) {
        // Foreign datagrams (another app's broadcast, a scan) are dropped silently: anything with
        // a wrong magic or an impossible length is simply not ours.
        guard let fragment = VideoDatagram(datagram: datagram) else { return }
        handle(fragment: fragment)
    }

    /// Cuts fragments out of a byte stream. TCP has no message boundaries, so the buffer is parsed
    /// header-by-header and keeps whatever is left of a partially arrived fragment.
    private func handle(bytes: Data) {
        streamBytes.append(bytes)
        while streamBytes.count >= VideoDatagram.headerBytes {
            guard let header = VideoDatagram.Header(bytes: streamBytes.peek(VideoDatagram.headerBytes)) else {
                // Nothing downstream can resynchronise a stream that has lost framing.
                fail("the video stream lost framing")
                return
            }
            let total = VideoDatagram.headerBytes + header.payloadLength
            guard streamBytes.count >= total else { return }
            streamBytes.consume(VideoDatagram.headerBytes)
            handle(fragment: VideoDatagram(header: header, payload: streamBytes.take(header.payloadLength)))
        }
    }

    private func handle(fragment: VideoDatagram) {
        receiving = true
        statistics.bytes += fragment.wireBytes

        if fragment.header.flags.contains(.aborted) {
            statistics.droppedAccessUnits += 1
            clearReassembly()
            requestKeyframe(reason: "frame aborted")
            return
        }

        // A fragment for the frame already stalled on a retransmit repairs the past; it does not
        // start the future, even though the stream has moved on to a later frame id.
        if var waiting = stalled, waiting.frameId == fragment.header.frameId {
            if waiting.insert(fragment) {
                if waiting.isComplete {
                    stallTimer?.cancel()
                    stallTimer = nil
                    stalled = nil
                    // A repair that lands after a later frame was already shown is stale: the
                    // decoder has moved past it. Count it as lost instead of feeding it late.
                    if let last = lastEmittedFrameId, waiting.frameId < last {
                        statistics.droppedAccessUnits += 1
                    } else {
                        statistics.recoveredAccessUnits += 1
                        emit(waiting)
                    }
                } else {
                    stalled = waiting
                }
            }
            return
        }

        if let current = pending, current.frameId != fragment.header.frameId {
            pending = nil
            stall(current)
        }

        if pending == nil {
            if let last = lastEmittedFrameId, fragment.header.frameId != last &+ 1 {
                // A gap means the sender's fragments were lost; only a keyframe can repair it.
                requestKeyframe(reason: "frame gap after \(last)")
            }
            pending = PartialFrame(fragment: fragment)
        }

        guard var current = pending, current.insert(fragment) else { return }
        pending = current
        if current.isComplete {
            pending = nil
            emit(current)
        }
    }

    /// Holds an incomplete frame for [nackGrace] and asks for exactly its missing fragments.
    /// A live mirror only has room for one such frame: a second one means the first is already
    /// older than the refresh interval it was encoded for, so it is dropped instead.
    private func stall(_ frame: PartialFrame) {
        if let previous = stalled {
            statistics.droppedAccessUnits += 1
            Log.video.debug("dropping stalled frame \(previous.frameId, privacy: .public)")
        }
        stallTimer?.cancel()
        stallTimer = nil
        stalled = nil

        let missing = frame.missing
        guard !missing.isEmpty, missing.count <= maxNackIndices else {
            statistics.droppedAccessUnits += 1
            requestKeyframe(reason: "incomplete frame \(frame.frameId)")
            return
        }

        stalled = frame
        statistics.retransmitRequests += 1
        signalling?.requestRetransmit(frameId: frame.frameId, indices: missing)

        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.stalled?.frameId == frame.frameId else { return }
            self.stalled = nil
            self.stallTimer = nil
            self.statistics.droppedAccessUnits += 1
            self.requestKeyframe(reason: "frame \(frame.frameId) was not repaired")
        }
        stallTimer = item
        queue.asyncAfter(deadline: .now() + nackGrace, execute: item)
    }

    private func emit(_ frame: PartialFrame) {
        let keyframe = frame.flags.contains(.keyframe)
        let config = frame.flags.contains(.config)
        let accessUnit = frame.assemble()

        // A repaired frame can be emitted after the frame that followed it, so the watermark
        // only ever moves forward; gap detection must not fire on out-of-order repair.
        if let last = lastEmittedFrameId {
            if frame.frameId > last { lastEmittedFrameId = frame.frameId }
        } else {
            lastEmittedFrameId = frame.frameId
        }
        statistics.accessUnits += 1

        guard !accessUnit.isEmpty else { return }
        deliver { [weak self] delegate in
            guard let self = self else { return }
            delegate.videoReceiver(self, didReceive: accessUnit, keyframe: keyframe, config: config)
        }
    }

    private func clearReassembly() {
        stallTimer?.cancel()
        stallTimer = nil
        pending = nil
        stalled = nil
    }

    // MARK: - Feedback

    /// Asks the server for an IDR. Throttled, because loss arrives in bursts.
    func requestKeyframe(reason: String = "decoder") {
        queue.async { [weak self] in
            self?.requestKeyframe(force: false, reason: reason)
        }
    }

    private func requestKeyframe(force: Bool, reason: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        if !force, now &- lastKeyframeRequestNanos < keyframeRequestInterval { return }
        lastKeyframeRequestNanos = now
        statistics.keyframeRequests += 1
        Log.video.debug("keyframe needed (\(reason, privacy: .public))")
        signalling?.requestKeyframe()
    }

    // MARK: - Introspection

    /// Snapshot for the stats overlay. Called from the main queue; the receiver's queue never
    /// waits on the main queue, so this cannot deadlock.
    func statisticsSnapshot() -> Statistics {
        queue.sync { statistics }
    }

    private func deliver(_ body: @escaping (VideoReceiverDelegate) -> Void) {
        guard let delegate = self.delegate else { return }
        body(delegate)
    }
}

// MARK: - Byte link

/// The link reports on `queue`, the same serial queue the reassembler lives on.
extension VideoReceiver: ByteLinkDelegate {

    func link(_ link: ByteLink, didChange state: LinkState) {
        switch state {
        case .connecting:
            update(state: .connecting)
        case .ready:
            update(state: .ready)
            // The phone also forces an IDR the moment a sink attaches; this is the belt to that
            // brace, and it covers a reconnect where the sink never went away.
            requestKeyframe(force: true, reason: "stream attached")
        case .closed:
            fail("the phone closed the video stream")
        case .failed(let reason):
            fail("video stream failed: \(reason)")
        }
    }

    func link(_ link: ByteLink, didReceive data: Data) {
        handle(bytes: data)
    }
}

// MARK: - Stream buffering

/// Append-and-consume byte buffer for the TCP video stream.
///
/// A cursor rather than `removeFirst()` per fragment: the stream delivers tens of fragments per
/// frame, and shifting the whole buffer for each of them would be the most expensive thing in the
/// receive path. The buffer is compacted only when the consumed prefix is worth reclaiming.
private struct ByteQueue {

    private var storage = Data()
    private var cursor = 0

    private static let compactionThreshold = 64 * 1024

    var count: Int { storage.count - cursor }

    mutating func append(_ data: Data) {
        storage.append(data)
    }

    /// The next `count` bytes without consuming them. The result is a slice, so it shares storage
    /// with the buffer and must not outlive the next mutation.
    func peek(_ count: Int) -> Data {
        let start = storage.startIndex + cursor
        return storage[start ..< start + count]
    }

    mutating func consume(_ count: Int) {
        cursor += count
        if cursor >= storage.count {
            storage.removeAll(keepingCapacity: true)
            cursor = 0
        } else if cursor >= Self.compactionThreshold {
            storage.removeSubrange(storage.startIndex ..< storage.startIndex + cursor)
            cursor = 0
        }
    }

    /// Consumes and returns the next `count` bytes as a standalone `Data`.
    mutating func take(_ count: Int) -> Data {
        let slice = peek(count)
        let result = Data(slice)
        consume(count)
        return result
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        cursor = 0
    }
}
