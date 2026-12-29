//
//  DiscServerSectionView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Observation
import SwiftUI

/// Coordinates discovered and manually entered Mac disc servers plus their fetched manifests.
@MainActor
@Observable
final class DiscServerViewModel {
    // MARK: Constants

    /// UserDefaults key persisting the optional manual disc server URL.
    private static let manualServerURLKey = "discServerManualBaseURL"

    // MARK: State

    /// Bonjour discovery browser for `_nookplay-disc._tcp` services.
    let discovery = DiscServerDiscovery()
    /// HTTP client querying each server's `/v1/disc` manifest.
    private let client = DiscServerClient()

    /// Optional manually entered Mac disc server endpoint.
    var manualEndpoint: DiscServerEndpoint?
    /// Latest manifest fetched per server ID.
    private(set) var manifests: [String: DiscManifest] = [:]
    /// Latest fetch error message per server ID.
    private(set) var errors: [String: String] = [:]
    /// Server IDs currently refreshing their manifest.
    private(set) var loadingIDs: Set<String> = []
    /// Tracks whether initial Bonjour discovery has been triggered.
    private var hasStarted = false

    // MARK: Derived

    /// Combined list of Bonjour-discovered and manual servers (deduplicated by base URL).
    var endpoints: [DiscServerEndpoint] {
        var result: [DiscServerEndpoint] = discovery.discoveredServers
        if let manualEndpoint,
           !result.contains(where: { $0.id == manualEndpoint.id })
        {
            result.append(manualEndpoint)
        }
        return result
    }

    // MARK: Initialization

    /// Restores any saved manual disc server URL.
    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.manualServerURLKey),
           let url = URL(string: saved),
           let host = url.host,
           !host.isEmpty
        {
            manualEndpoint = DiscServerEndpoint(name: host, baseURL: url, isManual: true)
        }
    }

    // MARK: Actions

    /// Starts Bonjour discovery once and refreshes all known servers.
    func startIfNeeded() {
        guard !hasStarted else {
            return
        }
        hasStarted = true
        refresh()
    }

    /// Restarts Bonjour discovery and re-fetches manifests for every known server.
    func refresh() {
        discovery.start()
        Task {
            await refreshManifests()
        }
    }

    /// Fetches `/v1/disc` for every currently known endpoint in parallel.
    func refreshManifests() async {
        let targets = endpoints
        await withTaskGroup(of: Void.self) { group in
            for endpoint in targets {
                group.addTask {
                    await self.refreshManifest(for: endpoint)
                }
            }
        }
    }

    /// Fetches `/v1/disc` for a single disc server endpoint.
    func refreshManifest(for endpoint: DiscServerEndpoint) async {
        loadingIDs.insert(endpoint.id)
        defer { loadingIDs.remove(endpoint.id) }

        do {
            let manifest = try await client.fetchManifest(from: endpoint)
            manifests[endpoint.id] = manifest
            errors[endpoint.id] = nil
        } catch {
            manifests[endpoint.id] = nil
            errors[endpoint.id] = error.localizedDescription
        }
    }

    /// Persists and queries a manually added disc server base URL.
    func setManualServer(baseURL: URL) async {
        let normalized = Self.normalizedBaseURL(baseURL)
        UserDefaults.standard.set(normalized.absoluteString, forKey: Self.manualServerURLKey)
        let endpoint = DiscServerEndpoint(
            name: normalized.host ?? "Mac Disc Server",
            baseURL: normalized,
            isManual: true
        )
        manualEndpoint = endpoint
        await refreshManifest(for: endpoint)
    }

    /// Removes the manually configured disc server endpoint.
    func clearManualServer() {
        guard let manualEndpoint else {
            return
        }
        UserDefaults.standard.removeObject(forKey: Self.manualServerURLKey)
        manifests.removeValue(forKey: manualEndpoint.id)
        errors.removeValue(forKey: manualEndpoint.id)
        self.manualEndpoint = nil
    }

    /// Strips any path/query suffix from a user-entered disc server base URL.
    private static func normalizedBaseURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }
}

/// Renders discovered Mac disc companion servers inside the **Server** tab list.
struct DiscServerSectionView: View {
    /// Coordinator managing discovery and `/v1/disc` manifest polling.
    @Bindable var viewModel: DiscServerViewModel
    /// Callback invoked when the user launches playback for a mounted disc.
    let onPlayDisc: (AnyPlayableMediaSource) -> Void

    var body: some View {
        if !viewModel.endpoints.isEmpty {
            Section("Disc Drives") {
                ForEach(viewModel.endpoints) { endpoint in
                    DiscServerRow(
                        endpoint: endpoint,
                        manifest: viewModel.manifests[endpoint.id],
                        errorMessage: viewModel.errors[endpoint.id],
                        isLoading: viewModel.loadingIDs.contains(endpoint.id),
                        onRefresh: {
                            Task {
                                await viewModel.refreshManifest(for: endpoint)
                            }
                        },
                        onPlay: { source in
                            onPlayDisc(source)
                        }
                    )
                    .swipeActions(edge: .trailing) {
                        if endpoint.isManual {
                            Button("Remove", role: .destructive) {
                                viewModel.clearManualServer()
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Single row displaying a Mac disc companion server and its current mounted disc.
private struct DiscServerRow: View {
    /// Server endpoint represented by this row.
    let endpoint: DiscServerEndpoint
    /// Latest manifest fetched from `/v1/disc`, if available.
    let manifest: DiscManifest?
    /// Latest fetch error text, if the server could not be reached.
    let errorMessage: String?
    /// Whether a manifest refresh is currently in flight.
    let isLoading: Bool
    /// Reloads `/v1/disc` for this server.
    let onRefresh: () -> Void
    /// Starts playback of the mounted disc via `HTTPDiscDirectoryReader`.
    let onPlay: (AnyPlayableMediaSource) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(manifest?.status == .ready ? Color.accentColor : .secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(manifest?.serverName ?? endpoint.name)
                    .font(.headline)

                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(errorMessage != nil || manifest?.status == .error ? .red : .secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if isLoading {
                ProgressView()
            } else if let source = manifest?.makeMediaSource(
                baseURL: endpoint.baseURL,
                fallbackName: endpoint.name
            ) {
                Button("Play") {
                    onPlay(source)
                }
                .buttonStyle(.borderedProminent)
            }

            Button {
                onRefresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Refresh disc status")
        }
        .padding(.vertical, 6)
    }

    /// SF Symbol reflecting optical drive readiness.
    private var iconName: String {
        switch manifest?.status {
        case .ready:
            "opticaldiscdrive.fill"
        case .empty:
            "opticaldiscdrive"
        case .error, nil:
            "externaldrive.badge.wifi"
        }
    }

    /// User-facing subtitle describing the mounted disc or error state.
    private var statusText: String {
        if let errorMessage {
            return errorMessage
        }
        guard let manifest else {
            return endpoint.baseURL.absoluteString
        }
        switch manifest.status {
        case .ready:
            let kindLabel = manifest.kind == .bluray ? "Blu-ray" : "DVD"
            let label = manifest.label ?? "Disc"
            return "\(kindLabel): \(label)"
        case .empty:
            return "No disc inserted"
        case .error:
            return manifest.error ?? "Failed to unlock disc"
        }
    }
}
