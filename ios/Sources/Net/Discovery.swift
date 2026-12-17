import Foundation
import Network

protocol DiscoveryDelegate: AnyObject {
    func discovery(_ discovery: Discovery, didUpdate devices: [Discovery.Device])
    func discovery(_ discovery: Discovery, didFail reason: String)
}

/// Bonjour browsing for `_fone3._tcp`.
///
/// Discovery is a convenience only: `DeviceListViewController` also accepts a typed
/// `host[:port]`, because guest Wi-Fi and some corporate APs silently drop multicast. Nothing
/// here is allowed to be fatal, and a browse failure becomes a UI message.
final class Discovery {

    struct Device: Equatable {
        /// The Bonjour instance name; unique per advertiser, so it doubles as a stable key.
        let id: String
        let name: String
        let host: String
        let port: UInt16
        let pinRequired: Bool

        var endpointLabel: String { "\(host):\(port)" }
    }

    weak var delegate: DiscoveryDelegate?

    private let queue = DispatchQueue(label: "com.f0n3.discovery")
    private var browser: NWBrowser?
    /// In-flight resolutions, keyed by device id, so a repeat browse result does not open a
    /// second TCP connection to the same phone.
    private var resolvers: [String: NWConnection] = [:]
    private var devices: [String: Device] = [:]
    private var started = false

    /// How long a service resolution may take before we give up on it. Long enough for a slow
    /// AP's mDNS reply, short enough that a phone that vanished is not stuck "resolving".
    private let resolveTimeout: TimeInterval = 5

    deinit {
        browser?.cancel()
        for resolver in resolvers.values { resolver.cancel() }
    }

    // MARK: - Browsing

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.started else { return }
            self.started = true

            let parameters = NWParameters.tcp
            // AWDL/peer-to-peer matters for AirDrop-style transports only, but enabling it costs
            // nothing and makes discovery work when the phones share an iPhone hotspot.
            parameters.includePeerToPeer = true

            // `bonjourWithTXTRecord`, not `bonjour`: only this descriptor asks the stack to
            // resolve TXT records into `result.metadata`, and the `name`/`pin` keys are how the
            // list shows a model name instead of "Pixel 8 (f0n3)" and knows whether to expect
            // a PIN prompt.
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: Proto.serviceType, domain: nil),
                using: parameters
            )
            browser.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .failed(let error):
                    self.report("browse failed: \(error.localizedDescription)")
                case .cancelled:
                    break
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.handle(results: results)
            }
            self.browser = browser
            browser.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.started = false
            self.browser?.cancel()
            self.browser = nil
            for resolver in self.resolvers.values { resolver.cancel() }
            self.resolvers.removeAll()
            self.devices.removeAll()
        }
    }

    private func handle(results: Set<NWBrowser.Result>) {
        var seen = Set<String>()
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            seen.insert(name)
            if devices[name] != nil || resolvers[name] != nil { continue }

            var txt: [String: String] = [:]
            if case let .bonjour(record) = result.metadata {
                txt = record.dictionary
            }
            resolve(name: name, endpoint: result.endpoint, txt: txt)
        }

        // Drop devices whose advertisement disappeared.
        let vanished = devices.keys.filter { !seen.contains($0) }
        if !vanished.isEmpty {
            for key in vanished { devices.removeValue(forKey: key) }
            publish()
        }
    }

    // MARK: - Resolution

    /// `NWBrowser` never hands out a host/port pair: its result is an unresolved `.service`
    /// endpoint. The simplest reliable way to learn the SRV/A records is to open a short-lived
    /// TCP connection to the endpoint and read the address the stack actually dialled from
    /// `currentPath.remoteEndpoint`. Opening the connection is not wasted work either — it
    /// warms the mDNS cache, so the real connection dials without a second lookup.
    private func resolve(name: String, endpoint: NWEndpoint, txt: [String: String]) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: parameters)
        resolvers[name] = connection

        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self = self, let connection = connection else { return }
            if self.resolvers[name] === connection {
                self.resolvers.removeValue(forKey: name)
                connection.cancel()
                self.report("could not resolve \(name)")
            }
        }
        queue.asyncAfter(deadline: .now() + resolveTimeout, execute: timeout)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self = self, let connection = connection else { return }
            switch state {
            case .ready:
                timeout.cancel()
                guard case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint else {
                    self.resolvers.removeValue(forKey: name)
                    connection.cancel()
                    self.report("no address for \(name)")
                    return
                }
                let device = Device(
                    id: name,
                    name: txt["name"].flatMap { $0.isEmpty ? nil : $0 } ?? Self.displayName(from: name),
                    host: Self.hostString(host),
                    port: port.rawValue,
                    pinRequired: txt["pin"] != "0"
                )
                self.resolvers.removeValue(forKey: name)
                connection.cancel()
                self.devices[name] = device
                self.publish()
            case .failed, .cancelled:
                timeout.cancel()
                if self.resolvers[name] === connection { self.resolvers.removeValue(forKey: name) }
                if case .failed = state { self.report("could not resolve \(name)") }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - Helpers

    private func publish() {
        let snapshot = devices.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.discovery(self, didUpdate: snapshot)
        }
    }

    private func report(_ reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.discovery(self, didFail: reason)
        }
    }

    /// A dialable address string for `NWEndpoint.Host`.
    ///
    /// `Host` is an enum, not a `CustomStringConvertible`, so interpolation would go through
    /// `debugDescription` and could print decorations instead of an address. Matching the cases
    /// keeps `host` something `NWEndpoint.Host(_:)` can parse back on the real connection.
    private static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address):
            return String(describing: address)
        case .ipv6(let address):
            return String(describing: address)
        case .name(let name, _):
            return name
        default:
            return String(describing: host)
        }
    }

    /// "Pixel 8 (f0n3)" -> "Pixel 8": the suffix is noise in a table row.
    private static func displayName(from serviceName: String) -> String {
        guard let range = serviceName.range(of: " (f0n3)", options: .backwards) else {
            return serviceName
        }
        return String(serviceName[serviceName.startIndex..<range.lowerBound])
    }
}

