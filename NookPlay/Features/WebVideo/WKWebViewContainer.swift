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

    /// A focused interception script for HTML5 and MSE/HLS video playback.
    ///
    /// Targets two cases:
    /// - direct `http`/`https` media URLs exposed directly on a `<video>` element
    /// - MSE/`blob:` players where the page fetched an `.m3u8` HLS manifest via `fetch`/`XHR`
    private static let videoInterceptionScript = #"""
    (function() {
        if (window.__nookPlayVideoBridgeInstalled) {
            return;
        }

        window.__nookPlayVideoBridgeInstalled = true;

        var lastMasterHLSURL = null;
        var lastMasterHLSHeaders = {};
        var lastAnyHLSURL = null;
        var lastAnyHLSHeaders = {};
        var lastKeyHeaders = {};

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

        function recordCandidateURL(rawURL, rawHeaders) {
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

            // Capture key/license headers separately so auth tokens can be inspected/forwarded.
            if (lower.indexOf('saeslic') !== -1 || lower.indexOf('/lic') !== -1) {
                if (Object.keys(headers).length > 0) {
                    lastKeyHeaders = headers;
                }
                return;
            }

            if (lower.indexOf('.m3u8') === -1) {
                return;
            }

            lastAnyHLSURL = absoluteURL;
            if (Object.keys(headers).length > 0) {
                lastAnyHLSHeaders = headers;
            }

            if (lower.indexOf('/video_') === -1 && lower.indexOf('/audio_') === -1) {
                lastMasterHLSURL = absoluteURL;
                if (Object.keys(headers).length > 0) {
                    lastMasterHLSHeaders = headers;
                }
                postStreamDetected(absoluteURL, lastMasterHLSHeaders, true);
            }
        }

        function postStreamDetected(url, headers, isFallbackHLS) {
            if (!url || url.indexOf('http') !== 0) {
                return;
            }

            try {
                window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                    eventType: 'streamDetected',
                    reason: 'streamDetected',
                    streamURL: url,
                    streamHeaders: headers || {},
                    keyHeaders: lastKeyHeaders,
                    isFallbackHLS: !!isFallbackHLS,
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
                    recordCandidateURL(url, mergedHeaders);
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
                    recordCandidateURL(url, null);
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
                    recordCandidateURL(this.__nookPlayRequestURL, this.__nookPlayRequestHeaders);
                } catch (e) {}
                return originalXHRSetHeader.apply(this, arguments);
            };
        }

        function resolvedStreamInfo(video) {
            if (video) {
                var directURL = video.currentSrc || video.src || null;
                if (directURL && directURL.indexOf('http') === 0) {
                    return { url: directURL, headers: {}, isFallbackHLS: false };
                }
            }

            if (lastMasterHLSURL) {
                return { url: lastMasterHLSURL, headers: lastMasterHLSHeaders, isFallbackHLS: true };
            }

            if (lastAnyHLSURL) {
                return { url: lastAnyHLSURL, headers: lastAnyHLSHeaders, isFallbackHLS: true };
            }

            return null;
        }

        function postVideoPayload(video, reason) {
            var streamInfo = resolvedStreamInfo(video);
            if (!streamInfo || !streamInfo.url || streamInfo.url.indexOf('http') !== 0) {
                return false;
            }

            window.webkit.messageHandlers.nookPlayVideoBridge.postMessage({
                eventType: 'openFullscreen',
                reason: reason,
                streamURL: streamInfo.url,
                streamHeaders: streamInfo.headers,
                keyHeaders: lastKeyHeaders,
                isFallbackHLS: streamInfo.isFallbackHLS,
                pageURL: window.location.href,
                pageTitle: document.title || '',
                userAgent: navigator.userAgent || '',
                isFullscreen: !!document.fullscreenElement
            });
            return true;
        }

        function attachVideo(video) {
            if (!video || video.__nookPlayHandlersInstalled) {
                return;
            }

            video.__nookPlayHandlersInstalled = true;

            video.addEventListener('loadedmetadata', function() {
                var directURL = video.currentSrc || video.src || '';
                if (directURL && directURL.indexOf('http') === 0) {
                    postStreamDetected(directURL, {}, false);
                }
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
            viewModel.syncState(from: webView)
        }

        func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
            viewModel.syncState(from: webView)
        }

        func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
            viewModel.syncState(from: webView)
        }

        func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError error: Error) {
            viewModel.syncState(from: webView)
            viewModel.handleNavigationError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
            viewModel.syncState(from: webView)
            viewModel.handleNavigationError(error)
        }

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == WKWebViewContainer.videoBridgeMessageName,
                  let payload = message.body as? [String: Any]
            else {
                return
            }

            Task { @MainActor [viewModel] in
                await viewModel.handleInterceptedVideoPayload(payload)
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
