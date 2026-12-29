//
//  AboutView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import SwiftUI

/// Metadata describing a bundled open-source or application license document.
struct LicenseItem: Identifiable, Hashable {
    /// Stable identifier matching the bundled resource filename.
    let id: String
    /// Display name of the component or app.
    let title: String
    /// Version or origin note shown beneath the title.
    let subtitle: String
    /// Short license summary shown as a trailing badge.
    let licenseSummary: String
    /// Base filename (without `.txt`) bundled inside `NookPlay.app`.
    let resourceName: String
    /// Optional upstream release tag or repository URL.
    let sourceURL: URL?

    /// Loads the full license text from the app bundle (checking both flattened and subfolder layouts).
    func loadText() -> String {
        let url = Bundle.main.url(forResource: resourceName, withExtension: "txt")
            ?? Bundle.main.url(forResource: resourceName, withExtension: "txt", subdirectory: "Licenses")
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "License text (\(resourceName).txt) could not be loaded from the app bundle."
        }
        return text
    }
}

/// Lists NookPlay metadata, its own MIT license, and all bundled third-party licenses.
struct AboutView: View {
    // MARK: Constants

    /// NookPlay's own license entry displayed at the top of the licenses section.
    private static let appLicense = LicenseItem(
        id: "nookplay",
        title: "NookPlay",
        subtitle: "Copyright © 2026 Yuunan kin",
        licenseSummary: "MIT",
        resourceName: "NookPlay-MIT",
        sourceURL: nil
    )

    /// Bundled third-party library licenses matching the exact versions pinned in `Package.resolved`.
    private static let thirdPartyLicenses: [LicenseItem] = [
        LicenseItem(
            id: "aetherengine",
            title: "AetherEngine",
            subtitle: "v7.87.0 · MKV demuxing & playback engine",
            licenseSummary: "LGPL-3.0 + Exception",
            resourceName: "AetherEngine-LGPL-3.0-Exception",
            sourceURL: URL(string: "https://github.com/superuser404notfound/AetherEngine/releases/tag/7.87.0")
        ),
        LicenseItem(
            id: "ffmpegbuild",
            title: "FFmpegBuild",
            subtitle: "v4.4.0 · libavcodec, libavformat, libavutil, libswresample, libswscale, libavfilter, libzvbi",
            licenseSummary: "LGPL-2.1+",
            resourceName: "FFmpegBuild-LGPL-2.1",
            sourceURL: URL(string: "https://github.com/superuser404notfound/FFmpegBuild/releases/tag/4.4.0")
        ),
        LicenseItem(
            id: "dav1d",
            title: "dav1d",
            subtitle: "Bundled in FFmpegBuild v4.4.0 · AV1 decoder",
            licenseSummary: "BSD-2-Clause",
            resourceName: "dav1d-BSD-2-Clause",
            sourceURL: URL(string: "https://github.com/superuser404notfound/FFmpegBuild/tree/4.4.0/LICENSES")
        ),
        LicenseItem(
            id: "zimg",
            title: "zimg",
            subtitle: "Bundled in FFmpegBuild v4.4.0 · Colorspace & scaling",
            licenseSummary: "WTFPL",
            resourceName: "zimg-WTFPL",
            sourceURL: URL(string: "https://github.com/superuser404notfound/FFmpegBuild/tree/4.4.0/LICENSES")
        ),
        LicenseItem(
            id: "libzvbi",
            title: "libzvbi (ure.c)",
            subtitle: "Bundled in FFmpegBuild v4.4.0 · Teletext regex helper",
            licenseSummary: "MIT",
            resourceName: "libzvbi-ure-MIT",
            sourceURL: URL(string: "https://github.com/superuser404notfound/FFmpegBuild/tree/4.4.0/LICENSES")
        ),
        LicenseItem(
            id: "libdovi",
            title: "LibDovi (dovi_tool)",
            subtitle: "v2.3.0 · Copyright © quietvoid and contributors",
            licenseSummary: "MIT",
            resourceName: "LibDovi-MIT",
            sourceURL: URL(string: "https://github.com/superuser404notfound/LibDovi/releases/tag/2.3.0")
        ),
        LicenseItem(
            id: "anime4k",
            title: "Anime4K",
            subtitle: "Bundled in AetherEngine v7.87.0 · Copyright © 2019–2021 bloc97",
            licenseSummary: "MIT",
            resourceName: "Anime4K-MIT",
            sourceURL: URL(string: "https://github.com/bloc97/Anime4K")
        ),
    ]

    // MARK: Computed Metadata

    /// Formatted app marketing version and build number read from `Info.plist`.
    private var appVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "Version \(version) (\(build))"
    }

    // MARK: Body

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("NookPlay")
                        .font(.title2.weight(.semibold))
                    Text(appVersionText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("visionOS video player supporting local files, web streams, DLNA media servers, 180° SBS VR, and MKV playback.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                .padding(.vertical, 6)
            }

            Section("Application License") {
                NavigationLink(value: Self.appLicense) {
                    licenseRow(Self.appLicense)
                }
            }

            Section {
                ForEach(Self.thirdPartyLicenses) { item in
                    NavigationLink(value: item) {
                        licenseRow(item)
                    }
                }
            } header: {
                Text("Open-Source Licenses")
            } footer: {
                Text("FFmpeg frameworks are dynamically embedded in NookPlay.app/Frameworks/. No modifications were made to AetherEngine, FFmpegBuild, or LibDovi.")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: LicenseItem.self) { item in
            LicenseDetailView(item: item)
        }
    }

    /// Renders a compact list row displaying a component title, subtitle, and license badge.
    private func licenseRow(_ item: LicenseItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.headline)
                Text(item.subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(item.licenseSummary)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.secondary.opacity(0.14), in: Capsule())
        }
        .padding(.vertical, 2)
    }
}

/// Displays the full verbatim text of a selected license document.
private struct LicenseDetailView: View {
    /// Selected license metadata and resource locator.
    let item: LicenseItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let sourceURL = item.sourceURL {
                    Link(destination: sourceURL) {
                        Label("View Upstream Source", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.medium))
                    }
                }

                Text(item.loadText())
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack {
        AboutView()
    }
}
