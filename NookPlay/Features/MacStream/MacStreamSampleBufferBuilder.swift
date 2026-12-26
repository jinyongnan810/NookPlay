//
//  MacStreamSampleBufferBuilder.swift
//  NookPlay
//

import CoreFoundation
import CoreMedia
import Foundation
import NookPlayStreamProtocol

/// Converts serialized parameter sets and length-prefixed NALUs into `CMSampleBuffer` instances.
nonisolated enum MacStreamSampleBufferBuilder {
    /// Builds a `CMVideoFormatDescription` from the sender's `[codec][count]([len][bytes])*` blob.
    static func makeVideoFormatDescription(from configData: Data) -> (CMVideoFormatDescription, StreamVideoCodec)? {
        // Step 1: Parse the codec byte and parameter-set count.
        let start = configData.startIndex
        guard configData.count >= 5 else {
            return nil
        }

        let codecByte = configData[start]
        let codec: StreamVideoCodec = codecByte == 1 ? .hevc : .h264
        let count = Int(readBigEndianUInt32(from: configData, at: start + 1))
        guard count > 0, count <= 16 else {
            return nil
        }

        // Step 2: Slice out each VPS/SPS/PPS byte buffer.
        var cursor = start + 5
        var parameterSets: [Data] = []
        parameterSets.reserveCapacity(count)

        for _ in 0 ..< count {
            guard cursor + 4 <= configData.endIndex else {
                return nil
            }

            let length = Int(readBigEndianUInt32(from: configData, at: cursor))
            cursor += 4
            guard length > 0, cursor + length <= configData.endIndex else {
                return nil
            }

            parameterSets.append(Data(configData[cursor ..< (cursor + length)]))
            cursor += length
        }

        // Step 3: Allocate the CoreMedia format description while keeping buffers pinned.
        return makeFormatDescription(parameterSets: parameterSets, codec: codec).map { ($0, codec) }
    }

    /// Wraps a length-prefixed video frame inside a display-immediately `CMSampleBuffer`.
    static func makeVideoSampleBuffer(
        from frame: IncomingVideoFrame,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        // Step 1: Copy NALU bytes into a CoreMedia-owned CMBlockBuffer.
        let byteCount = frame.naluData.count
        guard byteCount > 0 else {
            return nil
        }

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

        let replaceStatus = frame.naluData.withUnsafeBytes { rawBuffer -> OSStatus in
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
        guard replaceStatus == kCMBlockBufferNoErr else {
            return nil
        }

        // Step 2: Build timing metadata and construct the CMSampleBuffer.
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frame.presentationTimeMicroseconds, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            return nil
        }

        // Step 3: Mark display-immediately and sync flags for minimal presentation latency.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0
        {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(frame.isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }

        return sampleBuffer
    }

    /// Recursively pins each parameter-set `Data` buffer while calling CoreMedia's C factory.
    private static func makeFormatDescription(
        parameterSets: [Data],
        codec: StreamVideoCodec
    ) -> CMVideoFormatDescription? {
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(parameterSets.count)
        sizes.reserveCapacity(parameterSets.count)

        func withPinned(_ index: Int) -> CMVideoFormatDescription? {
            if index == parameterSets.count {
                var description: CMVideoFormatDescription?
                let status: OSStatus = pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        guard let ptrBase = ptrBuf.baseAddress, let sizeBase = sizeBuf.baseAddress else {
                            return kCMFormatDescriptionError_InvalidParameter
                        }

                        if codec == .hevc {
                            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: parameterSets.count,
                                parameterSetPointers: ptrBase,
                                parameterSetSizes: sizeBase,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &description
                            )
                        } else {
                            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: parameterSets.count,
                                parameterSetPointers: ptrBase,
                                parameterSetSizes: sizeBase,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &description
                            )
                        }
                    }
                }
                return status == noErr ? description : nil
            }

            return parameterSets[index].withUnsafeBytes { rawBuffer -> CMVideoFormatDescription? in
                guard let pointer = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return nil
                }

                pointers.append(pointer)
                sizes.append(rawBuffer.count)
                return withPinned(index + 1)
            }
        }

        return withPinned(0)
    }

    /// Reads a big-endian `UInt32` from `data` at `index`.
    private static func readBigEndianUInt32(from data: Data, at index: Data.Index) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }
}
