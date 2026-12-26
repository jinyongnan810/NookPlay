//
//  MacStreamView.swift
//  NookPlay
//

import SwiftUI

/// Top-level tab listing Macs advertising NookPlay Sender on the local network.
struct MacStreamView: View {
    // MARK: Environment & State

    /// Shared app state presenting the full-screen Mac stream receiver.
    @Environment(AppModel.self) private var appModel
    /// Bonjour browser discovering `_nookplaystream._tcp` services.
    @State private var browser = MacSenderBrowser()

    // MARK: Body

    var body: some View {
        Group {
            if let errorMessage = browser.errorMessage {
                ContentUnavailableView {
                    Label("Discovery Error", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") {
                        browser.restart()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if browser.senders.isEmpty {
                ContentUnavailableView {
                    Label("No Macs Found", systemImage: "laptopcomputer")
                } description: {
                    Text("Open NookPlay Sender on your Mac, choose a display or window, and click Start Streaming.")
                } actions: {
                    HStack(spacing: 12) {
                        if browser.isBrowsing {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Refresh") {
                            browser.restart()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                List(browser.senders) { sender in
                    Button {
                        appModel.presentMacStream(for: sender)
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: "laptopcomputer")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 40)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(sender.name)
                                    .font(.headline)

                                Text("Tap to connect · Video & Audio")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Mac")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    browser.restart()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            browser.start()
        }
        .onDisappear {
            browser.stop()
        }
    }
}

#Preview {
    NavigationStack {
        MacStreamView()
    }
    .environment(AppModel())
}
