//
//  DiscServerModels.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Foundation

/// Identifies a discovered or manually added Mac disc companion server.
struct DiscServerEndpoint: Identifiable, Hashable, Codable, Sendable {
    /// Stable identifier derived from the server base URL string.
    var id: String {
        baseURL.absoluteString
    }

    /// Friendly display name advertised by Bonjour or entered manually.
    let name: String
    /// Base HTTP URL of the server (for example `http://192.168.11.4:8080`).
    let baseURL: URL
    /// Whether this server was added manually rather than discovered via Bonjour.
    let isManual: Bool
}

/// Readiness state reported by `GET /v1/disc`.
enum DiscManifestStatus: String, Codable, Sendable {
    /// A playable disc is mounted and ready for HTTP `Range` streaming.
    case ready
    /// No optical disc is currently mounted on the Mac.
    case empty
    /// A disc is mounted, but decryption or initialization failed.
    case error
}

/// Single file entry returned in the `/v1/disc` JSON manifest.
struct DiscManifestFile: Codable, Sendable, Hashable {
    /// Path relative to the disc root (e.g., `BDMV/PLAYLIST/00800.mpls`).
    let path: String
    /// Exact byte length of the file.
    let size: Int64
}

/// JSON payload returned by `GET /v1/disc` on the Mac companion server.
struct DiscManifest: Codable, Sendable, Hashable {
    /// Current status of the remote optical drive.
    let status: DiscManifestStatus
    /// Optional server display name echoed by the companion process.
    let serverName: String?
    /// Disc format (`bluray` or `dvd`), present when a disc is mounted.
    let kind: DiscStreamKind?
    /// Mounted disc volume label.
    let label: String?
    /// Stable hash uniquely identifying the disc contents.
    let fingerprint: String?
    /// Optional server-side error description when `status == .error`.
    let error: String?
    /// Full list of files inside `BDMV/` or `VIDEO_TS/`.
    let files: [DiscManifestFile]

    /// Builds a playable `AnyPlayableMediaSource` backed by `HTTPDiscDirectoryReader`.
    func makeMediaSource(baseURL: URL, fallbackName: String) -> AnyPlayableMediaSource? {
        guard status == .ready,
              let kind,
              !files.isEmpty
        else {
            return nil
        }

        // Step 1: Resolve each relative disc path to its percent-encoded `/v1/files/` URL.
        let resolvedFiles: [DiscStreamFile] = files.compactMap { entry in
            var fileURL = baseURL.appendingPathComponent("v1").appendingPathComponent("files")
            for component in entry.path.split(separator: "/") {
                fileURL.appendPathComponent(String(component))
            }
            return DiscStreamFile(path: entry.path, size: entry.size, url: fileURL)
        }

        guard !resolvedFiles.isEmpty else {
            return nil
        }

        // Step 2: Build the stable disc identity and descriptor used by `MKVPlayerViewModel`.
        let discLabel = (label?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? fallbackName
        let discFingerprint = fingerprint ?? "\(kind.rawValue)-\(discLabel)-\(resolvedFiles.count)"
        let descriptor = DiscStreamDescriptor(
            kind: kind,
            label: discLabel,
            fingerprint: discFingerprint,
            files: resolvedFiles
        )

        return AnyPlayableMediaSource(
            playbackID: PlaybackItemID(sourceType: .disc, rawID: discFingerprint),
            title: discLabel,
            subtitle: kind == .bluray ? "Blu-ray Disc" : "DVD-Video",
            streamURL: baseURL.appendingPathComponent("v1").appendingPathComponent("disc"),
            accessSession: nil,
            playbackLifetime: nil,
            discDescriptor: descriptor
        )
    }
}
