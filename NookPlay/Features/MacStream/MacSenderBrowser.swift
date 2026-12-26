//
//  MacSenderBrowser.swift
//  NookPlay
//

import Foundation
import Network
import NookPlayStreamProtocol
import Observation

/// Discovers nearby Macs advertising `_nookplaystream._tcp` via Bonjour.
@MainActor
@Observable
final class MacSenderBrowser {
    // MARK: Observable State

    /// Sorted list of Macs currently advertising NookPlay Sender on the LAN or P2P Wi-Fi.
    private(set) var senders: [DiscoveredMacSender] = []
    /// Indicates whether the Bonjour browser is actively scanning.
    private(set) var isBrowsing = false
    /// Latest browsing error message, if discovery failed to start.
    private(set) var errorMessage: String?

    // MARK: Private State

    /// Active `NWBrowser` scanning for `_nookplaystream._tcp`.
    @ObservationIgnored
    private var browser: NWBrowser?
    /// Dedicated background queue handling Bonjour discovery callbacks.
    @ObservationIgnored
    private let browserQueue = DispatchQueue(label: "com.kinn.NookPlay.macBrowser", qos: .userInitiated)

    // MARK: Lifecycle

    /// Begins scanning for Mac senders on the local network.
    func start() {
        guard browser == nil else {
            return
        }

        errorMessage = nil
        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        let descriptor = NWBrowser.Descriptor.bonjour(
            type: StreamProtocolConstants.bonjourServiceType,
            domain: nil
        )
        let newBrowser = NWBrowser(for: descriptor, using: parameters)

        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                switch state {
                case .ready:
                    isBrowsing = true
                    errorMessage = nil
                case let .failed(error):
                    isBrowsing = false
                    errorMessage = error.localizedDescription
                case .cancelled:
                    isBrowsing = false
                default:
                    break
                }
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let mapped = Self.mapResults(results)
            Task { @MainActor [weak self] in
                self?.senders = mapped
            }
        }

        browser = newBrowser
        newBrowser.start(queue: browserQueue)
    }

    /// Stops Bonjour discovery and clears the active browser instance.
    func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    /// Restarts discovery from scratch when the user taps Refresh.
    func restart() {
        stop()
        senders = []
        start()
    }

    // MARK: Helpers

    /// Converts raw `NWBrowser.Result` values into sorted, deduplicated sender descriptors.
    private nonisolated static func mapResults(_ results: Set<NWBrowser.Result>) -> [DiscoveredMacSender] {
        var uniqueByID: [String: DiscoveredMacSender] = [:]
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else {
                continue
            }

            let id = "\(name).\(type).\(domain)"
            uniqueByID[id] = DiscoveredMacSender(
                id: id,
                name: name,
                endpoint: result.endpoint
            )
        }

        return uniqueByID.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
