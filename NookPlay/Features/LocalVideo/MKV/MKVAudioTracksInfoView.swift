//
//  MKVAudioTracksInfoView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import SwiftUI

/// Custom `"Audio"` tab hosted inside `AVPlayerViewController.customInfoViewControllers` for MKV playback.
///
/// Replaces AVKit's built-in loopback audio menu (which mislabels untagged tracks and marks all
/// entries checked) with an exact single-selection list showing codec and channel layout badges.
struct MKVAudioTracksInfoView: View {
    /// Active MKV playback view model supplying discovered tracks and selection state.
    let viewModel: MKVPlayerViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(Array(viewModel.audioTracks.enumerated()), id: \.element.id) { offset, track in
                    let isSelected = viewModel.activeAudioTrackIndex == track.id
                    Button {
                        viewModel.selectAudioTrack(index: track.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.clear)
                                .frame(width: 20)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(MKVPlayerViewModel.audioTrackTitle(track, fallbackIndex: offset + 1))
                                    .font(.body.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(MKVPlayerViewModel.audioTrackFormatDetail(track))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            if let badge = MKVPlayerViewModel.audioTrackBadge(track) {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.white.opacity(isSelected ? 0.22 : 0.12), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? .white.opacity(0.14) : .clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
    }
}
