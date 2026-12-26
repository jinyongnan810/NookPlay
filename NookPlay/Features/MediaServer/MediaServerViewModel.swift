//
//  MediaServerViewModel.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import Foundation
import Observation

@MainActor
@Observable
final class MediaServerViewModel {
    // MARK: Observable State

    /// The media servers discovered during the latest scan.
    private(set) var discoveredServers: [DLNAMediaServer] = []
    /// Indicates whether a discovery scan is currently active.
    private(set) var isScanning = false
    /// A user-facing discovery error, if one occurs.
    private(set) var errorMessage: String?

    // MARK: Private Dependencies

    /// The SSDP discovery service for DLNA media servers.
    @ObservationIgnored
    private let discoveryService = DLNAServiceDiscovery()
    /// Tracks whether at least one scan has been started to prevent duplicate initial scans.
    @ObservationIgnored
    private var hasScannedOnce = false

    // MARK: Initialization

    /// Creates the discovery view model with optional preloaded state.
    ///
    /// The default values preserve production behavior. The seeded values exist so previews
    /// can render realistic discovery results without triggering live local-network work.
    init(
        discoveredServers: [DLNAMediaServer] = [],
        isScanning: Bool = false,
        errorMessage: String? = nil
    ) {
        self.discoveredServers = discoveredServers
        self.isScanning = isScanning
        self.errorMessage = errorMessage
        hasScannedOnce = !discoveredServers.isEmpty
    }

    // MARK: Public Actions

    /// Starts an automatic scan only if the view model has not scanned yet.
    func scanIfNeeded() {
        guard !hasScannedOnce else {
            return
        }

        scanForServers()
    }

    /// Starts a new DLNA discovery scan on the local network.
    func scanForServers() {
        guard !isScanning else {
            return
        }

        Task {
            await refreshServers()
        }
    }

    /// Performs an async DLNA discovery scan and updates the server list upon completion.
    func refreshServers() async {
        guard !isScanning else {
            return
        }

        // Step 1: Mark scan active and clear any previous error while keeping existing rows visible.
        hasScannedOnce = true
        isScanning = true
        errorMessage = nil

        defer {
            isScanning = false
        }

        // Step 2: Run SSDP discovery and replace the list with fresh DLNA media servers.
        do {
            let result = try await discoveryService.discover()
            discoveredServers = result.servers
        } catch is CancellationError {
            // Treat SwiftUI task cancellations as normal lifecycle events.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
