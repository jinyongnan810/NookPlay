//
//  WebBrowserView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import SwiftUI
import WebKit

/// An in-app browser for web-hosted video sites.
struct WebBrowserView: View {
    // MARK: Environment

    /// Shared app state used to present the native fullscreen player and immersive spaces.
    @Environment(AppModel.self) private var appModel
    /// Dismiss action used to return to the Web tab root when there is no previous URL.
    @Environment(\.dismiss) private var dismiss
    /// System action used to open the website immersive space.
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    /// System action used to dismiss any currently open immersive space.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    // MARK: State

    /// The browser state and navigation coordinator for this screen.
    @State private var viewModel: WebBrowserViewModel

    // MARK: Initialization

    /// Creates a browser screen for a specific destination URL.
    ///
    /// - Parameter initialURL: The first URL to load.
    init(initialURL: URL) {
        _viewModel = State(initialValue: WebBrowserViewModel(initialURL: initialURL))
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }

            WKWebViewContainer(viewModel: viewModel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
        .background(Color.black.opacity(0.04))
        .navigationTitle(viewModel.pageTitle.isEmpty ? "Browser" : viewModel.pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    handleBackAction()
                } label: {
                    Image(systemName: "chevron.backward")
                }
                .accessibilityLabel("Back")
            }

            if let currentURL = viewModel.currentURL {
                ToolbarItem(placement: .topBarTrailing) {
                    let isPinned = appModel.webHistoryStore.isPinned(url: currentURL)
                    Button {
                        appModel.webHistoryStore.togglePin(url: currentURL, title: viewModel.pageTitle)
                    } label: {
                        Image(systemName: isPinned ? "star.fill" : "star")
                            .foregroundStyle(isPinned ? .yellow : .primary)
                    }
                    .accessibilityLabel(isPinned ? "Unpin page" : "Pin page")
                }
            }

