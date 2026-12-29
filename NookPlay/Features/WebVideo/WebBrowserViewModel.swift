//
//  WebBrowserViewModel.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import Foundation
import Observation
import WebKit

/// Errors raised when presenting a website-provided immersive environment fails.
enum WebImmersiveEnvironmentError: LocalizedError {
    /// No SwiftUI presenter callback is currently connected.
    case presenterUnavailable
    /// The user cancelled opening the immersive space.
    case userCancelled
    /// The system failed to open the immersive space.
    case openFailed

    /// A user-readable description of the presentation failure.
    var errorDescription: String? {
        switch self {
        case .presenterUnavailable:
            "Unable to present the website's immersive environment right now."
        case .userCancelled:
            "Opening the immersive environment was cancelled."
        case .openFailed:
            "Failed to open the immersive environment."
        }
    }
}

/// Manages browser navigation state, media interception, and WebKit immersive environment requests.
@MainActor
@Observable
final class WebBrowserViewModel {
    /// A browser-to-native playback request emitted when the page exposes a media URL.
    typealias NativePlaybackRequestHandler = @MainActor (AnyPlayableMediaSource, StereoProjectionMode) -> Void
    /// A request to present a website-provided immersive environment inside an `ImmersiveSpace`.
    typealias ImmersiveEnvironmentPresentHandler = @MainActor (WKImmersiveEnvironment, WKWebView) async throws -> Void
    /// A request to dismiss a previously presented website-provided immersive environment.
    typealias ImmersiveEnvironmentDismissHandler = @MainActor (WKImmersiveEnvironment) async -> Void

    // MARK: Observable State

    /// The current page title, when available.
    private(set) var pageTitle = ""
    /// Indicates whether the current page is loading.
    private(set) var isLoading = false
    /// Indicates whether the attached web view can navigate back to a previous URL.
    private(set) var canGoBack = false
    /// A user-facing load error, if one occurs.
    private(set) var errorMessage: String?
    /// The latest stream URL detected on the page, enabling one-tap native playback without entering web fullscreen.
    private(set) var detectedMediaSource: AnyPlayableMediaSource?
    /// Indicates whether `detectedMediaSource` matched stereoscopic VR heuristics.
    private(set) var isDetectedMediaVR = false
    /// The active child web view opened via `window.open` or `target="_blank"`, presented in a sheet.
    private(set) var popupWebView: WKWebView?
    /// The current title displayed in the popup sheet navigation bar.
    private(set) var popupTitle = ""
    /// A user-facing load error shown in the popup sheet, if one occurs.
    private(set) var popupErrorMessage: String?
    /// The latest stream URL detected inside the popup web view, enabling one-tap native playback.
    private(set) var popupDetectedMediaSource: AnyPlayableMediaSource?
    /// Indicates whether `popupDetectedMediaSource` matched stereoscopic VR heuristics.
    private(set) var isPopupDetectedMediaVR = false

    // MARK: Private State

