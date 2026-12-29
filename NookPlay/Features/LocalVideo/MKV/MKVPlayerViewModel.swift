//
//  MKVPlayerViewModel.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// Manages MKV playback through a shared `AetherEngine` instance without affecting standard `AVPlayer` playback.
///
/// On AetherEngine's `.loopback` route (H.264/HEVC/HDR MKVs, including bridged DTS/TrueHD audio),
/// `currentAVPlayer` is exposed directly so NookPlay's existing `AVPlayerViewController`,
/// `DockingRegionComponent`, live theater spill, seat controls, and 180° SBS dome all keep working.
/// On `.software` routes (codecs Apple cannot decode natively), `AetherPlayerSurface` renders frames
/// both in the window and as a theater-positioned RealityKit attachment inside Nook.
@MainActor
@Observable
final class MKVPlayerViewModel: Identifiable {
    // MARK: Constants

    /// Resume positions within this window of completion are cleared instead of resumed.
    private static let resumeCompletionThresholdSeconds: Double = 10
    /// Minimum interval between periodic resume-progress disk writes in seconds.
    private static let progressSaveIntervalSeconds: Double = 10

    // MARK: Identity & Source

    /// Unique session identifier used for SwiftUI identity and ownership checks.
    let id = UUID()
    /// The MKV media item owned by this playback session.
    let mediaSource: AnyPlayableMediaSource

    // MARK: Observable State

    /// Active `AVPlayer` when AetherEngine is serving the MKV via its native loopback route.
    private(set) var currentAVPlayer: AVPlayer?
    /// Active AetherEngine delivery pipeline (`.loopback`, `.software`, etc.).
    private(set) var videoRoute: VideoRoute = .none
    /// Current playback state mirrored from `AetherEngine`.
    private(set) var playbackState: PlaybackState = .idle
    /// Current playback timestamp in seconds.
    private(set) var currentTime: Double = 0
    /// Total media duration in seconds.
    private(set) var duration: Double = 0
    /// Whether playback is currently advancing.
    private(set) var isPlaying = false
    /// Whether initial probing and loading are still in progress.
    private(set) var isPreparing = false
    /// User-facing error text when loading or playback fails.
    private(set) var errorMessage: String?
    /// Display aspect ratio derived from the active decoder or `AVPlayerItem`.
    private(set) var videoAspectRatio: CGFloat = 16 / 9
    /// Available audio tracks discovered by FFmpeg probing.
    private(set) var audioTracks: [TrackInfo] = []
    /// Identifier of the currently selected audio track.
    private(set) var activeAudioTrackIndex: Int?
    /// Available subtitle tracks discovered by FFmpeg probing.
    private(set) var subtitleTracks: [TrackInfo] = []
    /// Identifier of the currently selected subtitle track, or `nil` when subtitles are off.
    private(set) var activeSubtitleTrackIndex: Int?
    /// Whether the active AetherEngine loopback playlist serves native WebVTT subtitle renditions.
    private(set) var nativeSubtitleRenditionsServed = false
    /// Retained subtitle cues decoded by AetherEngine in raw source PTS.
    private(set) var subtitleCues: [SubtitleCue] = []
    /// Raw source-axis playback timestamp used to match `SubtitleCue` start/end intervals.
    private(set) var sourceTime: Double = 0
    /// Disc titles discovered when playing a DVD/Blu-ray ISO or remote virtual disc folder.
    private(set) var discTitles: [TitleInfo] = []
    /// Currently selected disc title, if playing a disc source.
    private(set) var selectedDiscTitle: TitleInfo?
    /// Disc chapters belonging to the currently selected title.
    private(set) var discChapters: [ChapterInfo] = []
    /// Active flat 2D or stereoscopic 180° SBS projection mode.
    var projectionMode: StereoProjectionMode = .flat2D

    // MARK: Engine Access

    /// Lazily instantiated app-wide `AetherEngine` shared across MKV sessions to avoid startup overhead.
    @ObservationIgnored
    private static var sharedEngine: AetherEngine?

    /// Engine instance driving this MKV playback session, if initialization succeeded.
    @ObservationIgnored
    private(set) var engine: AetherEngine?

    /// Whether the session currently renders through `AVPlayer` (enables native `DockingRegionComponent`).
    var usesNativeAVPlayer: Bool {
        videoRoute != .software && currentAVPlayer != nil
    }

    /// Whether the session is actively using AetherEngine's software decode and `AetherPlayerSurface`.
    var usesSoftwareSurface: Bool {
        videoRoute == .software
    }

    /// Subtitle codecs delivered as bitmaps that `AVPlayer` cannot render via WebVTT renditions.
    private static let bitmapSubtitleCodecs: Set<String> = [
        "hdmv_pgs_subtitle", "pgssub", "dvd_subtitle", "dvdsub",
        "dvb_subtitle", "dvbsub", "xsub",
    ]

    /// Returns `true` when the given subtitle track carries bitmap images (PGS/DVD/DVB).
    static func isBitmapSubtitleTrack(_ track: TrackInfo) -> Bool {
        bitmapSubtitleCodecs.contains(track.codec.lowercased())
    }

