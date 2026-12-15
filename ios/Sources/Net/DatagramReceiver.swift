import Foundation

/// Receive-only UDP socket: the video endpoint the phone streams to.
///
/// This is POSIX rather than `NWConnection` for one reason: the phone has to be *told* which port
/// to send to, that port only exists after `bind()`, and `getsockname()` is the only API that
/// answers "which port did the kernel give me". `NWConnection` hides its local endpoint behind
/// `currentPath`, which is neither immediate nor guaranteed.
///
/// Nothing is ever sent from here — the video nomination and every keyframe request travel down
/// the authenticated control channel — so the socket is never connected to an address and `recv`
/// is enough. All state lives on the queue the receiver was created with; a `DispatchSourceRead`
/// on that queue is what wakes it up.
final class DatagramReceiver {

    let port: UInt16

    /// Called for every datagram, on the receiver's queue. Nil until `start()`.
    var onDatagram: ((Data) -> Void)?

    private let descriptor: Int32
    private let source: DispatchSourceRead

    private static let addressBytes = socklen_t(MemoryLayout<sockaddr_in>.size)

    /// Darwin's `SO_NET_SERVICE_TYPE` socket option and its `NET_SERVICE_TYPE_VI` value
    /// (interactive video). The header defines them as macros for C only — Swift does not import
    /// them, so they are spelled out from `<sys/socket.h>`: BE=0, BK=1, SIG=2, VI=3, VO=4, RV=5.
    private static let netServiceTypeOption: Int32 = 0x1116
    private static let netServiceTypeVideo: Int32 = 3

    /// Nil when the socket cannot be created or bound (no descriptors, sandbox, exhausted memory).
    init?(queue: DispatchQueue, receiveBufferBytes: Int = 1 << 20) {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }

        var size: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &size, socklen_t(MemoryLayout<Int32>.size))
        // The default receive buffer is a few tens of kilobytes, which is under two frames at a
        // 60 Hz mirror: one scheduler hiccup would then show up as loss.
        var receiveBuffer = Int32(receiveBufferBytes)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        // Video is interactive: tell the network stack this socket is latency-critical so Wi-Fi
        // power-save and per-flow queueing treat it like a call rather than like bulk traffic.
        // Best-effort — a refused option must not stop the socket from being created.
        var serviceType = Self.netServiceTypeVideo
        setsockopt(descriptor, SOL_SOCKET, Self.netServiceTypeOption, &serviceType, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0                                  // any port; we report what we got
        address.sin_addr = in_addr(s_addr: INADDR_ANY)

        let ready = withUnsafePointer(to: &address) { pointer -> Bool in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, Self.addressBytes) == 0
            }
        }
        guard ready else {
            close(descriptor)
            return nil
        }

        var named = sockaddr_in()
        var namedLength = Self.addressBytes
        let resolved = withUnsafeMutablePointer(to: &named) { pointer -> Bool in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &namedLength) == 0
            }
        }
        guard resolved else {
            close(descriptor)
            return nil
        }

        port = UInt16(bigEndian: named.sin_port)
        self.descriptor = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)

        // The descriptor is closed by the source's cancel handler, so a cancelled source can never
        // leave a live socket behind — and a descriptor closed twice would close someone else's.
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit {
        source.cancel()
    }

    /// Stops delivery and releases the socket. Idempotent.
    func stop() {
        onDatagram = nil
        source.cancel()
    }

    /// Drains everything queued. One readable event can stand for several datagrams, and reading
    /// only one per event would let the kernel buffer fill up behind a busy encoder.
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let received = recv(descriptor, &buffer, buffer.count, 0)
            if received > 0 {
                onDatagram?(Data(buffer[0..<received]))
            } else if received == 0 {
                // A zero-length datagram: legal UDP, and consumed, so the next read makes progress.
                continue
            } else {
                return                                        // EAGAIN: caught up
            }
        }
    }
}
