//
//  StereoVideoRenderer.swift
//  NookPlay
//
//  Created by Codex on 2026/12/26.
//

import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal
import QuartzCore
import RealityKit

/// Extracts decoded frames from `AVPlayer` and splits side-by-side stereo halves into RealityKit textures.
@MainActor
final class StereoVideoRenderer {
    /// Error thrown when the exported stereo material asset does not contain a shader graph material.
    private enum StereoMaterialLoadError: LocalizedError {
        /// No `ShaderGraphMaterial` was found on the exported carrier entity hierarchy.
        case missingShaderGraphMaterial

        /// Human-readable description of the loading failure.
        var errorDescription: String? {
            switch self {
            case .missingShaderGraphMaterial:
                "StereoVideoMaterial.reality did not contain a ShaderGraphMaterial."
            }
        }
    }

    // MARK: Constants

    /// Exported `.reality` resource name containing the stereo video material carrier entity.
    private static let materialEntityName = "StereoVideoMaterial"
    /// Shader parameter name receiving the left-eye texture.
    private static let leftEyeParameter = "leftEye"
    /// Shader parameter name receiving the right-eye texture.
    private static let rightEyeParameter = "rightEye"

    // MARK: Private Dependencies

    /// Metal device used for GPU-backed Core Image rendering.
    private let metalDevice: MTLDevice?
    /// Metal command queue executing frame split renders.
    private let commandQueue: MTLCommandQueue?
    /// Core Image context converting video pixel buffers into RGB textures.
    private let ciContext: CIContext?
    /// Target sRGB color space matching the `bgra8Unorm_srgb` low-level textures.
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    // MARK: Runtime State

    /// The player currently supplying decoded video frames.
    private weak var player: AVPlayer?
    /// The player item that currently has `videoOutput` attached.
    private weak var attachedItem: AVPlayerItem?
    /// Video output pulling decoded `CVPixelBuffer` frames from `AVPlayer`.
    private var videoOutput: AVPlayerItemVideoOutput?
    /// RealityKit shader graph material switching textures per eye.
    private var stereoMaterial: ShaderGraphMaterial?
    /// The dome model entity displaying the active stereo material.
    private weak var domeEntity: ModelEntity?
    /// Low-level texture holding the current left-eye frame.
    private var leftEyeTexture: LowLevelTexture?
    /// Low-level texture holding the current right-eye frame.
    private var rightEyeTexture: LowLevelTexture?
    /// Eye dimensions currently allocated for `leftEyeTexture` and `rightEyeTexture`.
    private var currentEyeSize: CGSize = .zero
    /// Tracks whether the first frame has already been logged in debug builds.
    private var didLogFirstFrame = false

    // MARK: Initialization

    /// Initializes the Metal and Core Image resources required for stereo frame splitting.
    init() {
        let device = MTLCreateSystemDefaultDevice()
        metalDevice = device
        commandQueue = device?.makeCommandQueue()
        ciContext = device.map { CIContext(mtlDevice: $0) }
    }

    // MARK: Lifecycle

    /// Loads the stereo shader material and binds the renderer to a player and dome entity.
    ///
    /// - Parameters:
    ///   - player: The active `AVPlayer` streaming or playing the video.
    ///   - entity: The inward-facing dome `ModelEntity` receiving the material.
    func attach(player: AVPlayer, to entity: ModelEntity) async throws {
        // Step 1: Load the exported stereo shader graph material once (keep default `writesDepth = true`
        // because visionOS `.full` immersion requires depth writes for the dome surface).
        if stereoMaterial == nil {
            stereoMaterial = try await loadStereoMaterial()
        }

        // Step 2: Store references and attach `AVPlayerItemVideoOutput` to the current item.
        self.player = player
        domeEntity = entity
        didLogFirstFrame = false
        attachVideoOutputIfNeeded(to: player.currentItem)

        // Step 3: Apply the stereo material immediately so RealityKit is ready once frames arrive.
        applyMaterialToDome()
    }

    /// Detaches video output observers and releases GPU texture references.
    func detach() {
        if let videoOutput {
            videoOutput.suppressesPlayerRendering = false
        }

        if let attachedItem, let videoOutput {
            attachedItem.remove(videoOutput)
        }

        attachedItem = nil
        videoOutput = nil
        player = nil
        domeEntity = nil
        leftEyeTexture = nil
        rightEyeTexture = nil
        currentEyeSize = .zero
        didLogFirstFrame = false
    }

