//
//  MKVTrackPreferencesStore.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Foundation

/// Persisted per-video audio and subtitle track choices for MKV playback.
nonisolated struct MKVTrackPreference: Codable, Equatable, Sendable {
    /// Last selected FFmpeg audio stream ID for this video, if any.
    var audioTrackID: Int?
    /// Last selected FFmpeg subtitle stream ID for this video, if any.
    var subtitleTrackID: Int?
    /// Last selected subtitle language tag so `.loopback` can mark it `DEFAULT=YES` on reopen.
    var subtitleLanguage: String?
    /// Explicit per-video subtitle toggle (`nil` defers to the global default-on setting).
    var subtitlesEnabled: Bool?
}

/// Persists global MKV subtitle default state and per-video audio/subtitle selections.
///
/// Mirrors `PlaybackProgressStore`'s JSON file layout under `Application Support/NookPlay/`
/// so track preferences remain isolated from normal `AVPlayer` playback.
actor MKVTrackPreferencesStore {
    // MARK: Constants

    /// `UserDefaults` key storing whether MKV subtitles default to on for new videos.
    private static let subtitlesEnabledByDefaultKey = "mkvSubtitlesEnabledByDefault"
    /// Filename holding per-video audio and subtitle track selections.
    private static let preferencesFileName = "mkv-track-preferences.json"

    // MARK: Dependencies

    /// File manager used to read and atomically write the preferences JSON file.
    private let fileManager: FileManager
    /// Backing JSON file URL under `Application Support/NookPlay/`.
    private let fileURL: URL
    /// Defaults store persisting the global subtitle default-on toggle.
    private let userDefaults: UserDefaults

    // MARK: Initialization

    /// Creates a store backed by `Application Support/NookPlay/mkv-track-preferences.json`.
    init(
        fileManager: FileManager = .default,
        userDefaults: UserDefaults = .standard
    ) {
        self.fileManager = fileManager
        self.userDefaults = userDefaults

        let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directoryURL = appSupportURL.appendingPathComponent("NookPlay", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent(Self.preferencesFileName)
    }

    // MARK: Global Subtitle Default

    /// Returns whether MKV subtitles should start enabled for videos without a saved override.
    func isSubtitlesEnabledByDefault() -> Bool {
        if userDefaults.object(forKey: Self.subtitlesEnabledByDefaultKey) == nil {
            return true
        }
        return userDefaults.bool(forKey: Self.subtitlesEnabledByDefaultKey)
    }

    /// Persists the global default-on toggle remembered from the user's latest subtitle toggle.
    func setSubtitlesEnabledByDefault(_ enabled: Bool) {
        userDefaults.set(enabled, forKey: Self.subtitlesEnabledByDefaultKey)
    }

    // MARK: Per-Video Track Preferences

    /// Loads the saved audio/subtitle selection for the specified video, if any.
    func loadPreference(for itemID: PlaybackItemID) -> MKVTrackPreference? {
        loadAllPreferences()[itemID.storageKey]
    }

    /// Saves the selected audio stream ID for the specified video.
    func saveAudioTrackID(_ trackID: Int, for itemID: PlaybackItemID) {
        var all = loadAllPreferences()
        var preference = all[itemID.storageKey] ?? MKVTrackPreference()
        preference.audioTrackID = trackID
        all[itemID.storageKey] = preference
        persist(all)
    }

    /// Saves the selected subtitle state for the specified video and updates the global default.
    func saveSubtitleSelection(
        trackID: Int?,
        language: String? = nil,
        enabled: Bool,
        for itemID: PlaybackItemID
    ) {
        var all = loadAllPreferences()
        var preference = all[itemID.storageKey] ?? MKVTrackPreference()
        preference.subtitlesEnabled = enabled
        preference.subtitleTrackID = enabled ? trackID : nil
        preference.subtitleLanguage = enabled ? language : nil
        all[itemID.storageKey] = preference
        persist(all)
        setSubtitlesEnabledByDefault(enabled)
    }

    // MARK: Private Persistence

    /// Reads all stored per-video preferences from disk, returning empty on missing or invalid JSON.
    private func loadAllPreferences() -> [String: MKVTrackPreference] {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return [:]
        }

        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode([String: MKVTrackPreference].self, from: data)
        } catch {
            return [:]
        }
    }

    /// Writes the full preference map atomically to disk.
    private func persist(_ preferences: [String: MKVTrackPreference]) {
        do {
            let directoryURL = fileURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(preferences)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            assertionFailure("Failed to persist MKV track preferences: \(error.localizedDescription)")
        }
    }
}
