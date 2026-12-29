//
//  PlaybackSourceType.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import Foundation

/// Identifies the origin of a playable media item for persistence and routing.
enum PlaybackSourceType: String, Codable, Sendable {
    /// Local file picked from Files, iCloud Drive, or Photos.
    case local
    /// Stream discovered through the in-app web browser.
    case web
    /// Media served by a DLNA/UPnP server or direct HTTP URL.
    case dlna
    /// Virtual DVD or Blu-ray disc streamed from the Mac companion server.
    case disc
}
