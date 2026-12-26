//
//  MacStreamScreenRenderer.swift
//  NookPlay
//

import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import RealityKit
import Synchronization
import VideoToolbox

/// Decodes incoming `CMSampleBuffer` frames into a RealityKit `LowLevelTexture` for Void Space docking.
final nonisolated class MacStreamScreenRenderer: @unchecked Sendable {
    /// Mutable decoder and latest-frame state synchronized by `Mutex`.
    private struct DecoderState {
        /// Active hardware decompression session.
        var decompressionSession: VTDecompressionSession?
        /// Format description associated with the current decompression session.
        var formatDescription: CMVideoFormatDescription?
        /// Most recently decoded `CVPixelBuffer` awaiting upload on the next RealityKit frame.
        var latestPixelBuffer: CVPixelBuffer?
        /// Whether a new decoded frame is available since the last GPU render.
        var hasNewFrame = false
    }

    /// Synchronizes decoder lifecycle and latest-frame handoff across threads.
    private let state = Mutex(DecoderState())
    /// Metal command queue executing Core Image blits into the RealityKit texture.
    private let commandQueue: MTLCommandQueue?
    /// GPU-backed Core Image context converting decoded frames into sRGB textures.
    private let ciContext: CIContext?
    /// Target sRGB color space matching the `bgra8Unorm_srgb` `LowLevelTexture`.
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    /// Current RealityKit texture displaying the Mac screen.
    @MainActor private var texture: LowLevelTexture?
    /// Pixel dimensions currently allocated for `texture`.
    @MainActor private var currentTextureSize: CGSize = .zero
    /// RealityKit entity receiving the unlit video material.
    @MainActor private weak var screenEntity: ModelEntity?

    /// Initializes GPU resources needed for low-latency texture updates.
    init() {
        let device = MTLCreateSystemDefaultDevice()
        commandQueue = device?.makeCommandQueue()
        ciContext = device.map { CIContext(mtlDevice: $0) }
    }

    /// Releases the hardware decompression session on deallocation.
    deinit {
        invalidateDecoder()
    }

    /// Binds a RealityKit `ModelEntity` that will display decoded Mac frames.
    @MainActor
    func attach(to entity: ModelEntity) {
        screenEntity = entity
    }

    /// Detaches the screen entity and frees decoder/texture resources.
    @MainActor
    func detach() {
        invalidateDecoder()
        screenEntity = nil
        texture = nil
        currentTextureSize = .zero
    }

    /// Submits an encoded video `CMSampleBuffer` to the hardware decompression session.
    func decode(sampleBuffer: CMSampleBuffer, formatDescription: CMVideoFormatDescription) {
        guard let session = ensureDecompressionSession(for: formatDescription) else {
            return
        }

        let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: flags,
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer, let self else {
                return
            }

            state.withLock { state in
                state.latestPixelBuffer = imageBuffer
                state.hasNewFrame = true
            }
        }
    }

    /// Uploads the newest decoded `CVPixelBuffer` to the RealityKit texture if one arrived.
    @MainActor
    func updateFrame() {
        guard let commandQueue,
              let ciContext,
              let srgbColorSpace
        else {
            return
        }

        let pixelBuffer: CVPixelBuffer? = state.withLock { state in
            guard state.hasNewFrame, let buffer = state.latestPixelBuffer else {
                return nil
            }

            state.hasNewFrame = false
            return buffer
        }
        guard let pixelBuffer else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else {
            return
        }

        let size = CGSize(width: width, height: height)
        if texture == nil || currentTextureSize != size {
            do {
                try recreateTexture(size: size)
            } catch {
                return
            }
        }

        guard let texture,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            return
        }

        let destinationTexture = texture.replace(using: commandBuffer)
        let destination = CIRenderDestination(
            width: destinationTexture.width,
            height: destinationTexture.height,
            pixelFormat: destinationTexture.pixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { destinationTexture }
        )
        destination.isFlipped = true
        destination.colorSpace = srgbColorSpace

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        _ = try? ciContext.startTask(toRender: image, to: destination)
        commandBuffer.commit()
    }

    /// Tears down the decompression session and clears any pending pixel buffer.
    func invalidateDecoder() {
        let session = state.withLock { state -> VTDecompressionSession? in
            let current = state.decompressionSession
            state.decompressionSession = nil
            state.formatDescription = nil
            state.latestPixelBuffer = nil
            state.hasNewFrame = false
            return current
        }

        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    /// Creates or replaces the decompression session whenever `formatDescription` changes.
    private func ensureDecompressionSession(for formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        let existing = state.withLock { state -> VTDecompressionSession? in
            if let session = state.decompressionSession,
               let currentFormat = state.formatDescription,
               CMFormatDescriptionEqual(currentFormat, otherFormatDescription: formatDescription)
            {
                return session
            }

            return nil
        }

        if let existing {
            return existing
        }

        invalidateDecoder()

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var createdSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &createdSession
        )
        guard status == noErr, let session = createdSession else {
            return nil
        }

        state.withLock { state in
            state.decompressionSession = session
            state.formatDescription = formatDescription
        }
        return session
    }

    /// Allocates a new `LowLevelTexture` and binds an unlit material to `screenEntity`.
    @MainActor
    private func recreateTexture(size: CGSize) throws {
        let descriptor = LowLevelTexture.Descriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Int(size.width),
            height: Int(size.height),
            depth: 1,
            mipmapLevelCount: 1,
            textureUsage: [.shaderRead, .shaderWrite, .renderTarget]
        )

        let newTexture = try LowLevelTexture(descriptor: descriptor)
        let resource = try TextureResource(from: newTexture)
        var material = UnlitMaterial()
        material.color = .init(texture: .init(resource))

        texture = newTexture
        currentTextureSize = size

        if let screenEntity, var modelComponent = screenEntity.model {
            modelComponent.materials = [material]
            screenEntity.model = modelComponent
        }
    }
}
