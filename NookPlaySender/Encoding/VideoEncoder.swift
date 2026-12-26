//
//  VideoEncoder.swift
//  NookPlaySender
//

import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import NookPlayStreamProtocol
import Synchronization
import VideoToolbox

/// Hardware-accelerated low-latency video encoder wrapping `VTCompressionSession`.
final nonisolated class VideoEncoder: @unchecked Sendable {
    /// Internal mutable state synchronized by `Mutex` across capture and network threads.
    private struct State {
        /// Active VideoToolbox compression session, recreated when resolution or preset changes.
        var session: VTCompressionSession?
        /// Currently configured output frame width in pixels.
        var width = 0
        /// Currently configured output frame height in pixels.
        var height = 0
        /// Currently configured encoder bitrate in bits per second.
        var bitrate = 0
        /// Currently configured target frame rate.
        var fps = 0
        /// Active output codec (HEVC preferred, H.264 fallback).
        var activeCodec: StreamVideoCodec = .hevc
        /// Forces the next submitted frame to encode as an IDR keyframe.
        var forceNextKeyframe = true
        /// Most recently emitted serialized parameter-set config payload.
        var latestConfigData: Data?
    }

    /// Serializes session lifecycle, configuration, and keyframe requests.
    private let state = Mutex(State())
    /// Callback invoked with each encoded video frame.
    private let onEncodedChunk: @Sendable (EncodedVideoChunk) -> Void

    /// Creates a video encoder that forwards encoded frames to `onEncodedChunk`.
    init(onEncodedChunk: @escaping @Sendable (EncodedVideoChunk) -> Void) {
        self.onEncodedChunk = onEncodedChunk
    }

    /// Releases the underlying VideoToolbox session when deallocated.
    deinit {
        invalidate()
    }

    /// Returns the codec currently configured on the compression session.
    var activeCodec: StreamVideoCodec {
        state.withLock { $0.activeCodec }
    }

    /// Returns the latest serialized VPS/SPS/PPS config record, if one has been produced.
    var latestConfigData: Data? {
        state.withLock { $0.latestConfigData }
    }

    /// Requests that the next encoded frame be forced as an IDR keyframe.
    func requestKeyframe() {
        state.withLock { $0.forceNextKeyframe = true }
    }

    /// Tears down the active compression session and clears cached parameter sets.
    func invalidate() {
        let sessionToRelease = state.withLock { state -> VTCompressionSession? in
            let current = state.session
            state.session = nil
            state.width = 0
            state.height = 0
            state.latestConfigData = nil
            state.forceNextKeyframe = true
            return current
        }

        if let sessionToRelease {
            VTCompressionSessionInvalidate(sessionToRelease)
        }
    }

    /// Encodes a single `ScreenCaptureKit` video sample buffer into length-prefixed NALUs.
    func encode(sampleBuffer: CMSampleBuffer, preset: StreamPreset) {
        // Step 1: Extract the CVPixelBuffer and presentation timestamp from the capture sample.
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        guard width > 0, height > 0 else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)

        // Step 2: Ensure a matching VTCompressionSession exists for this frame size and preset.
        guard let (session, codec, forceKeyframe) = prepareSessionIfNeeded(
            width: width,
            height: height,
            bitrate: preset.targetBitrate,
            fps: preset.fps
        ) else {
            return
        }

        // Step 3: Submit the frame with optional force-keyframe hint and low-latency output handler.
        var frameProperties: [CFString: Any]?
        if forceKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
        }

        let callback = onEncodedChunk
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProperties as CFDictionary?,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSampleBuffer in
            guard status == noErr, let encodedSampleBuffer else {
                return
            }

            Self.handleEncodedSample(
                encodedSampleBuffer,
                codec: codec,
                onConfigUpdated: { [weak self] configData in
                    self?.state.withLock { $0.latestConfigData = configData }
                },
                onEncodedChunk: callback
            )
        }
    }

    /// Creates or replaces the compression session when dimensions or encoding parameters change.
    private func prepareSessionIfNeeded(
        width: Int,
        height: Int,
        bitrate: Int,
        fps: Int
    ) -> (VTCompressionSession, StreamVideoCodec, Bool)? {
        var oldSession: VTCompressionSession?
        let existing: (VTCompressionSession, StreamVideoCodec, Bool)? = state.withLock { state in
            if let session = state.session,
               state.width == width,
               state.height == height,
               state.bitrate == bitrate,
               state.fps == fps
            {
                let forceKeyframe = state.forceNextKeyframe
                state.forceNextKeyframe = false
                return (session, state.activeCodec, forceKeyframe)
            }

            oldSession = state.session
            state.session = nil
            return nil
        }

        if let existing {
            return existing
        }

        if let oldSession {
            VTCompressionSessionInvalidate(oldSession)
        }

        // Prefer HEVC for sharper desktop text per megabit; fall back to H.264 if unavailable.
        let candidates: [(StreamVideoCodec, CMVideoCodecType)] = [
            (.hevc, kCMVideoCodecType_HEVC),
            (.h264, kCMVideoCodecType_H264),
        ]

        for (codec, codecType) in candidates {
            guard let session = Self.makeSession(
                width: width,
                height: height,
                codecType: codecType,
                bitrate: bitrate,
                fps: fps
            ) else {
                continue
            }

            state.withLock { state in
                state.session = session
                state.width = width
                state.height = height
                state.bitrate = bitrate
                state.fps = fps
                state.activeCodec = codec
                state.forceNextKeyframe = false
                state.latestConfigData = nil
            }
            return (session, codec, true)
        }

        return nil
    }

    /// Allocates and configures a real-time, zero-reorder `VTCompressionSession`.
    private static func makeSession(
        width: Int,
        height: Int,
        codecType: CMVideoCodecType,
        bitrate: Int,
        fps: Int
    ) -> VTCompressionSession? {
        var createdSession: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &createdSession
        )
        guard status == noErr, let session = createdSession else {
            return nil
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)

        // Clamp burst spikes slightly above average bitrate to prevent Wi-Fi buffer bloat.
        let bytesPerSecond = Int(Double(bitrate) * 1.35 / 8.0)
        let dataRateLimits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)

        // Tag output as Rec.709 SDR for consistent color reproduction on visionOS.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if codecType == kCMVideoCodecType_HEVC {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    /// Extracts keyframe flags, parameter sets, and length-prefixed NALUs from an encoded sample.
    private static func handleEncodedSample(
        _ sampleBuffer: CMSampleBuffer,
        codec: StreamVideoCodec,
        onConfigUpdated: @Sendable (Data) -> Void,
        onEncodedChunk: @Sendable (EncodedVideoChunk) -> Void
    ) {
        // Step 1: Determine whether the sample is an independently decodable sync frame.
        let isKeyframe = Self.isSyncSample(sampleBuffer)

        // Step 2: Serialize VPS/SPS/PPS parameter sets whenever a keyframe arrives.
        var configData: Data?
        if isKeyframe, let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) {
            configData = Self.serializeParameterSets(from: formatDescription, codec: codec)
            if let configData {
                onConfigUpdated(configData)
            }
        }

        // Step 3: Copy length-prefixed NALU bytes straight from the CMBlockBuffer.
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else {
            return
        }

        var naluData = Data(count: totalLength)
        let copyStatus = naluData.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kCMBlockBufferBadOffsetParameterErr
            }

            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: baseAddress
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return
        }

        // Step 4: Convert the presentation timestamp to microseconds and emit the encoded chunk.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicroseconds = pts.isValid && pts.seconds.isFinite
            ? Int64((pts.seconds * 1_000_000.0).rounded())
            : 0

        onEncodedChunk(
            EncodedVideoChunk(
                codec: codec,
                presentationTimeMicroseconds: ptsMicroseconds,
                isKeyframe: isKeyframe,
                naluData: naluData,
                configData: configData
            )
        )
    }

    /// Checks `CMSampleBuffer` attachments to identify IDR/sync keyframes.
    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first
        else {
            return true
        }

        let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }

    /// Encodes codec parameter sets as `[1 byte codec][4B BE count]([4B BE len][bytes])*`.
    private static func serializeParameterSets(
        from formatDescription: CMFormatDescription,
        codec: StreamVideoCodec
    ) -> Data? {
        var parameterSets: [Data] = []
        var parameterSetCount = 0

        if codec == .hevc {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &parameterSetCount,
                nalUnitHeaderLengthOut: nil
            ) == noErr else {
                return nil
            }

            for index in 0 ..< parameterSetCount {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let pointer, size > 0 {
                    parameterSets.append(Data(bytes: pointer, count: size))
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &parameterSetCount,
                nalUnitHeaderLengthOut: nil
            ) == noErr else {
                return nil
            }

            for index in 0 ..< parameterSetCount {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let pointer, size > 0 {
                    parameterSets.append(Data(bytes: pointer, count: size))
                }
            }
        }

        guard !parameterSets.isEmpty else {
            return nil
        }

        var data = Data()
        data.append(codec == .hevc ? 1 : 0)
        var countBE = UInt32(parameterSets.count).bigEndian
        withUnsafeBytes(of: &countBE) { data.append(contentsOf: $0) }
        for set in parameterSets {
            var lengthBE = UInt32(set.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }
            data.append(set)
        }
        return data
    }
}
