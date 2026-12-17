import Foundation
import Network
import os

/// Connection states a link reports, always on the queue it was built with.
enum LinkState: Equatable {
    case connecting
    case ready
    /// The far end ended the stream cleanly. Who that is depends on the link: the phone for a
    /// direct connection, the relay for one through the tunnel.
    case closed
    /// Terminal failure. A bare reason; the owner adds the context ("connection failed: …").
    case failed(String)
}

protocol ByteLinkDelegate: AnyObject {
    func link(_ link: ByteLink, didChange state: LinkState)
    func link(_ link: ByteLink, didReceive data: Data)
}

/// A byte stream to one of the phone's ports, however it is reached.
///
/// The control and video code both need the same three verbs — connect, write bytes, read bytes
/// — and nothing else, so the transport is behind a protocol and the session state machines
/// above it do not know whether they are on a LAN socket or a WebSocket through Cloudflare.
///
/// Every call into `delegate` lands on the queue the link was built with, in the order the bytes
/// arrived. After `cancel()` there are no further calls at all.
protocol ByteLink: AnyObject {
    var delegate: ByteLinkDelegate? { get set }
    func start()
    func send(_ data: Data)
    func cancel()
}

// MARK: - Direct TCP

/// A plain TCP connection to the phone's own address: the LAN path, and the only path that can
/// carry UDP alongside it.
final class TcpLink: ByteLink {

    weak var delegate: ByteLinkDelegate?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let maxReceiveLength: Int
    /// Set once a terminal state has been reported, so a `failed` followed by `cancelled` from
    /// Network.framework cannot reach the delegate as two events.
    private var finished = false

    /// Nil when `port` is not a valid port number; the caller reports that as a bad address.
    init?(
        host: String,
        port: UInt16,
        queue: DispatchQueue,
        serviceClass: NWParameters.ServiceClass,
        connectionTimeout: Int,
        keepalive: Bool,
        maxReceiveLength: Int
    ) {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }

        let tcp = NWProtocolTCP.Options()
        // Input messages are tiny and latency-critical, so Nagle has to go.
        tcp.noDelay = true
        tcp.connectionTimeout = connectionTimeout
        // The server pushes STATS once a second; a keepalive catches a phone that vanished
        // without sending a FIN (Wi-Fi drop, hotspot teardown).
        tcp.enableKeepalive = keepalive
        tcp.keepaliveIdle = 10

        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = serviceClass

        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        self.queue = queue
        self.maxReceiveLength = maxReceiveLength
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            // Delivered on `queue` because that is the queue the connection was started on.
            self?.handle(state)
        }
        connection.start(queue: queue)
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { error in
            if let error = error {
                Log.net.error("send failed: \(error.localizedDescription, privacy: .public)")
            }
        })
    }

    func cancel() {
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func handle(_ state: NWConnection.State) {
        guard !finished else { return }
        switch state {
        case .setup, .preparing, .waiting:
            // No route yet (wrong network, AP roaming). Network.framework retries on its own;
            // the owner's own deadline decides when to give up.
            delegate?.link(self, didChange: .connecting)
        case .ready:
            delegate?.link(self, didChange: .ready)
            receive()
        case .failed(let error):
            finish(.failed(error.localizedDescription))
        case .cancelled:
            finish(.failed("connection cancelled"))
        @unknown default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: maxReceiveLength) {
            [weak self] data, _, isComplete, error in
            guard let self = self, !self.finished else { return }
            if let data = data, !data.isEmpty {
                self.delegate?.link(self, didReceive: data)
            }
            if let error = error {
                self.finish(.failed(error.localizedDescription))
                return
            }
            if isComplete {
                self.finish(.closed)
                return
            }
            self.receive()
        }
    }

    private func finish(_ state: LinkState) {
        guard !finished else { return }
        finished = true
        delegate?.link(self, didChange: state)
    }
}

// MARK: - Relay over WebSocket

/// The phone's port, tunnelled: a binary WebSocket to `wss://<relay>/f3p/<key>/<route>`.
///
/// The relay answers a wrong or missing key with 404, so a handshake failure here is the only
/// signal that the address is wrong — the phone never sees the attempt. The relay pings every
/// 20 s and Cloudflare drops a WebSocket that has been idle for about 100 s, so this link pings
/// on its own schedule too: the video stream goes quiet whenever the screen is still.
///
/// All state is confined to `queue`, which is also the URLSession delegate queue, so the open,
/// data and close callbacks cannot race each other or reorder by more than one hop.
final class RelayLink: NSObject, ByteLink {

    weak var delegate: ByteLinkDelegate?

    private let url: URL
    private let queue: DispatchQueue
    private let pingInterval: TimeInterval
    private let connectionTimeout: TimeInterval

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var finished = false

