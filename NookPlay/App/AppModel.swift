//
//  AppModel.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import Foundation
import Observation
import SwiftUI
import WebKit

/// The top-level tabs shown in the main app window.
enum AppTab: Hashable {
    /// Local video library and photo picker.
    case local
    /// In-app web video browser.
    case web
    /// Local network DLNA/UPnP media servers.
    case mediaServer
    /// App metadata, NookPlay license, and bundled open-source notices.
    case about
}

/// A navigation payload for an opened web browser destination.
struct WebDestination: Identifiable, Hashable {
    /// The destination URL to load in the in-app browser.
    let url: URL

    /// A stable identity for navigation updates.
    var id: String {
        url.absoluteString
    }
}

/// Shared application state coordinating navigation, native playback, and immersive spaces.
@MainActor
@Observable
final class AppModel {
    // MARK: Constants

    /// The scene identifier for the app's primary browsing and player window.
    static let mainWindowID = "main-window"
    /// The scene identifier for the native video player immersive space.
    static let playerImmersiveSpaceID = "player-immersive-space"
    /// The scene identifier for website-provided immersive environments.
    static let webImmersiveSpaceID = "web-immersive-space"
    /// `UserDefaults` key persisting the flat-video theater seating distance.
    private static let theaterSeatPositionKey = "theaterSeatPosition"
    /// `UserDefaults` key persisting the flat-video theater seating elevation.
    private static let theaterSeatHeightKey = "theaterSeatHeight"

    // MARK: Observable State

    /// The current navigation path for the main window's `NavigationStack`.
    ///
    /// This stays in shared app state so feature views can trigger navigation
    /// without directly owning or rebuilding the root stack.
    var path: [AppRoute] = []
    /// The currently selected top-level tab, preserved across VR window dismissal and reopen.
    var selectedTab: AppTab = .local
    /// The active navigation stack inside the Web tab, preserved across VR window dismissal.
    var webNavigationPath: [WebDestination] = []
    /// The most recently visited URL inside the Web tab so reopening restores the exact page.
    @ObservationIgnored
    var lastVisitedWebURL: URL?
    /// Previous URLs visited within the active Web session, preserving back navigation across VR resets.
    @ObservationIgnored
    private(set) var webBackStack: [URL] = []
    /// Prevents a fallback back-navigation load from re-pushing the page being left.
    @ObservationIgnored
    private var suppressNextWebBackPush = false
    /// Persisted recent web browse history (capped at 5 entries).
    let webHistoryStore = WebHistoryStore()
    /// Selected horizontal seating distance for flat videos in the custom environment.
    var theaterSeatPosition: TheaterSeatPosition {
        didSet {
            userDefaults.set(theaterSeatPosition.rawValue, forKey: Self.theaterSeatPositionKey)
        }
    }

    /// Selected vertical seating height for flat videos in the custom environment.
    var theaterSeatHeight: TheaterSeatHeight {
        didSet {
            userDefaults.set(theaterSeatHeight.rawValue, forKey: Self.theaterSeatHeightKey)
        }
    }

    /// The current shared playback session, if one is active.
    var activePlayerViewModel: PlayerViewModel?
    /// Whether the windowed player UI should currently be presented.
    var isPlayerPresented = false
    /// The active MKV playback session powered by `AetherEngine`, if one is active.
    var activeMKVViewModel: MKVPlayerViewModel?
    /// Whether the fullscreen MKV player cover should currently be presented.
    var isMKVPlayerPresented = false
    /// Whether the immersive playback environment is currently open.
    var isImmersiveSpacePresented = false
    /// Immersion style for the player space (`.mixed` shows real-life surroundings in VR, `.full` hides them for Nook).
    var playerImmersionStyle: ImmersionStyle = .mixed
    /// Whether the primary window is currently open in the scene hierarchy.
    var isMainWindowOpen = false
    /// Whether the primary window was intentionally closed to keep stereo VR unobstructed.
    var isStereoWindowDismissed = false
    /// The active website-provided immersive environment awaiting or inside presentation.
    var activeWebImmersiveEnvironment: WKImmersiveEnvironment?
    /// Whether the website immersive space scene is currently visible.
    var isWebImmersiveSpacePresented = false

    // MARK: Private State

    /// Backing defaults store used to persist user preferences across launches.
    @ObservationIgnored
    private let userDefaults: UserDefaults
    /// The web view that owns the currently presented immersive environment.
    @ObservationIgnored
    private weak var activeWebImmersiveWebView: WKWebView?
    /// Tracks dismissals initiated by WebKit so `onDisappear` does not echo a duplicate dismiss.
    @ObservationIgnored
    private var isDismissingWebImmersiveFromWeb = false

