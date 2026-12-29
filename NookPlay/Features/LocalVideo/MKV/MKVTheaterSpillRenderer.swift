//
//  MKVTheaterSpillRenderer.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import CoreGraphics
import Foundation
import Metal
import RealityKit
import simd

/// Drives live ambient floor and ceiling light spill for software-decoded MKVs inside Nook.
///
/// Native `ND_realitykit_light_spill_diffuse` only reacts to docked `AVPlayer` video. When an MKV
/// runs on AetherEngine's `.software` route, this renderer hides the `AVPlayer`-only `Ground` and
/// `Ceiling` planes and displays two soft `UnlitMaterial` spill planes updated from
/// `AetherEngine.installVideoFrameTap`. Normal `AVPlayer` videos and loopback MKVs are untouched.
@MainActor
final class MKVTheaterSpillRenderer {
    // MARK: Constants

    /// Horizontal resolution of the soft bilinear-filtered spill texture.
    private static let spillWidth = 64
    /// Vertical/depth resolution of the soft bilinear-filtered spill texture.
    private static let spillDepth = 36
    /// Maximum tap update rate in frames per second for smooth low-cost ambient spill.
    private static let tapMaxFPS = 15
    /// Width multiplier stretching ambient spill softly past the screen edges.
    private static let spillWidthMultiplier: Float = 1.45
    /// Depth of the floor and ceiling spill pool extending forward from the screen plane in meters.
    private static let spillDepthMeters: Float = 26.0
    /// Brightness multiplier bringing diffuse bounce light up to a natural cinema level.
    private static let spillBrightness: Float = 1.35
    /// Subtle warm-neutral fallback glow kept visible before frames arrive so surfaces never vanish.
    private static let fallbackRGB: (Float, Float, Float) = (0.14, 0.16, 0.20)
    /// Soft peak-strength offset right beside the screen plane matching `DefaultAttenuationMap.exr`.
    private static let peakDepthNormalized: Float = 0.08

    // MARK: Entities & GPU State

    /// Floor spill plane facing upward (`+Y`).
    private let floorEntity = ModelEntity()
    /// Ceiling spill plane facing downward (`-Y`).
    private let ceilingEntity = ModelEntity()
    /// Metal device used to create staging textures for GPU-safe `LowLevelTexture` uploads.
    private let metalDevice: MTLDevice?
    /// Metal command queue executing blit uploads into the spill textures.
    private let commandQueue: MTLCommandQueue?
    /// Shared-memory staging texture holding floor pixels before blitting to the private GPU texture.
    private var floorStagingTexture: MTLTexture?
    /// Shared-memory staging texture holding ceiling pixels before blitting to the private GPU texture.
    private var ceilingStagingTexture: MTLTexture?
    /// Reusable `LowLevelTexture` carrying the live floor glow.
    private var floorTexture: LowLevelTexture?
    /// Reusable `LowLevelTexture` carrying the live ceiling glow.
    private var ceilingTexture: LowLevelTexture?
    /// Precomputed `[spillDepth * spillWidth]` elliptical attenuation mask fading to `#000000`.
    private let attenuationMask: [Float]
    /// Reusable RGBA byte buffer for uploading floor spill pixels.
    private var floorBytes: [UInt8]
    /// Reusable RGBA byte buffer for uploading ceiling spill pixels.
    private var ceilingBytes: [UInt8]
    /// Background task consuming `AetherEngine.VideoTapFrame` updates.
    private var tapTask: Task<Void, Never>?
    /// Weak reference to the engine currently feeding video tap frames.
    private weak var activeEngine: AetherEngine?
    /// Tracks whether the spill planes have already been attached to the RealityKit scene root.
    private var isInstalled = false
    /// Tracks whether the spill planes are currently active and visible.
    private(set) var isActive = false
    /// Last screen width applied to the spill plane geometry.
    private var lastSpillWidth: Float = 0

    // MARK: Initialization