    /// The current page URL.
    private(set) var currentURL: URL?
    /// The initial URL requested for the browser session.
    let initialURL: URL
    /// The hosted web view, retained weakly to avoid lifecycle cycles.
    @ObservationIgnored
    private weak var webView: WKWebView?
    /// KVO observation catching SPA (`pushState` / `replaceState`) URL changes that skip navigation delegates.
    @ObservationIgnored
    private var urlObservation: NSKeyValueObservation?
    /// KVO observation updating browse history when the webpage title resolves asynchronously.
    @ObservationIgnored
    private var titleObservation: NSKeyValueObservation?
    /// KVO observation tracking whether the web view can navigate backward.
    @ObservationIgnored
    private var canGoBackObservation: NSKeyValueObservation?
    /// KVO observation updating the popup sheet title as OAuth or target pages load.
    @ObservationIgnored
    private var popupTitleObservation: NSKeyValueObservation?
    /// KVO observation catching SPA URL changes inside the popup so stale detected streams clear.
    @ObservationIgnored
    private var popupURLObservation: NSKeyValueObservation?
    /// The current URL loaded in the popup web view, tracked independently from the main browser.
    @ObservationIgnored
    private var popupCurrentURL: URL?
    /// Called when the browser resolves a media URL that can be handed to the native player.
    @ObservationIgnored
    var onNativePlaybackRequested: NativePlaybackRequestHandler?
    /// Called when a website requests presenting an immersive environment.
    @ObservationIgnored
    var onPresentImmersiveEnvironment: ImmersiveEnvironmentPresentHandler?
    /// Called when a website requests dismissing its immersive environment.
    @ObservationIgnored
    var onDismissImmersiveEnvironment: ImmersiveEnvironmentDismissHandler?
    /// Called whenever the web view navigates to a new URL so app state can restore it after VR.
    @ObservationIgnored
    var onURLChanged: (@MainActor (URL) -> Void)?
    /// Called whenever the page URL or title changes so browse history stays up to date.
    @ObservationIgnored
    var onPageMetadataChanged: (@MainActor (URL, String) -> Void)?

    /// Exposes the currently attached web view for lifecycle ownership checks.
    var attachedWebView: WKWebView? {
        webView
    }

    // MARK: Initialization

    /// Creates a browser view model for an initial URL.
    ///
    /// - Parameter initialURL: The first page the embedded browser should load.
    init(initialURL: URL) {
        self.initialURL = initialURL
        currentURL = initialURL
    }

    // MARK: Public Actions

