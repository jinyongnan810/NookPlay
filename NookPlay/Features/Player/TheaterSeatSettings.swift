//
//  TheaterSeatSettings.swift
//  NookPlay
//
//  Created by Codex on 2026/12/27.
//

import Foundation
import SwiftUI

/// Horizontal seating distance presets inside the custom flat-video environment.
enum TheaterSeatPosition: String, CaseIterable, Identifiable, Sendable {
    /// Closest viewing row for a larger apparent screen size.
    case front
    /// Balanced mid-theater viewing row used as the default preset.
    case middle
    /// Farthest viewing row matching the original `Scene.reality` dock depth.
    case behind

    /// Stable identifier for SwiftUI `ForEach` and `Picker` tags.
    var id: Self {
        self
    }

    /// Short display label shown in the system player panel.
    var title: LocalizedStringResource {
        switch self {
        case .front:
            LocalizedStringResource("Front", comment: "Theater seat distance preset closest to the screen")
        case .middle:
            LocalizedStringResource("Middle", comment: "Theater seat distance preset at the middle row")
        case .behind:
            LocalizedStringResource("Behind", comment: "Theater seat distance preset farthest from the screen")
        }
    }

    /// World-space Z coordinate applied to `Video_Dock`, floor spill, and ceiling spill in meters.
    var dockZMeters: Float {
        switch self {
        case .front:
            -12.5
        case .middle:
            -17.0
        case .behind:
            -22.0
        }
    }
}

/// Vertical seating elevation presets inside the custom flat-video environment.
enum TheaterSeatHeight: String, CaseIterable, Identifiable, Sendable {
    /// Default floor-level seating matching the original `Scene.reality` elevation.
    case ground
    /// Elevated seating shifting the room downward so the viewer feels seated on a balcony.
    case balcony

    /// Stable identifier for SwiftUI `ForEach` and `Picker` tags.
    var id: Self {
        self
    }

    /// Short display label shown in the system player panel.
    var title: LocalizedStringResource {
        switch self {
        case .ground:
            LocalizedStringResource("Ground", comment: "Theater seat height preset at floor level")
        case .balcony:
            LocalizedStringResource("Balcony", comment: "Theater seat height preset at elevated balcony level")
        }
    }

    /// World-space floor elevation in meters relative to the viewer origin.
    var floorYMeters: Float {
        switch self {
        case .ground:
            0
        case .balcony:
            -5.0
        }
    }
}

/// Compact seat-switching controls hosted inside `AVPlayerViewController.customInfoViewControllers`.
struct TheaterSeatControlsView: View {
    // MARK: State

    /// Shared app model storing persisted seating position and height preferences.
    @Bindable var appModel: AppModel

    // MARK: Body

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Distance")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Distance", selection: $appModel.theaterSeatPosition) {
                    ForEach(TheaterSeatPosition.allCases) { position in
                        Text(position.title)
                            .tag(position)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Height")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Height", selection: $appModel.theaterSeatHeight) {
                    ForEach(TheaterSeatHeight.allCases) { height in
                        Text(height.title)
                            .tag(height)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