// MARK: - Manual entry

/// Where to connect when Bonjour is unavailable or the user prefers an IP.
struct ServerTarget: Equatable {

    /// How the phone is reached.
    enum Kind: Equatable {
        /// Straight to the phone's own address, on the network the iPhone is on.
        case direct
        /// Through the F3P relay (relay/fone_relay.py behind fone.2031.lol). The key rides in the
        /// WebSocket path and is the only thing standing between the tunnel and the phone's
        /// video port, so it is never shown in the UI.
        case relay(key: String)
    }

    let host: String
    let port: UInt16
    let kind: Kind

    init(host: String, port: UInt16, kind: Kind = .direct) {
        self.host = host
        self.port = port
        self.kind = kind
    }

    var isRelay: Bool {
        if case .relay = kind { return true }
        return false
    }

    var label: String {
        switch kind {
        case .direct: return "\(host):\(port)"
        case .relay: return "\(host) (relay)"
        }
    }

    /// Accepts "10.0.0.5", " 10.0.0.5:27183 ", "10.0.0.5 27183", "fone.2031.lol" (the relay, with
    /// the key baked into the build) and, for a build without a key, "fone.2031.lol/<key>" (port
    /// 443 unless one is given). IPv6 literals are not supported: the port separator would be
    /// ambiguous and Android's advertiser is IPv4 anyway.
    static func parse(_ text: String, defaultPort: UInt16 = Proto.controlPort) -> ServerTarget? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // "host/<key>": the explicit relay form. The key is URL-safe base64 from the relay's
        // key file, and anything else in that position is refused rather than escaped, so a
        // pasted URL or a trailing slash cannot become part of the path.
        if let slash = trimmed.lastIndex(of: "/") {
            let authority = String(trimmed[trimmed.startIndex ..< slash])
            let key = String(trimmed[trimmed.index(after: slash)...])
            guard !authority.contains("/"), !authority.contains("://"),
                  isRelayKey(key),
                  let endpoint = parseHostPort(authority, defaultPort: relayPort) else { return nil }
            return ServerTarget(host: endpoint.host, port: endpoint.port, kind: .relay(key: key))
        }

        guard let endpoint = parseHostPort(trimmed, defaultPort: defaultPort) else { return nil }
        // The relay's own hostname is an address the user should have to type only once, by
        // itself: if this build carries the key, "fone.2031.lol" is the relay, not a LAN phone.
        if endpoint.host.lowercased() == RelayDefaults.host,
           endpoint.port == defaultPort || endpoint.port == relayPort,
           let key = RelayDefaults.key {
            return ServerTarget(host: RelayDefaults.host, port: relayPort, kind: .relay(key: key))
        }
        return ServerTarget(host: endpoint.host, port: endpoint.port)
    }

    /// The relay is reached over HTTPS, so its default port is the one Cloudflare answers on.
    private static let relayPort: UInt16 = 443

    /// The implicit-key target the device list offers as one tap, or nil for a build that was
    /// compiled without a key (a fork, or CI without the F3P_RELAY_KEY secret).
    static var relayDefault: ServerTarget? {
        guard let key = RelayDefaults.key else { return nil }
        return ServerTarget(host: RelayDefaults.host, port: relayPort, kind: .relay(key: key))
    }

    private static func parseHostPort(_ text: String, defaultPort: UInt16) -> (host: String, port: UInt16)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let separator = trimmed.contains(":") ? ":" : " "
        let parts = trimmed.split(separator: Character(separator), omittingEmptySubsequences: true)
        guard let hostPart = parts.first, !hostPart.isEmpty else { return nil }

        var port = defaultPort
        if parts.count > 1 {
            // A port that is present but unreadable is a typo, not a reason to fall back to the
            // default: "10.0.0.5:27183x" must not quietly dial 27183.
            guard let parsed = UInt16(parts[1]), parsed > 0 else { return nil }
            port = parsed
        }
        return (String(hostPart), port)
    }

    fileprivate static func isRelayKey(_ key: String) -> Bool {
        guard key.count >= 16 else { return false }
        return key.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }
}

/// The relay the phone is reachable through when it is not on the same Wi-Fi network.
///
/// The hostname is public and lives here; the key is not, because the build repo this app is
/// compiled from is public. CI injects it into the built `Info.plist` as `Fone3RelayKey` from the
/// `F3P_RELAY_KEY` secret, and a missing or malformed value simply means "no implicit relay" — the
/// user can still type `fone.2031.lol/<key>`.
enum RelayDefaults {
    static let host = "fone.2031.lol"

    static var key: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "Fone3RelayKey") as? String else {
            return nil
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return ServerTarget.isRelayKey(key) ? key : nil
    }
}
