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

    // MARK: Private State

    /// Persistence store reused with standard playback so resume history stays unified.
    @ObservationIgnored
    private let progressStore: PlaybackProgressStore
    /// Combine subscriptions mirroring `AetherEngine` publishers into `@Observable` properties.
    @ObservationIgnored
    private var cancellables: Set<AnyCancellable> = []
    /// KVO observation tracking `AVPlayerItem.presentationSize` on native loopback routes.
    @ObservationIgnored
    private var presentationSizeObservation: NSKeyValueObservation?
    /// Last playback timestamp persisted to `PlaybackProgressStore`.
    private var lastSavedProgressTime: Double = 0
    /// Prevents duplicate `load(url:)` calls when SwiftUI re-evaluates `.task`.
    private var hasStartedLoading = false
    /// Prevents duplicate teardown after the session has already stopped.
    private var hasStopped = false

    // MARK: Initialization

    /// Creates a new MKV playback session for the given media source.
    init(
        mediaSource: AnyPlayableMediaSource,
        progressStore: PlaybackProgressStore = PlaybackProgressStore()
    ) {
        self.mediaSource = mediaSource
        self.progressStore = progressStore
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

    /// Prepares the shared `AetherEngine`, restores resume progress, and starts MKV playback.
    func prepare() async {
        // Step 1: Avoid restarting playback if SwiftUI re-runs `.task` on an active session.
        guard !hasStartedLoading else {
            return
        }
        hasStartedLoading = true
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

            // Step 3: Load any saved resume timestamp (clearing entries near completion).
            let resumeSeconds = await resolveResumePosition()
            lastSavedProgressTime = resumeSeconds ?? 0

            // Step 4: Forward optional HTTP headers and start AetherEngine playback.
            var options = LoadOptions()
            if let headers = mediaSource.requestHeaders, !headers.isEmpty {
                options.httpHeaders = headers
            }

            try await engine.load(
                url: mediaSource.streamURL,
                startPosition: resumeSeconds,
                options: options
            )

            // Step 5: Refresh aspect ratio once FFmpeg probing completes.
            updateAspectRatio(from: engine)
        } catch is CancellationError {
            // A newer load superseded this one; leave error state untouched.
        } catch {
            errorMessage = error.localizedDescription
        }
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
        cancellables.removeAll()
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

    /// Switches the active audio track by FFmpeg stream ID.
    func selectAudioTrack(index: Int) {
        engine?.selectAudioTrack(index: index)
    }

    /// Switches the active subtitle track, or disables subtitles when `index` is `nil`.
    func selectSubtitleTrack(index: Int?) {
        if let index {
            engine?.selectSubtitleTrack(index: index)
        } else {
            engine?.clearSubtitle()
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
                observePresentationSize(on: player)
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
                self?.activeAudioTrackIndex = index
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

    /// Watches `AVPlayerItem.presentationSize` on native loopback routes for exact aspect ratios.
    private func observePresentationSize(on player: AVPlayer?) {
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil

        guard let item = player?.currentItem else {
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
        guard time.isFinite, time > 0 else {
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
