//
//  AudioEncoder.swift
//  NookPlaySender
//

import AudioToolbox
import CoreMedia
import Foundation
import NookPlayStreamProtocol
import Synchronization

/// Encodes `ScreenCaptureKit` stereo PCM sample buffers into raw AAC-LC access units.
final nonisolated class AudioEncoder: @unchecked Sendable {
    /// Fixed number of PCM samples consumed per AAC-LC access unit.
    private static let samplesPerAACFrame = 1024

    /// Mutable encoder state protected by `Mutex` so callbacks remain thread-safe.
    private struct State {
        /// Active AudioToolbox AAC converter instance.
        var converter: AudioConverterRef?
        /// Source PCM sample rate configured on the current converter.
        var sourceSampleRate: Double = 0
        /// Source PCM channel count configured on the current converter.
        var sourceChannels: UInt32 = 0
        /// Base64-encoded AudioSpecificConfig magic cookie sent in the session hello.
        var magicCookieBase64: String?
        /// Accumulated interleaved Float32 PCM bytes awaiting full 1024-sample AAC frames.
        var pendingPCM = Data()
        /// Presentation timestamp in microseconds for the start of `pendingPCM`.
        var nextPTSMicroseconds: Int64?
    }

    /// Context passed into the C `AudioConverterFillComplexBuffer` input callback.
    private final class InputBufferContext {
        /// Pinned raw pointer into the interleaved Float32 PCM frame.
        let baseAddress: UnsafeMutableRawPointer?
        /// Byte count of the interleaved Float32 PCM frame.
        let byteCount: Int
        /// Number of channels per frame.
        let channels: UInt32
        /// Whether the input buffer has already been handed to AudioConverter.
        var consumed = false

        /// Creates a temporary single-frame input provider context.
        init(baseAddress: UnsafeMutableRawPointer?, byteCount: Int, channels: UInt32) {
            self.baseAddress = baseAddress
            self.byteCount = byteCount
            self.channels = channels
        }
    }

    /// Synchronizes access to converter and staging PCM buffer.
    private let state = Mutex(State())
    /// Callback invoked whenever a complete AAC-LC frame is produced.
    private let onEncodedChunk: @Sendable (EncodedAudioChunk) -> Void

    /// Creates an AAC-LC encoder delivering encoded frames to `onEncodedChunk`.
    init(onEncodedChunk: @escaping @Sendable (EncodedAudioChunk) -> Void) {
        self.onEncodedChunk = onEncodedChunk
    }

    /// Disposes the AudioConverter resource on deallocation.
    deinit {
        invalidate()
    }

    /// Returns the Base64-encoded AAC `AudioSpecificConfig` cookie once initialized.
    var magicCookieBase64: String? {
        state.withLock { $0.magicCookieBase64 }
    }

    /// Destroys the active converter and discards any buffered PCM samples.
    func invalidate() {
        let converterToDispose = state.withLock { state -> AudioConverterRef? in
            let current = state.converter
            state.converter = nil
            state.sourceSampleRate = 0
            state.sourceChannels = 0
            state.pendingPCM.removeAll(keepingCapacity: false)
            state.nextPTSMicroseconds = nil
            return current
        }

        if let converterToDispose {
            AudioConverterDispose(converterToDispose)
        }
    }

    /// Accepts a `ScreenCaptureKit` audio sample buffer and emits zero or more AAC-LC frames.
    func encode(sampleBuffer: CMSampleBuffer) {
        // Step 1: Inspect the incoming PCM format description.
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else {
            return
        }

        let sourceASBD = asbdPointer.pointee
        guard sourceASBD.mFormatID == kAudioFormatLinearPCM,
              sourceASBD.mChannelsPerFrame > 0,
              sourceASBD.mSampleRate > 0
        else {
            return
        }

        // Step 2: Copy PCM samples as interleaved Float32 so the converter sees a uniform layout.
        guard let interleavedPCM = Self.extractInterleavedFloat32PCM(
            from: sampleBuffer,
            asbd: sourceASBD
        ), !interleavedPCM.isEmpty else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let incomingPTSMicroseconds = pts.isValid && pts.seconds.isFinite
            ? Int64((pts.seconds * 1_000_000.0).rounded())
            : nil

        // Step 3: Append samples, prepare the converter if needed, and drain complete 1024-sample frames.
        let sampleRate = sourceASBD.mSampleRate
        let channels = sourceASBD.mChannelsPerFrame
        let bytesPerFrame = Int(channels) * MemoryLayout<Float>.size
        let frameByteCount = Self.samplesPerAACFrame * bytesPerFrame

        var readyFrames: [(Data, Int64, AudioConverterRef)] = []
        state.withLock { state in
            if state.converter == nil
                || state.sourceSampleRate != sampleRate
                || state.sourceChannels != channels
            {
                if let existing = state.converter {
                    AudioConverterDispose(existing)
                }

                if let (converter, cookie) = Self.makeAACConverter(sampleRate: sampleRate, channels: channels) {
                    state.converter = converter
                    state.sourceSampleRate = sampleRate
                    state.sourceChannels = channels
                    state.magicCookieBase64 = cookie?.base64EncodedString()
                    state.pendingPCM.removeAll(keepingCapacity: true)
                    state.nextPTSMicroseconds = incomingPTSMicroseconds
                } else {
                    return
                }
            }

            guard let converter = state.converter else {
                return
            }

            if state.pendingPCM.isEmpty, let incomingPTSMicroseconds {
                state.nextPTSMicroseconds = incomingPTSMicroseconds
            }
            state.pendingPCM.append(interleavedPCM)

            let frameDurationMicroseconds = Int64(
                ((Double(Self.samplesPerAACFrame) / sampleRate) * 1_000_000.0).rounded()
            )
            while state.pendingPCM.count >= frameByteCount {
                let start = state.pendingPCM.startIndex
                let end = start + frameByteCount
                let slice = Data(state.pendingPCM[start ..< end])
                state.pendingPCM.removeSubrange(start ..< end)

                let framePTS = state.nextPTSMicroseconds ?? incomingPTSMicroseconds ?? 0
                state.nextPTSMicroseconds = framePTS + frameDurationMicroseconds
                readyFrames.append((slice, framePTS, converter))
            }
        }

        // Step 4: Run AAC compression outside the lock and emit encoded packets.
        for (pcmFrame, framePTS, converter) in readyFrames {
            guard let aacData = Self.convertFrame(pcmFrame, channels: channels, using: converter) else {
                continue
            }

            onEncodedChunk(
                EncodedAudioChunk(
                    presentationTimeMicroseconds: framePTS,
                    data: aacData
                )
            )
        }
    }

    /// Creates an AudioToolbox converter targeting 48 kHz (or source rate) AAC-LC output.
    private static func makeAACConverter(
        sampleRate: Double,
        channels: UInt32
    ) -> (AudioConverterRef, Data?)? {
        var inputASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var outputASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.samplesPerAACFrame),
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var createdConverter: AudioConverterRef?
        let createStatus = AudioConverterNew(&inputASBD, &outputASBD, &createdConverter)
        guard createStatus == noErr, let converter = createdConverter else {
            return nil
        }

        var targetBitrate = UInt32(StreamProtocolConstants.audioBitrate)
        AudioConverterSetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &targetBitrate
        )

        var cookieSize: UInt32 = 0
        var cookie: Data?
        if AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &cookieSize, nil) == noErr,
           cookieSize > 0
        {
            var cookieData = Data(count: Int(cookieSize))
            let status = cookieData.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                guard let baseAddress = rawBuffer.baseAddress else {
                    return OSStatus(paramErr)
                }

                return AudioConverterGetProperty(
                    converter,
                    kAudioConverterCompressionMagicCookie,
                    &cookieSize,
                    baseAddress
                )
            }
            if status == noErr {
                cookie = cookieData
            }
        }

        return (converter, cookie)
    }

    /// Converts a single 1024-sample interleaved Float32 PCM frame into an AAC-LC access unit.
    private static func convertFrame(
        _ pcmFrame: Data,
        channels: UInt32,
        using converter: AudioConverterRef
    ) -> Data? {
        var mutableInput = pcmFrame
        var maxOutputSize = 2048
        var outputData = Data(count: maxOutputSize)
        var packetDescription = AudioStreamPacketDescription()
        var outputPacketCount: UInt32 = 1

        let status = mutableInput.withUnsafeMutableBytes { rawInput -> OSStatus in
            let context = InputBufferContext(
                baseAddress: rawInput.baseAddress,
                byteCount: rawInput.count,
                channels: channels
            )
            let unmanagedContext = Unmanaged.passUnretained(context)

            return outputData.withUnsafeMutableBytes { rawOutput -> OSStatus in
                var outputBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: channels,
                        mDataByteSize: UInt32(maxOutputSize),
                        mData: rawOutput.baseAddress
                    )
                )

                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }

                        let ctx = Unmanaged<InputBufferContext>.fromOpaque(inUserData).takeUnretainedValue()
                        if ctx.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }

                        ctx.consumed = true
                        let bytesPerFrame = Int(ctx.channels) * MemoryLayout<Float>.size
                        let frameCount = ctx.byteCount / max(bytesPerFrame, 1)
                        ioNumberDataPackets.pointee = UInt32(frameCount)
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = ctx.channels
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(ctx.byteCount)
                        ioData.pointee.mBuffers.mData = ctx.baseAddress
                        return noErr
                    },
                    unmanagedContext.toOpaque(),
                    &outputPacketCount,
                    &outputBufferList,
                    &packetDescription
                )
            }
        }

        guard status == noErr, outputPacketCount > 0 else {
            return nil
        }

        maxOutputSize = Int(packetDescription.mDataByteSize)
        guard maxOutputSize > 0, maxOutputSize <= outputData.count else {
            return nil
        }

        outputData.count = maxOutputSize
        return outputData
    }

    /// Reads planar or interleaved Float32 / Int16 PCM from `CMSampleBuffer` as interleaved Float32.
    private static func extractInterleavedFloat32PCM(
        from sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription
    ) -> Data? {
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else {
            return nil
        }

        let rawBufferList = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer {
            rawBufferList.deallocate()
        }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: rawBufferList.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: bufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else {
            return nil
        }

        let buffers = UnsafeMutableAudioBufferListPointer(
            rawBufferList.assumingMemoryBound(to: AudioBufferList.self)
        )
        guard let firstBuffer = buffers.first, firstBuffer.mData != nil else {
            return nil
        }

        // Fast path: already interleaved Float32.
        if isFloat, !isNonInterleaved, asbd.mBitsPerChannel == 32, let base = firstBuffer.mData {
            return Data(bytes: base, count: Int(firstBuffer.mDataByteSize))
        }

        // Planar Float32 (ScreenCaptureKit's default macOS layout) → interleaved Float32.
        if isFloat, isNonInterleaved, asbd.mBitsPerChannel == 32, buffers.count >= channels {
            let sampleCount = Int(firstBuffer.mDataByteSize) / MemoryLayout<Float>.size
            var interleaved = [Float](repeating: 0, count: sampleCount * channels)
            for channel in 0 ..< channels {
                guard let channelPtr = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }

                for sample in 0 ..< sampleCount {
                    interleaved[sample * channels + channel] = channelPtr[sample]
                }
            }
            return interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        // Signed 16-bit integer PCM (interleaved or planar) → interleaved Float32.
        if isSignedInt, asbd.mBitsPerChannel == 16 {
            let scale: Float = 1.0 / 32768.0
            if isNonInterleaved, buffers.count >= channels {
                let sampleCount = Int(firstBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                var interleaved = [Float](repeating: 0, count: sampleCount * channels)
                for channel in 0 ..< channels {
                    guard let channelPtr = buffers[channel].mData?.assumingMemoryBound(to: Int16.self) else {
                        continue
                    }

                    for sample in 0 ..< sampleCount {
                        interleaved[sample * channels + channel] = Float(channelPtr[sample]) * scale
                    }
                }
                return interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
            }

            if let base = firstBuffer.mData?.assumingMemoryBound(to: Int16.self) {
                let totalSamples = Int(firstBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                var interleaved = [Float](repeating: 0, count: totalSamples)
                for index in 0 ..< totalSamples {
                    interleaved[index] = Float(base[index]) * scale
                }
                return interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
            }
        }

        return nil
    }
}
