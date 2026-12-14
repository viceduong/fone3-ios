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
    let host: String
    let port: UInt16

    var label: String { "\(host):\(port)" }

    /// Accepts "10.0.0.5", " 10.0.0.5:27183 " and "10.0.0.5 27183". IPv6 literals are not
    /// supported: the port separator would be ambiguous and Android's advertiser is IPv4 anyway.
    static func parse(_ text: String, defaultPort: UInt16 = Proto.controlPort) -> ServerTarget? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let separator = trimmed.contains(":") ? ":" : " "
        let parts = trimmed.split(separator: Character(separator), omittingEmptySubsequences: true)
        guard let hostPart = parts.first, !hostPart.isEmpty else { return nil }

        var port = defaultPort
        if parts.count > 1, let parsed = UInt16(parts[1]), parsed > 0 {
            port = parsed
        }
        return ServerTarget(host: String(hostPart), port: port)
    }
}
