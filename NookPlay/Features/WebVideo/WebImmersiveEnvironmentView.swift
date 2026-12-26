//
//  WebImmersiveEnvironmentView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/26.
//

import SwiftUI
import WebKit

/// Hosts a website-provided immersive environment inside a visionOS `ImmersiveSpace`.
struct WebImmersiveEnvironmentView: View {
    // MARK: Environment

    /// Shared app state holding the active WebKit immersive environment.
    @Environment(AppModel.self) private var appModel

    // MARK: Body

    var body: some View {
        Group {
            if let environment = appModel.activeWebImmersiveEnvironment {
                WebViewImmersiveEnvironmentView(environment)
            }
        }
        .onAppear {
            appModel.setWebImmersiveSpacePresented(true)
        }
        .onDisappear {
            appModel.handleWebImmersiveSpaceDisappear()
        }
        .persistentSystemOverlays(.hidden)
    }
}
