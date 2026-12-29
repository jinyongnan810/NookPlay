//
//  MKVTheaterSpillRenderer.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import CoreGraphics
import CoreImage
import Foundation
import Metal
import RealityKit
import simd

/// Renders subtle textured `Maple_Plywood` floor and ceiling light spill for software-decoded MKVs.
///
/// `Scene.reality`'s `ND_realitykit_light_spill_diffuse` shader only receives light from a docked
/// `AVPlayer`. For `.software` MKVs (e.g., VC-1/AV1/VP9), this renderer reuses the same
/// `maple_plywood_basecolor.png` grain texture and a smooth elliptical falloff curve matching
/// `DefaultAttenuationMap.exr`, multiplied on the GPU by a heavily blurred ambient wash from
/// `AetherEngine.installVideoFrameTap`. Normal `AVPlayer` videos and `.loopback` MKVs are untouched.
@MainActor
final class MKVTheaterSpillRenderer {
    // MARK: Constants

    /// Output resolution of the textured floor and ceiling spill maps.
    private static let outputSize = 512
    /// Resolution of the small blurred glow image before multiplying against the wood texture.
    private static let glowWidth = 48
    /// Depth rows in the small blurred glow image.
    private static let glowHeight = 32
    /// Maximum tap update rate in frames per second for smooth low-cost ambient spill.
    private static let tapMaxFPS = 12
    /// Width multiplier keeping side edges faded seamlessly to `#000000`.
    private static let spillWidthMultiplier: Float = 2.0
    /// Total depth of the spill planes in meters (matches `Ground`'s extended footprint).
    private static let spillDepthMeters: Float = 38.0
    /// Offset pinning the back edge exactly at the screen plane (`z = screenZ`) so it never peeks behind.
    private static let backEdgeBehindScreenMeters: Float = 0.0
    /// Fraction trimmed from each border of the plywood texture to remove dark panel-edge seams.
    private static let woodBorderCropFraction: CGFloat = 0.06
    /// Subtle diffuse bounce multiplier preventing harsh reflections while preserving wood detail.
    private static let spillBrightness: Float = 0.56
    /// Subtle neutral tint kept visible before frames arrive so surfaces feel gently grounded.
    private static let fallbackRGB: (Float, Float, Float) = (0.16, 0.17, 0.20)
    /// Horizontal smoothing radius in glow-texel units to remove sharp vertical stripes.
    private static let horizontalBlurRadius = 11
    /// Vertical smoothing blend rate shifting from edge color near screen to room average further out.
    private static let averageColorBlendPower: Float = 1.05

    // MARK: Entities & GPU State

    /// Floor spill plane facing upward (`+Y`).
    private let floorEntity = ModelEntity()
    /// Ceiling spill plane facing downward (`-Y`).
    private let ceilingEntity = ModelEntity()
    /// Metal device backing Core Image GPU renders.
    private let metalDevice: MTLDevice?
    /// Metal command queue executing per-frame composite passes.
    private let commandQueue: MTLCommandQueue?
    /// Core Image context multiplying wood grain, attenuation mask, and blurred video glow.
    private let ciContext: CIContext?
    /// Shared sRGB color space matching the `bgra8Unorm_srgb` `LowLevelTexture`s.
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    /// Shared-memory staging texture holding floor glow before GPU multiply.
    private var floorGlowStaging: MTLTexture?
    /// Shared-memory staging texture holding ceiling glow before GPU multiply.
    private var ceilingGlowStaging: MTLTexture?
    /// Reusable `LowLevelTexture` carrying the textured floor light spill.
    private var floorTexture: LowLevelTexture?
    /// Reusable `LowLevelTexture` carrying the textured ceiling light spill.
    private var ceilingTexture: LowLevelTexture?
    /// Pre-baked `woodGrain × attenuationMask × brightness` image used as a static GPU multiply base.
    private var woodAttenuationImage: CIImage?
    /// Reusable RGBA byte buffer for the small floor glow image.
    private var floorGlowBytes: [UInt8]
    /// Reusable RGBA byte buffer for the small ceiling glow image.
    private var ceilingGlowBytes: [UInt8]
    /// Reusable scratch buffer for wide Gaussian-smoothed edge color bands.
    private var smoothedBand = [SIMD3<Float>](repeating: .zero, count: glowWidth)
    /// Reusable raw edge color band sampled from the bottom or top portion of each frame.
    private var rawBand = [SIMD3<Float>](repeating: .zero, count: glowWidth)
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