    /// Returns a localized display name for an ISO language code, ignoring empty or `"und"` values.
    static func displayLanguage(for rawLanguage: String?) -> String? {
        guard let trimmed = rawLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "und"
        else {
            return nil
        }
        return Locale.current.localizedString(forLanguageCode: trimmed) ?? trimmed.uppercased()
    }

    /// Formats a user-facing track label combining language, track title, and format info.
    static func trackLabel(_ track: TrackInfo) -> String {
        let languageName = displayLanguage(for: track.language)
        let title = track.name.trimmingCharacters(in: .whitespacesAndNewlines)

        if track.channels > 0 {
            let detail = audioTrackFormatDetail(track)
            let heading = combinedTrackHeading(language: languageName, rawLanguage: track.language, title: title)
            return heading.map { "\($0) — \(detail)" } ?? detail
        }

        var parts: [String] = []
        if let heading = combinedTrackHeading(language: languageName, rawLanguage: track.language, title: title) {
            parts.append(heading)
        } else {
            parts.append(track.codec.uppercased())
        }
        if track.isForced {
            parts.append("Forced")
        }
        return parts.joined(separator: " ")
    }

    /// Combines localized language and track title when both are present without duplicating either.
    private static func combinedTrackHeading(
        language: String?,
        rawLanguage: String?,
        title: String
    ) -> String? {
        let hasLanguage = language != nil
        let hasTitle = !title.isEmpty

        if let language, hasTitle {
            let alreadyIncludesLanguage = title.localizedCaseInsensitiveContains(language)
                || (rawLanguage.map { title.localizedCaseInsensitiveContains($0) } ?? false)
            return alreadyIncludesLanguage ? title : "\(language) · \(title)"
        }
        if hasTitle {
            return title
        }
        if hasLanguage {
            return language
        }
        return nil
    }

    /// Returns a readable title combining language and track title without fabricating a wrong language.
    static func audioTrackTitle(_ track: TrackInfo, fallbackIndex: Int) -> String {
        let languageName = displayLanguage(for: track.language)
        let title = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return combinedTrackHeading(
            language: languageName,
            rawLanguage: track.language,
            title: title
        ) ?? "Track \(fallbackIndex)"
    }

    /// Formats the codec and channel layout description (e.g. `"TrueHD Atmos 7.1"`, `"AC-3 5.1"`).
    static func audioTrackFormatDetail(_ track: TrackInfo) -> String {
        var parts = [formattedAudioCodec(track)]
        if let channels = channelLayoutLabel(track.channels) {
            parts.append(channels)
        }
        if track.isCommentary {
            parts.append("Commentary")
        } else if track.isVisualImpaired {
            parts.append("Audio Description")
        }
        return parts.joined(separator: " ")
    }

    /// Short highlight badge shown on audio track rows (e.g. `"Atmos"`, `"DTS:X"`, `"7.1"`).
    static func audioTrackBadge(_ track: TrackInfo) -> String? {
        if track.isAtmos {
            return "Atmos"
        }
        if track.isDTSX {
            return "DTS:X"
        }
        return channelLayoutLabel(track.channels)
    }

    /// Maps libavcodec audio codec identifiers to human-readable format names.
    static func formattedAudioCodec(_ track: TrackInfo) -> String {
        let codec = track.codec.lowercased()
        switch codec {
        case "truehd":
            return track.isAtmos ? "TrueHD Atmos" : "TrueHD"
        case "eac3":
            return track.isAtmos ? "E-AC-3 Atmos" : "E-AC-3"
        case "ac3":
            return "AC-3"
        case "dts", "dca":
            return track.isDTSX ? "DTS:X" : "DTS"
        case "flac":
            return "FLAC"
        case "alac":
            return "ALAC"
        case "aac":
            return "AAC"
        case "opus":
            return "Opus"
        case "mp3":
            return "MP3"
        case "vorbis":
            return "Vorbis"
        case "pcm_s24le", "pcm_s24be":
            return "PCM 24-bit"
        case "pcm_s16le", "pcm_s16be":
            return "PCM 16-bit"
        case "pcm_s32le", "pcm_s32be", "pcm_f32le", "pcm_f32be":
            return "PCM 32-bit"
        default:
            if codec.hasPrefix("pcm_") {
                return "PCM"
            }
            return track.codec.uppercased()
        }
    }

    /// Converts an audio channel count into a standard layout string (`2.0`, `5.1`, `7.1`, etc.).
    static func channelLayoutLabel(_ channels: Int) -> String? {
        switch channels {
        case 1: "1.0"
        case 2: "2.0"
        case 3: "2.1"
        case 6: "5.1"
        case 8: "7.1"
        case 1 ... Int.max: "\(channels)ch"
        default: nil
        }
    }

    /// Bitmap subtitle tracks present in the current MKV (used when `AVPlayer` WebVTT cannot show them).
    var bitmapSubtitleTracks: [TrackInfo] {
        subtitleTracks.filter(Self.isBitmapSubtitleTrack)
    }

    /// Whether the active subtitle track is a bitmap track rendered via our overlay.
    var isActiveSubtitleBitmap: Bool {
        guard let activeID = activeSubtitleTrackIndex,
              let track = subtitleTracks.first(where: { $0.id == activeID })
        else {
            return false
        }
        return Self.isBitmapSubtitleTrack(track)
    }

