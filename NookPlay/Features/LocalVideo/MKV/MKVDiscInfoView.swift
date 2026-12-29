//
//  MKVDiscInfoView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import SwiftUI

/// Custom `"Disc"` tab hosted inside `AVPlayerViewController.customInfoViewControllers`
/// for DVD/Blu-ray sources, exposing title switching and chapter jumps.
struct MKVDiscInfoView: View {
    /// Active playback view model supplying discovered disc titles and chapters.
    let viewModel: MKVPlayerViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !viewModel.discTitles.isEmpty {
                    titlesSection
                }

                if !viewModel.discChapters.isEmpty {
                    chaptersSection
                }
            }
            .padding(16)
        }
    }

    // MARK: Sections

    /// Selectable list of titles discovered on the disc (sorted longest first by AetherEngine).
    private var titlesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Titles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            ForEach(viewModel.discTitles) { title in
                let isSelected = viewModel.selectedDiscTitle?.id == title.id
                Button {
                    viewModel.selectDiscTitle(id: title.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.clear)
                            .frame(width: 20)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(title.name)
                                .font(.body.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text(titleDetail(title))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? .white.opacity(0.14) : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Selectable list of chapters for the currently playing title.
    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Chapters")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            ForEach(viewModel.discChapters) { chapter in
                Button {
                    viewModel.selectDiscChapter(id: chapter.id)
                } label: {
                    HStack(spacing: 12) {
                        Text(Self.formatTimestamp(chapter.startSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 54, alignment: .leading)

                        Text(chapter.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Formatting

    /// Formats duration and chapter count metadata for a disc title row.
    private func titleDetail(_ title: TitleInfo) -> String {
        var parts = [Self.formatTimestamp(title.durationSeconds)]
        if title.chapterCount > 0 {
            parts.append("\(title.chapterCount) ch")
        }
        if let playlist = title.playlist, !playlist.isEmpty {
            parts.append(playlist)
        }
        return parts.joined(separator: " • ")
    }

    /// Formats seconds as `m:ss` or `h:mm:ss`.
    static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else {
            return "0:00"
        }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
