//
//  SenderTypes.swift
//  NookPlaySender
//

import Foundation
import NookPlayStreamProtocol
import ScreenCaptureKit

/// Quality and frame-rate presets selectable from the menu bar UI.
nonisolated enum StreamPreset: String, CaseIterable, Identifiable, Sendable {
    /// Balanced 1080p at 60 fps and 15 Mbps.
    case p1080_60
    /// Crisp 1440p at 60 fps and 25 Mbps.
    case p1440_60
    /// Up to 4K native resolution at 60 fps and 40 Mbps.
    case ultra4K_60

    /// Stable identifier for SwiftUI pickers.
    var id: String {
        rawValue
    }

    /// Short display title shown in the menu bar UI.
    var title: String {
        switch self {
        case .p1080_60: "1080p · 60 fps"
        case .p1440_60: "1440p · 60 fps"
        case .ultra4K_60: "4K · 60 fps"
        }
    }

    /// Maximum horizontal pixel dimension for this preset.
    var maxWidth: Int {
        switch self {
        case .p1080_60: 1920
        case .p1440_60: 2560
        case .ultra4K_60: 3840
        }
    }

    /// Maximum vertical pixel dimension for this preset.
    var maxHeight: Int {
        switch self {
        case .p1080_60: 1080
        case .p1440_60: 1440
        case .ultra4K_60: 2160
        }
    }

    /// Target capture and encoder frame rate in frames per second.
    var fps: Int {
        60
    }

    /// Target average video bitrate in bits per second.
    var targetBitrate: Int {
        switch self {
        case .p1080_60: 15_000_000
        case .p1440_60: 25_000_000
        case .ultra4K_60: 40_000_000
        }
    }
}

/// Top-level categories shown in the capture source selector.
enum CaptureSourceCategory: String, CaseIterable, Identifiable, Sendable {
    /// Entire physical or virtual macOS displays.
    case display
    /// Individual visible application windows.
    case window
    /// All windows belonging to a single running application.
    case application

    /// Stable identifier for segmented pickers.
    var id: String {
        rawValue
    }

    /// User-facing label for the category tab.
    var title: String {
        switch self {
        case .display: "Displays"
        case .window: "Windows"
        case .application: "Apps"
        }
    }
}

/// Lightweight, UI-friendly descriptor for a selectable `ScreenCaptureKit` source.
struct CaptureSourceItem: Identifiable, Hashable, Sendable {
    /// Discriminated identifier and underlying ScreenCaptureKit target key.
    enum Kind: Hashable, Sendable {
        /// Captures an entire display by `CGDirectDisplayID`.
        case display(displayID: CGDirectDisplayID)
        /// Captures a single window by `CGWindowID`.
        case window(windowID: CGWindowID)
        /// Captures all windows owned by a process on a specific display.
        case application(processID: pid_t, bundleIdentifier: String, displayID: CGDirectDisplayID)
    }

    /// Stable unique identifier derived from `kind`.
    let id: String
    /// Capture target classification and backing system ID.
    let kind: Kind
    /// Primary title displayed in the picker list.
    let title: String
    /// Secondary label describing resolution or owning app name.
    let subtitle: String
    /// Logical width reported by macOS in points or pixels.
    let width: Int
    /// Logical height reported by macOS in points or pixels.
    let height: Int

    /// Maps `kind` to its matching UI category tab.
    var category: CaptureSourceCategory {
        switch kind {
        case .display: .display
        case .window: .window
        case .application: .application
        }
    }
}

/// Snapshot of live capture and transport telemetry rendered in the menu bar popover.
struct SenderStreamStats: Sendable {
    /// Current encoded video width in pixels.
    var width = 0
    /// Current encoded video height in pixels.
    var height = 0
    /// Video frames encoded during the last sampling window.
    var fps = 0
    /// Approximate video bitrate in kilobits per second.
    var videoKbps = 0
    /// Approximate audio bitrate in kilobits per second.
    var audioKbps = 0
    /// Cumulative video frames dropped due to client backpressure.
    var droppedFrames = 0
    /// Names of currently connected Vision Pro receivers.
    var connectedClients: [String] = []
}

/// Encoded video frame ready to be wrapped in a `StreamPacket` and sent over TCP.
struct EncodedVideoChunk: Sendable {
    /// Active video codec used to produce `naluData`.
    let codec: StreamVideoCodec
    /// Presentation timestamp in microseconds on the capture clock.
    let presentationTimeMicroseconds: Int64
    /// Whether this frame is an independently decodable sync/IDR frame.
    let isKeyframe: Bool
    /// Length-prefixed `hvcc`/`avcc` sample payload bytes.
    let naluData: Data
    /// Serialized parameter-set config payload, attached on keyframes or codec changes.
    let configData: Data?
}

/// Encoded AAC-LC audio access unit ready to be framed and transmitted.
struct EncodedAudioChunk: Sendable {
    /// Presentation timestamp in microseconds on the capture clock.
    let presentationTimeMicroseconds: Int64
    /// Raw AAC-LC access unit bytes.
    let data: Data
}

/// Errors produced by `CaptureSourceProvider` when querying or resolving sources.
enum CaptureSourceError: LocalizedError, Sendable {
    /// The selected display, window, or application no longer exists on screen.
    case sourceUnavailable
    /// ScreenCaptureKit reported no displays available for capture.
    case noDisplaysAvailable

    /// Human-readable error message surfaced in the menu bar UI.
    var errorDescription: String? {
        switch self {
        case .sourceUnavailable:
            "The selected display, window, or app is no longer available."
        case .noDisplaysAvailable:
            "No capturable displays were found."
        }
    }
}
