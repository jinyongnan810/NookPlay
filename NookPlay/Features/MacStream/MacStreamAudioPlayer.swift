//
//  MacStreamAudioPlayer.swift
//  NookPlay
//

import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import Synchronization

/// Decodes and plays incoming AAC-LC audio frames via `AVSampleBufferAudioRenderer`.
final nonisolated class MacStreamAudioPlayer: @unchecked Sendable {
    /// Mutable audio pipeline state protected by `Mutex`.
    private struct State {
        /// Audio description built from the sender's `AudioSpecificConfig` magic cookie.
        var formatDescription: CMAudioFormatDescription?
        /// Tracks whether the synchronizer clock has been anchored to the first audio frame.
        var hasStartedClock = false
        /// Presentation timestamp of the most recently scheduled audio sample.
        var lastPTS: CMTime = .invalid
    }

    /// Serializes format-description setup and clock anchoring.
    private let state = Mutex(State())
    /// System AAC decoder and output renderer.
    private let audioRenderer = AVSampleBufferAudioRenderer()
    /// Render synchronizer driving real-time audio playback clock.
    private let synchronizer = AVSampleBufferRenderSynchronizer()

    /// Creates an audio player wired to its own low-latency render synchronizer.
    init() {
        synchronizer.addRenderer(audioRenderer)
        audioRenderer.volume = 1.0
    }

    /// Toggles output mute state without disrupting the underlying clock.
    func setMuted(_ isMuted: Bool) {
        audioRenderer.isMuted = isMuted
    }

    /// Configures the AAC-LC format description from the sender's Base64 magic cookie.
    func configure(sampleRate: Int, channels: Int, magicCookieBase64: String?) {
        var cookieData: Data?
        if let magicCookieBase64 {
            cookieData = Data(base64Encoded: magicCookieBase64)
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var description: CMAudioFormatDescription?
        let status: OSStatus = if let cookieData, !cookieData.isEmpty {
            cookieData.withUnsafeBytes { rawBuffer in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: rawBuffer.count,
                    magicCookie: rawBuffer.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        } else {
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &description
            )
        }

        guard status == noErr, let description else {
            return
        }

        state.withLock { state in
            state.formatDescription = description
        }
    }

    /// Returns the currently configured AAC-LC format description, if available.
    var currentFormatDescription: CMAudioFormatDescription? {
        state.withLock { $0.formatDescription }
    }

    /// Builds a `CMSampleBuffer` for an incoming AAC-LC frame without scheduling local playback.
    func makeSampleBuffer(from frame: IncomingAudioFrame) -> CMSampleBuffer? {
        guard let formatDescription = state.withLock({ $0.formatDescription }),
              !frame.data.isEmpty
        else {
            return nil
        }

        let pts = CMTime(value: frame.presentationTimeMicroseconds, timescale: 1_000_000)
        return Self.makeAudioSampleBuffer(
            data: frame.data,
            pts: pts,
            formatDescription: formatDescription
        )
    }

    /// Wraps and enqueues an incoming AAC-LC frame for immediate real-time playback.
    func enqueue(_ frame: IncomingAudioFrame) {
        // Step 1: Ensure an AAC format description exists and the renderer has room.
        guard let formatDescription = state.withLock({ $0.formatDescription }),
              !frame.data.isEmpty
        else {
            return
        }

        if audioRenderer.status == .failed {
            audioRenderer.flush()
            state.withLock { $0.hasStartedClock = false }
        }

        // Step 2: Anchor or re-anchor the synchronizer clock if the stream jumped significantly.
        let pts = CMTime(value: frame.presentationTimeMicroseconds, timescale: 1_000_000)
        let shouldRestartClock = state.withLock { state -> Bool in
            if !state.hasStartedClock {
                state.hasStartedClock = true
                state.lastPTS = pts
                return true
            }

            if state.lastPTS.isValid {
                let delta = abs((pts - state.lastPTS).seconds)
                if delta > 1.5 {
                    state.lastPTS = pts
                    return true
                }
            }

            state.lastPTS = pts
            return false
        }

        if shouldRestartClock {
            audioRenderer.flush()
            synchronizer.setRate(1.0, time: pts)
        }

        // Step 3: Copy the raw AAC access unit into a CMBlockBuffer and build the CMSampleBuffer.
        guard let sampleBuffer = Self.makeAudioSampleBuffer(
            data: frame.data,
            pts: pts,
            formatDescription: formatDescription
        ) else {
            return
        }

        // Step 4: Enqueue the audio sample if the renderer isn't backed up.
        if audioRenderer.isReadyForMoreMediaData {
            audioRenderer.enqueue(sampleBuffer)
        }
    }

    /// Flushes queued audio samples and resets playback state when disconnecting.
    func stop() {
        synchronizer.setRate(0, time: .zero)
        audioRenderer.flush()
        state.withLock { state in
            state.hasStartedClock = false
            state.lastPTS = .invalid
        }
    }

    /// Creates a `CMSampleBuffer` containing one raw AAC-LC packet with an explicit packet description.
    private static func makeAudioSampleBuffer(
        data: Data,
        pts: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        let byteCount = data.count
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        let copyStatus = data.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kCMBlockBufferBadOffsetParameterErr
            }

            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 1024,
            mDataByteSize: UInt32(byteCount)
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            presentationTimeStamp: pts,
            packetDescriptions: &packetDescription,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr else {
            return nil
        }

        return sampleBuffer
    }
}