    /// Precomputes the smooth elliptical falloff mask and reusable pixel buffers.
    init() {
        let device = MTLCreateSystemDefaultDevice()
        metalDevice = device
        commandQueue = device?.makeCommandQueue()

        let count = Self.spillWidth * Self.spillDepth
        floorBytes = [UInt8](repeating: 0, count: count * 4)
        ceilingBytes = [UInt8](repeating: 0, count: count * 4)

        var mask = [Float](repeating: 0, count: count)
        for row in 0 ..< Self.spillDepth {
            // `v = 0` sits right at the screen edge; `v = 1` fades smoothly out toward the viewer.
            let v = Float(row) / Float(max(Self.spillDepth - 1, 1))
            let depthFactor: Float
            if v < Self.peakDepthNormalized {
                let ramp = v / max(Self.peakDepthNormalized, 0.001)
                depthFactor = 0.58 + 0.42 * sin(ramp * .pi * 0.5)
            } else {
                let decay = (v - Self.peakDepthNormalized) / max(1.0 - Self.peakDepthNormalized, 0.001)
                depthFactor = pow(max(0, 1.0 - decay), 2.1)
            }

            for col in 0 ..< Self.spillWidth {
                let u = (Float(col) / Float(max(Self.spillWidth - 1, 1))) * 2.0 - 1.0
                let sideFactor = pow(max(0, 1.0 - u * u), 1.6)
                mask[row * Self.spillWidth + col] = depthFactor * sideFactor
            }
        }
        attenuationMask = mask

        floorEntity.name = "MKVSoftwareFloorSpill"
        ceilingEntity.name = "MKVSoftwareCeilingSpill"
        floorEntity.isEnabled = false
        ceilingEntity.isEnabled = false
        ceilingEntity.orientation = simd_quatf(angle: .pi, axis: [0, 0, 1])
    }

    // MARK: Lifecycle

    /// Adds the reusable floor and ceiling spill entities to the RealityKit scene root once.
    func install(in root: Entity) {
        guard !isInstalled else {
            return
        }
        isInstalled = true
        prepareTexturesAndMaterialsIfNeeded()
        root.addChild(floorEntity)
        root.addChild(ceilingEntity)
    }

    /// Activates the live spill planes and starts consuming small sRGB frames from `engine`.
    func activate(engine: AetherEngine) {
        let wasSameEngine = activeEngine === engine && isActive
        isActive = true
        floorEntity.isEnabled = true
        ceilingEntity.isEnabled = true

        guard !wasSameEngine else {
            return
        }

        // Paint a gentle baseline ambient glow immediately so floor and ceiling are visible right away.
        uploadUniformFallbackGlow()
        startTap(for: engine)
    }

    /// Stops frame tapping and hides the software spill planes without affecting `Ground`/`Ceiling`.
    func deactivate() {
        isActive = false
        tapTask?.cancel()
        tapTask = nil
        activeEngine?.removeVideoFrameTap()
        activeEngine = nil
        floorEntity.isEnabled = false
        ceilingEntity.isEnabled = false
    }

    /// Updates floor and ceiling plane size and position to stay aligned with the theater screen.
    func updateLayout(
        centerX: Float,
        floorY: Float,
        ceilingY: Float,
        screenZ: Float,
        screenWidth: Float,
        duration: TimeInterval,
        animated: Bool
    ) {
        let spillWidth = max(screenWidth * Self.spillWidthMultiplier, 12.0)
        if abs(spillWidth - lastSpillWidth) > 0.1 {
            lastSpillWidth = spillWidth
            let mesh = MeshResource.generatePlane(width: spillWidth, depth: Self.spillDepthMeters)
            let floorMaterials = floorEntity.model?.materials ?? []
            let ceilingMaterials = ceilingEntity.model?.materials ?? []
            floorEntity.model = ModelComponent(mesh: mesh, materials: floorMaterials)
            ceilingEntity.model = ModelComponent(mesh: mesh, materials: ceilingMaterials)
        }

        // Pin the back edge (`local -depth/2`) directly at the screen plane (`screenZ`).
        let centerZ = screenZ + Self.spillDepthMeters * 0.5
        let floorTarget = SIMD3<Float>(centerX, floorY, centerZ)
        let ceilingTarget = SIMD3<Float>(centerX, ceilingY, centerZ)

        move(floorEntity, to: floorTarget, duration: duration, animated: animated)
        move(ceilingEntity, to: ceilingTarget, duration: duration, animated: animated)
    }

    // MARK: Private Helpers

