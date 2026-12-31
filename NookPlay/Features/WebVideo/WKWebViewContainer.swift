//
//  WKWebViewContainer.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import SwiftUI
import WebKit

/// A SwiftUI wrapper around `WKWebView` for the in-app browser flow.
struct WKWebViewContainer: UIViewRepresentable {
    /// The JavaScript bridge name used for browser-to-native media interception.
    private static let videoBridgeMessageName = "nookPlayVideoBridge"
    /// A desktop Safari user agent matching the running OS version for OAuth and website compatibility.
    static let safariUserAgent: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version.majorVersion).\(version.minorVersion) Safari/605.1.15"
    }()

    /// Enables verbose JS bridge diagnostics in Debug builds only.
    #if DEBUG
        private static let isBridgeDebugLoggingEnabled = true
    #else
        private static let isBridgeDebugLoggingEnabled = false
    #endif

    /// The browser state model that owns navigation actions and UI state.
    let viewModel: WebBrowserViewModel

    /// Creates a configured web view for interactive browsing.
    ///
    /// - Parameter context: The representable context from SwiftUI.
    /// - Returns: A configured `WKWebView` instance.
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.allowsImmersiveEnvironments = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.videoInterceptionScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        configuration.userContentController.add(
            context.coordinator,
            name: Self.videoBridgeMessageName
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.immersiveEnvironmentDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .black
        webView.isOpaque = false

        viewModel.attach(webView: webView)
        return webView
    }

    /// Updates the browser model whenever SwiftUI refreshes the wrapped view.
    ///
    /// - Parameters:
    ///   - webView: The wrapped `WKWebView`.
    ///   - context: The representable context from SwiftUI.
    func updateUIView(_ webView: WKWebView, context _: Context) {
        viewModel.attach(webView: webView)
    }

    /// Creates the delegate coordinator used to observe navigation changes.
    ///
    /// - Returns: A new web view coordinator.
    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    /// Returns the interception script configured for the active build's debug logging flag.
    private static var videoInterceptionScript: String {
        rawVideoInterceptionScript.replacingOccurrences(
            of: "__NOOKPLAY_DEBUG_ENABLED__",
            with: isBridgeDebugLoggingEnabled ? "true" : "false"
        )
    }

    /// A focused interception script for HTML5 and MSE/HLS video playback.
    ///
    /// Targets two cases:
    /// - direct `http`/`https` media URLs exposed directly on a `<video>` element
    /// - MSE/`blob:` players where the page fetched an `.m3u8` HLS manifest via `fetch`/`XHR`
    private static let rawVideoInterceptionScript = #"""
    (function() {
        if (window.__nookPlayVideoBridgeInstalled) {
            return;
        }

        window.__nookPlayVideoBridgeInstalled = true;

        var debugEnabled = __NOOKPLAY_DEBUG_ENABLED__;
        var lastPageKey = currentPageKey();
        var lastMasterHLSURL = null;
        var lastMasterHLSHeaders = {};
        var lastAnyHLSURL = null;
        var lastAnyHLSHeaders = {};
        var lastKeyHeaders = {};
        var drmBlockedURLs = {};
        var vrPathPattern = /(?:^|[\/_\-.])(?:vr|vr180|vr360|sbs|180x180|equirect|equirectangular|fisheye)(?:$|[\/_\-.])/i;
        var vrKeywordPattern = /(?:^|[\/_\-.?&=])(?:vr180|vr360|sbs|180x180|equirect|equirectangular|fisheye)(?:$|[\/_\-.?&=])/i;

        function headerNames(headers) {
            return Object.keys(headers || {}).sort();
        }

        function sanitizeURLForLog(rawURL) {
            if (!rawURL || typeof rawURL !== 'string') {
                return '';
            }
            try {
                var parsed = new URL(rawURL, window.location.href);
                var sensitiveParams = /^(?:authorization|auth|token|access_token|u-isem-token|sig|signature|key)$/i;
                parsed.searchParams.forEach(function(_, paramKey) {
                    if (sensitiveParams.test(paramKey)) {
                        parsed.searchParams.set(paramKey, 'REDACTED');
                    }
                });
                return parsed.href;
            } catch (e) {
                return rawURL;
            }
        }

        function debugLog(message, details) {
            if (!debugEnabled) {
                return;
            }
            try {
                window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                    eventType: 'debugLog',
                    message: message,
                    details: details || {},
                    pageURL: window.location.href
                });
            } catch (e) {}
        }

        function mergeHeaders(target, incoming) {
            var changed = false;
            if (!incoming || typeof incoming !== 'object') {
                return false;
            }

            Object.keys(incoming).forEach(function(key) {
                var value = incoming[key];
                if (typeof value !== 'string' || value.length === 0) {
                    return;
                }
                var lowerKey = key.toLowerCase();
                var existingKey = null;
                Object.keys(target).forEach(function(candidateKey) {
                    if (candidateKey.toLowerCase() === lowerKey) {
                        existingKey = candidateKey;
                    }
                });
                if (existingKey && target[existingKey] === value) {
                    return;
                }
                if (existingKey && existingKey !== key) {
                    delete target[existingKey];
                }
                target[key] = value;
                changed = true;
            });

            return changed;
        }

        function combinedStreamHeaders(baseHeaders) {
            var merged = {};
            mergeHeaders(merged, lastAnyHLSHeaders);
            mergeHeaders(merged, baseHeaders);
            return merged;
        }

        function currentPageKey() {
            return (window.location.origin || '') + (window.location.pathname || '');
        }

        function resetStreamCacheIfPageChanged() {
            var pageKey = currentPageKey();
            if (pageKey === lastPageKey) {
                return;
            }
            lastPageKey = pageKey;
            lastMasterHLSURL = null;
            lastMasterHLSHeaders = {};
            lastAnyHLSURL = null;
            lastAnyHLSHeaders = {};
            lastKeyHeaders = {};
            drmBlockedURLs = {};
        }

        function markCurrentStreamAsDRM(reason, explicitURL) {
            resetStreamCacheIfPageChanged();
            if (explicitURL) {
                drmBlockedURLs[explicitURL] = true;
            }
            if (lastMasterHLSURL) {
                drmBlockedURLs[lastMasterHLSURL] = true;
            }
            if (lastAnyHLSURL) {
                drmBlockedURLs[lastAnyHLSURL] = true;
            }
            lastMasterHLSURL = null;
            lastMasterHLSHeaders = {};
            lastAnyHLSURL = null;
            lastAnyHLSHeaders = {};
            lastKeyHeaders = {};
            try {
                window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                    eventType: 'drmDetected',
                    reason: reason || 'drmDetected',
                    pageURL: window.location.href
                });
            } catch (e) {}
        }

        function isDRMProtectedURL(url) {
            if (!url || typeof url !== 'string') {
                return false;
            }
            var lower = url.toLowerCase();
            return lower.indexOf('skd://') === 0 ||
                lower.indexOf('_fp.m3u8') !== -1 ||
                lower.indexOf('_fp/') !== -1 ||
                lower.indexOf('/fplic') !== -1 ||
                lower.indexOf('fairplay') !== -1;
        }

        function isUnsupportedNativeVideoURL(rawURL) {
            if (!rawURL || typeof rawURL !== 'string') {
                return true;
            }
            try {
                var parsed = new URL(rawURL, window.location.href);
                var pathname = (parsed.pathname || '').toLowerCase();
                return pathname.endsWith('.webm') || pathname.endsWith('.ogv') || pathname.endsWith('.ogg');
            } catch (e) {
                return false;
            }
        }

        function isLikelyVRURL(rawURL) {
            if (!rawURL || typeof rawURL !== 'string') {
                return false;
            }
            try {
                var parsed = new URL(rawURL, window.location.href);
                if (vrPathPattern.test(parsed.pathname || '')) {
                    return true;
                }
                return vrKeywordPattern.test(parsed.href || '');
            } catch (e) {
                return vrKeywordPattern.test(rawURL);
            }
        }

        function hasVRCanvasPlayer(video) {
            if (!document.querySelectorAll) {
                return false;
            }

            // Recognize well-known WebGL/VR engines such as Three.js and A-Frame.
            if (document.querySelector('canvas[data-engine*="three"], a-scene')) {
                return true;
            }

            if (!video) {
                return false;
            }

            // Treat a hidden video paired with a large visible canvas as a WebGL VR player.
            var isVideoHidden = false;
            try {
                var videoStyle = window.getComputedStyle(video);
                var videoRect = video.getBoundingClientRect();
                isVideoHidden = videoStyle.display === 'none' ||
                    videoStyle.visibility === 'hidden' ||
                    videoRect.width < 16 ||
                    videoRect.height < 16;
            } catch (e) {}

            if (!isVideoHidden) {
                return false;
            }

            var canvases = document.querySelectorAll('canvas');
            for (var i = 0; i < canvases.length; i++) {
                try {
                    var rect = canvases[i].getBoundingClientRect();
                    if (rect.width >= 150 && rect.height >= 150) {
                        return true;
                    }
                } catch (e) {}
            }

            return false;
        }

        function isDRMProtectedVideo(video, streamURL) {
            if (isDRMProtectedURL(streamURL)) {
                return true;
            }
            try {
                if (video && video.mediaKeys) {
                    return true;
                }
            } catch (e) {}
            return false;
        }

        function isLikelyVRVideo(video, streamURL) {
            return isLikelyVRURL(streamURL) ||
                isLikelyVRURL(window.location.href) ||
                hasVRCanvasPlayer(video);
        }

        function headersToObject(rawHeaders) {
            var result = {};
            if (!rawHeaders) {
                return result;
            }

            try {
                if (typeof Headers !== 'undefined' && rawHeaders instanceof Headers) {
                    rawHeaders.forEach(function(value, key) {
                        result[String(key)] = String(value);
                    });
                } else if (Array.isArray(rawHeaders)) {
                    rawHeaders.forEach(function(pair) {
                        if (pair && pair.length >= 2) {
                            result[String(pair[0])] = String(pair[1]);
                        }
                    });
                } else if (typeof rawHeaders === 'object') {
                    Object.keys(rawHeaders).forEach(function(key) {
                        result[String(key)] = String(rawHeaders[key]);
                    });
                }
            } catch (e) {}

            return result;
        }

        function refreshDetectedStream(reason) {
            var targetURL = lastMasterHLSURL || lastAnyHLSURL;
            if (!targetURL || isDRMProtectedURL(targetURL) || isUnsupportedNativeVideoURL(targetURL)) {
                return;
            }
            var headers = combinedStreamHeaders(lastMasterHLSHeaders);
            postStreamDetected(targetURL, headers, true, isLikelyVRVideo(null, targetURL), reason);
        }

        function hlsPathname(rawURL) {
            if (!rawURL || typeof rawURL !== 'string') {
                return '';
            }
            try {
                return (new URL(rawURL, window.location.href).pathname || '').toLowerCase();
            } catch (e) {
                return rawURL.toLowerCase();
            }
        }

        function hlsBaseName(pathname) {
            var lastSlash = pathname.lastIndexOf('/');
            var filename = lastSlash === -1 ? pathname : pathname.slice(lastSlash + 1);
            return filename.replace(/\.m3u8$/i, '');
        }

        function isAudioOrSidecarHLSURL(rawURL) {
            var pathname = hlsPathname(rawURL);
            if (!pathname) {
                return false;
            }
            // Match dedicated sidecar directories such as `/audio/.../ts_audio_123.m3u8` and `/subtitles/...`.
            if (/(?:^|\/)(?:audio|sub|subtitle|subtitles|caption|captions|text|iframe|i-frame)(?:\/|$)/i.test(pathname)) {
                return true;
            }
            if (/(?:^|\/)audio_/i.test(pathname)) {
                return true;
            }
            var baseName = hlsBaseName(pathname);
            return /(?:^|[_\-.])(?:audio|subtitle|subtitles|caption|captions|iframe|i-frame)(?:[_\-.]|$)/i.test(baseName);
        }

        function isMediaVariantHLSURL(rawURL) {
            if (isAudioOrSidecarHLSURL(rawURL)) {
                return true;
            }
            var pathname = hlsPathname(rawURL);
            if (!pathname) {
                return false;
            }
            if (/(?:^|\/)video_/i.test(pathname)) {
                return true;
            }
            var baseName = hlsBaseName(pathname);
            return /(?:^|[_\-.])video[_-]/i.test(baseName);
        }

        function isInterestingDebugURL(lower) {
            return lower.indexOf('.m3u8') !== -1 ||
                lower.indexOf('.mpd') !== -1 ||
                lower.indexOf('saeslic') !== -1 ||
                lower.indexOf('/fplic') !== -1 ||
                lower.indexOf('/lic') !== -1 ||
                lower.indexOf('activate_token') !== -1;
        }

        function recordCandidateURL(rawURL, rawHeaders, source) {
            resetStreamCacheIfPageChanged();

            if (!rawURL || typeof rawURL !== 'string') {
                return;
            }

            var absoluteURL;
            try {
                absoluteURL = new URL(rawURL, window.location.href).href;
            } catch (e) {
                return;
            }

            if (absoluteURL.indexOf('http') !== 0) {
                return;
            }

            var headers = headersToObject(rawHeaders);
            var lower = absoluteURL.toLowerCase();
            var isDRM = isDRMProtectedURL(absoluteURL);

            if (isInterestingDebugURL(lower)) {
                debugLog('networkCandidate', {
                    source: source || 'unknown',
                    url: sanitizeURLForLog(absoluteURL),
                    headerNames: headerNames(headers),
                    isDRM: isDRM
                });
            }

            // Skip FairPlay/DRM manifests completely and clear any cached stream tied to this DRM session.
            if (isDRM) {
                if (lower.indexOf('.m3u8') !== -1 || lower.indexOf('/fplic') !== -1 || lower.indexOf('fairplay') !== -1) {
                    debugLog('skippedDRMURL', { source: source || 'unknown', url: sanitizeURLForLog(absoluteURL) });
                }
                markCurrentStreamAsDRM(source || 'networkDRM', lower.indexOf('.m3u8') !== -1 ? absoluteURL : null);
                return;
            }

            // Capture key/license headers separately so auth tokens are forwarded and refresh cached streams.
            if (lower.indexOf('saeslic') !== -1 || lower.indexOf('/lic') !== -1) {
                if (mergeHeaders(lastKeyHeaders, headers)) {
                    refreshDetectedStream('keyHeaders');
                }
                return;
            }

            if (lower.indexOf('.m3u8') === -1 || drmBlockedURLs[absoluteURL]) {
                return;
            }

            var isSidecarHLS = isAudioOrSidecarHLSURL(absoluteURL);
            var isVariantHLS = isMediaVariantHLSURL(absoluteURL);

            // Prevent audio/subtitle sidecars or video variants from overwriting a master HLS manifest.
            if (!lastAnyHLSURL || !isVariantHLS || (!isSidecarHLS && isAudioOrSidecarHLSURL(lastAnyHLSURL))) {
                lastAnyHLSURL = absoluteURL;
            }
            var didMergeAnyHeaders = mergeHeaders(lastAnyHLSHeaders, headers);

            if (!isVariantHLS) {
                lastMasterHLSURL = absoluteURL;
                mergeHeaders(lastMasterHLSHeaders, headers);
                postStreamDetected(
                    absoluteURL,
                    combinedStreamHeaders(lastMasterHLSHeaders),
                    true,
                    isLikelyVRVideo(null, absoluteURL),
                    'masterHLS'
                );
            } else if (didMergeAnyHeaders) {
                // Re-post when media playlists carry auth headers absent from the master manifest request.
                refreshDetectedStream('mediaHLSHeaders');
            }
        }

        function postStreamDetected(url, headers, isFallbackHLS, isVR, reason) {
            if (!url || url.indexOf('http') !== 0 || isDRMProtectedURL(url) || drmBlockedURLs[url]) {
                return;
            }

            try {
                window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                    eventType: 'streamDetected',
                    reason: reason || 'streamDetected',
                    streamURL: url,
                    streamHeaders: headers || {},
                    keyHeaders: lastKeyHeaders,
                    isFallbackHLS: !!isFallbackHLS,
                    isVR: !!isVR,
                    pageURL: window.location.href,
                    pageTitle: document.title || '',
                    userAgent: navigator.userAgent || ''
                });
            } catch (e) {}
        }

        // Hook `fetch` to capture HLS master manifests and request headers from MSE players.
        var originalFetch = window.fetch;
        if (originalFetch) {
            window.fetch = function(input, init) {
                try {
                    var url = typeof input === 'string' ? input : (input && input.url);
                    var mergedHeaders = headersToObject(input && input.headers);
                    var initHeaders = headersToObject(init && init.headers);
                    Object.keys(initHeaders).forEach(function(key) {
                        mergedHeaders[key] = initHeaders[key];
                    });
                    recordCandidateURL(url, mergedHeaders, 'fetch');
                } catch (e) {}
                return originalFetch.apply(this, arguments);
            };
        }

        // Hook `XMLHttpRequest.open` and `setRequestHeader` for players fetching `.m3u8` via XHR.
        var originalXHROpen = XMLHttpRequest.prototype.open;
        var originalXHRSetHeader = XMLHttpRequest.prototype.setRequestHeader;
        if (originalXHROpen) {
            XMLHttpRequest.prototype.open = function(method, url) {
                try {
                    this.__nookPlayRequestURL = url;
                    this.__nookPlayRequestHeaders = {};
                    recordCandidateURL(url, null, 'xhr.open');
                } catch (e) {}
                return originalXHROpen.apply(this, arguments);
            };
        }
        if (originalXHRSetHeader) {
            XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
                try {
                    if (!this.__nookPlayRequestHeaders) {
                        this.__nookPlayRequestHeaders = {};
                    }
                    this.__nookPlayRequestHeaders[String(name)] = String(value);
                    recordCandidateURL(this.__nookPlayRequestURL, this.__nookPlayRequestHeaders, 'xhr.header');
                } catch (e) {}
                return originalXHRSetHeader.apply(this, arguments);
            };
        }

        function resolvedStreamInfo(video) {
            resetStreamCacheIfPageChanged();

            if (video) {
                var directURL = video.currentSrc || video.src || null;
                if (directURL && directURL.indexOf('http') === 0) {
                    return { url: directURL, headers: combinedStreamHeaders({}), isFallbackHLS: false };
                }
            }

            if (lastMasterHLSURL) {
                return { url: lastMasterHLSURL, headers: combinedStreamHeaders(lastMasterHLSHeaders), isFallbackHLS: true };
            }

            if (lastAnyHLSURL) {
                return { url: lastAnyHLSURL, headers: combinedStreamHeaders({}), isFallbackHLS: true };
            }

            return null;
        }

        function postVideoPayload(video, reason) {
            var streamInfo = resolvedStreamInfo(video);
            if (!streamInfo || !streamInfo.url || streamInfo.url.indexOf('http') !== 0) {
                debugLog('fullscreenNoStream', {
                    reason: reason,
                    currentSrc: sanitizeURLForLog((video && video.currentSrc) || ''),
                    src: sanitizeURLForLog((video && video.src) || ''),
                    hasMediaKeys: !!(video && video.mediaKeys),
                    readyState: video ? video.readyState : -1
                });
                return false;
            }

            var isDRM = isDRMProtectedVideo(video, streamInfo.url);
            var isVR = isLikelyVRVideo(video, streamInfo.url);

            // Leave normal 2D and FairPlay/EME videos untouched in WebKit's native player.
            if (isDRM || !isVR) {
                if (isDRM) {
                    markCurrentStreamAsDRM(reason || 'fullscreenDRM', streamInfo.url);
                }
                debugLog('fullscreenNotIntercepted', {
                    reason: reason,
                    url: sanitizeURLForLog(streamInfo.url),
                    isDRM: isDRM,
                    isVR: isVR,
                    hasMediaKeys: !!(video && video.mediaKeys)
                });
                return false;
            }

            window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                eventType: 'openFullscreen',
                reason: reason,
                streamURL: streamInfo.url,
                streamHeaders: streamInfo.headers,
                keyHeaders: lastKeyHeaders,
                isFallbackHLS: streamInfo.isFallbackHLS,
                isVR: true,
                pageURL: window.location.href,
                pageTitle: document.title || '',
                userAgent: navigator.userAgent || '',
                isFullscreen: !!document.fullscreenElement
            });
            return true;
        }

        function notifyDetectedStream(video, reason) {
            var streamInfo = resolvedStreamInfo(video);
            debugLog('videoEvent', {
                reason: reason || 'unknown',
                currentSrc: sanitizeURLForLog((video && video.currentSrc) || ''),
                src: sanitizeURLForLog((video && video.src) || ''),
                hasMediaKeys: !!(video && video.mediaKeys),
                readyState: video ? video.readyState : -1,
                resolvedURL: sanitizeURLForLog((streamInfo && streamInfo.url) || ''),
                streamHeaderNames: headerNames(streamInfo && streamInfo.headers),
                keyHeaderNames: headerNames(lastKeyHeaders)
            });

            if (!streamInfo || !streamInfo.url || streamInfo.url.indexOf('http') !== 0) {
                return;
            }
            if (isDRMProtectedVideo(video, streamInfo.url)) {
                debugLog('skippedDRMVideo', {
                    reason: reason || 'unknown',
                    url: sanitizeURLForLog(streamInfo.url),
                    hasMediaKeys: !!(video && video.mediaKeys)
                });
                markCurrentStreamAsDRM(reason || 'videoDRM', streamInfo.url);
                return;
            }
            if (isUnsupportedNativeVideoURL(streamInfo.url)) {
                debugLog('skippedUnsupportedURL', {
                    reason: reason || 'unknown',
                    url: sanitizeURLForLog(streamInfo.url)
                });
                return;
            }
            postStreamDetected(
                streamInfo.url,
                streamInfo.headers,
                streamInfo.isFallbackHLS,
                isLikelyVRVideo(video, streamInfo.url),
                reason || 'videoEvent'
            );
        }

        function attachVideo(video) {
            if (!video || video.__nookPlayHandlersInstalled) {
                return;
            }

            video.__nookPlayHandlersInstalled = true;

            video.addEventListener('loadedmetadata', function() {
                notifyDetectedStream(video, 'loadedmetadata');
            });

            video.addEventListener('webkitbeginfullscreen', function() {
                if (postVideoPayload(video, 'webkitbeginfullscreen')) {
                    try {
                        video.pause();
                        if (video.webkitExitFullscreen) {
                            video.webkitExitFullscreen();
                        }
                        if (video.webkitExitFullScreen) {
                            video.webkitExitFullScreen();
                        }
                    } catch (e) {}
                }
            });

            video.addEventListener('fullscreenchange', function() {
                if (document.fullscreenElement === video) {
                    if (postVideoPayload(video, 'fullscreenchange')) {
                        try {
                            video.pause();
                            if (document.exitFullscreen) {
                                document.exitFullscreen();
                            }
                            if (document.webkitExitFullscreen) {
                                document.webkitExitFullscreen();
                            }
                        } catch (e) {}
                    }
                }
            });

            video.addEventListener('play', function() {
                notifyDetectedStream(video, 'play');
                if (document.fullscreenElement === video) {
                    postVideoPayload(video, 'play-while-fullscreen');
                }
            });
        }

        function hookFullscreenMethod(proto, methodName, returnsPromise) {
            if (!proto || !proto[methodName]) {
                return;
            }

            var original = proto[methodName];
            proto[methodName] = function() {
                try {
                    var targetVideo = null;
                    if (this && this.tagName === 'VIDEO') {
                        targetVideo = this;
                    } else if (this && this.querySelector) {
                        targetVideo = this.querySelector('video');
                    }

                    if (targetVideo && postVideoPayload(targetVideo, methodName)) {
                        try {
                            targetVideo.pause();
                        } catch (e) {}
                        return returnsPromise ? Promise.resolve() : undefined;
                    }
                } catch (e) {}
                return original.apply(this, arguments);
            };
        }

        // Hook all standard and WebKit-prefixed fullscreen entry points (including capital-S variants).
        hookFullscreenMethod(HTMLVideoElement.prototype, 'requestFullscreen', true);
        hookFullscreenMethod(HTMLVideoElement.prototype, 'webkitRequestFullscreen', false);
        hookFullscreenMethod(HTMLVideoElement.prototype, 'webkitRequestFullScreen', false);
        hookFullscreenMethod(HTMLVideoElement.prototype, 'webkitEnterFullscreen', false);
        hookFullscreenMethod(HTMLVideoElement.prototype, 'webkitEnterFullScreen', false);
        hookFullscreenMethod(Element.prototype, 'requestFullscreen', true);
        hookFullscreenMethod(Element.prototype, 'webkitRequestFullscreen', false);
        hookFullscreenMethod(Element.prototype, 'webkitRequestFullScreen', false);

        function scanAndObserve() {
            if (document.querySelectorAll) {
                document.querySelectorAll('video').forEach(attachVideo);
            }

            var target = document.documentElement || document.body;
            if (!target) {
                return;
            }

            var observer = new MutationObserver(function(mutations) {
                mutations.forEach(function(mutation) {
                    mutation.addedNodes.forEach(function(node) {
                        if (!node || node.nodeType !== Node.ELEMENT_NODE) {
                            return;
                        }

                        if (node.tagName === 'VIDEO') {
                            attachVideo(node);
                        }

                        if (node.querySelectorAll) {
                            node.querySelectorAll('video').forEach(attachVideo);
                        }
                    });
                });
            });

            observer.observe(target, {
                childList: true,
                subtree: true
            });
        }

        if (document.documentElement) {
            scanAndObserve();
        } else {
            document.addEventListener('DOMContentLoaded', scanAndObserve, { once: true });
        }
    })();
    """#
}

// MARK: - Coordinator

extension WKWebViewContainer {
    /// Bridges WebKit navigation, script, and immersive environment callbacks into the browser model.
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKImmersiveEnvironmentDelegate {
        /// The browser model receiving navigation state updates.
        private let viewModel: WebBrowserViewModel

        /// Creates a coordinator for a specific browser model.
        ///
        /// - Parameter viewModel: The observable browser state model.
        init(viewModel: WebBrowserViewModel) {
            self.viewModel = viewModel
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
            handleStateSync(for: webView)
        }

        func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
            handleStateSync(for: webView)
        }

        func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
            handleStateSync(for: webView)
        }

        func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError error: Error) {
            handleNavigationFailure(error, for: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
            handleNavigationFailure(error, for: webView)
        }

        // MARK: WKUIDelegate

        /// Creates a child web view for popups and `target="_blank"` navigation while preserving opener state.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures _: WKWindowFeatures
        ) -> WKWebView? {
            // Keep nested links inside the already open popup instead of stacking multiple sheets.
            if webView === viewModel.popupWebView {
                if navigationAction.targetFrame == nil {
                    webView.load(navigationAction.request)
                }
                return nil
            }

            // Initialize the child web view with WebKit's provided configuration so cookies and `window.opener` stay intact.
            let popupWebView = WKWebView(frame: .zero, configuration: configuration)
            popupWebView.customUserAgent = WKWebViewContainer.safariUserAgent
            popupWebView.navigationDelegate = self
            popupWebView.uiDelegate = self
            popupWebView.allowsBackForwardNavigationGestures = true
            popupWebView.scrollView.contentInsetAdjustmentBehavior = .never
            popupWebView.backgroundColor = .black
            popupWebView.isOpaque = false

            viewModel.presentPopup(webView: popupWebView)
            // Do not call `popupWebView.load(...)` here; WebKit performs the load and preserves POST/opener metadata.
            return popupWebView
        }

        /// Dismisses the popup sheet when the webpage calls `window.close()`.
        func webViewDidClose(_ webView: WKWebView) {
            viewModel.dismissPopup(for: webView)
        }

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == WKWebViewContainer.videoBridgeMessageName,
                  let sourceWebView = message.webView,
                  sourceWebView === viewModel.attachedWebView || sourceWebView === viewModel.popupWebView,
                  let payload = message.body as? [String: Any]
            else {
                return
            }

            Task { @MainActor [viewModel, sourceWebView] in
                await viewModel.handleInterceptedVideoPayload(payload, from: sourceWebView)
            }
        }

        // MARK: Helpers

        /// Routes navigation state updates to either the main browser or the active popup sheet.
        private func handleStateSync(for webView: WKWebView) {
            if webView === viewModel.attachedWebView {
                viewModel.syncState(from: webView)
            } else if webView === viewModel.popupWebView {
                viewModel.syncPopupState(from: webView)
            }
        }

        /// Routes navigation errors to either the main browser or the active popup sheet.
        private func handleNavigationFailure(_ error: Error, for webView: WKWebView) {
            if webView === viewModel.attachedWebView {
                viewModel.syncState(from: webView)
                viewModel.handleNavigationError(error)
            } else if webView === viewModel.popupWebView {
                viewModel.syncPopupState(from: webView)
                viewModel.handlePopupNavigationError(error, from: webView)
            }
        }

        // MARK: WKImmersiveEnvironmentDelegate

        /// Authorizes whether a webpage frame may request an immersive environment.
        func webView(_: WKWebView, shouldAllowImmersiveEnvironmentFrom frame: WKFrameInfo) async -> Bool {
            await viewModel.shouldAllowImmersiveEnvironment(from: frame)
        }

        /// Presents a website-provided immersive environment through the browser view model.
        func webView(_ webView: WKWebView, presentImmersiveEnvironment environment: WKImmersiveEnvironment) async throws {
            try await viewModel.presentImmersiveEnvironment(environment, from: webView)
        }

        /// Dismisses an active website-provided immersive environment through the browser view model.
        func webView(_: WKWebView, dismissImmersiveEnvironment environment: WKImmersiveEnvironment) async {
            await viewModel.dismissImmersiveEnvironment(environment)
        }
    }
}

/// A lightweight SwiftUI wrapper displaying a WebKit-created popup `WKWebView` inside a sheet.
struct WKPopupWebViewContainer: UIViewRepresentable {
    /// The child web view created by WebKit in `createWebViewWith`.
    let webView: WKWebView

    /// Returns the existing child web view directly so WebKit preserves its pending load and opener link.
    func makeUIView(context _: Context) -> WKWebView {
        webView
    }

    /// Leaves the popup web view managed directly by WebKit and its coordinator delegate.
    func updateUIView(_: WKWebView, context _: Context) {}
}