    /// Initializes GPU resources and reusable glow buffers.
    init() {
        let device = MTLCreateSystemDefaultDevice()
        metalDevice = device
        commandQueue = device?.makeCommandQueue()
        ciContext = device.map { CIContext(mtlDevice: $0) }

        let count = Self.glowWidth * Self.glowHeight
        floorGlowBytes = [UInt8](repeating: 0, count: count * 4)
        ceilingGlowBytes = [UInt8](repeating: 0, count: count * 4)

        floorEntity.name = "MKVSoftwareFloorSpill"
        ceilingEntity.name = "MKVSoftwareCeilingSpill"
        floorEntity.isEnabled = false
        ceilingEntity.isEnabled = false
        ceilingEntity.orientation = simd_quatf(angle: .pi, axis: [0, 0, 1])
    }

    // MARK: Lifecycle

    /// Adds the reusable textured floor and ceiling spill planes to the RealityKit scene root once.
    func install(in root: Entity) {
        guard !isInstalled else {
            return
        }
        isInstalled = true
        prepareTexturesAndMaterialsIfNeeded()
        root.addChild(floorEntity)
        root.addChild(ceilingEntity)
    }

    /// Activates the textured spill planes and starts consuming small sRGB frames from `engine`.
    func activate(engine: AetherEngine) {
        let wasSameEngine = activeEngine === engine && isActive
        isActive = true
        floorEntity.isEnabled = true
        ceilingEntity.isEnabled = true

        guard !wasSameEngine else {
            return
        }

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

    /// Updates floor and ceiling plane dimensions and positions to stay aligned with the theater screen.
    func updateLayout(
        centerX: Float,
        floorY: Float,
        ceilingY: Float,
        screenZ: Float,
        screenWidth: Float,
        duration: TimeInterval,
        animated: Bool
    ) {
        let spillWidth = max(screenWidth * Self.spillWidthMultiplier, 36.0)
        if abs(spillWidth - lastSpillWidth) > 0.1 {
            lastSpillWidth = spillWidth
            let mesh = MeshResource.generatePlane(width: spillWidth, depth: Self.spillDepthMeters)
            let floorMaterials = floorEntity.model?.materials ?? []
            let ceilingMaterials = ceilingEntity.model?.materials ?? []
            floorEntity.model = ModelComponent(mesh: mesh, materials: floorMaterials)
            ceilingEntity.model = ModelComponent(mesh: mesh, materials: ceilingMaterials)
        }

        // Tuck the back edge slightly behind `screenZ` so the smooth falloff curve wraps naturally.
        let centerZ = (screenZ - Self.backEdgeBehindScreenMeters) + Self.spillDepthMeters * 0.5
        let floorTarget = SIMD3<Float>(centerX, floorY, centerZ)
        let ceilingTarget = SIMD3<Float>(centerX, ceilingY, centerZ)

        move(floorEntity, to: floorTarget, duration: duration, animated: animated)
        move(ceilingEntity, to: ceilingTarget, duration: duration, animated: animated)
    }

    // MARK: Private Setup

    /// Creates GPU textures, pre-bakes `maple_plywood × attenuation`, and binds `UnlitMaterial`.
    private func prepareTexturesAndMaterialsIfNeeded() {
        guard floorTexture == nil, ceilingTexture == nil else {
            return
        }

        // Step 1: Allocate `512×512` `bgra8Unorm_srgb` `LowLevelTexture`s for floor and ceiling.
        let outputDescriptor = LowLevelTexture.Descriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Self.outputSize,
            height: Self.outputSize,
            depth: 1,
            mipmapLevelCount: 1,
            textureUsage: [.shaderRead, .shaderWrite, .renderTarget]
        )

        // Step 2: Allocate tiny `48×32` shared staging textures for smooth ambient glow uploads.
        let glowDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: Self.glowWidth,
            height: Self.glowHeight,
            mipmapped: false
        )
        glowDescriptor.storageMode = .shared
        glowDescriptor.usage = [.shaderRead]