    /// Whether subtitles should be drawn by `MKVSubtitleOverlayView` instead of `AVPlayer`.
    var shouldRenderOverlaySubtitles: Bool {
        guard activeSubtitleTrackIndex != nil else {
            return false
        }
        // Always draw software-route subtitles and PGS/DVD/DVB bitmap subtitles via our instant
        // overlay so `.loopback` never waits on AetherEngine's 240s Vision OCR pre-fill gate.
        return usesSoftwareSurface || isActiveSubtitleBitmap
    }

    /// Subtitle cues active at the current `sourceTime` for rendering inside `MKVSubtitleOverlayView`.
    var activeSubtitleCues: [SubtitleCue] {
        guard shouldRenderOverlaySubtitles else {
            return []
        }
        return subtitleCues.filter { cue in
            cue.startTime <= sourceTime && sourceTime < cue.endTime
        }
    }

    // MARK: Private State

    /// Persistence store reused with standard playback so resume history stays unified.
    @ObservationIgnored
    private let progressStore: PlaybackProgressStore
    /// Persistence store remembering global subtitle default-on and per-video track choices.
    @ObservationIgnored
    private let trackPreferencesStore: MKVTrackPreferencesStore
    /// Combine subscriptions mirroring `AetherEngine` publishers into `@Observable` properties.
    @ObservationIgnored
    private var cancellables: Set<AnyCancellable> = []
    /// Prevents duplicate `AVPlayerItem.mediaSelectionDidChangeNotification` registrations.
    @ObservationIgnored
    private var mediaSelectionObserver: NSObjectProtocol?
    /// Tracks whether the most recent selection was intentionally enabled via AVKit's menu.
    private var didEnableNativeSubtitleFromAVKit = false
    /// Tracks the last `AVPlayerItem` we checked for legible-option changes.
    @ObservationIgnored
    private weak var observedSelectionItem: AVPlayerItem?
    /// Timestamp of our last programmatic subtitle change to ignore self-induced AVKit notifications.
    @ObservationIgnored
    private var suppressMediaSelectionSyncUntil: Date = .distantPast
    /// KVO observation tracking `AVPlayerItem.presentationSize` on native loopback routes.
    @ObservationIgnored
    private var presentationSizeObservation: NSKeyValueObservation?
    /// Last playback timestamp persisted to `PlaybackProgressStore`.
    private var lastSavedProgressTime: Double = 0
    /// Prevents duplicate `load(url:)` calls when SwiftUI re-evaluates `.task`.
    private var hasStartedLoading = false
    /// Marks when initial `engine.load(...)` finished so subsequent track changes are persisted.
    private var hasCompletedInitialLoad = false
    /// Tracks whether subtitles should be enabled automatically once the session loads.
    private var shouldAutoEnableSubtitles = false
    /// Prevents duplicate teardown after the session has already stopped.
    private var hasStopped = false

    // MARK: Initialization

    /// Creates a new MKV playback session for the given media source.
    init(
        mediaSource: AnyPlayableMediaSource,
        progressStore: PlaybackProgressStore = PlaybackProgressStore(),
        trackPreferencesStore: MKVTrackPreferencesStore = MKVTrackPreferencesStore()
    ) {
        self.mediaSource = mediaSource
        self.progressStore = progressStore
        self.trackPreferencesStore = trackPreferencesStore
    }

    // MARK: Lifecycle

    /// Lazily creates or returns the shared `AetherEngine` instance.
    private static func resolveSharedEngine() throws -> AetherEngine {
        if let sharedEngine {
            return sharedEngine
        }

        let created = try AetherEngine()
        created.nativeAudioSessionActivationEnabled = true
        sharedEngine = created
        return created
    }

    /// Returns preferred subtitle language tags derived from the user's system locales.
    private static var defaultSubtitleLanguages: [String] {
        var tags: [String] = []
        for identifier in Locale.preferredLanguages {
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !tags.contains(trimmed) {
                tags.append(trimmed)
            }
        }
        return tags.isEmpty ? ["en"] : tags
    }

