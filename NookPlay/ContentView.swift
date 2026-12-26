//
//  ContentView.swift
//  NookPlay
//
//  Created by Yuunan kin on 2026/03/19.
//

import SwiftUI

/// The root container for the main app window.
///
/// This view hosts the app's three top-level video areas in tabs.
struct ContentView: View {
    // MARK: Environment

    /// Shared app state holding tab selection, web navigation stack, and playback session.
    @Environment(AppModel.self) private var appModel

    // MARK: Body

    var body: some View {
        @Bindable var appModel = appModel

        TabView(selection: $appModel.selectedTab) {
            NavigationStack {
                LocalVideoPickerView()
            }
            .tabItem {
                Label("Local", systemImage: "internaldrive")
            }
            .tag(AppTab.local)

            #if DEBUG
                NavigationStack(path: $appModel.webNavigationPath) {
                    WebEntryView()
                        .navigationDestination(for: WebDestination.self) { destination in
                            WebBrowserView(initialURL: appModel.lastVisitedWebURL ?? destination.url)
                        }
                }
                .onChange(of: appModel.webNavigationPath) { _, newPath in
                    if newPath.isEmpty {
                        appModel.resetWebSessionNavigation()
                    }
                }
                .tabItem {
                    Label("Web", systemImage: "network")
                }
                .tag(AppTab.web)
            #endif

            NavigationStack {
                MediaServerView()
            }
            .tabItem {
                Label("Server", systemImage: "cloud")
            }
            .tag(AppTab.mediaServer)

            NavigationStack {
                MacStreamView()
            }
            .tabItem {
                Label("Mac", systemImage: "laptopcomputer")
            }
            .tag(AppTab.mac)
        }
        .tabViewStyle(.sidebarAdaptable)
        .onAppear {
            appModel.setMainWindowOpen(true)
        }
        .onDisappear {
            appModel.setMainWindowOpen(false)
        }
        .fullScreenCover(
            isPresented: Binding(
                get: {
                    appModel.isPlayerPresented && appModel.activePlayerViewModel != nil
                },
                set: { isPresented in
                    guard !isPresented,
                          !appModel.isStereoWindowDismissed,
                          let activePlayerViewModel = appModel.activePlayerViewModel
                    else {
                        return
                    }

                    appModel.endPlayback(for: activePlayerViewModel)
                }
            )
        ) {
            if let activePlayerViewModel = appModel.activePlayerViewModel {
                PlayerView(viewModel: activePlayerViewModel)
            }
        }
        .fullScreenCover(
            isPresented: Binding(
                get: {
                    appModel.isMacStreamPresented && appModel.activeMacStreamSession != nil
                },
                set: { isPresented in
                    guard !isPresented,
                          let session = appModel.activeMacStreamSession,
                          !session.isImmersiveMode
                    else {
                        return
                    }

                    session.stop()
                    appModel.endMacStream(for: session)
                }
            )
        ) {
            if let session = appModel.activeMacStreamSession {
                MacStreamPlayerView(session: session)
            }
        }
    }
}

#Preview(windowStyle: .automatic) {
    ContentView()
        .environment(AppModel())
}
