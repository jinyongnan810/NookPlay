//
//  MKVSubtitleOverlayView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import SwiftUI

/// Renders active AetherEngine subtitle cues (plain text, styled rich text, and PGS/DVB/DVD bitmaps).
///
/// Always place this view inside the exact aspect-fitted rectangle of the video frame so
/// normalized `SubtitleImage.position` coordinates align accurately with the picture.
struct MKVSubtitleOverlayView: View {
    /// Subtitle cues currently active at the playback clock's `sourceTime`.
    let cues: [SubtitleCue]
    /// Scales text size proportionally to the host container (larger inside the 1920pt Nook screen).
    let containerWidth: CGFloat

    /// Font size derived proportionally from the rendered video width.
    private var fontSize: CGFloat {
        max(18, min(58, containerWidth * 0.03))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ForEach(cues) { cue in
                    cueView(cue, in: geometry.size)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .allowsHitTesting(false)
    }

    // MARK: Cue Rendering

    /// Dispatches each cue body to the appropriate bitmap or text renderer.
    @ViewBuilder
    private func cueView(_ cue: SubtitleCue, in size: CGSize) -> some View {
        switch cue.body {
        case let .image(image):
            bitmapCueView(image, in: size)
        case let .text(text):
            textCueContainer(Text(text), placement: cue.placement, in: size)
        case let .richText(runs):
            textCueContainer(buildRichText(runs), placement: cue.placement, in: size)
        }
    }

    /// Places a decoded PGS/DVB/DVD bitmap subtitle at its authored canvas coordinates.
    private func bitmapCueView(_ image: SubtitleImage, in size: CGSize) -> some View {
        let canvasRect = resolvedCanvasRect(for: image.canvasSize, in: size)
        let frameWidth = max(1, image.position.width * canvasRect.width)
        let frameHeight = max(1, image.position.height * canvasRect.height)
        let centerX = canvasRect.minX + image.position.midX * canvasRect.width
        let centerY = canvasRect.minY + image.position.midY * canvasRect.height

        return Image(decorative: image.cgImage, scale: 1.0)
            .interpolation(.high)
            .resizable()
            .frame(width: frameWidth, height: frameHeight)
            .position(x: centerX, y: centerY)
    }

    /// Maps a subtitle composition canvas width-aligned and center-anchored onto the video bounds.
    private func resolvedCanvasRect(for canvasSize: CGSize, in viewSize: CGSize) -> CGRect {
        guard canvasSize.width > 0, canvasSize.height > 0, viewSize.width > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }

        let scale = viewSize.width / canvasSize.width
        let mappedHeight = canvasSize.height * scale
        let originY = (viewSize.height - mappedHeight) * 0.5
        return CGRect(x: 0, y: originY, width: viewSize.width, height: mappedHeight)
    }

    /// Renders a styled or plain text subtitle anchored near the bottom (or ASS placement if present).
    private func textCueContainer(
        _ content: Text,
        placement: SubtitleTextPlacement?,
        in size: CGSize
    ) -> some View {
        let alignment = verticalAlignment(for: placement?.alignment)
        let horizontalPadding = max(24, size.width * 0.06)
        let verticalPadding = max(18, size.height * 0.055)

        return VStack {
            if alignment != .top {
                Spacer(minLength: 0)
            }

            content
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.9), radius: fontSize * 0.14, x: 0, y: 1)
                .padding(.horizontal, fontSize * 0.45)
                .padding(.vertical, fontSize * 0.2)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: fontSize * 0.28, style: .continuous))
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)

            if alignment == .top || alignment == .center {
                Spacer(minLength: 0)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// Combines styled `SubtitleTextRun` spans into a single attributed SwiftUI `Text`.
    private func buildRichText(_ runs: [SubtitleTextRun]) -> Text {
        runs.reduce(Text("")) { partial, run in
            var segment = Text(run.text)
            if run.isBold {
                segment = segment.bold()
            }
            if run.isItalic {
                segment = segment.italic()
            }
            if run.isUnderlined {
                segment = segment.underline()
            }
            if run.isStruckThrough {
                segment = segment.strikethrough()
            }
            if let color = run.color {
                segment = segment.foregroundStyle(
                    Color(
                        red: Double(color.r) / 255.0,
                        green: Double(color.g) / 255.0,
                        blue: Double(color.b) / 255.0
                    )
                )
            }
            return Text("\(partial)\(segment)")
        }
    }

    /// Maps ASS numpad alignment (`1`–`9`) to a vertical edge position.
    private func verticalAlignment(for numpadAlignment: Int?) -> VerticalAlignment {
        guard let numpadAlignment else {
            return .bottom
        }
        switch numpadAlignment {
        case 7, 8, 9:
            return .top
        case 4, 5, 6:
            return .center
        default:
            return .bottom
        }
    }
}