    // MARK: Initialization

    /// Creates shared app state and restores persisted theater seat preferences.
    ///
    /// - Parameter userDefaults: The defaults store used for preference persistence.
    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        theaterSeatPosition = userDefaults
            .string(forKey: Self.theaterSeatPositionKey)
            .flatMap(TheaterSeatPosition.init(rawValue:)) ?? .middle
        theaterSeatHeight = userDefaults
            .string(forKey: Self.theaterSeatHeightKey)
            .flatMap(TheaterSeatHeight.init(rawValue:)) ?? .ground
    }

    // MARK: Navigation

    /// Pushes a destination onto the main window's navigation path.
    ///
    /// - Parameter route: The app route to display next.
    func open(_ route: AppRoute) {
        path.append(route)
    }

    /// Opens a URL inside the Web tab navigation stack.
    ///
    /// - Parameter url: The initial web destination to load.
    func openWebDestination(_ url: URL) {
        selectedTab = .web
        lastVisitedWebURL = url
        webBackStack.removeAll()
        suppressNextWebBackPush = false
        webHistoryStore.record(url: url, title: nil)
        webNavigationPath = [WebDestination(url: url)]
    }

    /// Updates the tracked web URL and maintains the fallback back stack for forward/back transitions.
    ///
    /// - Parameter url: The newly active webpage URL.
    func recordVisitedWebURL(_ url: URL) {
        let nextKey = WebHistoryStore.canonicalKey(for: url)
        let previousURL = lastVisitedWebURL
        lastVisitedWebURL = url

        if suppressNextWebBackPush {
            suppressNextWebBackPush = false
            return
        }

        guard let previousURL,
              WebHistoryStore.canonicalKey(for: previousURL) != nextKey
        else {
            return
        }

        // If the browser moved back to the previous tracked page, pop it instead of pushing again.
        if let lastBackURL = webBackStack.last,
           WebHistoryStore.canonicalKey(for: lastBackURL) == nextKey
        {
            webBackStack.removeLast()
            return
        }

        webBackStack.append(previousURL)
    }

    /// Pops the previous URL from the fallback back stack when `WKWebView.canGoBack` is empty.
    ///
    /// - Returns: The previous URL to load, or `nil` when already at the root of the session.
    func popWebBackURL() -> URL? {
        guard let previousURL = webBackStack.popLast() else {
            return nil
        }

        suppressNextWebBackPush = true
        return previousURL
    }

    /// Clears tracked web session navigation state when returning to the Web entry screen.
    func resetWebSessionNavigation() {
        lastVisitedWebURL = nil
        webBackStack.removeAll()
        suppressNextWebBackPush = false
    }

    /// Records a visited webpage URL and title into recent browse history.
    ///
    /// - Parameters:
    ///   - url: The visited webpage URL.
    ///   - title: The observed webpage title.
    func recordWebHistory(url: URL, title: String?) {
        webHistoryStore.record(url: url, title: title)
    }

    // MARK: Native Playback

    /// Starts a new shared playback session and presents the windowed player.
    ///
    /// - Parameters:
    ///   - mediaSource: The media item to play.
    ///   - initialProjectionMode: Optional projection mode to apply immediately on launch.
    func presentPlayer(
        for mediaSource: AnyPlayableMediaSource,
        initialProjectionMode: StereoProjectionMode = .flat2D
    ) {
        let viewModel = PlayerViewModel(mediaSource: mediaSource)
        viewModel.setProjectionMode(initialProjectionMode)
        activePlayerViewModel = viewModel
        isPlayerPresented = true
    }

    /// Starts a new shared playback session using an already-prepared player view model.
    ///
    /// - Parameter viewModel: The playback session to present.
    func presentPlayer(_ viewModel: PlayerViewModel) {
        activePlayerViewModel = viewModel
        isPlayerPresented = true
    }

    /// Updates app state to match the immersive space visibility.
    ///
    /// - Parameter isPresented: Whether the immersive playback environment is currently open.
    func setImmersiveSpacePresented(_ isPresented: Bool) {
        isImmersiveSpacePresented = isPresented
    }

    /// Tracks whether the primary window is currently visible so VR exit restores it when needed.
    ///
    /// - Parameter isOpen: `true` when the primary window appears, `false` when it closes.
    func setMainWindowOpen(_ isOpen: Bool) {
        isMainWindowOpen = isOpen
        if isOpen {
            isStereoWindowDismissed = false
        }
    }

    /// Marks that the primary window is being dismissed intentionally while stereo VR runs.
    func markStereoWindowDismissed() {
        isStereoWindowDismissed = true
    }

    /// Ends the current shared playback session when its owning player view is dismissed.
    ///
    /// - Parameter viewModel: The player view model being dismissed.
    func endPlayback(for viewModel: PlayerViewModel) {
        guard activePlayerViewModel === viewModel else {
            return
        }

        isPlayerPresented = false
        isImmersiveSpacePresented = false
        activePlayerViewModel = nil
    }

    // MARK: MKV Playback

    /// Starts an isolated MKV playback session via `AetherEngine` without affecting `AVPlayer` playback.
    ///
    /// - Parameters:
    ///   - mediaSource: The MKV media item to play.
    ///   - initialProjectionMode: Optional projection mode applied on launch.
    func presentMKVPlayer(
        for mediaSource: AnyPlayableMediaSource,
        initialProjectionMode: StereoProjectionMode = .flat2D
    ) {
        let viewModel = MKVPlayerViewModel(mediaSource: mediaSource)
        viewModel.setProjectionMode(initialProjectionMode)
        activeMKVViewModel = viewModel
        isMKVPlayerPresented = true
    }

    /// Ends the active MKV playback session when its owning view is dismissed.
    ///
    /// - Parameter viewModel: The MKV player view model being dismissed.
    func endMKVPlayback(for viewModel: MKVPlayerViewModel) {
        guard activeMKVViewModel === viewModel else {
            return
        }

        isMKVPlayerPresented = false
        isImmersiveSpacePresented = false
        activeMKVViewModel = nil
    }

    // MARK: Web Immersive Environments

    /// Stores the website immersive environment and its owning web view before opening the space.
    ///
    /// - Parameters:
    ///   - environment: The immersive environment provided by WebKit.
    ///   - webView: The web view requesting presentation.
    func beginWebImmersiveEnvironment(_ environment: WKImmersiveEnvironment, from webView: WKWebView) {
        isDismissingWebImmersiveFromWeb = false
        activeWebImmersiveEnvironment = environment
        activeWebImmersiveWebView = webView
    }

    /// Updates app state when the website immersive space becomes visible or hidden.
    ///
    /// - Parameter isPresented: Whether the website immersive space is currently open.
    func setWebImmersiveSpacePresented(_ isPresented: Bool) {
        isWebImmersiveSpacePresented = isPresented
    }

    /// Marks that WebKit initiated dismissal of the active immersive environment.
    ///
    /// - Parameter environment: The immersive environment being dismissed by WebKit.
    func beginDismissingWebImmersiveEnvironment(for environment: WKImmersiveEnvironment) {
        guard activeWebImmersiveEnvironment === environment else {
            return
        }

        isDismissingWebImmersiveFromWeb = true
    }

    /// Clears the active website immersive environment if it matches the given instance.
    ///
    /// - Parameter environment: The environment to clear, or `nil` to clear unconditionally.
    func endWebImmersiveEnvironment(_ environment: WKImmersiveEnvironment? = nil) {
        if let environment, activeWebImmersiveEnvironment !== environment {
            return
        }

        activeWebImmersiveEnvironment = nil
        activeWebImmersiveWebView = nil
        isWebImmersiveSpacePresented = false
        isDismissingWebImmersiveFromWeb = false
    }

    /// Checks whether the supplied web view owns the active website immersive environment.
    ///
    /// - Parameter webView: The web view to compare against the active owner.
    /// - Returns: `true` if `webView` owns the active immersive environment.
    func ownsWebImmersiveEnvironment(for webView: WKWebView) -> Bool {
        activeWebImmersiveWebView === webView && activeWebImmersiveEnvironment != nil
    }

    /// Handles system or user dismissal of the website immersive space.
    func handleWebImmersiveSpaceDisappear() {
        // Step 1: Capture the current ownership and dismissal source before resetting flags.
        let webViewToNotify = isDismissingWebImmersiveFromWeb ? nil : activeWebImmersiveWebView
        let didCloseFromWeb = isDismissingWebImmersiveFromWeb

        // Step 2: Reset presentation state so subsequent requests can open cleanly.
        endWebImmersiveEnvironment()

        // Step 3: Tell WebKit to end its session only when the space closed outside WebKit.
        guard !didCloseFromWeb, let webViewToNotify else {
            return
        }

        Task {
            await webViewToNotify.dismissImmersiveEnvironment()
        }
    }
}