    /// Prepares the shared `AetherEngine`, restores resume and track preferences, and starts playback.
    func prepare() async {
        // Step 1: Avoid restarting playback if SwiftUI re-runs `.task` on an active session.
        guard !hasStartedLoading else {
            return
        }
        hasStartedLoading = true
        hasCompletedInitialLoad = false
        hasStopped = false
        isPreparing = true
        errorMessage = nil

        defer {
            isPreparing = false
        }

        do {
            // Step 2: Acquire the lazily created shared engine and wire Combine bindings.
            let engine = try Self.resolveSharedEngine()
            self.engine = engine
            bindEngine(engine)

            // Step 3: Load saved resume position and per-video/global track preferences.
            let resumeSeconds = await resolveResumePosition()
            lastSavedProgressTime = resumeSeconds ?? 0
            let savedPreference = await trackPreferencesStore.loadPreference(for: mediaSource.playbackID)
            let globalSubtitlesDefault = await trackPreferencesStore.isSubtitlesEnabledByDefault()
            let wantsSubtitlesOn = savedPreference?.subtitlesEnabled ?? globalSubtitlesDefault
            shouldAutoEnableSubtitles = wantsSubtitlesOn

            // Step 4: Configure eager WebVTT text readers and saved track defaults.
            // Keep `nativeAudioTrackMenu = false` because our custom `Audio` info tab displays
            // exact single-selection state and codec/channel formats (AVKit's loopback menu marks
            // all untagged tracks checked and mislabels them with the device locale).
            // For optical disc sources (`discDescriptor != nil`), disable eager native subtitle
            // readers and background scrub previews so side demuxers do not compete with the
            // single-head drive or trigger redundant full-playlist scans.
            let isDiscSource = mediaSource.discDescriptor != nil
            var options = LoadOptions()
            options.isLive = mediaSource.isLiveStream
            options.prepareNativeSubtitles = true
            options.eagerNativeSubtitleReaders = !isDiscSource
            options.generatesBackgroundScrubPreviews = !isDiscSource
            options.nativeAudioTrackMenu = false
            if wantsSubtitlesOn {
                if let savedSubtitleID = savedPreference?.subtitleTrackID {
                    options.initialSubtitleTrackID = savedSubtitleID
                    if let savedLanguage = savedPreference?.subtitleLanguage, !savedLanguage.isEmpty {
                        options.nativeSubtitlePreferredLanguages = [savedLanguage]
                    }
                } else {
                    let preferredLanguages = Self.defaultSubtitleLanguages
                    options.preferredSubtitleLanguages = preferredLanguages
                    options.nativeSubtitlePreferredLanguages = preferredLanguages
                }
            }
            if let headers = mediaSource.requestHeaders, !headers.isEmpty {
                options.httpHeaders = headers
            }

            #if DEBUG
                print(
                    "=== MKV LOAD === id:", mediaSource.playbackID.storageKey,
                    "wantsSub:", wantsSubtitlesOn,
                    "savedAudio:", savedPreference?.audioTrackID ?? -1,
                    "savedSub:", savedPreference?.subtitleTrackID ?? -1,
                    "savedSubEnabled:", savedPreference?.subtitlesEnabled as Any,
                    "globalSubDefault:", globalSubtitlesDefault
                )
            #endif

            if let descriptor = mediaSource.discDescriptor {
                let readerFiles = descriptor.files.map {
                    HTTPDiscDirectoryReader.File(path: $0.path, size: $0.size, url: $0.url)
                }
                let directoryReader = HTTPDiscDirectoryReader(
                    files: readerFiles,
                    preferredPlaylist: nil,
                    httpHeaders: mediaSource.requestHeaders ?? [:]
                )
                try await engine.load(
                    source: .custom(directoryReader),
                    startPosition: resumeSeconds,
                    options: options,
                    audioSourceStreamIndex: savedPreference?.audioTrackID.map(Int32.init)
                )
            } else {
                try await engine.load(
                    url: mediaSource.streamURL,
                    startPosition: resumeSeconds,
                    options: options,
                    audioSourceStreamIndex: savedPreference?.audioTrackID.map(Int32.init)
                )
            }

            // Step 5: Finalize default subtitle activation (including untagged tracks & native rendering).
            applyInitialSubtitleSelectionIfNeeded(on: engine, wantsSubtitlesOn: wantsSubtitlesOn)
            hasCompletedInitialLoad = true

            // Step 6: Refresh aspect ratio once FFmpeg probing completes.
            updateAspectRatio(from: engine)
        } catch is CancellationError {
            // A newer load superseded this one; leave error state untouched.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Ensures the desired initial subtitle track is active without stalling on bitmap OCR.
    private func applyInitialSubtitleSelectionIfNeeded(on engine: AetherEngine, wantsSubtitlesOn: Bool) {
        guard wantsSubtitlesOn else {
            return
        }

        // If no track matched `preferredSubtitleLanguages` or saved ID (e.g. untagged track),
        // fall back to the container default or first available subtitle track.
        let targetID = engine.activeSubtitleTrackIndex
            ?? (engine.subtitleTracks.first(where: \.isDefault) ?? engine.subtitleTracks.first)?.id

        guard let targetID else {
            return
        }

        activateSubtitle(trackID: targetID, on: engine)
    }

    /// Activates a subtitle track instantly: text uses native WebVTT, bitmaps use `markerOnly` + overlay.
    private func activateSubtitle(trackID: Int, on engine: AetherEngine, fromAVKit: Bool = false) {
        shouldAutoEnableSubtitles = true
        suppressMediaSelectionSyncUntil = Date().addingTimeInterval(0.4)
        engine.selectSubtitleTrack(index: trackID)

        guard usesNativeAVPlayer, engine.nativeSubtitleRenditionsServed else {
            return
        }

        let track = engine.subtitleTracks.first(where: { $0.id == trackID })
        let isBitmap = track.map(Self.isBitmapSubtitleTrack) ?? false

        #if DEBUG
            print(
                "=== MKV SUB ACTIVATE === trackID:", trackID,
                "codec:", track?.codec ?? "?",
                "lang:", track?.language ?? "nil",
                "name:", track?.name ?? "",
                "isBitmap:", isBitmap,
                "fromAVKit:", fromAVKit
            )
        #endif

        didEnableNativeSubtitleFromAVKit = true
        if isBitmap {
            // Keep AVKit's menu checkmark via `markerOnly: true` without arming AetherEngine's
            // 240s Vision OCR worker; `MKVSubtitleOverlayView` renders the crisp bitmap immediately.
            engine.setNativeSubtitleRendering(false)
            if let ordinal = nativeSubtitleOrdinal(for: trackID, on: engine) {
                engine.setNativeSubtitleSelected(track: ordinal, markerOnly: true)
            }
        } else {
            // Enable native WebVTT rendering directly without sending a transient `select(nil)` first.
            engine.setNativeSubtitleRendering(true)
        }
    }

    /// Resolves the `NativeSubtitleTrack` ordinal matching an FFmpeg subtitle stream ID.
    private func nativeSubtitleOrdinal(for trackID: Int, on engine: AetherEngine) -> Int? {
        guard let trackIndex = engine.subtitleTracks.firstIndex(where: { $0.id == trackID }) else {
            return nil
        }

        let nativeTracks = engine.nativeSubtitleTracks
        if engine.subtitleTracks.count == nativeTracks.count {
            return nativeTracks[trackIndex].ordinal
        }

        let track = engine.subtitleTracks[trackIndex]
        if !track.name.isEmpty,
           let byName = nativeTracks.first(where: { $0.displayName.localizedCaseInsensitiveContains(track.name) })
        {
            return byName.ordinal
        }

        if let lang = track.language?.lowercased(),
           let byLang = nativeTracks.first(where: { $0.language?.lowercased().hasPrefix(lang.prefix(2)) == true })
        {
            return byLang.ordinal
        }

        return nil
    }

    /// Stops playback, persists final progress, and clears subscriptions.
    func handleDisappear() {
        guard !hasStopped else {
            return
        }
        hasStopped = true

        let finalTime = currentTime
        let totalDuration = duration
        Task {
            await saveProgress(time: finalTime, totalDuration: totalDuration, force: true)
        }

        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
        if let mediaSelectionObserver {
            NotificationCenter.default.removeObserver(mediaSelectionObserver)
            self.mediaSelectionObserver = nil
        }
        observedSelectionItem = nil
        didEnableNativeSubtitleFromAVKit = false
        cancellables.removeAll()
        engine?.setNativeSubtitleRendering(false)
        engine?.stop()
        currentAVPlayer = nil
        isPlaying = false
    }

    /// Persists playback progress whenever the scene moves away from `.active`.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        guard phase != .active else {
            return
        }

        let snapshotTime = currentTime
        let snapshotDuration = duration
        Task {
            await saveProgress(time: snapshotTime, totalDuration: snapshotDuration, force: true)
        }
    }