        guard let device = metalDevice,
              let floorStaging = device.makeTexture(descriptor: glowDescriptor),
              let ceilingStaging = device.makeTexture(descriptor: glowDescriptor),
              let floorTex = try? LowLevelTexture(descriptor: outputDescriptor),
              let ceilingTex = try? LowLevelTexture(descriptor: outputDescriptor),
              let floorResource = try? TextureResource(from: floorTex),
              let ceilingResource = try? TextureResource(from: ceilingTex)
        else {
            return
        }

        floorGlowStaging = floorStaging
        ceilingGlowStaging = ceilingStaging
        floorTexture = floorTex
        ceilingTexture = ceilingTex
        woodAttenuationImage = makeWoodAttenuationImage()

        let floorMaterial = UnlitMaterial(texture: floorResource)
        let ceilingMaterial = UnlitMaterial(texture: ceilingResource)

        let mesh = MeshResource.generatePlane(width: 44, depth: Self.spillDepthMeters)
        floorEntity.model = ModelComponent(mesh: mesh, materials: [floorMaterial])
        ceilingEntity.model = ModelComponent(mesh: mesh, materials: [ceilingMaterial])
        lastSpillWidth = 44

        uploadUniformFallbackGlow()
    }

    /// Pre-bakes the tiled `Maple_Plywood` grain multiplied by a smooth elliptical falloff mask.
    private func makeWoodAttenuationImage() -> CIImage? {
        let size = Self.outputSize
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)

        // Step 1: Load the `Maple_Plywood` wood grain, crop dark border seams, and stretch once
        // across the spill plane so no tile grid lines appear on floor or ceiling.
        let tiledWood: CIImage
        if let url = Bundle.main.url(
            forResource: "maple_plywood_basecolor",
            withExtension: "png"
        ),
            let wood = CIImage(contentsOf: url)
        {
            let insetX = wood.extent.width * Self.woodBorderCropFraction
            let insetY = wood.extent.height * Self.woodBorderCropFraction
            let croppedWood = wood.cropped(to: wood.extent.insetBy(dx: insetX, dy: insetY))
            tiledWood = croppedWood
                .transformed(by: CGAffineTransform(
                    translationX: -croppedWood.extent.minX,
                    y: -croppedWood.extent.minY
                ))
                .transformed(by: CGAffineTransform(
                    scaleX: CGFloat(size) / max(croppedWood.extent.width, 1),
                    y: CGFloat(size) / max(croppedWood.extent.height, 1)
                ))
                .cropped(to: bounds)
        } else {
            tiledWood = CIImage(color: CIColor(red: 0.65, green: 0.54, blue: 0.43)).cropped(to: bounds)
        }

        // Step 2: Generate a smooth elliptical attenuation mask matching `DefaultAttenuationMap.exr`
        // (bright right under/above the screen edge, fading smoothly outward to pure black).
        var maskBytes = [UInt8](repeating: 0, count: size * size * 4)
        let peakNormalized: Float = 0.04

        for row in 0 ..< size {
            // Core Image Y=0 is bottom; map `row = size - 1` (Metal row 0) to the screen edge.
            let v = Float(size - 1 - row) / Float(max(size - 1, 1))
            let depthWeight: Float
            if v < peakNormalized {
                let ramp = max(0, v) / max(peakNormalized, 0.001)
                depthWeight = 0.78 + 0.22 * sin(ramp * .pi * 0.5)
            } else {
                let decay = (v - peakNormalized) / max(1.0 - peakNormalized, 0.001)
                depthWeight = pow(max(0, 1.0 - decay), 2.35)
            }

            for col in 0 ..< size {
                let u = (Float(col) / Float(max(size - 1, 1))) * 2.0 - 1.0
                let sideWeight = pow(max(0, 1.0 - u * u), 1.85)
                let combined = min(max(depthWeight * sideWeight * Self.spillBrightness, 0), 1)
                let value = UInt8(combined * 255)
                let offset = (row * size + col) * 4
                maskBytes[offset] = value
                maskBytes[offset + 1] = value
                maskBytes[offset + 2] = value
                maskBytes[offset + 3] = 255
            }
        }

        let maskData = Data(maskBytes)
        let maskImage = CIImage(
            bitmapData: maskData,
            bytesPerRow: size * 4,
            size: CGSize(width: size, height: size),
            format: .RGBA8,
            colorSpace: srgbColorSpace
        )

        // Step 3: Multiply wood grain by attenuation once and cache it for fast per-frame compositing.
        let multiplied = tiledWood.applyingFilter(
            "CIMultiplyCompositing",
            parameters: [kCIInputBackgroundImageKey: maskImage]
        )
        return ciContext?.createCGImage(multiplied, from: bounds).map { CIImage(cgImage: $0) }
    }

    // MARK: Frame Tapping & Rendering

    /// Starts streaming low-res sRGB frames from `AetherEngine` into the blurred spill composite.
    private func startTap(for engine: AetherEngine) {
        tapTask?.cancel()
        activeEngine?.removeVideoFrameTap()
        activeEngine = engine

        let stream = engine.installVideoFrameTap(maxFPS: Self.tapMaxFPS, maxWidth: Self.glowWidth)
        tapTask = Task { [weak self] in
            for await frame in stream {
                guard !Task.isCancelled else {
                    break
                }
                self?.upload(frame: frame)
            }
        }
    }

    /// Renders a subtle ambient fallback glow multiplied onto the real `Maple_Plywood` texture.
    private func uploadUniformFallbackGlow() {
        let r = UInt8(min(max(Self.fallbackRGB.0, 0), 1) * 255)
        let g = UInt8(min(max(Self.fallbackRGB.1, 0), 1) * 255)
        let b = UInt8(min(max(Self.fallbackRGB.2, 0), 1) * 255)

        for idx in 0 ..< (Self.glowWidth * Self.glowHeight) {
            let offset = idx * 4
            floorGlowBytes[offset] = r
            floorGlowBytes[offset + 1] = g
            floorGlowBytes[offset + 2] = b
            floorGlowBytes[offset + 3] = 255

            ceilingGlowBytes[offset] = r
            ceilingGlowBytes[offset + 1] = g
            ceilingGlowBytes[offset + 2] = b
            ceilingGlowBytes[offset + 3] = 255
        }

        compositeSpillTextures()
    }

    /// Converts a `VideoTapFrame` into a wide, stripe-free diffuse color wash for floor and ceiling.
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

            // Step 1: Build a heavily smoothed bottom-edge wash for the floor.
            let floorStartRow = Int(Float(srcHeight) * 0.58)
            let floorAvg = fillDiffuseWash(
                src: src,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                rowRange: floorStartRow ..< srcHeight,
                mirrorX: false,
                destination: &floorGlowBytes
            )

            // Step 2: Build a heavily smoothed top-edge wash for the ceiling (mirrored X for 180° Z rotation).
            let ceilingEndRow = max(1, Int(Float(srcHeight) * 0.42))
            let ceilingAvg = fillDiffuseWash(
                src: src,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                rowRange: 0 ..< ceilingEndRow,
                mirrorX: true,
                destination: &ceilingGlowBytes
            )

            // Keep very dark scenes softly grounded instead of blinking completely away.
            _ = (floorAvg, ceilingAvg)
        }

        compositeSpillTextures()
    }

    /// Averages a vertical slice horizontally, applies a wide blur, and blends smoothly into a room average.
    private func fillDiffuseWash(
        src: UnsafePointer<UInt8>,
        srcWidth: Int,
        srcHeight: Int,
        rowRange: Range<Int>,
        mirrorX: Bool,
        destination: inout [UInt8]
    ) -> SIMD3<Float> {
        let safeRows = max(1, rowRange.count)
        var roomAverage = SIMD3<Float>.zero

        // Step 1: Collapse the vertical edge band into a single 1D horizontal color strip.
        for col in 0 ..< Self.glowWidth {
            let u = Float(col) / Float(max(Self.glowWidth - 1, 1))
            let mappedX = mirrorX ? (1.0 - u) : u
            let srcX = min(srcWidth - 1, max(0, Int(mappedX * Float(srcWidth - 1))))
            var sum = SIMD3<Float>.zero
            for y in rowRange {
                let offset = (min(y, srcHeight - 1) * srcWidth + srcX) * 4
                sum.x += Float(src[offset]) / 255.0
                sum.y += Float(src[offset + 1]) / 255.0
                sum.z += Float(src[offset + 2]) / 255.0
            }
            let sample = sum / Float(safeRows)
            rawBand[col] = sample
            roomAverage += sample
        }
        roomAverage /= Float(Self.glowWidth)

        // Blend a soft baseline floor so dark frames still show faint textured wood depth.
        let baseline = SIMD3<Float>(Self.fallbackRGB.0, Self.fallbackRGB.1, Self.fallbackRGB.2) * 0.45
        roomAverage = simd_max(roomAverage, baseline)

        // Step 2: Run two-pass wide box blur to emulate diffuse Lambertian bounce (no barcode streaks).
        boxBlurBand(input: rawBand, output: &smoothedBand, radius: Self.horizontalBlurRadius)
        boxBlurBand(input: smoothedBand, output: &rawBand, radius: Self.horizontalBlurRadius)

        // Step 3: Fill the 2D glow buffer, smoothly merging left/right colors into `roomAverage` with depth.
        for row in 0 ..< Self.glowHeight {
            let v = Float(row) / Float(max(Self.glowHeight - 1, 1))
            let avgBlend = pow(v, Self.averageColorBlendPower)
            for col in 0 ..< Self.glowWidth {
                let edgeColor = simd_max(rawBand[col], baseline)
                let color = simd_mix(edgeColor, roomAverage, SIMD3<Float>(repeating: avgBlend))
                let offset = (row * Self.glowWidth + col) * 4
                destination[offset] = UInt8(min(max(color.x, 0), 1) * 255)
                destination[offset + 1] = UInt8(min(max(color.y, 0), 1) * 255)
                destination[offset + 2] = UInt8(min(max(color.z, 0), 1) * 255)
                destination[offset + 3] = 255
            }
        }

        return roomAverage
    }

    /// Runs a clamped 1D box blur across the horizontal color strip.
    private func boxBlurBand(input: [SIMD3<Float>], output: inout [SIMD3<Float>], radius: Int) {
        let count = input.count
        for i in 0 ..< count {
            var sum = SIMD3<Float>.zero
            var weightTotal: Float = 0
            for delta in -radius ... radius {
                let idx = min(max(i + delta, 0), count - 1)
                sum += input[idx]
                weightTotal += 1
            }
            output[i] = sum / max(weightTotal, 1)
        }
    }

    /// Multiplies both blurred glow maps against the pre-baked `Maple_Plywood` attenuation image on GPU.
    private func compositeSpillTextures() {
        guard let woodBase = woodAttenuationImage,
              let ciContext,
              let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let floorStaging = floorGlowStaging,
              let ceilingStaging = ceilingGlowStaging,
              let floorTex = floorTexture,
              let ceilingTex = ceilingTexture,
              let colorSpace = srgbColorSpace
        else {
            return
        }

        let region = MTLRegionMake2D(0, 0, Self.glowWidth, Self.glowHeight)
        let bytesPerRow = Self.glowWidth * 4
        floorGlowBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                floorStaging.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        ceilingGlowBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                ceilingStaging.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }

        let bounds = CGRect(x: 0, y: 0, width: Self.outputSize, height: Self.outputSize)
        renderComposite(
            glowStaging: floorStaging,
            woodBase: woodBase,
            destination: floorTex.replace(using: commandBuffer),
            bounds: bounds,
            colorSpace: colorSpace,
            ciContext: ciContext,
            commandBuffer: commandBuffer
        )
        renderComposite(
            glowStaging: ceilingStaging,
            woodBase: woodBase,
            destination: ceilingTex.replace(using: commandBuffer),
            bounds: bounds,
            colorSpace: colorSpace,
            ciContext: ciContext,
            commandBuffer: commandBuffer
        )
        commandBuffer.commit()
    }

    /// Scales a tiny glow texture up smoothly and multiplies it with the textured wood base on GPU.
    private func renderComposite(
        glowStaging: MTLTexture,
        woodBase: CIImage,
        destination: MTLTexture,
        bounds: CGRect,
        colorSpace: CGColorSpace,
        ciContext: CIContext,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let glowImage = CIImage(mtlTexture: glowStaging, options: [.colorSpace: colorSpace]) else {
            return
        }

        let scaledGlow = glowImage
            .clampedToExtent()
            .transformed(by: CGAffineTransform(
                scaleX: bounds.width / CGFloat(Self.glowWidth),
                y: bounds.height / CGFloat(Self.glowHeight)
            ))
            .cropped(to: bounds)

        let combined = scaledGlow.applyingFilter(
            "CIMultiplyCompositing",
            parameters: [kCIInputBackgroundImageKey: woodBase]
        )
        ciContext.render(
            combined,
            to: destination,
            commandBuffer: commandBuffer,
            bounds: bounds,
            colorSpace: colorSpace
        )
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