    /// Attaches a web view instance to the model and loads the initial request once.
    ///
    /// - Parameter webView: The `WKWebView` managed by the representable wrapper.
    func attach(webView: WKWebView) {
        let shouldLoadInitialURL = self.webView !== webView
        self.webView = webView

        if shouldLoadInitialURL {
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor [weak self, webView] in
                    self?.syncState(from: webView)
                }
            }
            titleObservation = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor [weak self, webView] in
                    self?.syncState(from: webView)
                }
            }
            canGoBackObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor [weak self, webView] in
                    self?.syncState(from: webView)
                }
            }
        }

        syncState(from: webView)

        if shouldLoadInitialURL, webView.url == nil {
            load(initialURL)
        }
    }

    /// Loads a specific URL in the browser.
    ///
    /// - Parameter url: The destination to request.
    func load(_ url: URL) {
        currentURL = url
        errorMessage = nil
        detectedMediaSource = nil
        isDetectedMediaVR = false
        webView?.load(URLRequest(url: url))
    }

    /// Navigates backward inside the web view history when available.
    ///
    /// - Returns: `true` if the web view navigated back, or `false` if already at its first page.
    func goBack() -> Bool {
        guard let webView, webView.canGoBack else {
            return false
        }

        webView.goBack()
        return true
    }

    /// Updates browser state from the latest web view navigation state.
    ///
    /// - Parameter webView: The web view to read from.
    func syncState(from webView: WKWebView) {
        let previousURL = currentURL
        let didURLChange: Bool
        if let url = webView.url, url != currentURL {
            currentURL = url
            // Clear cached stream detection when moving to a different host or path (including SPA routes).
            if Self.pageKey(for: url) != previousURL.map(Self.pageKey(for:)) {
                detectedMediaSource = nil
                isDetectedMediaVR = false
                lastInterceptedStreamURL = nil
                lastInterceptedAt = nil
            }
            onURLChanged?(url)
            didURLChange = true
        } else {
            didURLChange = false
        }

        let nextTitle = webView.title ?? pageTitle
        let didTitleChange = nextTitle != pageTitle
        pageTitle = nextTitle
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack

        if didURLChange || didTitleChange, let resolvedURL = webView.url ?? currentURL {
            onPageMetadataChanged?(resolvedURL, pageTitle)
        }
    }

    /// Updates the error message for a failed navigation.
    ///
    /// - Parameter error: The navigation error reported by WebKit.
    func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }

        errorMessage = error.localizedDescription
        isLoading = false
    }

    // MARK: Popup Windows

    /// Presents a child web view created by WebKit for `window.open` or `target="_blank"` navigation.
    ///
    /// - Parameter webView: The popup `WKWebView` preserving WebKit's configuration and opener link.
    func presentPopup(webView: WKWebView) {
        // Step 1: Tear down any previously active popup before replacing it.
        if popupWebView !== webView {
            dismissPopup()
        }

        // Step 2: Store the popup and reset presentation metadata.
        popupWebView = webView
        popupCurrentURL = webView.url
        popupTitle = webView.title ?? webView.url?.host ?? ""
        popupErrorMessage = nil
        clearPopupDetectedMedia()

        // Step 3: Observe title and URL updates because OAuth and SPA popups mutate both dynamically.
        popupTitleObservation = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, webView] in
                self?.syncPopupState(from: webView)
            }
        }
        popupURLObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, webView] in
                self?.syncPopupState(from: webView)
            }
        }
    }

    /// Updates the popup sheet title and clears stale media detection when the popup navigates.
    ///
    /// - Parameter webView: The popup web view reporting state changes.
    func syncPopupState(from webView: WKWebView) {
        guard webView === popupWebView else {
            return
        }

        if let url = webView.url, url != popupCurrentURL {
            if Self.pageKey(for: url) != popupCurrentURL.map(Self.pageKey(for:)) {
                clearPopupDetectedMedia()
            }
            popupCurrentURL = url
        }

        if let title = webView.title, !title.isEmpty {
            popupTitle = title
        } else if popupTitle.isEmpty, let host = webView.url?.host {
            popupTitle = host
        }
    }

    /// Updates the popup error banner when navigation inside the popup web view fails.
    ///
    /// - Parameters:
    ///   - error: The navigation error reported by WebKit.
    ///   - webView: The popup web view where the failure occurred.
    func handlePopupNavigationError(_ error: Error, from webView: WKWebView) {
        guard webView === popupWebView else {
            return
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }

        popupErrorMessage = error.localizedDescription
    }

    /// Dismisses the active popup web view and clears its delegates and observers.
    ///
    /// - Parameter webView: Optional popup instance to match so stale close callbacks do not dismiss a newer popup.
    func dismissPopup(for webView: WKWebView? = nil) {
        if let webView, popupWebView !== webView {
            return
        }

        popupTitleObservation = nil
        popupURLObservation = nil
        if let activePopup = popupWebView {
            activePopup.stopLoading()
            activePopup.uiDelegate = nil
            activePopup.navigationDelegate = nil
        }
        popupWebView = nil
        popupCurrentURL = nil
        popupTitle = ""
        popupErrorMessage = nil
        clearPopupDetectedMedia()
    }

    // MARK: URL Normalization

    /// Converts free-form user input into a loadable URL when possible.
    ///
    /// - Parameter rawValue: The user-entered address text.
    /// - Returns: A normalized URL, or `nil` if the text can't produce a valid web URL.
    static func normalizedURL(from rawValue: String) -> URL? {
        let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else {
            return nil
        }

        if let explicitURL = URL(string: trimmedValue), explicitURL.scheme != nil {
            return explicitURL
        }

        guard !trimmedValue.contains(" ") else {
            return nil
        }

        return URL(string: "https://\(trimmedValue)")
    }

    // MARK: Immersive Environments

    /// Approves immersive environment requests initiated from the in-app browser.
    ///
    /// - Parameter frame: The web frame requesting an immersive environment.
    /// - Returns: `true` to allow the webpage to transition into an immersive environment.
    func shouldAllowImmersiveEnvironment(from _: WKFrameInfo) async -> Bool {
        true
    }

    /// Forwards a website immersive environment presentation request to the SwiftUI host.
    ///
    /// - Parameters:
    ///   - environment: The immersive environment created by WebKit.
    ///   - webView: The web view requesting presentation.
    func presentImmersiveEnvironment(_ environment: WKImmersiveEnvironment, from webView: WKWebView) async throws {
        guard let onPresentImmersiveEnvironment else {
            throw WebImmersiveEnvironmentError.presenterUnavailable
        }

        try await onPresentImmersiveEnvironment(environment, webView)
    }

    /// Forwards a website immersive environment dismissal request to the SwiftUI host.
    ///
    /// - Parameter environment: The immersive environment being dismissed by WebKit.
    func dismissImmersiveEnvironment(_ environment: WKImmersiveEnvironment) async {
        await onDismissImmersiveEnvironment?(environment)
    }

    // MARK: Native Playback Handoff

    /// Opens the latest detected stream directly in 180° SBS VR mode without triggering web fullscreen.
    func openDetectedStreamInVR() async {
        await openDetectedStream(in: .sideBySide180, from: webView, mediaSource: detectedMediaSource, isPopup: false)
    }

    /// Opens the latest detected flat stream in the native player so custom environments are available.
    func openDetectedStreamInPlayer() async {
        await openDetectedStream(in: .flat2D, from: webView, mediaSource: detectedMediaSource, isPopup: false)
    }

    /// Opens the latest popup-detected stream directly in 180° SBS VR mode.
    func openPopupDetectedStreamInVR() async {
        await openDetectedStream(
            in: .sideBySide180,
            from: popupWebView,
            mediaSource: popupDetectedMediaSource,
            isPopup: true
        )
    }

    /// Opens the latest popup-detected flat stream in the native player.
    func openPopupDetectedStreamInPlayer() async {
        await openDetectedStream(
            in: .flat2D,
            from: popupWebView,
            mediaSource: popupDetectedMediaSource,
            isPopup: true
        )
    }

    /// Suspends web playback and launches the latest detected stream in the requested projection mode.
    private func openDetectedStream(
        in projectionMode: StereoProjectionMode,
        from targetWebView: WKWebView?,
        mediaSource: AnyPlayableMediaSource?,
        isPopup: Bool
    ) async {
        guard let targetWebView, let mediaSource else {
            return
        }

        // Capture the live URL right before launching or dismissing so SPA route updates stay accurate.
        if isPopup {
            syncPopupState(from: targetWebView)
            await dismissPopupAndPresentPlayer(for: mediaSource, projectionMode: projectionMode, from: targetWebView)
        } else {
            syncState(from: targetWebView)
            await stopWebMediaPresentations(in: targetWebView)
            onNativePlaybackRequested?(mediaSource, projectionMode)
        }
    }

    /// Attempts to route an intercepted browser video into the app's native player flow.
    ///
    /// - Parameters:
    ///   - payload: The JavaScript message body emitted by the embedded web page.
    ///   - sourceWebView: The web view that posted the message; defaults to the main browser web view.
    func handleInterceptedVideoPayload(_ payload: [String: Any], from sourceWebView: WKWebView? = nil) async {
        // Step 1: Identify whether the event originated from the main browser or the active popup.
        let targetWebView: WKWebView
        let isPopup: Bool
        if let sourceWebView {
            if sourceWebView === webView {
                targetWebView = sourceWebView
                isPopup = false
            } else if sourceWebView === popupWebView {
                targetWebView = sourceWebView
                isPopup = true
            } else {
                return
            }
        } else if let webView {
            targetWebView = webView
            isPopup = false
        } else {
            return
        }

        let eventType = payload["eventType"] as? String
        if eventType == "debugLog" {
            #if DEBUG
                let message = payload["message"] as? String ?? "event"
                let details = payload["details"] as? [String: Any] ?? [:]
                let prefix = isPopup ? "=== WEB VIDEO POPUP DEBUG ===" : "=== WEB VIDEO DEBUG ==="
                print(prefix, message, details)
            #endif
            return
        }

        if eventType == "drmDetected" {
            #if DEBUG
                let prefix = isPopup ? "=== WEB VIDEO POPUP DEBUG ===" : "=== WEB VIDEO DEBUG ==="
                print(prefix, "drmDetectedClear", payload["reason"] ?? "unknown")
            #endif
            if isPopup {
                clearPopupDetectedMedia()
            } else {
                clearMainDetectedMedia()
            }
            return
        }

        // Step 2: Sync the source web view URL (including SPA routes) and ignore DRM or unsupported streams.
        let rawPageURL = payload["pageURL"] as? String
        let payloadPageURL = rawPageURL.flatMap(URL.init(string:))
        if isPopup {
            syncPopupState(from: targetWebView)
            if let payloadPageURL, payloadPageURL != popupCurrentURL {
                if Self.pageKey(for: payloadPageURL) != popupCurrentURL.map(Self.pageKey(for:)) {
                    clearPopupDetectedMedia()
                }
                popupCurrentURL = payloadPageURL
            }
        } else {
            syncState(from: targetWebView)
            if let payloadPageURL, payloadPageURL != currentURL {
                if Self.pageKey(for: payloadPageURL) != currentURL.map(Self.pageKey(for:)) {
                    detectedMediaSource = nil
                    isDetectedMediaVR = false
                    lastInterceptedStreamURL = nil
                    lastInterceptedAt = nil
                }
                currentURL = payloadPageURL
                onURLChanged?(payloadPageURL)
            }
        }

        guard let rawStreamURL = payload["streamURL"] as? String,
              let candidateStreamURL = URL(string: rawStreamURL),
              !Self.isDRMProtectedStream(url: candidateStreamURL),
              !Self.isUnsupportedNativeVideoURL(candidateStreamURL)
        else {
            #if DEBUG
                let skippedDisplay = (payload["streamURL"] as? String)
                    .flatMap(URL.init(string:))
                    .map(Self.redactedURLString) ?? "nil"
                let prefix = isPopup ? "=== WEB VIDEO POPUP DEBUG ===" : "=== WEB VIDEO DEBUG ==="
                print(prefix, "swiftSkippedStream", skippedDisplay)
            #endif
            return
        }

        let isStreamDetectedEvent = eventType == "streamDetected"
        let isVRPayload = (payload["isVR"] as? Bool) == true
        let hasVRURLSignal = Self.isLikelyVRURL(candidateStreamURL) || payloadPageURL.map(Self.isLikelyVRURL) == true
        let isVRStream = isVRPayload || hasVRURLSignal

        // Keep automatic fullscreen interception VR-only; flat videos are opt-in via the toolbar button.
        guard isStreamDetectedEvent || isVRStream else {
            return
        }

        let requestHeaders = await makeRequestHeaders(from: payload, webView: targetWebView)
        guard let mediaSource = makePlayableMediaSource(
            from: payload,
            requestHeaders: requestHeaders,
            fallbackPageURL: isPopup ? popupCurrentURL : currentURL,
            fallbackPageTitle: isPopup ? popupTitle : pageTitle
        ) else {
            return
        }

        // Step 3: Cache the latest playable source without letting a flat preview overwrite a VR stream.
        if isPopup {
            if !isPopupDetectedMediaVR || isVRStream {
                popupDetectedMediaSource = mediaSource
                isPopupDetectedMediaVR = isVRStream
            }
        } else {
            if !isDetectedMediaVR || isVRStream {
                detectedMediaSource = mediaSource
                isDetectedMediaVR = isVRStream
            }
        }
        if isStreamDetectedEvent {
            return
        }

        // Step 4: Debounce duplicate events emitted by a single fullscreen gesture while still
        // allowing the user to reopen the same stream after closing the native player.
        let now = Date()
        let lastURL = isPopup ? lastPopupInterceptedStreamURL : lastInterceptedStreamURL
        let lastTimestamp = isPopup ? lastPopupInterceptedAt : lastInterceptedAt
        if mediaSource.streamURL == lastURL,
           let lastTimestamp,
           now.timeIntervalSince(lastTimestamp) < Self.interceptionDebounceInterval
        {
            return
        }

        if isPopup {
            lastPopupInterceptedStreamURL = mediaSource.streamURL
            lastPopupInterceptedAt = now
        } else {
            lastInterceptedStreamURL = mediaSource.streamURL
            lastInterceptedAt = now
        }

        #if DEBUG
            print(
                isPopup ? "=== WEB VIDEO POPUP INTERCEPT === reason:" : "=== WEB VIDEO INTERCEPT === reason:",
                payload["reason"] ?? "unknown",
                "isFallbackHLS:",
                payload["isFallbackHLS"] ?? false,
                "headerNames:",
                requestHeaders.keys.sorted(),
                "url:",
                mediaSource.streamURL.absoluteString
            )
        #endif

        // Step 5: Stop and suspend the webpage's own media session, and dismiss the popup sheet
        // when handing off from a popup so the ancestor `fullScreenCover` can present cleanly.
        if isPopup {
            await dismissPopupAndPresentPlayer(for: mediaSource, projectionMode: .flat2D, from: targetWebView)
        } else {
            await stopWebMediaPresentations(in: targetWebView)
            onNativePlaybackRequested?(mediaSource, .flat2D)
        }
    }

    /// Resumes suspended web media playback after the native player closes.
    func resumeWebMediaIfNeeded() async {
        guard isWebMediaSuspended, let webView else {
            return
        }

        isWebMediaSuspended = false
        await webView.setAllMediaPlaybackSuspended(false)
    }

    // MARK: Helpers

    /// Minimum interval before the same intercepted stream URL can reopen the native player.
    private static let interceptionDebounceInterval: TimeInterval = 1.5
    /// Delay allowing the popup sheet dismissal animation to settle before presenting the player cover.
    private static let popupDismissTransitionDelayMilliseconds = 350
    /// The most recent media URL handed to the native player from the main browser.
    private var lastInterceptedStreamURL: URL?
    /// Timestamp when `lastInterceptedStreamURL` was last forwarded.
    private var lastInterceptedAt: Date?
    /// The most recent media URL handed to the native player from a popup web view.
    private var lastPopupInterceptedStreamURL: URL?
    /// Timestamp when `lastPopupInterceptedStreamURL` was last forwarded.
    private var lastPopupInterceptedAt: Date?
    /// Tracks whether `setAllMediaPlaybackSuspended(true)` was called so resume stays paired.
    private var isWebMediaSuspended = false

    /// Clears cached stream detection and interception debounce state for the main browser web view.
    private func clearMainDetectedMedia() {
        detectedMediaSource = nil
        isDetectedMediaVR = false
        lastInterceptedStreamURL = nil
        lastInterceptedAt = nil
    }

    /// Clears cached stream detection and interception debounce state for the popup web view.
    private func clearPopupDetectedMedia() {
        popupDetectedMediaSource = nil
        isPopupDetectedMediaVR = false
        lastPopupInterceptedStreamURL = nil
        lastPopupInterceptedAt = nil
    }

    /// Stops popup playback, dismisses the popup sheet, and then presents the native player cover.
    private func dismissPopupAndPresentPlayer(
        for mediaSource: AnyPlayableMediaSource,
        projectionMode: StereoProjectionMode,
        from popup: WKWebView
    ) async {
        // Step 1: Suspend, pause, and close any fullscreen media started inside the popup.
        await popup.setAllMediaPlaybackSuspended(true)
        await popup.pauseAllMediaPlayback()
        await popup.closeAllMediaPresentations()

        // Step 2: Dismiss the sheet before `ContentView` presents its `fullScreenCover`.
        dismissPopup(for: popup)
        try? await Task.sleep(for: .milliseconds(Self.popupDismissTransitionDelayMilliseconds))

        // Step 3: Present the native player with the captured media source and projection mode.
        onNativePlaybackRequested?(mediaSource, projectionMode)
    }

    /// Pauses, suspends, and closes WebKit media presentations including late `<video>` fullscreen transitions.
    private func stopWebMediaPresentations(in webView: WKWebView) async {
        if !isWebMediaSuspended {
            isWebMediaSuspended = true
            await webView.setAllMediaPlaybackSuspended(true)
        }

        await webView.pauseAllMediaPlayback()
        await webView.closeAllMediaPresentations()

        // Retry unconditionally because `WKWebView.fullscreenState` only tracks element
        // fullscreen and can report `.notInFullscreen` while `LinearMediaKit` is still opening.
        for delayMilliseconds in [150, 350, 650] {
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard isWebMediaSuspended else {
                break
            }
            await webView.closeAllMediaPresentations()
        }
    }

    /// Builds HTTP headers and mirrors matching WebKit cookies into `HTTPCookieStorage.shared`
    /// so HLS sub-playlists and SAMPLE-AES key fetches can authenticate properly.
    private func makeRequestHeaders(from payload: [String: Any], webView: WKWebView) async -> [String: String] {
        // Step 1: Start with standard page context headers.
        var headers: [String: String] = [:]

        if let rawPageURL = payload["pageURL"] as? String,
           let pageURL = URL(string: rawPageURL)
        {
            headers["Referer"] = pageURL.absoluteString
            if let scheme = pageURL.scheme, let host = pageURL.host {
                headers["Origin"] = "\(scheme)://\(host)"
            }
        }

        if let userAgent = payload["userAgent"] as? String, !userAgent.isEmpty {
            headers["User-Agent"] = userAgent
        }

        // Step 2: Merge headers captured from the page's `.m3u8` and key requests (key headers win on conflict).
        if let streamHeaders = payload["streamHeaders"] as? [String: String] {
            for (key, value) in streamHeaders where !Self.isDisallowedHeaderName(key) {
                headers[key] = value
            }
        }

        if let keyHeaders = payload["keyHeaders"] as? [String: String] {
            for (key, value) in keyHeaders where !Self.isDisallowedHeaderName(key) {
                headers[key] = value
            }
        }

        // Step 3: Mirror WebKit cookies into `HTTPCookieStorage.shared` and attach matching cookies.
        let allCookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        for cookie in allCookies {
            HTTPCookieStorage.shared.setCookie(cookie)
        }

        guard let rawStreamURL = payload["streamURL"] as? String,
              let streamURL = URL(string: rawStreamURL),
              let streamHost = streamURL.host?.lowercased()
        else {
            return headers
        }

        let matchingCookies = allCookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return !domain.isEmpty && (streamHost == domain || streamHost.hasSuffix(".\(domain)"))
        }

        #if DEBUG
            let capturedStreamHeaderNames = (payload["streamHeaders"] as? [String: String])?.keys.sorted() ?? []
            let capturedKeyHeaderNames = (payload["keyHeaders"] as? [String: String])?.keys.sorted() ?? []
            print(
                "=== WEB VIDEO AUTH === reason:",
                payload["reason"] ?? "unknown",
                "totalCookies:",
                allCookies.count,
                "matchingCookies:",
                matchingCookies.count,
                "streamHeaderNames:",
                capturedStreamHeaderNames,
                "keyHeaderNames:",
                capturedKeyHeaderNames,
                "url:",
                Self.redactedURLString(streamURL)
            )
        #endif

        if !matchingCookies.isEmpty {
            let cookieHeaders = HTTPCookie.requestHeaderFields(with: matchingCookies)
            for (key, value) in cookieHeaders {
                headers[key] = value
            }
        }

        return headers
    }

    /// Builds a normalized origin+path key to detect real page changes across SPA routes.
    private static func pageKey(for url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        return "\(scheme)://\(host)\(url.path)"
    }

    /// Returns `true` for FairPlay/DRM URLs that `AVPlayer` cannot play without a content key loader.
    private static func isDRMProtectedStream(url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        return lower.hasPrefix("skd://") ||
            lower.contains("_fp.m3u8") ||
            lower.contains("_fp/") ||
            lower.contains("/fplic") ||
            lower.contains("fairplay")
    }

    /// Query parameter names whose values are redacted in debug logs.
    private static let sensitiveLogQueryParameters: Set<String> = [
        "authorization",
        "auth",
        "token",
        "access_token",
        "u-isem-token",
        "sig",
        "signature",
        "key",
    ]

    /// Masks sensitive query parameter values before printing URLs in debug logs.
    private static func redactedURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems
        else {
            return url.absoluteString
        }

        components.queryItems = queryItems.map { item in
            if sensitiveLogQueryParameters.contains(item.name.lowercased()) {
                return URLQueryItem(name: item.name, value: "REDACTED")
            }
            return item
        }
        return components.string ?? url.absoluteString
    }

    /// Returns `true` for container formats that `AVPlayer` cannot play natively.
    private static func isUnsupportedNativeVideoURL(_ url: URL) -> Bool {
        let lowerPath = url.path.lowercased()
        return lowerPath.hasSuffix(".webm") || lowerPath.hasSuffix(".ogv") || lowerPath.hasSuffix(".ogg")
    }

    /// Regex matching VR-specific URL path segments without matching normal words or resolutions.
    private static let vrPathRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\/_\-.])(?:vr|vr180|vr360|sbs|180x180|equirect|equirectangular|fisheye)(?:$|[\/_\-.])"#,
        options: [.caseInsensitive]
    )

    /// Regex matching unambiguous VR keywords anywhere in a URL string.
    private static let vrKeywordRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\/_\-.?&=])(?:vr180|vr360|sbs|180x180|equirect|equirectangular|fisheye)(?:$|[\/_\-.?&=])"#,
        options: [.caseInsensitive]
    )

    /// Returns `true` when the URL path or query contains recognizable VR stream indicators.
    private static func isLikelyVRURL(_ url: URL) -> Bool {
        let path = url.path
        if let vrPathRegex,
           vrPathRegex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        {
            return true
        }

        let fullString = url.absoluteString
        if let vrKeywordRegex,
           vrKeywordRegex.firstMatch(in: fullString, range: NSRange(fullString.startIndex..., in: fullString)) != nil
        {
            return true
        }

        return false
    }

    /// Rejects hop-by-hop and byte-range headers that `AVURLAsset` manages itself.
    private static func isDisallowedHeaderName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "host" || lower == "content-length" || lower == "connection" || lower == "range"
    }

    /// Builds a playable media source from a browser interception payload when possible.
    ///
    /// The JavaScript bridge sends page metadata as loose dictionary values, so this method
    /// centralizes the validation and URL filtering needed before anything reaches `AVPlayer`.
    private func makePlayableMediaSource(
        from payload: [String: Any],
        requestHeaders: [String: String],
        fallbackPageURL: URL?,
        fallbackPageTitle: String
    ) -> AnyPlayableMediaSource? {
        guard let rawStreamURL = payload["streamURL"] as? String,
              let streamURL = URL(string: rawStreamURL),
              let scheme = streamURL.scheme?.lowercased(),
              ["http", "https"].contains(scheme)
        else {
            return nil
        }

        let resolvedPageURL: URL? = if let rawPageURL = payload["pageURL"] as? String {
            URL(string: rawPageURL)
        } else {
            fallbackPageURL
        }
        let resolvedPageTitle = payload["pageTitle"] as? String ?? fallbackPageTitle

        guard let media = WebPlayableMedia(
            streamURL: streamURL,
            pageURL: resolvedPageURL,
            pageTitle: resolvedPageTitle,
            requestHeaders: requestHeaders.isEmpty ? nil : requestHeaders
        ) else {
            return nil
        }

        return media.asMediaSource
    }
}