    /// Creates the GPU textures and `UnlitMaterial` bindings once.
    private func prepareTexturesAndMaterialsIfNeeded() {
        guard floorTexture == nil, ceilingTexture == nil else {
            return
        }

        var descriptor = LowLevelTexture.Descriptor()
        descriptor.textureType = .type2D
        descriptor.pixelFormat = .rgba8Unorm
        descriptor.width = Self.spillWidth
        descriptor.height = Self.spillDepth
        descriptor.depth = 1
        descriptor.mipmapLevelCount = 1
        descriptor.textureUsage = [.shaderRead, .shaderWrite, .renderTarget]

        let stagingDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: Self.spillWidth,
            height: Self.spillDepth,
            mipmapped: false
        )
        stagingDescriptor.storageMode = .shared
        stagingDescriptor.usage = [.shaderRead]

        guard let device = metalDevice,
              let floorStaging = device.makeTexture(descriptor: stagingDescriptor),
              let ceilingStaging = device.makeTexture(descriptor: stagingDescriptor),
              let floorTex = try? LowLevelTexture(descriptor: descriptor),
              let ceilingTex = try? LowLevelTexture(descriptor: descriptor),
              let floorResource = try? TextureResource(from: floorTex),
              let ceilingResource = try? TextureResource(from: ceilingTex)
        else {
            return
        }

        floorStagingTexture = floorStaging
        ceilingStagingTexture = ceilingStaging
        floorTexture = floorTex
        ceilingTexture = ceilingTex

        let floorMaterial = UnlitMaterial(texture: floorResource)
        let ceilingMaterial = UnlitMaterial(texture: ceilingResource)

        let mesh = MeshResource.generatePlane(width: 30, depth: Self.spillDepthMeters)
        floorEntity.model = ModelComponent(mesh: mesh, materials: [floorMaterial])
        ceilingEntity.model = ModelComponent(mesh: mesh, materials: [ceilingMaterial])
        lastSpillWidth = 30

