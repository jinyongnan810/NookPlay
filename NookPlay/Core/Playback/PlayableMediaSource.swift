//
//  PlayableMediaSource.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import Foundation

/// A source of playable media that can be handed to the shared player flow.
///
/// Keeping this protocol small lets local, web, and DLNA items all feed the
/// same playback UI and persistence logic.
protocol PlayableMediaSource {
    /// The stable identifier used for resume persistence and recents.
    var playbackID: PlaybackItemID { get }
    /// The main display title for the media item.
    var title: String { get }
    /// A secondary label for the media item, when available.
    var subtitle: String? { get }
    /// The URL the player should open.
    var streamURL: URL { get }
}

/// Optical disc format served over HTTP `Range` by the Mac companion server.
enum DiscStreamKind: String, Codable, Sendable, Hashable {
    /// Blu-ray disc containing a `BDMV/` folder.
    case bluray
    /// DVD-Video disc containing a `VIDEO_TS/` folder.
    case dvd
}

/// Single file entry inside a remote virtual disc directory listing.
struct DiscStreamFile: Sendable, Hashable {
    /// Path relative to the disc root (e.g. `BDMV/PLAYLIST/00800.mpls`).
    let path: String
    /// Exact byte size of the file.
    let size: Int64
    /// Direct HTTP `Range`-capable URL serving this file's decrypted bytes.
    let url: URL
}

/// Describes a remote virtual DVD/Blu-ray disc streamed via `HTTPDiscDirectoryReader`.
struct DiscStreamDescriptor: Sendable, Hashable {
    /// Disc format (`bluray` or `dvd`).
    let kind: DiscStreamKind
    /// Human-readable disc volume label.
    let label: String
    /// Stable disc fingerprint used to keep resume positions isolated per disc.
    let fingerprint: String
    /// Complete directory listing fed to `AetherEngine`'s `HTTPDiscDirectoryReader`.
    let files: [DiscStreamFile]
}

/// A type-erased playable source used by views and view models.
struct AnyPlayableMediaSource: PlayableMediaSource {
    /// The stable identifier for this media item.
    let playbackID: PlaybackItemID
    /// The user-facing title for this media item.
    let title: String
    /// The optional subtitle shown alongside the title.
    let subtitle: String?
    /// The URL loaded by `AVPlayer`.
    let streamURL: URL
    /// A live security-scoped access session for local files, if one is required.
    ///
    /// Remote sources leave this as `nil`.
    let accessSession: SecurityScopedAccess?
    /// A retained cleanup token for resources that should live for the playback session.
    ///
    /// Local photo-library imports use this to delete temporary copied files when
    /// the player releases the source.
    let playbackLifetime: PlaybackLifetimeResource?
    /// Optional HTTP headers forwarded when creating `AVURLAsset` for authenticated streams.
    let requestHeaders: [String: String]?
    /// Whether the source should be treated as a live non-seekable stream by `AetherEngine`.
    let isLiveStream: Bool
    /// Optional remote virtual disc directory metadata for `HTTPDiscDirectoryReader`.
    let discDescriptor: DiscStreamDescriptor?

    /// Creates a type-erased playable media source.
    init(
        playbackID: PlaybackItemID,
        title: String,
        subtitle: String?,
        streamURL: URL,
        accessSession: SecurityScopedAccess?,
        playbackLifetime: PlaybackLifetimeResource?,
        requestHeaders: [String: String]? = nil,
        isLiveStream: Bool = false,
        discDescriptor: DiscStreamDescriptor? = nil
    ) {
        self.playbackID = playbackID
        self.title = title
        self.subtitle = subtitle
        self.streamURL = streamURL
        self.accessSession = accessSession
        self.playbackLifetime = playbackLifetime
        self.requestHeaders = requestHeaders
        self.isLiveStream = isLiveStream
        self.discDescriptor = discDescriptor
    }
}

/// A resource that should remain alive for the duration of a playback session.
protocol PlaybackLifetimeResource: AnyObject {}
