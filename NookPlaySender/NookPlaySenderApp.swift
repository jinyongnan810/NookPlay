//
//  NookPlaySenderApp.swift
//  NookPlaySender
//

import SwiftUI

/// Entry point for the macOS menu bar companion app that streams screen and audio to NookPlay.
@main
struct NookPlaySenderApp: App {
    /// Shared sender coordinator owned for the lifetime of the menu bar app.
    @State private var model = SenderModel()

    var body: some Scene {
        MenuBarExtra(
            "NookPlay Sender",
            systemImage: model.isStreaming ? "dot.radiowaves.left.and.right" : "rectangle.on.rectangle"
        ) {
            MenuBarView(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}
