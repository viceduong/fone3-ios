import UIKit

/// The first screen: phones found over Bonjour, plus a typed address for the networks where
/// multicast is blocked (guest Wi-Fi, most corporate APs, and any hotspot with client isolation),
/// and for a phone that is not on the same network at all and is reached through the relay.
final class DeviceListViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, DiscoveryDelegate {

    private enum Section: Int, CaseIterable {
        case discovered
        case manual
    }

    private enum ManualRow {
        /// The address used last, offered again in one tap.
        case last(ServerTarget)
        /// The prompt for a new address.
        case enter
    }

    /// The last address the user typed, key and all. A relay address carries 32 random characters
    /// in its path; asking for them again on every launch would make remote access useless, so
    /// the typed string is kept in the app's own defaults, which nothing else on the phone reads.
    private static let lastTargetKey = "f0n3.lastTarget"

    private var manualRows: [ManualRow] {
        var rows: [ManualRow] = []
        if let text = UserDefaults.standard.string(forKey: Self.lastTargetKey),
           let target = ServerTarget.parse(text) {
            rows.append(.last(target))
        }
        rows.append(.enter)
        return rows
    }

    private func remember(_ text: String) {
        UserDefaults.standard.set(text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.lastTargetKey)
    }

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let discovery = Discovery()

    private var devices: [Discovery.Device] = []
    /// Last browse/resolve failure, shown inside the empty "Phones" section instead of an alert:
    /// discovery failing is normal on restrictive networks, not an error worth a dialog.
    private var failureMessage: String?

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "f0n3"
        view.backgroundColor = .systemGroupedBackground

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        navigationItem.largeTitleDisplayMode = .always
        navigationController?.navigationBar.prefersLargeTitles = true
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .refresh,
            target: self,
            action: #selector(refreshDiscovery)
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        discovery.delegate = self
        discovery.start()
        tableView.reloadData()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Browsing only matters while the list is on screen; on a phone that is already paired
        // this is the difference between an idle radio and a constant mDNS trickle.
        discovery.stop()
        discovery.delegate = nil
    }

    // MARK: - Actions

    @objc private func refreshDiscovery() {
        discovery.stop()
        devices.removeAll()
        failureMessage = nil
        tableView.reloadData()
        discovery.start()
    }

    private func promptForAddress() {
        let alert = UIAlertController(
            title: "Connect to address",
            message: "Enter the Android phone's IP address, optionally with a port, or the relay"
                + " address as host/key.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "192.168.1.24:27183  or  fone.2031.lol/<key>"
            field.keyboardType = .numbersAndPunctuation
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Connect", style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            guard let target = ServerTarget.parse(text) else {
                self?.reportInvalidAddress(text)
                return
            }
            self?.remember(text)
            self?.openMirror(target: target, name: target.host)
        })
        present(alert, animated: true)
    }

    private func reportInvalidAddress(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = trimmed.isEmpty
            ? "Nothing was entered. Use something like 192.168.1.24 or 192.168.1.24:27183."
            : "“\(trimmed)” is not an address. Use host, host:port, \"host port\" or host/key for the relay."
        let alert = UIAlertController(title: "Cannot read that address", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func openMirror(target: ServerTarget, name: String) {
        let mirror = MirrorViewController(target: target, name: name)
        navigationController?.pushViewController(mirror, animated: true)
    }

    // MARK: - DiscoveryDelegate

    func discovery(_ discovery: Discovery, didUpdate devices: [Discovery.Device]) {
        self.devices = devices
        if !devices.isEmpty { failureMessage = nil }
        tableView.reloadSections(IndexSet(integer: Section.discovered.rawValue), with: .none)
    }

    func discovery(_ discovery: Discovery, didFail reason: String) {
        failureMessage = reason
        tableView.reloadSections(IndexSet(integer: Section.discovered.rawValue), with: .none)
    }

    // MARK: - UITableViewDataSource

    func numberOfSections(in tableView: UITableView) -> Int {
        Section.allCases.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section) {
        case .discovered:
            // One placeholder row while the browse is empty, so the section is never a bare
            // header with nothing under it.
            return devices.isEmpty ? 1 : devices.count
        case .manual:
            return manualRows.count
        case .none:
            return 0
        }
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .discovered: return "Phones"
        case .manual: return "Address"
        case .none: return nil
        }
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard Section(rawValue: section) == .discovered else { return nil }
        return "Both phones must be on the same Wi-Fi network. The Android app shows a 6-digit PIN "
            + "when you connect; nothing is sent off the network."
            + "\n\nFor a phone on another network, enter the relay address "
            + "(for example fone.2031.lol/<key>) under Address. Traffic then goes through the "
            + "relay, not directly to the phone."
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        // Cells are built by hand rather than registered by class: only the `.subtitle` style has
        // both labels, and a registered plain `UITableViewCell` would silently drop the detail
        // line (the endpoint) on every row.
        let cell: UITableViewCell
        if let reusable = tableView.dequeueReusableCell(withIdentifier: "cell") {
            cell = reusable
        } else {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
        }
        cell.backgroundColor = .secondarySystemGroupedBackground
        cell.detailTextLabel?.text = nil
        cell.textLabel?.numberOfLines = 1
        cell.textLabel?.textColor = .label

        switch Section(rawValue: indexPath.section) {
        case .discovered where devices.isEmpty:
            cell.textLabel?.text = failureMessage ?? "Searching for f0n3 phones…"
            cell.textLabel?.textColor = .secondaryLabel
            cell.textLabel?.numberOfLines = 0
            cell.accessoryType = .none
            cell.selectionStyle = .none

        case .discovered:
            let device = devices[indexPath.row]
            cell.textLabel?.text = device.name
            cell.detailTextLabel?.text = device.endpointLabel
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default

        case .manual:
            switch manualRows[indexPath.row] {
            case .last(let target):
                cell.textLabel?.text = target.label
                cell.textLabel?.textColor = .label
                cell.detailTextLabel?.text = "Last address"
            case .enter:
                cell.textLabel?.text = "Enter address…"
                cell.textLabel?.textColor = .link
            }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default

        case .none:
            break
        }
        return cell
    }

    // MARK: - UITableViewDelegate

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Section(rawValue: indexPath.section) {
        case .discovered where devices.isEmpty:
            // Tapping the placeholder re-runs the browse instead of doing nothing.
            refreshDiscovery()
        case .discovered:
            let device = devices[indexPath.row]
            openMirror(target: ServerTarget(host: device.host, port: device.port), name: device.name)
        case .manual:
            switch manualRows[indexPath.row] {
            case .last(let target):
                openMirror(target: target, name: target.host)
            case .enter:
                promptForAddress()
            }
        case .none:
            break
        }
    }
}
