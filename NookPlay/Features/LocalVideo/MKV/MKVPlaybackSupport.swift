//
//  MKVPlaybackSupport.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Foundation
import UniformTypeIdentifiers

/// Helpers for recognizing Matroska (`.mkv`) media so normal `AVPlayer` playback remains untouched.
enum MKVPlaybackSupport {
    /// File extensions routed through the `AetherEngine` MKV playback path.
    static let fileExtensions: Set<String> = ["mkv", "mk3d"]

    /// MIME types reported by DLNA servers for Matroska video streams.
    static let mimeTypes: Set<String> = [
        "video/x-matroska",
        "video/matroska",
    ]

    /// `UTType` representing Matroska video files for the system file importer.
    static let matroskaUTType: UTType = .init(filenameExtension: "mkv")
        ?? UTType(mimeType: "video/x-matroska")
        ?? .data

    /// File importer content types exposing both standard movies and `.mkv` files.
    static var supportedFileImporterContentTypes: [UTType] {
        var types: [UTType] = [.movie]
        if !types.contains(matroskaUTType) {
            types.append(matroskaUTType)
        }
        return types
    }

    /// Returns `true` when the given URL, filename, or MIME type identifies an MKV video.
    static func isMKV(
        url: URL,
        displayFilename: String? = nil,
        mimeType: String? = nil
    ) -> Bool {
        // Step 1: Check explicit MIME type from DLNA or server metadata.
        if let normalizedMime = mimeType?
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            mimeTypes.contains(normalizedMime)
        {
            return true
        }

        // Step 2: Check the URL path extension directly.
        let urlExtension = url.pathExtension.lowercased()
        if fileExtensions.contains(urlExtension) {
            return true
        }

        // Step 3: Fall back to a display filename extension (helpful for query-string stream URLs).
        if let displayFilename {
            let filenameExtension = URL(fileURLWithPath: displayFilename).pathExtension.lowercased()
            if fileExtensions.contains(filenameExtension) {
                return true
            }
        }

        return false
    }

    /// Checks filename hints for 180° side-by-side stereo MKVs without invoking MP4 box scanning.
    static func hasStereo180FilenameHint(_ filename: String?) -> Bool {
        guard let lowered = filename?.lowercased(), !lowered.isEmpty else {
            return false
        }

        let markers = [
            "vr180", "180sbs", "sbs180", "180lr", "lr180",
            "180x180", "hsbs", "fsbs", "sbs_180", "180_sbs",
        ]
        return markers.contains { lowered.contains($0) }
    }
}
