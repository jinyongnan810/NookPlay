//
//  NookPlayApp.swift
//  NookPlay
//
//  Created by Yuunan kin on 2026/03/19.
//

import SwiftUI

@main
struct NookPlayApp: App {
    // MARK: State

    /// Shared app state injected into both the main window and immersive scene.
    @State private var appModel = AppModel()

    /// The currently selected immersion style for website-provided immersive environments.
    @State private var webImmersionStyle: ImmersionStyle = .full
    /// Immersion style used when projecting a live Mac stream in Void Space.
    @State private var macImmersionStyle: ImmersionStyle = .full

    init() {
        LocalVideoAccessManager.removeStaleTemporaryPlaybackFiles()
    }

    // MARK: Scenes

    var body: some Scene {
        @Bindable var appModel = appModel

        WindowGroup(id: AppModel.mainWindowID) {
            ContentView()
                .environment(appModel)
        }
        // TODO: Revisit minimum window sizing on visionOS. The current runtime
        // doesn't appear to honor the attempted SwiftUI and UIKit minimum-size
        // constraints for this regular window, so the home layout should remain
        // resilient when the window is manually shrunk.

        ImmersiveSpace(id: AppModel.playerImmersiveSpaceID) {
            ImmersivePlayerView()
                .environment(appModel)
        }
        .immersionStyle(selection: $appModel.playerImmersionStyle, in: .mixed, .full)
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.visible)

        ImmersiveSpace(id: AppModel.webImmersiveSpaceID) {
            WebImmersiveEnvironmentView()
                .environment(appModel)
        }
        .immersionStyle(selection: $webImmersionStyle, in: .full)
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.hidden)

        ImmersiveSpace(id: AppModel.macImmersiveSpaceID) {
            MacStreamImmersiveView()
                .environment(appModel)
        }
        .immersionStyle(selection: $macImmersionStyle, in: .full)
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.visible)
    }
}