            if viewModel.detectedMediaSource != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    if viewModel.isDetectedMediaVR {
                        Button("VR 180°", systemImage: "view.3d") {
                            Task {
                                await viewModel.openDetectedStreamInVR()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Open in Player", systemImage: "play.rectangle") {
                            Task {
                                await viewModel.openDetectedStreamInPlayer()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint("Plays the detected video in the native player with custom environments.")
                    }
                }
            }
        }
        .onAppear {
            // Reassign callbacks during appearance so the view model always targets the
            // current shared app model and SwiftUI scene actions.
            viewModel.onNativePlaybackRequested = { mediaSource, initialProjectionMode in
                appModel.presentPlayer(for: mediaSource, initialProjectionMode: initialProjectionMode)
            }
            viewModel.onPresentImmersiveEnvironment = { environment, webView in
                try await presentWebImmersiveEnvironment(environment, from: webView)
            }
            viewModel.onDismissImmersiveEnvironment = { environment in
                await dismissWebImmersiveEnvironment(environment)
            }
            viewModel.onURLChanged = { url in
                appModel.recordVisitedWebURL(url)
            }
            viewModel.onPageMetadataChanged = { url, title in
                appModel.recordWebHistory(url: url, title: title)
            }
            if let currentURL = viewModel.currentURL {
                appModel.recordVisitedWebURL(currentURL)
            }
        }
        .onChange(of: appModel.isPlayerPresented) { _, isPresented in
            guard !isPresented else {
                return
            }

            Task {
                await viewModel.resumeWebMediaIfNeeded()
            }
        }
        .onDisappear {
            // Avoid resuming web playback when the main window is intentionally hidden for stereo VR.
            if !appModel.isPlayerPresented, !appModel.isStereoWindowDismissed {
                Task {
                    await viewModel.resumeWebMediaIfNeeded()
                }
            }

            // Tear down the immersive space if the user leaves the browser owning it.
            guard let webView = viewModel.attachedWebView,
                  appModel.ownsWebImmersiveEnvironment(for: webView)
            else {
                return
            }

            Task {
                await dismissImmersiveSpace()
            }
        }
        .sheet(
            isPresented: popupSheetBinding,
            onDismiss: {
                viewModel.dismissPopup()
            }
        ) {
            if let popupWebView = viewModel.popupWebView {
                popupSheetView(for: popupWebView)
            }
        }
    }

    // MARK: Helpers

    /// Bridges `viewModel.popupWebView` presence into a SwiftUI sheet presentation binding.
    private var popupSheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.popupWebView != nil },
            set: { isPresented in
                if !isPresented {
                    viewModel.dismissPopup()
                }
            }
        )
    }

    /// Builds the modal container hosting a popup `WKWebView` with title and close controls.
    ///
    /// - Parameter popupWebView: The child web view created by WebKit.
    private func popupSheetView(for popupWebView: WKWebView) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let errorMessage = viewModel.popupErrorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                }

                WKPopupWebViewContainer(webView: popupWebView)
                    .id(ObjectIdentifier(popupWebView))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            }
            .navigationTitle(viewModel.popupTitle.isEmpty ? "Browser" : viewModel.popupTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        viewModel.dismissPopup()
                    }
                }

                if viewModel.popupDetectedMediaSource != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        if viewModel.isPopupDetectedMediaVR {
                            Button("VR 180°", systemImage: "view.3d") {
                                Task {
                                    await viewModel.openPopupDetectedStreamInVR()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button("Open in Player", systemImage: "play.rectangle") {
                                Task {
                                    await viewModel.openPopupDetectedStreamInPlayer()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityHint("Plays the detected video in the native player with custom environments.")
                        }
                    }
                }
            }
        }
        .frame(minWidth: 760, idealWidth: 960, minHeight: 580, idealHeight: 680)
    }

    /// Navigates to the previous webpage when available, otherwise returns to the Web entry screen.
    private func handleBackAction() {
        if viewModel.goBack() {
            return
        }

        if let previousURL = appModel.popWebBackURL() {
            viewModel.load(previousURL)
            return
        }

        dismiss()
    }

    /// Dismisses any existing immersive space and opens the website immersive space.
    ///
    /// - Parameters:
    ///   - environment: The immersive environment provided by WebKit.
    ///   - webView: The web view requesting presentation.
    private func presentWebImmersiveEnvironment(
        _ environment: WKImmersiveEnvironment,
        from webView: WKWebView
    ) async throws {
        // Step 1: Close any immersive space that is already open before presenting the web space.
        if appModel.isImmersiveSpacePresented || appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        // Step 2: Store the environment and owning web view so the space scene can render it.
        appModel.beginWebImmersiveEnvironment(environment, from: webView)

        // Step 3: Ask visionOS to open the dedicated web immersive space and report failures to WebKit.
        let result = await openImmersiveSpace(id: AppModel.webImmersiveSpaceID)
        switch result {
        case .opened:
            return
        case .userCancelled:
            appModel.endWebImmersiveEnvironment(environment)
            throw WebImmersiveEnvironmentError.userCancelled
        case .error:
            appModel.endWebImmersiveEnvironment(environment)
            throw WebImmersiveEnvironmentError.openFailed
        @unknown default:
            appModel.endWebImmersiveEnvironment(environment)
            throw WebImmersiveEnvironmentError.openFailed
        }
    }

    /// Dismisses the website immersive space in response to a WebKit dismissal request.
    ///
    /// - Parameter environment: The immersive environment being dismissed by WebKit.
    private func dismissWebImmersiveEnvironment(_ environment: WKImmersiveEnvironment) async {
        // Step 1: Mark that WebKit initiated dismissal to prevent echoing a redundant callback.
        appModel.beginDismissingWebImmersiveEnvironment(for: environment)

        // Step 2: Close the immersive space when it is still visible.
        if appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        // Step 3: Clear any remaining environment reference.
        appModel.endWebImmersiveEnvironment(environment)
    }
}

#Preview {
    NavigationStack {
        WebBrowserView(initialURL: URL(string: "https://www.apple.com")!)
    }
}
