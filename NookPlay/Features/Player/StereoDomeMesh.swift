//
//  StereoDomeMesh.swift
//  NookPlay
//
//  Created by Codex on 2026/12/26.
//

import Foundation
import RealityKit

/// The projection modes supported by the native video player.
enum StereoProjectionMode: String, CaseIterable, Identifiable {
    /// Standard flat 2D playback via `AVPlayerViewController`.
    case flat2D
    /// Stereoscopic 180-degree side-by-side equirectangular playback in an immersive dome.
    case sideBySide180
    /// Stereoscopic 360-degree side-by-side equirectangular playback in an immersive sphere.
    case sideBySide360

    /// Stable identifier for SwiftUI pickers and loops.
    var id: String {
        rawValue
    }

    /// Short display title for player UI controls.
    var title: String {
        switch self {
        case .flat2D:
            "2D"
        case .sideBySide180:
            "180° SBS"
        case .sideBySide360:
            "360° SBS"
        }
    }

    /// Whether this mode renders inside the custom RealityKit stereo dome.
    var isStereoImmersive: Bool {
        self != .flat2D
    }

    /// Total horizontal field of view in radians covered by the mesh.
    var horizontalSpanRadians: Float {
        switch self {
        case .flat2D:
            0
        case .sideBySide180:
            .pi
        case .sideBySide360:
            .pi * 2
        }
    }
}

/// Builds inward-facing spherical meshes for equirectangular 180° and 360° playback.
enum StereoDomeMesh {
    /// Default sphere radius in meters around the viewer.
    static let defaultRadius: Float = 10.0

    /// Generates an inward-facing equirectangular mesh centered at the origin facing `-Z`.
    ///
    /// - Parameters:
    ///   - mode: The target projection mode (`sideBySide180` or `sideBySide360`).
    ///   - radius: The distance in meters from the viewer to the inner surface.
    ///   - horizontalSegments: Number of columns around the azimuth span.
    ///   - verticalSegments: Number of rows from nadir (`-π/2`) to zenith (`+π/2`).
    /// - Returns: A RealityKit `MeshResource` ready for stereo material rendering.
    static func makeMesh(
        for mode: StereoProjectionMode,
        radius: Float = defaultRadius,
        horizontalSegments: Int = 96,
        verticalSegments: Int = 48
    ) throws -> MeshResource {
        // Step 1: Validate the requested projection span and allocate vertex buffers.
        let horizontalSpan = mode.horizontalSpanRadians
        precondition(horizontalSpan > 0, "Flat 2D mode does not use a spherical dome mesh.")

        let halfSpan = horizontalSpan * 0.5
        let columns = max(horizontalSegments, 16)
        let rows = max(verticalSegments, 12)

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var textureCoordinates: [SIMD2<Float>] = []
        var indices: [UInt32] = []

        positions.reserveCapacity((columns + 1) * (rows + 1))
        normals.reserveCapacity((columns + 1) * (rows + 1))
        textureCoordinates.reserveCapacity((columns + 1) * (rows + 1))
        indices.reserveCapacity(columns * rows * 6)

        // Step 2: Generate vertices across azimuth (left to right) and elevation (bottom to top).
        for row in 0 ... rows {
            let v = Float(row) / Float(rows)
            let elevation = (v - 0.5) * .pi
            let cosElevation = cos(elevation)
            let sinElevation = sin(elevation)

            for column in 0 ... columns {
                let u = Float(column) / Float(columns)
                let azimuth = -halfSpan + u * horizontalSpan
                let sinAzimuth = sin(azimuth)
                let cosAzimuth = cos(azimuth)

                let direction = SIMD3<Float>(
                    cosElevation * sinAzimuth,
                    sinElevation,
                    -cosElevation * cosAzimuth
                )

                positions.append(direction * radius)
                normals.append(-direction)
                textureCoordinates.append(SIMD2<Float>(u, v))
            }
        }

        // Step 3: Emit inward-facing counter-clockwise triangles so front faces point to the viewer.
        let stride = columns + 1
        for row in 0 ..< rows {
            for column in 0 ..< columns {
                let bottomLeft = UInt32(row * stride + column)
                let bottomRight = bottomLeft + 1
                let topLeft = bottomLeft + UInt32(stride)
                let topRight = topLeft + 1

                indices.append(contentsOf: [
                    bottomLeft, bottomRight, topRight,
                    bottomLeft, topRight, topLeft,
                ])
            }
        }

        // Step 4: Assemble the RealityKit mesh descriptor and build the resource.
        var descriptor = MeshDescriptor(name: "StereoDome_\(mode.rawValue)")
        descriptor.positions = MeshBuffer(positions)
        descriptor.normals = MeshBuffer(normals)
        descriptor.textureCoordinates = MeshBuffer(textureCoordinates)
        descriptor.primitives = .triangles(indices)
        return try MeshResource.generate(from: [descriptor])
    }
}
