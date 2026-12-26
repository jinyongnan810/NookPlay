//
//  MenuBarView.swift
//  NookPlaySender
//

import AppKit
import SwiftUI

/// Compact menu bar popover allowing users to select a Mac source, configure A/V, and stream.
struct MenuBarView: View {
    /// Shared sender state driving capture, encoding, and live stats.
    @Bindable var model: SenderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            if model.needsScreenRecordingPermission {
                permissionBanner
            }

            if let errorMessage = model.errorMessage, !model.needsScreenRecordingPermission {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            sourceSection
            settingsSection

            if model.isStreaming {
                statsRow
            }

            Divider()
            actionRow
        }
        .padding(16)
        .frame(width: 340)
        .task {
            await model.refreshSources()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task {
                await model.refreshSources()
            }
        }
        .onChange(of: model.selectedCategory) { _, newCategory in
            if newCategory == .window || newCategory == .application {
                Task {
                    await model.refreshSources()
                }
            }
        }
    }

    // MARK: Subviews

    /// Displays app title and a live status indicator dot.
    private var headerRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text("NookPlay Sender")
                    .font(.headline)

                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                Task {
                    await model.refreshSources()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(model.isBusy)
            .help("Refresh displays, windows, and apps")
        }
    }

    /// Prompts the user to grant Screen & System Audio Recording permission when denied.
    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Screen Recording permission required", systemImage: "lock.shield")
                .font(.caption.weight(.semibold))

            Text("Enable NookPlay Sender under Privacy & Security → Screen & System Audio Recording, then refresh.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open System Settings") {
                model.openScreenRecordingSettings()
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Segmented category selector and scrollable list of capturable sources.
    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Source Type", selection: $model.selectedCategory) {
                ForEach(CaptureSourceCategory.allCases) { category in
                    Text(category.title).tag(category)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ScrollView {
                LazyVStack(spacing: 4) {
                    if model.filteredSources.isEmpty {
                        Text("No \(model.selectedCategory.title.lowercased()) available")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(model.filteredSources) { source in
                            sourceRow(for: source)
                        }
                    }
                }
                .padding(4)
            }
            .frame(height: 180)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Renders a single selectable display, window, or application row.
    private func sourceRow(for source: CaptureSourceItem) -> some View {
        let isSelected = model.selectedSource?.id == source.id

        return Button {
            model.selectSource(source)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: iconName(for: source.category))
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(source.title)
                        .font(.callout)
                        .lineLimit(1)

                    Text(source.subtitle)
                        .font(.caption2)
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .foregroundStyle(isSelected ? .white : .primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Quality preset picker and audio capture toggle.
    private var settingsSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Quality")
                    .font(.callout)
                Spacer()
                Picker("Quality", selection: $model.selectedPreset) {
                    ForEach(StreamPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: model.selectedPreset) { _, _ in
                    Task {
                        await model.applyLiveConfigurationUpdate()
                    }
                }
            }

            Toggle("Capture Audio (48 kHz Stereo AAC)", isOn: $model.isAudioEnabled)
                .font(.callout)
                .onChange(of: model.isAudioEnabled) { _, _ in
                    Task {
                        await model.applyLiveConfigurationUpdate()
                    }
                }
        }
    }

    /// Compact live telemetry line shown while actively streaming.
    private var statsRow: some View {
        HStack(spacing: 12) {
            Text("\(model.stats.width)×\(model.stats.height)")
            Text("\(model.stats.fps) fps")
            Text(String(format: "%.1f Mbps", Double(model.stats.videoKbps) / 1000.0))
            if model.isAudioEnabled {
                Text("\(model.stats.audioKbps) kbps ♪")
            }
            Spacer()
            if model.stats.droppedFrames > 0 {
                Text("Drop \(model.stats.droppedFrames)")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Primary stream toggle and Quit buttons.
    private var actionRow: some View {
        HStack {
            Button(model.isStreaming ? "Stop Streaming" : "Start Streaming") {
                Task {
                    if model.isStreaming {
                        await model.stopStreaming()
                    } else {
                        await model.startStreaming()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isStreaming ? .red : .accentColor)
            .disabled(model.isBusy)

            Spacer()

            Button("Quit") {
                Task {
                    await model.stopStreaming()
                    NSApplication.shared.terminate(nil)
                }
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: Helpers

    /// Indicator color reflecting idle, advertising, and active receiver states.
    private var statusColor: Color {
        guard model.isStreaming else {
            return .gray
        }

        return model.stats.connectedClients.isEmpty ? .orange : .green
    }

    /// Returns an SF Symbol representing each source category.
    private func iconName(for category: CaptureSourceCategory) -> String {
        switch category {
        case .display: "display"
        case .window: "macwindow"
        case .application: "app.dashed"
        }
    }
}