    // MARK: Transport Controls

    /// Toggles between playing and paused states.
    func togglePlayback() {
        guard let engine else {
            return
        }

        if isPlaying {
            engine.pause()
            let snapshotTime = currentTime
            let snapshotDuration = duration
            Task {
                await saveProgress(time: snapshotTime, totalDuration: snapshotDuration, force: true)
            }
        } else {
            engine.play()
        }
    }

    /// Starts or resumes playback on the underlying engine.
    func play() {
        engine?.play()
    }

    /// Pauses playback on the underlying engine.
    func pause() {
        engine?.pause()
    }

    /// Seeks playback to an absolute timestamp in seconds.
    func seek(to seconds: Double) {
        guard let engine else {
            return
        }

        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = clamped
        Task {
            await engine.seek(to: clamped)
        }
    }

    /// Moves playback forward or backward by a relative offset in seconds.
    func skip(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    /// Switches the active audio track by FFmpeg stream ID and persists it for this video.
    func selectAudioTrack(index: Int) {
        engine?.selectAudioTrack(index: index)
        let itemID = mediaSource.playbackID
        Task {
            await trackPreferencesStore.saveAudioTrackID(index, for: itemID)
        }
    }

    /// Switches the active DVD/Blu-ray disc title by its 0-based ordinal ID.
    func selectDiscTitle(id: Int) {
        engine?.selectTitle(id: id)
    }

    /// Seeks playback to the specified disc chapter on the active title.
    func selectDiscChapter(id: Int) {
        engine?.selectChapter(id: id)
    }

    /// Switches the active subtitle track, persisting both per-video choice and global default.
    func selectSubtitleTrack(index: Int?) {
        guard let engine else {
            return
        }

        let itemID = mediaSource.playbackID
        if let index {
            let language = engine.subtitleTracks.first(where: { $0.id == index })?.language
            activateSubtitle(trackID: index, on: engine)
            Task {
                await trackPreferencesStore.saveSubtitleSelection(
                    trackID: index,
                    language: language,
                    enabled: true,
                    for: itemID
                )
            }
        } else {
            shouldAutoEnableSubtitles = false
            didEnableNativeSubtitleFromAVKit = false
            suppressMediaSelectionSyncUntil = Date().addingTimeInterval(0.4)
            engine.setNativeSubtitleSelected(track: nil, markerOnly: false)
            engine.setNativeSubtitleRendering(false)
            engine.clearSubtitle()
            Task {
                await trackPreferencesStore.saveSubtitleSelection(trackID: nil, enabled: false, for: itemID)
            }
        }
    }

    /// Updates the desired 2D or stereoscopic 180° SBS projection mode.
    func setProjectionMode(_ mode: StereoProjectionMode) {
        projectionMode = mode
    }

    // MARK: Engine Observation

    /// Subscribes to `AetherEngine` Combine publishers and mirrors them to `@Observable` state.
    private func bindEngine(_ engine: AetherEngine) {
        cancellables.removeAll()

        engine.$state
            .sink { [weak self] newState in
                guard let self else {
                    return
                }
                playbackState = newState
                isPlaying = newState == .playing

                if case let .error(message) = newState {
                    errorMessage = message
                } else if newState == .ended {
                    lastSavedProgressTime = 0
                    let itemID = mediaSource.playbackID
                    Task {
                        await self.progressStore.removeResumeEntry(for: itemID)
                    }
                }
            }
            .store(in: &cancellables)

        engine.$videoRoute
            .sink { [weak self] route in
                guard let self else {
                    return
                }
                #if DEBUG
                    print("=== MKV ROUTE === route:", route.rawValue, "hasAVPlayer:", engine.currentAVPlayer != nil)
                #endif
                videoRoute = route
                updateAspectRatio(from: engine)
            }
            .store(in: &cancellables)

        engine.$currentAVPlayer
            .sink { [weak self] player in
                guard let self else {
                    return
                }
                #if DEBUG
                    print("=== MKV AVPLAYER === nil:", player == nil, "route:", engine.videoRoute.rawValue)
                #endif
                currentAVPlayer = player
            }
            .store(in: &cancellables)

        // Observe `currentAVPlayerItem` separately because `currentAVPlayer` emits before its
        // `AVPlayerItem` is attached; observing `player.currentItem` there missed the real item.
        engine.$currentAVPlayerItem
            .sink { [weak self] item in
                guard let self else {
                    return
                }
                #if DEBUG
                    print("=== MKV AVPLAYER ITEM === nil:", item == nil)
                #endif
                observePresentationSize(on: item)
                observeMediaSelection(on: item)
            }
            .store(in: &cancellables)

        engine.$nativeSubtitleRenditionsServed
            .sink { [weak self] served in
                guard let self else {
                    return
                }
                nativeSubtitleRenditionsServed = served
                if served,
                   hasCompletedInitialLoad,
                   shouldAutoEnableSubtitles,
                   let activeID = engine.activeSubtitleTrackIndex,
                   !didEnableNativeSubtitleFromAVKit
                {
                    activateSubtitle(trackID: activeID, on: engine)
                }
            }
            .store(in: &cancellables)

        engine.$discTitles
            .sink { [weak self] titles in
                self?.discTitles = titles
            }
            .store(in: &cancellables)

        engine.$selectedDiscTitle
            .sink { [weak self] title in
                self?.selectedDiscTitle = title
            }
            .store(in: &cancellables)

        engine.$discChapters
            .sink { [weak self] chapters in
                self?.discChapters = chapters
            }
            .store(in: &cancellables)

        // When the user picks a subtitle in `AVPlayerViewController`'s built-in menu, AetherEngine
        // temporarily deselects it and emits `systemCaptionRequest`. Respond by selecting the track
        // and calling `setNativeSubtitleRendering(true)` so AVKit keeps it enabled and renders cues.
        engine.systemCaptionRequest
            .sink { [weak self] request in
                guard let self else {
                    return
                }
                #if DEBUG
                    print(
                        "=== MKV SUBTITLE REQUEST === trackID:", request.trackID ?? -1,
                        "lang:", request.language ?? "nil"
                    )
                #endif
                handleSystemCaptionRequest(request, on: engine)
            }
            .store(in: &cancellables)

        engine.$duration
            .sink { [weak self] newDuration in
                self?.duration = newDuration.isFinite ? max(0, newDuration) : 0
            }
            .store(in: &cancellables)

        engine.clock.$currentTime
            .sink { [weak self] newTime in
                guard let self, newTime.isFinite else {
                    return
                }
                currentTime = max(0, newTime)
                let snapshotDuration = duration
                Task {
                    await self.saveProgress(time: newTime, totalDuration: snapshotDuration, force: false)
                }
            }
            .store(in: &cancellables)

        engine.$audioTracks
            .sink { [weak self] tracks in
                self?.audioTracks = tracks
            }
            .store(in: &cancellables)

        engine.$activeAudioTrackIndex
            .sink { [weak self] index in
                guard let self else {
                    return
                }
                let previousIndex = activeAudioTrackIndex
                activeAudioTrackIndex = index

                // Persist user-initiated audio switches made from AVKit's built-in audio menu.
                if hasCompletedInitialLoad, let index, index != previousIndex {
                    let itemID = mediaSource.playbackID
                    Task {
                        await self.trackPreferencesStore.saveAudioTrackID(index, for: itemID)
                    }
                }
            }
            .store(in: &cancellables)

        engine.$subtitleTracks
            .sink { [weak self] tracks in
                self?.subtitleTracks = tracks
            }
            .store(in: &cancellables)

        engine.$activeSubtitleTrackIndex
            .sink { [weak self] index in
                self?.activeSubtitleTrackIndex = index
            }
            .store(in: &cancellables)

        engine.$subtitleCues
            .sink { [weak self] cues in
                self?.subtitleCues = cues
            }
            .store(in: &cancellables)

        engine.clock.$sourceTime
            .sink { [weak self] newSourceTime in
                guard let self, newSourceTime.isFinite else {
                    return
                }
                sourceTime = max(0, newSourceTime)
            }
            .store(in: &cancellables)

        engine.$softwareDisplaySize
            .sink { [weak self] size in
                guard let self, let size, size.width > 0, size.height > 0 else {
                    return
                }
                videoAspectRatio = size.width / size.height
            }
            .store(in: &cancellables)

        engine.$sourceVideoWidth
            .combineLatest(engine.$sourceVideoHeight)
            .sink { [weak self] _, _ in
                guard let self else {
                    return
                }
                updateAspectRatio(from: engine)
            }
            .store(in: &cancellables)
    }

    /// Watches `AVPlayerItem.mediaSelectionDidChangeNotification` so AVKit Off and A→B switches persist.
    private func observeMediaSelection(on item: AVPlayerItem?) {
        if let mediaSelectionObserver {
            NotificationCenter.default.removeObserver(mediaSelectionObserver)
            self.mediaSelectionObserver = nil
        }

        guard let item else {
            observedSelectionItem = nil
            return
        }

        observedSelectionItem = item
        mediaSelectionObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSelectionFromAVKit(for: item)
            }
        }
    }

    /// Synchronizes both Off selections and Track A→B switches made inside AVKit's built-in menu.
    private func syncSelectionFromAVKit(for item: AVPlayerItem) {
        guard hasCompletedInitialLoad,
              observedSelectionItem === item,
              Date() >= suppressMediaSelectionSyncUntil,
              let engine
        else {
            return
        }

        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  observedSelectionItem === item,
                  Date() >= suppressMediaSelectionSyncUntil
            else {
                return
            }

            let selectedOption = item.currentMediaSelection.selectedMediaOption(in: group)

            #if DEBUG
                print(
                    "=== MKV AVKIT LEGIBLE CHANGE ===",
                    "selected:", selectedOption?.displayName ?? "Off",
                    "tag:", selectedOption?.extendedLanguageTag ?? "nil",
                    "currentActiveID:", engine.activeSubtitleTrackIndex ?? -1
                )
            #endif

            // Case 1: User turned subtitles Off in AVKit's menu.
            guard let selectedOption else {
                guard didEnableNativeSubtitleFromAVKit || engine.activeSubtitleTrackIndex != nil else {
                    return
                }
                didEnableNativeSubtitleFromAVKit = false
                shouldAutoEnableSubtitles = false
                suppressMediaSelectionSyncUntil = Date().addingTimeInterval(0.4)
                engine.setNativeSubtitleRendering(false)
                engine.clearSubtitle()
                let itemID = mediaSource.playbackID
                await trackPreferencesStore.saveSubtitleSelection(trackID: nil, enabled: false, for: itemID)
                return
            }

            // Case 2: User switched directly to another subtitle track in AVKit's menu (e.g., JA → EN).
            guard let resolvedTrackID = resolveSubtitleTrackID(
                for: selectedOption,
                in: group,
                on: engine
            ) else {
                return
            }

            guard resolvedTrackID != engine.activeSubtitleTrackIndex else {
                return
            }

            activateSubtitle(trackID: resolvedTrackID, on: engine, fromAVKit: true)
            let language = engine.subtitleTracks.first(where: { $0.id == resolvedTrackID })?.language
            let itemID = mediaSource.playbackID
            await trackPreferencesStore.saveSubtitleSelection(
                trackID: resolvedTrackID,
                language: language,
                enabled: true,
                for: itemID
            )
        }
    }

    /// Maps an `AVMediaSelectionOption` back to its corresponding FFmpeg subtitle stream ID.
    private func resolveSubtitleTrackID(
        for option: AVMediaSelectionOption,
        in group: AVMediaSelectionGroup,
        on engine: AetherEngine
    ) -> Int? {
        guard let optionIndex = group.options.firstIndex(of: option) else {
            return nil
        }

        let nativeTracks = engine.nativeSubtitleTracks
        let subtitleTracks = engine.subtitleTracks
        let optionName = option.displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Step 1: Try exact 1:1 ordinal match when lists align cleanly.
        if subtitleTracks.count == nativeTracks.count, optionIndex < subtitleTracks.count {
            let candidate = subtitleTracks[optionIndex]
            let nativeName = nativeTracks[optionIndex].displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if optionName.localizedCaseInsensitiveCompare(nativeName) == .orderedSame
                || optionName.localizedCaseInsensitiveCompare(candidate.name) == .orderedSame
                || languagesMatch(option.extendedLanguageTag, candidate.language)
            {
                return candidate.id
            }
        }

        // Step 2: Match by normalized display name first (distinguishes forced vs full tracks).
        if !optionName.isEmpty,
           let byName = subtitleTracks.first(where: {
               !$0.name.isEmpty && $0.name.localizedCaseInsensitiveCompare(optionName) == .orderedSame
           })
        {
            return byName.id
        }

        // Step 3: Match by language + same-language rank across `AVMediaSelectionGroup.options`.
        if let optionTag = option.extendedLanguageTag {
            let matchingIndices = group.options.indices.filter {
                languagesMatch(group.options[$0].extendedLanguageTag, optionTag)
            }
            let rank = matchingIndices.firstIndex(of: optionIndex) ?? 0
            let candidateTracks = subtitleTracks.filter { languagesMatch($0.language, optionTag) }
            if rank < candidateTracks.count {
                return candidateTracks[rank].id
            }
            if let first = candidateTracks.first {
                return first.id
            }
        }

        // Step 4: Positional fallback when track counts match.
        return optionIndex < subtitleTracks.count ? subtitleTracks[optionIndex].id : nil
    }

    /// Compares two ISO 639-1 / 639-2 / BCP-47 language codes using `Locale.Language`.
    private func languagesMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = lhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let rhs = rhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lhs.isEmpty,
              !rhs.isEmpty
        else {
            return false
        }

        if lhs == rhs {
            return true
        }

        let lhsCode = Locale.Language(identifier: lhs).languageCode?.identifier ?? lhs
        let rhsCode = Locale.Language(identifier: rhs).languageCode?.identifier ?? rhs
        return lhsCode == rhsCode
    }

    /// Activates the subtitle track requested by `AVPlayerViewController`'s built-in subtitle menu.
    private func handleSystemCaptionRequest(_ request: SystemCaptionRequest, on engine: AetherEngine) {
        // Step 1: Resolve by exact track ID first (distinguishes forced vs full tracks in one language).
        let resolvedTrackID: Int? = if let trackID = request.trackID {
            trackID
        } else if let language = request.language {
            subtitleTracks.first { languagesMatch($0.language, language) }?.id
        } else {
            nil
        }

        guard let resolvedTrackID else {
            return
        }

        // Step 2: Activate immediately (WebVTT for text, `markerOnly` + instant overlay for bitmaps)
        // and persist both per-video and global preference state.
        activateSubtitle(trackID: resolvedTrackID, on: engine, fromAVKit: true)
        let language = engine.subtitleTracks.first(where: { $0.id == resolvedTrackID })?.language
        let itemID = mediaSource.playbackID
        Task {
            await trackPreferencesStore.saveSubtitleSelection(
                trackID: resolvedTrackID,
                language: language,
                enabled: true,
                for: itemID
            )
        }
    }

    /// Watches `AVPlayerItem.presentationSize` on native loopback routes for exact aspect ratios.
    private func observePresentationSize(on item: AVPlayerItem?) {
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil

        guard let item else {
            return
        }

        presentationSizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observedItem, _ in
            let size = observedItem.presentationSize
            Task { @MainActor [weak self, size] in
                guard size.width > 0, size.height > 0 else {
                    return
                }
                self?.videoAspectRatio = size.width / size.height
            }
        }
    }

    /// Computes the best available display aspect ratio from `AetherEngine` metadata.
    private func updateAspectRatio(from engine: AetherEngine) {
        if let displaySize = engine.softwareDisplaySize,
           displaySize.width > 0,
           displaySize.height > 0
        {
            videoAspectRatio = displaySize.width / displaySize.height
            return
        }

        let width = CGFloat(engine.sourceVideoWidth)
        let height = CGFloat(engine.sourceVideoHeight)
        if width > 0, height > 0 {
            let par = CGFloat(engine.sourceVideoPixelAspectRatio > 0 ? engine.sourceVideoPixelAspectRatio : 1)
            videoAspectRatio = (width * par) / height
        }
    }

    // MARK: Resume Persistence

    /// Loads any saved resume position, clearing entries close to the end of the video.
    private func resolveResumePosition() async -> Double? {
        guard !mediaSource.isLiveStream else {
            return nil
        }

        guard let entry = await progressStore.loadResumeEntry(for: mediaSource.playbackID),
              entry.lastPositionSeconds > 0
        else {
            return nil
        }

        if let entryDuration = entry.durationSeconds,
           entryDuration > 0,
           entry.lastPositionSeconds >= entryDuration - Self.resumeCompletionThresholdSeconds
        {
            await progressStore.removeResumeEntry(for: mediaSource.playbackID)
            return nil
        }

        return entry.lastPositionSeconds
    }

    /// Saves the current MKV playback position using the shared resume store.
    private func saveProgress(time: Double, totalDuration: Double, force: Bool) async {
        guard !mediaSource.isLiveStream, time.isFinite, time > 0 else {
            return
        }

        if !force, time - lastSavedProgressTime < Self.progressSaveIntervalSeconds {
            return
        }

        let entry = ResumeEntry(
            itemID: mediaSource.playbackID,
            title: mediaSource.title,
            subtitle: mediaSource.subtitle,
            lastPositionSeconds: time,
            durationSeconds: totalDuration.isFinite && totalDuration > 0 ? totalDuration : nil,
            lastPlayedAt: .now
        )
        await progressStore.saveResumeEntry(entry)
        lastSavedProgressTime = time
    }
}