        uploadUniformFallbackGlow()
    }

    /// Starts streaming low-res sRGB frames from `AetherEngine` into the spill textures.
    private func startTap(for engine: AetherEngine) {
        tapTask?.cancel()
        activeEngine?.removeVideoFrameTap()
        activeEngine = engine

        let stream = engine.installVideoFrameTap(maxFPS: Self.tapMaxFPS, maxWidth: Self.spillWidth)
        tapTask = Task { [weak self] in
            for await frame in stream {
                guard !Task.isCancelled else {
                    break
                }
                self?.upload(frame: frame)
            }
        }
    }

    /// Renders a soft ambient fallback glow into both spill planes.
    private func uploadUniformFallbackGlow() {
        let (rBase, gBase, bBase) = Self.fallbackRGB
        for row in 0 ..< Self.spillDepth {
            for col in 0 ..< Self.spillWidth {
                let index = row * Self.spillWidth + col
                let weight = attenuationMask[index]
                let offset = index * 4
                let r = UInt8(min(max(rBase * weight, 0), 1) * 255)
                let g = UInt8(min(max(gBase * weight, 0), 1) * 255)
                let b = UInt8(min(max(bBase * weight, 0), 1) * 255)

                floorBytes[offset] = r
                floorBytes[offset + 1] = g
                floorBytes[offset + 2] = b
                floorBytes[offset + 3] = 255

                ceilingBytes[offset] = r
                ceilingBytes[offset + 1] = g
                ceilingBytes[offset + 2] = b
                ceilingBytes[offset + 3] = 255
            }
        }

        replaceTexture(floorTexture, staging: floorStagingTexture, with: floorBytes)
        replaceTexture(ceilingTexture, staging: ceilingStagingTexture, with: ceilingBytes)
    }

    /// Samples a `VideoTapFrame` into floor (bottom edge) and ceiling (top edge) light-spill textures.
    private func upload(frame: VideoTapFrame) {
        let srcWidth = frame.width
        let srcHeight = frame.height
        guard srcWidth > 0, srcHeight > 0, frame.rgba.count >= srcWidth * srcHeight * 4 else {
            return
        }

        frame.rgba.withUnsafeBytes { rawBuffer in
            guard let src = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }

            for row in 0 ..< Self.spillDepth {
                let v = Float(row) / Float(max(Self.spillDepth - 1, 1))
                // Floor samples near the bottom of the frame moving slightly inward with distance.
                let floorSrcY = min(srcHeight - 1, max(0, Int((1.0 - min(0.45, v * 0.55)) * Float(srcHeight - 1))))
                // Ceiling samples near the top of the frame moving slightly inward with distance.
                let ceilingSrcY = min(srcHeight - 1, max(0, Int(min(0.45, v * 0.55) * Float(srcHeight - 1))))

                for col in 0 ..< Self.spillWidth {
                    let u = Float(col) / Float(max(Self.spillWidth - 1, 1))
                    let floorSrcX = min(srcWidth - 1, max(0, Int(u * Float(srcWidth - 1))))
                    // Ceiling is rotated 180° around Z, so mirror X to preserve left-to-right color alignment.
                    let ceilingSrcX = srcWidth - 1 - floorSrcX

                    let destIndex = row * Self.spillWidth + col
                    let weight = attenuationMask[destIndex] * Self.spillBrightness
                    let destOffset = destIndex * 4

                    let fOffset = (floorSrcY * srcWidth + floorSrcX) * 4
                    let fr = max(Self.fallbackRGB.0 * 0.35, Float(src[fOffset]) / 255.0)
                    let fg = max(Self.fallbackRGB.1 * 0.35, Float(src[fOffset + 1]) / 255.0)
                    let fb = max(Self.fallbackRGB.2 * 0.35, Float(src[fOffset + 2]) / 255.0)
                    floorBytes[destOffset] = UInt8(min(max(fr * weight, 0), 1) * 255)
                    floorBytes[destOffset + 1] = UInt8(min(max(fg * weight, 0), 1) * 255)
                    floorBytes[destOffset + 2] = UInt8(min(max(fb * weight, 0), 1) * 255)
                    floorBytes[destOffset + 3] = 255

                    let cOffset = (ceilingSrcY * srcWidth + ceilingSrcX) * 4
                    let cr = max(Self.fallbackRGB.0 * 0.35, Float(src[cOffset]) / 255.0)
                    let cg = max(Self.fallbackRGB.1 * 0.35, Float(src[cOffset + 1]) / 255.0)
                    let cb = max(Self.fallbackRGB.2 * 0.35, Float(src[cOffset + 2]) / 255.0)
                    ceilingBytes[destOffset] = UInt8(min(max(cr * weight, 0), 1) * 255)
                    ceilingBytes[destOffset + 1] = UInt8(min(max(cg * weight, 0), 1) * 255)
                    ceilingBytes[destOffset + 2] = UInt8(min(max(cb * weight, 0), 1) * 255)
                    ceilingBytes[destOffset + 3] = 255
                }
            }
        }

        replaceTexture(floorTexture, staging: floorStagingTexture, with: floorBytes)
        replaceTexture(ceilingTexture, staging: ceilingStagingTexture, with: ceilingBytes)
    }

    /// Uploads tightly packed RGBA bytes via a shared staging texture into a private `LowLevelTexture`.
    private func replaceTexture(
        _ texture: LowLevelTexture?,
        staging: MTLTexture?,
        with bytes: [UInt8]
    ) {
        guard let texture,
              let staging,
              let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = commandBuffer.makeBlitCommandEncoder()
        else {
            return
        }

        let region = MTLRegionMake2D(0, 0, Self.spillWidth, Self.spillDepth)
        let bytesPerRow = Self.spillWidth * 4
        bytes.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return
            }
            staging.replace(region: region, mipmapLevel: 0, withBytes: baseAddress, bytesPerRow: bytesPerRow)
        }

        let destination = texture.replace(using: commandBuffer)
        blitEncoder.copy(
            from: staging,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: Self.spillWidth, height: Self.spillDepth, depth: 1),
            to: destination,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blitEncoder.endEncoding()
        commandBuffer.commit()
    }

    /// Moves a spill plane immediately or smoothly in sync with seat preset animations.
    private func move(_ entity: ModelEntity, to target: SIMD3<Float>, duration: TimeInterval, animated: Bool) {
        guard simd_distance(entity.position, target) > 0.001 else {
            return
        }

        if animated {
            var transform = entity.transform
            transform.translation = target
            entity.move(to: transform, relativeTo: entity.parent, duration: duration, timingFunction: .easeInOut)
        } else {
            entity.position = target
        }
    }
}