    /// Checks for a newly decoded video frame and renders left/right eye halves on the GPU.
    func updateFrame() {
        // Step 1: Ensure we stay attached if `AVPlayer` swapped items during playback.
        guard let player,
              let commandQueue,
              let ciContext,
              let srgbColorSpace
        else {
            return
        }

        let currentItem = player.currentItem
        if currentItem !== attachedItem {
            attachVideoOutputIfNeeded(to: currentItem)
        }

        // Step 2: Query the output for a new pixel buffer matching the current display time.
        guard let videoOutput else {
            return
        }

        let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isValid,
              videoOutput.hasNewPixelBuffer(forItemTime: itemTime),
              let readOnlyBuffer = videoOutput.pixelBufferAndDisplayTime(forItemTime: itemTime).pixelBuffer
        else {
            return
        }

        // Step 3: Access the read-only pixel buffer safely to resize textures and render both eyes.
        readOnlyBuffer.withUnsafeBuffer { pixelBuffer in
            let fullWidth = CVPixelBufferGetWidth(pixelBuffer)
            let fullHeight = CVPixelBufferGetHeight(pixelBuffer)
            let halfWidth = fullWidth / 2
            guard halfWidth > 0, fullHeight > 0 else {
                return
            }

            let eyeSize = CGSize(width: halfWidth, height: fullHeight)
            if eyeSize != currentEyeSize || leftEyeTexture == nil || rightEyeTexture == nil {
                do {
                    try recreateEyeTextures(size: eyeSize)
                } catch {
                    #if DEBUG
                        print("=== STEREO VR ERROR === Failed to create eye textures:", error)
                    #endif
                    return
                }
            }

            guard let leftEyeTexture,
                  let rightEyeTexture,
                  let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                return
            }

            // Step 4: Crop the side-by-side frame and render both eyes in one command buffer.
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let leftRect = CGRect(x: 0, y: 0, width: halfWidth, height: fullHeight)
            let rightRect = CGRect(x: halfWidth, y: 0, width: halfWidth, height: fullHeight)

            let leftImage = ciImage.cropped(to: leftRect)
            let rightImage = ciImage
                .cropped(to: rightRect)
                .transformed(by: CGAffineTransform(translationX: -CGFloat(halfWidth), y: 0))

            let leftMetalTexture = leftEyeTexture.replace(using: commandBuffer)
            let rightMetalTexture = rightEyeTexture.replace(using: commandBuffer)

            renderImage(
                leftImage,
                to: leftMetalTexture,
                using: ciContext,
                commandBuffer: commandBuffer,
                colorSpace: srgbColorSpace
            )
            renderImage(
                rightImage,
                to: rightMetalTexture,
                using: ciContext,
                commandBuffer: commandBuffer,
                colorSpace: srgbColorSpace
            )

            // Keep the read-only pixel buffer alive until the GPU finishes reading it.
            commandBuffer.addCompletedHandler { _ in
                _ = readOnlyBuffer
            }
            commandBuffer.commit()

            #if DEBUG
                if !didLogFirstFrame {
                    didLogFirstFrame = true
                    print("=== STEREO VR === First SBS frame rendered: \(fullWidth)x\(fullHeight) (eye \(halfWidth)x\(fullHeight))")
                }
            #endif
        }
    }

    // MARK: Helpers

    /// Loads the exported carrier entity and extracts its embedded `ShaderGraphMaterial`.
    private func loadStereoMaterial() async throws -> ShaderGraphMaterial {
        let carrier = try await Entity(named: Self.materialEntityName)
        guard let material = findShaderGraphMaterial(in: carrier) else {
            throw StereoMaterialLoadError.missingShaderGraphMaterial
        }

        return material
    }

    /// Recursively searches an entity hierarchy for the first `ShaderGraphMaterial`.
    private func findShaderGraphMaterial(in entity: Entity) -> ShaderGraphMaterial? {
        if let materials = entity.components[ModelComponent.self]?.materials {
            for material in materials {
                if let shaderMaterial = material as? ShaderGraphMaterial {
                    return shaderMaterial
                }
            }
        }

        for child in entity.children {
            if let shaderMaterial = findShaderGraphMaterial(in: child) {
                return shaderMaterial
            }
        }

        return nil
    }

    /// Attaches a Metal-compatible BGRA video output to the supplied player item.
    private func attachVideoOutputIfNeeded(to item: AVPlayerItem?) {
        if let attachedItem, let videoOutput {
            attachedItem.remove(videoOutput)
        }

        attachedItem = item
        guard let item else {
            videoOutput = nil
            return
        }

        let attributes = CVPixelBufferAttributes(
            pixelFormatTypes: [CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA)],
            compatibility: [.metalTexture]
        )
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
        output.suppressesPlayerRendering = true
        item.add(output)
        videoOutput = output
    }

    /// Allocates left and right `LowLevelTexture` instances and binds them to the shader material.
    private func recreateEyeTextures(size: CGSize) throws {
        let descriptor = LowLevelTexture.Descriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Int(size.width),
            height: Int(size.height),
            depth: 1,
            mipmapLevelCount: 1,
            textureUsage: [.shaderRead, .shaderWrite, .renderTarget]
        )

        let left = try LowLevelTexture(descriptor: descriptor)
        let right = try LowLevelTexture(descriptor: descriptor)
        leftEyeTexture = left
        rightEyeTexture = right
        currentEyeSize = size

        let leftResource = try TextureResource(from: left)
        let rightResource = try TextureResource(from: right)

        if var material = stereoMaterial {
            try material.setParameter(name: Self.leftEyeParameter, value: .textureResource(leftResource))
            try material.setParameter(name: Self.rightEyeParameter, value: .textureResource(rightResource))
            stereoMaterial = material
            applyMaterialToDome()
        }
    }

    /// Updates the dome entity's material array when the shader material changes.
    private func applyMaterialToDome() {
        guard let domeEntity,
              let stereoMaterial,
              var modelComponent = domeEntity.model
        else {
            return
        }

        modelComponent.materials = [stereoMaterial]
        domeEntity.model = modelComponent
    }

    /// Renders a cropped `CIImage` into a destination Metal texture on the given command buffer.
    private func renderImage(
        _ image: CIImage,
        to texture: MTLTexture,
        using context: CIContext,
        commandBuffer: MTLCommandBuffer,
        colorSpace: CGColorSpace
    ) {
        let destination = CIRenderDestination(
            width: texture.width,
            height: texture.height,
            pixelFormat: texture.pixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { texture }
        )
        destination.isFlipped = true
        destination.colorSpace = colorSpace

        _ = try? context.startTask(toRender: image, to: destination)
    }
}