    /// Nil when the address cannot form a URL, which the caller reports as a bad address.
    init?(
        host: String,
        port: UInt16,
        key: String,
        route: LinkRoute,
        queue: DispatchQueue,
        connectionTimeout: Int,
        pingInterval: TimeInterval = 10
    ) {
        // Cloudflare's proxy only listens on 443, and an explicit :443 in the URL is noise.
        let authority = port == 443 ? host : "\(host):\(port)"
        guard let url = URL(string: "wss://\(authority)/f3p/\(key)/\(route.rawValue)") else { return nil }
        self.url = url
        self.queue = queue
        self.pingInterval = pingInterval
        self.connectionTimeout = TimeInterval(connectionTimeout)
    }

    func start() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = connectionTimeout
        // No route to retry: a relay that refused the WebSocket has refused it.
        configuration.waitsForConnectivity = false

        let delegateQueue = OperationQueue()
        // An OperationQueue with an underlying dispatch queue must be serial; that is also what
        // keeps the URLSession callbacks and this object's state on one thread.
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        delegateQueue.name = "com.f0n3.relay"

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
        self.session = session

        let task = session.webSocketTask(with: url)
        // The relay forwards whatever the phone wrote, one WebSocket message per read: a chunk
        // is at most 64 KiB, well inside this. Pinned because the default is smaller than a
        // phone-sized IDR would be if a future relay ever coalesced reads.
        task.maximumMessageSize = 1024 * 1024
        self.task = task
        task.resume()
    }

    func send(_ data: Data) {
        guard !finished, let task = task else { return }
        task.send(.data(data)) { error in
            if let error = error {
                Log.net.error("relay send failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func cancel() {
        finished = true
        pingTimer?.cancel()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        // The session retains this object as its delegate; only invalidation releases it.
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: Receiving

    private func receive() {
        guard let task = task, !finished else { return }
        task.receive { [weak self] result in
            guard let self = self else { return }
            // Not every URLSession completion comes back on the delegate queue; hopping keeps
            // the "all state on `queue`" rule true regardless.
            self.queue.async {
                guard !self.finished else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .data(let data):
                        self.delegate?.link(self, didReceive: data)
                    case .string(let text):
                        // The relay only sends binary frames. A text frame still carries bytes
                        // the phone wrote, so it is handed over rather than dropped.
                        if let data = text.data(using: .utf8) {
                            self.delegate?.link(self, didReceive: data)
                        }
                    @unknown default:
                        break
                    }
                    self.receive()
                case .failure(let error):
                    self.finish(.failed(error.localizedDescription))
                }
            }
        }
    }

    // MARK: Keepalive

    private func startPinging() {
        guard pingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.finished, let task = self.task else { return }
            task.sendPing { [weak self] error in
                guard let error = error, let self = self else { return }
                self.queue.async {
                    self.finish(.failed("relay ping failed: \(error.localizedDescription)"))
                }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func finish(_ state: LinkState) {
        guard !finished else { return }
        finished = true
        pingTimer?.cancel()
        pingTimer = nil
        delegate?.link(self, didChange: state)
    }
}

extension RelayLink: URLSessionWebSocketDelegate {

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol: String?) {
        guard !finished, webSocketTask === task else { return }
        delegate?.link(self, didChange: .ready)
        receive()
        startPinging()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        guard !finished, webSocketTask === task else { return }
        finish(.closed)
    }

    func urlSession(_ session: URLSession, task sessionTask: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished, sessionTask === task else { return }
        let reason = error?.localizedDescription ?? "relay connection ended"
        finish(.failed(reason))
    }
}

// MARK: - Choosing a link

/// Which of the phone's ports a link is for. Over the relay the route is part of the URL; on a
/// direct connection the port is a plain TCP port.
enum LinkRoute: String {
    case control
    case video
}

extension ServerTarget {
    /// Builds the link to one of the phone's ports.
    ///
    /// A direct target dials the phone on `port` — the control port for the control link, the
    /// port the phone advertised for video. A relay target ignores that phone port entirely and
    /// dials the relay on the port the address named (443 unless one was given): the relay knows
    /// which of the phone's ports a route belongs to, and the phone's own video port is not
    /// reachable from outside. Only the route tells the relay what to bridge.
    func makeLink(
        route: LinkRoute,
        port: UInt16,
        queue: DispatchQueue,
        serviceClass: NWParameters.ServiceClass,
        connectionTimeout: Int,
        keepalive: Bool,
        maxReceiveLength: Int
    ) -> ByteLink? {
        switch kind {
        case .direct:
            return TcpLink(
                host: host,
                port: port,
                queue: queue,
                serviceClass: serviceClass,
                connectionTimeout: connectionTimeout,
                keepalive: keepalive,
                maxReceiveLength: maxReceiveLength
            )
        case .relay(let key):
            // `self.port` is the relay's port from the parsed address, which is the only one the
            // tunnel listens on; the phone's port the caller passed means nothing out here.
            return RelayLink(host: host, port: self.port, key: key, route: route, queue: queue,
                             connectionTimeout: connectionTimeout)
        }
    }
}
