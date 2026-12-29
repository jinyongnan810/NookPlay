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
    /// Discovers Mac disc companion servers advertising `_nookplay-disc._tcp`.
    @State private var discViewModel = DiscServerViewModel()
    /// Controls presentation of the direct HTTP stream URL sheet.
    @State private var isDirectURLSheetPresented = false
    /// Deferred stream source presented after the URL sheet finishes dismissing.
    @State private var pendingDirectSource: AnyPlayableMediaSource?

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
            DiscServerSectionView(viewModel: discViewModel) { discSource in
                appModel.presentMKVPlayer(for: discSource)
            }

            if let errorMessage = viewModel.errorMessage, !viewModel.discoveredServers.isEmpty {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }

            if !viewModel.discoveredServers.isEmpty {
                Section(discViewModel.endpoints.isEmpty ? "" : "Media Servers") {
                    ForEach(viewModel.discoveredServers) { server in
                        NavigationLink {
                            MediaServerBrowserView(server: server)
                        } label: {
                            MediaServerRow(server: server)
                        }
                    }
                }
            }
        }
        .overlay {
            if viewModel.discoveredServers.isEmpty, discViewModel.endpoints.isEmpty {
                emptyStateSection
            }
        }
        .navigationTitle("Media Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                directURLToolbarButton
            }
            ToolbarItem(placement: .primaryAction) {
                scanToolbarButton
            }
        }
        .sheet(isPresented: $isDirectURLSheetPresented, onDismiss: presentPendingDirectSource) {
            DirectStreamURLSheet(
                onPlay: { source in
                    pendingDirectSource = source
                },
                onAddDiscServer: { baseURL in
                    Task {
                        await discViewModel.setManualServer(baseURL: baseURL)
                    }
                }
            )
        }
        .refreshable {
            discViewModel.refresh()
            await viewModel.refreshServers()
        }
        .task {
            // Only auto-scan on initial mount when the Server tab is actually active.
            guard appModel.selectedTab == .mediaServer else {
                return
            }
            discViewModel.startIfNeeded()
            viewModel.scanIfNeeded()
        }
        .onChange(of: appModel.selectedTab) { oldTab, newTab in
            // Auto-scan whenever switching back to the Server tab from another tab.
            if oldTab != .mediaServer, newTab == .mediaServer {
                discViewModel.refresh()
                viewModel.scanForServers()
            }
        }
        .onChange(of: discViewModel.discovery.discoveredServers) { _, newServers in
            for server in newServers where discViewModel.manifests[server.id] == nil && !discViewModel.loadingIDs.contains(server.id) {
                Task {
                    await discViewModel.refreshManifest(for: server)
                }
            }
        }
    }

    // MARK: Sections

    /// Launches the queued direct stream source once the URL sheet has dismissed cleanly.
    private func presentPendingDirectSource() {
        guard let source = pendingDirectSource else {
            return
        }
        pendingDirectSource = nil
        appModel.presentMKVPlayer(for: source)
    }

    /// The compact toolbar button to open a direct HTTP stream or disc URL.
    private var directURLToolbarButton: some View {
        Button {
            isDirectURLSheetPresented = true
        } label: {
            Label("Open URL", systemImage: "link.badge.plus")
        }
    }

    /// The compact toolbar button to manually re-scan or show scan progress.
    private var scanToolbarButton: some View {
        Button {
            discViewModel.refresh()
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

// MARK: - DirectStreamURLSheet

/// Prompts for a direct HTTP/HTTPS stream URL and routes it through `AetherEngine`.
private struct DirectStreamURLSheet: View {
    // MARK: Environment

    /// Dismiss action for closing the sheet after cancel or launch.
    @Environment(\.dismiss) private var dismiss

    // MARK: Persisted Input

    /// Last entered direct stream URL persisted across launches for quick re-testing.
    @AppStorage("directStreamLastURL") private var urlString = ""
    /// Whether to mark the stream as live (disables seeking and resume persistence).
    @AppStorage("directStreamIsLive") private var isLiveStream = true

    // MARK: Local State

    /// Validation feedback shown when the entered URL is empty or unsupported.
    @State private var validationError: String?

    // MARK: Callback

    /// Invoked with the constructed media source when the user starts playback.
    let onPlay: (AnyPlayableMediaSource) -> Void
    /// Invoked when the user saves the URL as a manual Mac disc companion server.
    let onAddDiscServer: (URL) -> Void

    // MARK: Body

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField("http://192.168.11.4:8080/stream/00668.m2ts", text: $urlString)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(submit)

                        if !urlString.isEmpty {
                            Button {
                                urlString = ""
                                validationError = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear URL")
                        }
                    }

                    if let validationError {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Stream or Disc Server URL")
                } footer: {
                    Text("Enter a direct stream URL (.m2ts, .mkv, .iso) or a Mac disc server address like http://192.168.11.4:8080.")
                }

                Section {
                    Toggle("Live stream", isOn: $isLiveStream)
                } footer: {
                    Text("Keep enabled for non-seekable live streams. Turn off for seekable HTTP Range URLs.")
                }

                Section {
                    Button {
                        addDiscServer()
                    } label: {
                        Label("Save as Disc Server", systemImage: "opticaldiscdrive")
                    }
                } footer: {
                    Text("Use this if Bonjour doesn't find your Mac automatically (queries /v1/disc for full titles, chapters, and seeking).")
                }
            }
            .navigationTitle("Open Stream URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Play", action: submit)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: Validation & Launch

    /// Validates and saves the entered host as a manual Mac disc companion server.
    private func addDiscServer() {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else {
            validationError = "Please enter a valid http:// or https:// URL."
            return
        }
        validationError = nil
        dismiss()
        onAddDiscServer(url)
    }

    /// Validates the entered URL, builds an `AnyPlayableMediaSource`, and starts playback.
    private func submit() {
        // Step 1: Trim whitespace and verify an HTTP(S) URL with a non-empty host.
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else {
            validationError = "Please enter a valid http:// or https:// URL."
            return
        }

        // Step 2: Derive a readable display title from the URL path or host.
        let lastComponent = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (lastComponent.isEmpty || lastComponent == "/") ? host : lastComponent

        // Step 3: Build the source and dismiss before presenting the player cover.
        let source = AnyPlayableMediaSource(
            playbackID: PlaybackItemID(
                sourceType: .dlna,
                rawID: "direct::\(url.absoluteString)"
            ),
            title: title,
            subtitle: host,
            streamURL: url,
            accessSession: nil,
            playbackLifetime: nil,
            isLiveStream: isLiveStream
        )

        validationError = nil
        dismiss()
        onPlay(source)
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
