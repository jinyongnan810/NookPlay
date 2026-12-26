//
//  MediaServerView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import SwiftUI

/// The DLNA media-server discovery screen.
struct MediaServerView: View {
    // MARK: Environment

    /// Shared app state used to detect when the user switches to the Server tab.
    @Environment(AppModel.self) private var appModel

    // MARK: State

    /// The discovery state and results shown on this screen.
    @State private var viewModel: MediaServerViewModel

    // MARK: Initialization

    /// Creates the live discovery screen with its own empty view model.
    @MainActor
    init() {
        _viewModel = State(initialValue: MediaServerViewModel())
    }

    /// Accepts a preconfigured view model for previews and other controlled render contexts.
    @MainActor
    init(viewModel: MediaServerViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    // MARK: Body

    var body: some View {
        List {
            if let errorMessage = viewModel.errorMessage, !viewModel.discoveredServers.isEmpty {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }

            ForEach(viewModel.discoveredServers) { server in
                NavigationLink {
                    MediaServerBrowserView(server: server)
                } label: {
                    MediaServerRow(server: server)
                }
            }
        }
        .overlay {
            if viewModel.discoveredServers.isEmpty {
                emptyStateSection
            }
        }
        .navigationTitle("Media Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                scanToolbarButton
            }
        }
        .refreshable {
            await viewModel.refreshServers()
        }
        .task {
            // Only auto-scan on initial mount when the Server tab is actually active.
            guard appModel.selectedTab == .mediaServer else {
                return
            }
            viewModel.scanIfNeeded()
        }
        .onChange(of: appModel.selectedTab) { oldTab, newTab in
            // Auto-scan whenever switching back to the Server tab from another tab.
            if oldTab != .mediaServer, newTab == .mediaServer {
                viewModel.scanForServers()
            }
        }
    }

    // MARK: Sections

    /// The compact toolbar button to manually re-scan or show scan progress.
    private var scanToolbarButton: some View {
        Button {
            viewModel.scanForServers()
        } label: {
            if viewModel.isScanning {
                ProgressView()
            } else {
                Label("Scan", systemImage: "arrow.clockwise")
            }
        }
        .disabled(viewModel.isScanning)
    }

    /// The empty-state content shown while scanning, after a failure, or when no servers are found.
    @ViewBuilder
    private var emptyStateSection: some View {
        if viewModel.isScanning {
            ContentUnavailableView {
                ProgressView()
                    .controlSize(.large)
            } description: {
                Text("Scanning…")
            }
        } else if let errorMessage = viewModel.errorMessage {
            ContentUnavailableView {
                Label("Scan Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                scanAgainButton
            }
        } else {
            ContentUnavailableView {
                Label("No Servers Found", systemImage: "network.slash")
            } actions: {
                scanAgainButton
            }
        }
    }

    /// The retry button presented in idle or failed empty states.
    private var scanAgainButton: some View {
        Button("Scan Again") {
            viewModel.scanForServers()
        }
        .buttonStyle(.borderedProminent)
    }
}

// MARK: - MediaServerRow

/// Displays a single discovered DLNA media server row.
private struct MediaServerRow: View {
    /// The discovered media server to display.
    let server: DLNAMediaServer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(primaryTitle)
                    .font(.headline)

                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The most useful display title available for the server.
    private var primaryTitle: String {
        server.displayName
    }

    /// Concise supporting metadata shown below the main title.
    private var subtitle: String? {
        var parts: [String] = []

        for value in [server.manufacturer, server.modelName] {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !parts.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
            else {
                continue
            }
            parts.append(trimmed)
        }

        if parts.isEmpty, let host = server.location.host, !host.isEmpty {
            return host
        }

        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }
}

#Preview {
    NavigationStack {
        MediaServerView(
            viewModel: MediaServerViewModel(
                discoveredServers: [
                    DLNAMediaServer(
                        id: "preview-plex-server",
                        usn: "uuid:preview-plex-server::upnp:rootdevice",
                        location: URL(string: "http://192.168.1.50:32469/description.xml")!,
                        searchTarget: "urn:schemas-upnp-org:device:MediaServer:1",
                        serverHeader: "Plex Media Server/1.41.0.8994",
                        friendlyName: "Living Room Plex",
                        manufacturer: "Plex, Inc.",
                        modelName: "Plex Media Server",
                        contentDirectory: DLNAContentDirectoryService(
                            serviceType: "urn:schemas-upnp-org:service:ContentDirectory:1",
                            controlURL: URL(string: "http://192.168.1.50:32469/upnp/control/content_directory")!,
                            eventSubURL: URL(string: "http://192.168.1.50:32469/upnp/event/content_directory"),
                            scpdURL: URL(string: "http://192.168.1.50:32469/xml/content_directory.xml")
                        ),
                        isConfirmedMediaServer: true,
                        responseHeaders: [
                            "location": "http://192.168.1.50:32469/description.xml",
                            "server": "Plex Media Server/1.41.0.8994",
                        ]
                    ),
                ]
            )
        )
    }
    .environment(AppModel())
}
