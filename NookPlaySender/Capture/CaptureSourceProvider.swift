//
//  CaptureSourceProvider.swift
//  NookPlaySender
//

import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Discovers capturable displays, windows, and applications via `ScreenCaptureKit`.
struct CaptureSourceProvider {
    /// Resolved `SCContentFilter` plus target pixel dimensions for starting or updating capture.
    nonisolated struct ResolvedCapture: Sendable {
        /// Content filter passed directly to `SCStream`.
        let filter: SCContentFilter
        /// Output pixel width clamped to the selected preset and rounded to an even number.
        let width: Int
        /// Output pixel height clamped to the selected preset and rounded to an even number.
        let height: Int
        /// Human-readable name advertised in the stream `hello` message.
        let title: String
    }

    /// Queries macOS for all currently shareable displays, visible windows, and running apps.
    nonisolated func fetchSources() async throws -> [CaptureSourceItem] {
        // Step 1: Query shareable content (this also triggers Screen Recording permission if needed).
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let selfBundleID = Bundle.main.bundleIdentifier
        var items: [CaptureSourceItem] = []

        // Step 2: Add all connected displays using NSScreen localized names when available.
        let screenNames = await Self.displayNamesByID()
        for display in content.displays {
            let name = screenNames[display.displayID] ?? "Display \(display.displayID)"
            items.append(
                CaptureSourceItem(
                    id: "display-\(display.displayID)",
                    kind: .display(displayID: display.displayID),
                    title: name,
                    subtitle: "\(display.width) × \(display.height)",
                    width: display.width,
                    height: display.height
                )
            )
        }

        // Step 3: Add visible top-level windows, skipping tiny chrome and our own helper app.
        let windows = content.windows.filter { window in
            guard window.isOnScreen,
                  window.windowLayer == 0,
                  window.frame.width >= 160,
                  window.frame.height >= 120,
                  let app = window.owningApplication,
                  app.bundleIdentifier != selfBundleID
            else {
                return false
            }

            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !title.isEmpty
        }

        for window in windows {
            let appName = window.owningApplication?.applicationName ?? "Unknown App"
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? appName
            items.append(
                CaptureSourceItem(
                    id: "window-\(window.windowID)",
                    kind: .window(windowID: window.windowID),
                    title: title,
                    subtitle: "\(appName) · \(Int(window.frame.width)) × \(Int(window.frame.height))",
                    width: Int(window.frame.width),
                    height: Int(window.frame.height)
                )
            )
        }

        // Step 4: Add unique running applications that currently own at least one shareable window.
        if let primaryDisplay = content.displays.first {
            var seenBundleIDs = Set<String>()
            let appWindows = content.windows.filter { window in
                window.isOnScreen && window.windowLayer == 0 && window.frame.width >= 100 && window.frame.height >= 80
            }
            for window in appWindows {
                guard let app = window.owningApplication,
                      app.bundleIdentifier != selfBundleID,
                      !app.bundleIdentifier.isEmpty,
                      seenBundleIDs.insert(app.bundleIdentifier).inserted
                else {
                    continue
                }

                items.append(
                    CaptureSourceItem(
                        id: "app-\(app.bundleIdentifier)",
                        kind: .application(
                            processID: app.processID,
                            bundleIdentifier: app.bundleIdentifier,
                            displayID: primaryDisplay.displayID
                        ),
                        title: app.applicationName,
                        subtitle: app.bundleIdentifier,
                        width: primaryDisplay.width,
                        height: primaryDisplay.height
                    )
                )
            }
        }

        return items
    }

    /// Resolves a `CaptureSourceItem` into a live `SCContentFilter` scaled to `preset`.
    nonisolated func resolveCapture(for item: CaptureSourceItem, preset: StreamPreset) async throws -> ResolvedCapture {
        // Step 1: Refresh shareable content so closed windows or unplugged displays fail cleanly.
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let selfApp = content.applications.first { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let excludedApps = selfApp.map { [$0] } ?? []

        // Step 2: Build the SCContentFilter matching the requested source kind.
        let filter: SCContentFilter
        let rawWidth: Int
        let rawHeight: Int
        let title: String

        switch item.kind {
        case let .display(displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureSourceError.sourceUnavailable
            }

            filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            let scale = await Self.displayScaleFactor(for: display.displayID)
            rawWidth = Int((CGFloat(display.width) * scale).rounded())
            rawHeight = Int((CGFloat(display.height) * scale).rounded())
            title = item.title

        case let .window(windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw CaptureSourceError.sourceUnavailable
            }

            filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = CGFloat(filter.pointPixelScale)
            rawWidth = max(Int((window.frame.width * scale).rounded()), 2)
            rawHeight = max(Int((window.frame.height * scale).rounded()), 2)
            title = item.title

        case let .application(processID, bundleIdentifier, displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw CaptureSourceError.noDisplaysAvailable
            }

            guard let app = content.applications.first(where: {
                $0.processID == processID || $0.bundleIdentifier == bundleIdentifier
            }) else {
                throw CaptureSourceError.sourceUnavailable
            }

            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            let scale = await Self.displayScaleFactor(for: display.displayID)
            rawWidth = Int((CGFloat(display.width) * scale).rounded())
            rawHeight = Int((CGFloat(display.height) * scale).rounded())
            title = item.title
        }

        // Step 3: Clamp dimensions to the selected preset while preserving aspect ratio and even sizing.
        let outputSize = Self.scaledEvenSize(
            width: rawWidth,
            height: rawHeight,
            maxWidth: preset.maxWidth,
            maxHeight: preset.maxHeight
        )
        return ResolvedCapture(filter: filter, width: outputSize.width, height: outputSize.height, title: title)
    }

    /// Computes even pixel dimensions that fit inside `maxWidth × maxHeight` without upscaling.
    nonisolated static func scaledEvenSize(
        width: Int,
        height: Int,
        maxWidth: Int,
        maxHeight: Int
    ) -> (width: Int, height: Int) {
        let safeWidth = max(width, 2)
        let safeHeight = max(height, 2)
        let widthRatio = Double(maxWidth) / Double(safeWidth)
        let heightRatio = Double(maxHeight) / Double(safeHeight)
        let scale = min(1.0, min(widthRatio, heightRatio))

        let scaledWidth = max(2, Int((Double(safeWidth) * scale).rounded()) & ~1)
        let scaledHeight = max(2, Int((Double(safeHeight) * scale).rounded()) & ~1)
        return (scaledWidth, scaledHeight)
    }

    /// Returns localized names for connected screens keyed by `CGDirectDisplayID`.
    private static func displayNamesByID() -> [CGDirectDisplayID: String] {
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }

            names[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
        }
        return names
    }

    /// Looks up the backing scale factor for a given `CGDirectDisplayID`, defaulting to `2.0`.
    private static func displayScaleFactor(for displayID: CGDirectDisplayID) -> CGFloat {
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDirectDisplayID(number.uint32Value) == displayID
            else {
                continue
            }

            return screen.backingScaleFactor
        }
        return 2.0
    }
}
