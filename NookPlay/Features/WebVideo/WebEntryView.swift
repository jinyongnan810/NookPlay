//
//  WebEntryView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import SwiftUI

/// The entry screen for the app's web video flow.
struct WebEntryView: View {
    /// Shared app state retaining the Web tab navigation stack across VR window dismissal.
    @Environment(AppModel.self) private var appModel
    /// The persisted URL text shown when the user returns to the web entry screen.
    @AppStorage("webVideoPrefilledAddress") private var storedAddressText = ""

    // MARK: State

    /// The free-form URL text entered by the user.
    @State private var addressText = ""
    /// The latest validation error for URL entry.
    @State private var errorMessage: String?

    // MARK: Body

    var body: some View {
        ScrollView {
            VStack(alignment: .center, spacing: 28) {
                ContentUnavailableView {
                    Label("Web Video", systemImage: "globe")
                } description: {
                    Text("Open a video website in an in-app browser with native web navigation controls.")
                } actions: {
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            TextField("Enter website URL", text: $addressText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onSubmit {
                                    openRequestedURL()
                                }

                            if !addressText.isEmpty {
                                Button {
                                    addressText = ""
                                    storedAddressText = ""
                                    errorMessage = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear URL")
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                        .frame(minWidth: 280, idealWidth: 420, maxWidth: 520)

                        Button("Open") {
                            openRequestedURL()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 680)

                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                if !appModel.webHistoryStore.pinnedEntries.isEmpty {
                    pinnedSection
                        .frame(maxWidth: 680)
                        .padding(.horizontal, 24)
                }

                if !appModel.webHistoryStore.entries.isEmpty {
                    recentHistorySection
                        .frame(maxWidth: 680)
                        .padding(.horizontal, 24)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 32)
        }
        .navigationTitle("Web Video")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if addressText.isEmpty {
                addressText = storedAddressText
            }
        }
    }

    // MARK: Subviews

    /// Displays user-pinned web links for one-tap reopening.
    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Pinned", systemImage: "star.fill")
                .font(.headline)

            VStack(spacing: 8) {
                ForEach(appModel.webHistoryStore.pinnedEntries) { entry in
                    linkListRow(for: entry)
                }
            }
        }
    }

    /// Displays up to 5 recently visited web links for one-tap reopening.
    private var recentHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Recent", systemImage: "clock")
                    .font(.headline)

                Spacer()

                Button("Clear", role: .destructive) {
                    appModel.webHistoryStore.clear()
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }

            VStack(spacing: 8) {
                ForEach(appModel.webHistoryStore.entries) { entry in
                    linkListRow(for: entry)
                }
            }
        }
    }

    /// Renders a single clickable row used by both the Pinned and Recent sections.
    ///
    /// - Parameter entry: The saved link entry to display.
    private func linkListRow(for entry: WebHistoryEntry) -> some View {
        Button {
            openHistoryEntry(entry)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.displayTitle)
                    .font(.body)
                    .lineLimit(1)

                Text(entry.url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Actions

    /// Validates the entered address and pushes the browser screen when valid.
    private func openRequestedURL() {
        guard let normalizedURL = WebBrowserViewModel.normalizedURL(from: addressText) else {
            errorMessage = "Enter a valid website address."
            return
        }

        let trimmedAddressText = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        storedAddressText = trimmedAddressText.isEmpty ? normalizedURL.absoluteString : trimmedAddressText
        addressText = storedAddressText
        errorMessage = nil
        appModel.openWebDestination(normalizedURL)
    }

    /// Reopens a link selected from recent browse history.
    ///
    /// - Parameter entry: The history item tapped by the user.
    private func openHistoryEntry(_ entry: WebHistoryEntry) {
        addressText = entry.url.absoluteString
        storedAddressText = entry.url.absoluteString
        errorMessage = nil
        appModel.openWebDestination(entry.url)
    }
}

#Preview {
    NavigationStack {
        WebEntryView()
    }
    .environment(AppModel())
}
