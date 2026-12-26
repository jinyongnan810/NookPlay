//
//  WebHistoryStore.swift
//  NookPlay
//
//  Created by Codex on 2026/12/26.
//

import Foundation
import Observation

/// A single recently visited webpage stored for quick reopening in the Web tab.
struct WebHistoryEntry: Identifiable, Codable, Hashable, Sendable {
    /// The visited page URL.
    let url: URL
    /// The page title observed when the URL was visited.
    let title: String
    /// Timestamp of the most recent visit.
    let visitedAt: Date

    /// Stable canonical identifier so trailing slashes, host casing, or fragments collapse cleanly.
    var id: String {
        WebHistoryStore.canonicalKey(for: url)
    }

    /// Readable title falling back to host or full URL when the page has no title yet.
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }

        return url.host ?? url.absoluteString
    }
}

/// Persists the most recent web browsing history entries (up to 5 links).
@MainActor
@Observable
final class WebHistoryStore {
    // MARK: Constants

    /// Maximum number of recent history links retained.
    static let maxEntryCount = 5
    /// `UserDefaults` key storing the encoded history array.
    private static let storageKey = "webBrowseHistory"

    // MARK: Observable State

    /// Recent visited links ordered newest first.
    private(set) var entries: [WebHistoryEntry] = []

    // MARK: Private State

    /// Backing defaults store used to persist entries across launches.
    @ObservationIgnored
    private let userDefaults: UserDefaults

    // MARK: Initialization

    /// Creates a history store backed by the given `UserDefaults` instance.
    ///
    /// - Parameter userDefaults: The defaults store for persistence.
    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        entries = Self.loadEntries(from: userDefaults)
    }

    // MARK: Public Actions

    /// Records a visit, keeping an existing title when the new title is empty and capping at 5 items.
    ///
    /// - Parameters:
    ///   - url: The visited HTTP/HTTPS URL.
    ///   - title: The observed page title, if available.
    func record(url: URL, title: String?) {
        // Step 1: Accept only valid HTTP/HTTPS web URLs.
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme)
        else {
            return
        }

        // Step 2: Compute a canonical key and preserve a prior non-empty title if needed.
        let key = Self.canonicalKey(for: url)
        let normalizedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingTitle = entries.first { $0.id == key }?.title ?? ""
        let resolvedTitle = normalizedTitle.isEmpty ? existingTitle : normalizedTitle

        // Step 3: Move the entry to the front, deduplicate by canonical key, and cap at 5 items.
        let updatedEntry = WebHistoryEntry(url: url, title: resolvedTitle, visitedAt: .now)
        var nextEntries = entries.filter { $0.id != key }
        nextEntries.insert(updatedEntry, at: 0)
        if nextEntries.count > Self.maxEntryCount {
            nextEntries = Array(nextEntries.prefix(Self.maxEntryCount))
        }

        entries = nextEntries
        persist()
    }

    /// Produces a normalized key for deduplicating equivalent URLs (host casing, trailing slash, fragment).
    ///
    /// - Parameter url: The URL to normalize.
    /// - Returns: A canonical string key suitable for equality checks.
    static func canonicalKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }

        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil

        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80)
        {
            components.port = nil
        }

        var path = components.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path == "/" ? "" : path

        return components.string ?? url.absoluteString
    }

    /// Removes all saved browse history entries.
    func clear() {
        entries.removeAll()
        persist()
    }

    // MARK: Persistence Helpers

    /// Loads previously saved entries from `UserDefaults`, collapsing any legacy duplicates.
    private static func loadEntries(from userDefaults: UserDefaults) -> [WebHistoryEntry] {
        guard let data = userDefaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([WebHistoryEntry].self, from: data)
        else {
            return []
        }

        var seenKeys: Set<String> = []
        var uniqueEntries: [WebHistoryEntry] = []

        for entry in decoded {
            let key = canonicalKey(for: entry.url)
            guard seenKeys.insert(key).inserted else {
                continue
            }
            uniqueEntries.append(entry)
            if uniqueEntries.count == maxEntryCount {
                break
            }
        }

        return uniqueEntries
    }

    /// Encodes and saves the current entries list to `UserDefaults`.
    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else {
            return
        }

        userDefaults.set(data, forKey: Self.storageKey)
    }
}
