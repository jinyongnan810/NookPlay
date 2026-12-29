//
//  DiscServerDiscovery.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Darwin
import Foundation
import Observation

/// Discovers Mac disc companion servers advertising `_nookplay-disc._tcp` via Bonjour.
@MainActor
@Observable
final class DiscServerDiscovery: NSObject {
    // MARK: Constants

    /// Bonjour service type matching `tools/disc-server/disc_server.py` and `Info.plist`.
    private static let serviceType = "_nookplay-disc._tcp."
    /// Default Bonjour search domain on the local network.
    private static let searchDomain = "local."

    // MARK: Observable State

    /// Resolved disc servers discovered on the local network.
    private(set) var discoveredServers: [DiscServerEndpoint] = []
    /// Whether Bonjour browsing is currently active.
    private(set) var isSearching = false

    // MARK: Internal Bonjour State

    /// Underlying `NetServiceBrowser` scanning for `_nookplay-disc._tcp`.
    @ObservationIgnored
    private var browser: NetServiceBrowser?
    /// Services currently being resolved to IPv4/hostname and port.
    @ObservationIgnored
    private var pendingServices: [NetService] = []
    /// Resolved endpoints keyed by Bonjour service name.
    @ObservationIgnored
    private var endpointsByName: [String: DiscServerEndpoint] = [:]

    // MARK: Lifecycle

    /// Starts (or restarts) Bonjour discovery for Mac disc companion servers.
    func start() {
        stop()
        endpointsByName.removeAll()
        discoveredServers = []
        isSearching = true

        let newBrowser = NetServiceBrowser()
        newBrowser.delegate = self
        browser = newBrowser
        newBrowser.searchForServices(ofType: Self.serviceType, inDomain: Self.searchDomain)
    }

    /// Stops browsing and cancels any pending service resolutions.
    func stop() {
        browser?.stop()
        browser = nil
        for service in pendingServices {
            service.stop()
            service.delegate = nil
        }
        pendingServices.removeAll()
        isSearching = false
    }

    // MARK: Helpers

    /// Extracts an IPv4 address string from resolved `sockaddr` records when available.
    private static func preferredIPv4Address(from addresses: [Data]?) -> String? {
        guard let addresses else {
            return nil
        }

        for addressData in addresses {
            let result: String? = addressData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else {
                    return nil
                }
                let sockaddrPtr = baseAddress.assumingMemoryBound(to: sockaddr.self)
                guard sockaddrPtr.pointee.sa_family == sa_family_t(AF_INET) else {
                    return nil
                }

                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(
                    sockaddrPtr,
                    socklen_t(addressData.count),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                guard status == 0 else {
                    return nil
                }
                return String(cString: hostBuffer)
            }

            if let result, !result.isEmpty {
                return result
            }
        }

        return nil
    }

    /// Publishes the sorted list of resolved servers.
    private func publishServers() {
        discoveredServers = endpointsByName.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

// MARK: - NetServiceBrowserDelegate

extension DiscServerDiscovery: NetServiceBrowserDelegate {
    nonisolated func netServiceBrowser(
        _: NetServiceBrowser,
        didFind service: NetService,
        moreComing _: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            service.delegate = self
            pendingServices.append(service)
            service.resolve(withTimeout: 5.0)
        }
    }

    nonisolated func netServiceBrowser(
        _: NetServiceBrowser,
        didRemove service: NetService,
        moreComing _: Bool
    ) {
        let name = service.name
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            endpointsByName.removeValue(forKey: name)
            publishServers()
        }
    }
}

// MARK: - NetServiceDelegate

extension DiscServerDiscovery: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let port = sender.port
        let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let addresses = sender.addresses

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            pendingServices.removeAll { $0 === sender }
            guard port > 0,
                  let host = Self.preferredIPv4Address(from: addresses) ?? hostName,
                  !host.isEmpty,
                  let baseURL = URL(string: "http://\(host):\(port)")
            else {
                return
            }

            endpointsByName[name] = DiscServerEndpoint(
                name: name,
                baseURL: baseURL,
                isManual: false
            )
            publishServers()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve _: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            self?.pendingServices.removeAll { $0 === sender }
        }
    }
}
