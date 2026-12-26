//
//  StereoVideoDetector.swift
//  NookPlay
//
//  Created by Codex on 2026/12/26.
//

import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

/// Detects whether a local video file should open in 180° side-by-side VR or flat 2D mode.
enum StereoVideoDetector {
    // MARK: Constants

    /// Aspect ratio bounds covering both 16:9 half-SBS and 2:1 full equirectangular SBS frames.
    private static let broadSBSAspectRatioRange: ClosedRange<CGFloat> = 1.70 ... 2.25
    /// Tighter aspect ratio bounds typical of 2:1 equirectangular VR180 files.
    private static let equirectangular2To1Range: ClosedRange<CGFloat> = 1.95 ... 2.05
    /// Minimum pixel standard deviation required so dark or flat frames are ignored.
    private static let minimumFrameContrast: Float = 12.0
    /// Minimum left/right luminance correlation required alongside a visible center seam.
    private static let minimumCorrelationWithSeam: Float = 0.72
    /// Minimum left/right luminance correlation when a 2:1 frame lacks a strong center seam.
    private static let minimumStrongCorrelation: Float = 0.85
    /// Minimum center-seam difference ratio relative to average neighboring-column differences.
    private static let minimumSeamJumpRatio: Float = 1.6
    /// Maximum number of ISO BMFF boxes inspected when scanning MP4 headers.
    private static let maxMP4BoxesScanned = 2048
    /// Maximum container nesting depth allowed during MP4 box traversal.
    private static let maxMP4BoxDepth = 8
    /// Width of each downscaled half-frame sampled for stereo-pair comparison.
    private static let sampleEyeWidth = 64
    /// Height of each downscaled half-frame sampled for stereo-pair comparison.
    private static let sampleEyeHeight = 64

    /// Container box types that may wrap video stereo/projection metadata atoms.
    private static let containerBoxTypes: Set<String> = [
        "moov", "trak", "mdia", "minf", "stbl", "stsd", "sv3d", "proj",
    ]
    /// Video sample-entry box types whose trailing bytes may hold `st3d` or `sv3d` child boxes.
    private static let sampleEntryHeaderOffsets: [String: UInt64] = [
        "avc1": 78, "avc3": 78, "hvc1": 78, "hev1": 78,
        "vp09": 78, "av01": 78, "mp4v": 78,
    ]
    /// Explicit combined filename markers that unambiguously indicate 180° SBS VR.
    private static let strongFilenameMarkers: [String] = [
        "vr180", "180sbs", "sbs180", "180lr", "lr180", "180x180", "hsbs", "fsbs",
    ]

    // MARK: Public API

    /// Analyzes metadata, MP4 stereo atoms, filename hints, and sampled frames to pick a projection mode.
    ///
    /// - Parameters:
    ///   - url: The local video file URL to inspect.
    ///   - displayFilename: Optional original filename (useful for Photos imports copied under a UUID).
    /// - Returns: `.sideBySide180` when the video looks like playable 180° SBS VR; otherwise `.flat2D`.
    static func detectProjectionMode(for url: URL, displayFilename: String? = nil) async -> StereoProjectionMode {
        let asset = AVURLAsset(url: url)

        // Step 1: Confirm the file is playable and contains a video track.
        guard await (try? asset.load(.isPlayable)) == true,
              let videoTrack = try? await asset.loadTracks(withMediaType: .video).first
        else {
            return .flat2D
        }

        let aspectRatio = await loadDisplayAspectRatio(for: videoTrack)

        // Step 2: Check CoreMedia projection and packing extensions on the video track.
        if let detected = await detectFromFormatDescriptions(track: videoTrack, aspectRatio: aspectRatio) {
            logDetection("CoreMedia metadata", mode: detected, url: url)
            return detected
        }

        // Step 3: Scan MP4 container boxes (`st3d` / `sv3d`) without reading video payload bytes.
        if url.isFileURL,
           let detected = detectFromMP4Atoms(url: url, aspectRatio: aspectRatio)
        {
            logDetection("MP4 stereo atoms", mode: detected, url: url)
            return detected
        }

        // Step 4: Check filename keywords paired with a non-portrait aspect ratio.
        let filename = displayFilename ?? url.lastPathComponent
        if matchesStereo180Filename(filename, aspectRatio: aspectRatio) {
            logDetection("filename hint (\(filename))", mode: .sideBySide180, url: url)
            return .sideBySide180
        }

        // Step 5: Fall back to comparing left/right halves across a few downscaled frames.
        if let aspectRatio,
           broadSBSAspectRatioRange.contains(aspectRatio),
           await matchesSideBySideFrames(asset: asset, aspectRatio: aspectRatio)
        {
            logDetection("sampled frame similarity", mode: .sideBySide180, url: url)
            return .sideBySide180
        }

        logDetection("default fallback", mode: .flat2D, url: url)
        return .flat2D
    }

    // MARK: Layer 1 — CoreMedia Format Descriptions

    /// Checks Apple's CoreMedia projection and view-packing extensions for 180° SBS metadata.
    private static func detectFromFormatDescriptions(
        track: AVAssetTrack,
        aspectRatio: CGFloat?
    ) async -> StereoProjectionMode? {
        guard let descriptions = try? await track.load(.formatDescriptions) else {
            return nil
        }

        for description in descriptions {
            let projection = CMFormatDescriptionGetExtension(
                description,
                extensionKey: kCMFormatDescriptionExtension_ProjectionKind
            ) as? String

            if projection == (kCMFormatDescriptionProjectionKind_HalfEquirectangular as String) {
                return .sideBySide180
            }

            if projection == (kCMFormatDescriptionProjectionKind_Equirectangular as String) {
                return .flat2D
            }

            let viewPacking = CMFormatDescriptionGetExtension(
                description,
                extensionKey: kCMFormatDescriptionExtension_ViewPackingKind
            ) as? String

            if viewPacking == (kCMFormatDescriptionViewPackingKind_SideBySide as String),
               let aspectRatio,
               broadSBSAspectRatioRange.contains(aspectRatio)
            {
                return .sideBySide180
            }
        }

        return nil
    }

    // MARK: Layer 2 — MP4 Stereo & Projection Atoms

    /// Scans local MP4 headers for `st3d` (left-right stereo) and `sv3d` (`equi` projection) boxes.
    private static func detectFromMP4Atoms(url: URL, aspectRatio: CGFloat?) -> StereoProjectionMode? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer {
            try? fileHandle.close()
        }

        guard let fileSize = try? fileHandle.seekToEnd(), fileSize > 8 else {
            return nil
        }

        var state = MP4ScanState()
        scanMP4Range(
            fileHandle: fileHandle,
            start: 0,
            end: fileSize,
            depth: 0,
            state: &state
        )

        guard state.stereoMode == 2 else {
            return nil
        }

        if let isHalfEquirectangular = state.isHalfEquirectangular {
            return isHalfEquirectangular ? .sideBySide180 : .flat2D
        }

        if let aspectRatio, broadSBSAspectRatioRange.contains(aspectRatio) {
            return .sideBySide180
        }

        return nil
    }

    /// Recursively iterates ISO BMFF box headers within `[start, end)` while skipping media payloads.
    private static func scanMP4Range(
        fileHandle: FileHandle,
        start: UInt64,
        end: UInt64,
        depth: Int,
        state: inout MP4ScanState
    ) {
        guard depth <= maxMP4BoxDepth else {
            return
        }

        var offset = start
        while offset + 8 <= end, state.scannedBoxCount < maxMP4BoxesScanned {
            state.scannedBoxCount += 1

            guard let header = readBytes(from: fileHandle, offset: offset, count: 8) else {
                return
            }

            let compactSize = UInt64(readUInt32BE(header, at: 0))
            let boxType = String(decoding: header[4 ..< 8], as: UTF8.self)
            var headerSize: UInt64 = 8
            var boxSize = compactSize

            if compactSize == 1 {
                guard offset + 16 <= end,
                      let extHeader = readBytes(from: fileHandle, offset: offset + 8, count: 8)
                else {
                    return
                }
                boxSize = readUInt64BE(extHeader, at: 0)
                headerSize = 16
            } else if compactSize == 0 {
                boxSize = end - offset
            }

            guard boxSize >= headerSize, offset + boxSize <= end else {
                return
            }

            let payloadStart = offset + headerSize
            let boxEnd = offset + boxSize

            if boxType == "st3d", payloadStart + 5 <= boxEnd,
               let payload = readBytes(from: fileHandle, offset: payloadStart, count: 5)
            {
                state.stereoMode = payload[4]
            } else if boxType == "equi", payloadStart + 20 <= boxEnd,
                      let payload = readBytes(from: fileHandle, offset: payloadStart, count: 20)
            {
                // Equirectangular projection bounds are 0.32 fixed-point fractions of full 360° width.
                let leftBound = readUInt32BE(payload, at: 12)
                let rightBound = readUInt32BE(payload, at: 16)
                let combinedHorizontalInset = UInt64(leftBound) + UInt64(rightBound)
                state.isHalfEquirectangular = combinedHorizontalInset >= 0x4000_0000
            } else if boxType == "stsd", payloadStart + 8 <= boxEnd {
                scanMP4Range(fileHandle: fileHandle, start: payloadStart + 8, end: boxEnd, depth: depth + 1, state: &state)
            } else if let entryOffset = sampleEntryHeaderOffsets[boxType], payloadStart + entryOffset < boxEnd {
                scanMP4Range(fileHandle: fileHandle, start: payloadStart + entryOffset, end: boxEnd, depth: depth + 1, state: &state)
            } else if containerBoxTypes.contains(boxType), boxType != "stsd" {
                scanMP4Range(fileHandle: fileHandle, start: payloadStart, end: boxEnd, depth: depth + 1, state: &state)
            }

            offset = boxEnd
        }
    }

    /// Reads an exact byte slice at the given file offset, returning `nil` on short reads.
    private static func readBytes(from handle: FileHandle, offset: UInt64, count: Int) -> [UInt8]? {
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: count)
            guard let data, data.count == count else {
                return nil
            }
            return [UInt8](data)
        } catch {
            return nil
        }
    }

    /// Decodes a big-endian unsigned 32-bit integer from a byte array.
    private static func readUInt32BE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    /// Decodes a big-endian unsigned 64-bit integer from a byte array.
    private static func readUInt64BE(_ bytes: [UInt8], at index: Int) -> UInt64 {
        (UInt64(readUInt32BE(bytes, at: index)) << 32)
            | UInt64(readUInt32BE(bytes, at: index + 4))
    }

    // MARK: Layer 3 — Filename Heuristics

    /// Detects explicit VR180 / SBS naming conventions when the video is not portrait-oriented.
    private static func matchesStereo180Filename(_ filename: String, aspectRatio: CGFloat?) -> Bool {
        if let aspectRatio, aspectRatio < 1.2 {
            return false
        }

        let stem = (filename as NSString).deletingPathExtension.lowercased()
        if strongFilenameMarkers.contains(where: { stem.contains($0) }) {
            return true
        }

        let tokens = Set(
            stem.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        )

        if tokens.contains("180"),
           tokens.contains("sbs") || tokens.contains("lr") || tokens.contains("3d")
        {
            return true
        }

        if tokens.contains("sbs"),
           let aspectRatio,
           broadSBSAspectRatioRange.contains(aspectRatio)
        {
            return true
        }

        return false
    }

    // MARK: Layer 4 — Sampled Frame Analysis

    /// Samples up to three frames and checks for matching left/right stereo halves and a center seam.
    private static func matchesSideBySideFrames(asset: AVAsset, aspectRatio: CGFloat) async -> Bool {
        guard let durationSeconds = try? await asset.load(.duration).seconds,
              durationSeconds.isFinite,
              durationSeconds > 0
        else {
            return false
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: sampleEyeWidth * 2, height: sampleEyeHeight)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let fractions = [0.15, 0.45, 0.75]
        let times = fractions.map { CMTime(seconds: max(durationSeconds * $0, 0), preferredTimescale: 600) }

        var validFrameCount = 0
        var matchingFrameCount = 0
        let isNear2To1 = equirectangular2To1Range.contains(aspectRatio)

        for time in times {
            guard !Task.isCancelled else {
                return false
            }

            guard let (cgImage, _) = try? await generator.image(at: time),
                  let metrics = computeFrameStereoMetrics(from: cgImage)
            else {
                continue
            }

            validFrameCount += 1
            let matchesWithSeam = metrics.correlation >= minimumCorrelationWithSeam
                && metrics.seamJumpRatio >= minimumSeamJumpRatio
            let matchesStrong2To1 = isNear2To1 && metrics.correlation >= minimumStrongCorrelation

            if matchesWithSeam || matchesStrong2To1 {
                matchingFrameCount += 1
            }
        }

        guard validFrameCount > 0 else {
            return false
        }

        return validFrameCount == 1 ? matchingFrameCount == 1 : matchingFrameCount >= 2
    }

    /// Computes left/right luminance correlation and center-seam discontinuity on a grayscale buffer.
    private static func computeFrameStereoMetrics(from image: CGImage) -> FrameStereoMetrics? {
        let width = sampleEyeWidth * 2
        let height = sampleEyeHeight
        var pixels = [UInt8](repeating: 0, count: width * height)

        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let halfWidth = sampleEyeWidth
        let sampleCount = Float(halfWidth * height)

        // Step 1: Accumulate means for left and right halves.
        var leftSum: Float = 0
        var rightSum: Float = 0
        for row in 0 ..< height {
            let rowStart = row * width
            for col in 0 ..< halfWidth {
                leftSum += Float(pixels[rowStart + col])
                rightSum += Float(pixels[rowStart + halfWidth + col])
            }
        }

        let leftMean = leftSum / sampleCount
        let rightMean = rightSum / sampleCount

        // Step 2: Compute Pearson correlation between the left and right halves.
        var covariance: Float = 0
        var leftVar: Float = 0
        var rightVar: Float = 0
        for row in 0 ..< height {
            let rowStart = row * width
            for col in 0 ..< halfWidth {
                let leftDelta = Float(pixels[rowStart + col]) - leftMean
                let rightDelta = Float(pixels[rowStart + halfWidth + col]) - rightMean
                covariance += leftDelta * rightDelta
                leftVar += leftDelta * leftDelta
                rightVar += rightDelta * rightDelta
            }
        }

        let leftStd = (leftVar / sampleCount).squareRoot()
        let rightStd = (rightVar / sampleCount).squareRoot()
        guard leftStd >= minimumFrameContrast, rightStd >= minimumFrameContrast else {
            return nil
        }

        let correlation = covariance / (leftVar * rightVar).squareRoot()

        // Step 3: Compare absolute pixel jumps across the center seam against neighboring columns.
        var seamDiff: Float = 0
        var interiorDiff: Float = 0
        var interiorColumnPairs = 0

        for row in 0 ..< height {
            let rowStart = row * width
            seamDiff += abs(Float(pixels[rowStart + halfWidth]) - Float(pixels[rowStart + halfWidth - 1]))

            for col in 0 ..< (width - 1) where col != halfWidth - 1 {
                interiorDiff += abs(Float(pixels[rowStart + col + 1]) - Float(pixels[rowStart + col]))
                if row == 0 {
                    interiorColumnPairs += 1
                }
            }
        }

        let meanSeamDiff = seamDiff / Float(height)
        let meanInteriorDiff = interiorDiff / Float(height * max(interiorColumnPairs, 1))
        let seamJumpRatio = meanInteriorDiff > 0.001 ? meanSeamDiff / meanInteriorDiff : 0

        return FrameStereoMetrics(correlation: correlation, seamJumpRatio: seamJumpRatio)
    }

    // MARK: Utilities

    /// Returns the track's display aspect ratio after applying its preferred rotation transform.
    private static func loadDisplayAspectRatio(for track: AVAssetTrack) async -> CGFloat? {
        guard let naturalSize = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform)
        else {
            return nil
        }

        let transformed = naturalSize.applying(transform)
        let width = abs(transformed.width)
        let height = abs(transformed.height)
        guard width > 0, height > 0 else {
            return nil
        }

        return width / height
    }

    /// Emits a debug-only log explaining which heuristic selected the projection mode.
    private static func logDetection(_ reason: String, mode: StereoProjectionMode, url: URL) {
        #if DEBUG
            print("[StereoVideoDetector] \(url.lastPathComponent) -> \(mode.rawValue) (\(reason))")
        #endif
    }
}

/// Accumulated stereo and projection state collected while traversing MP4 container boxes.
private struct MP4ScanState {
    /// Stereo layout byte from the `st3d` box (`2` = left-right side-by-side).
    var stereoMode: UInt8?
    /// Indicates whether an `equi` projection box spans roughly half the sphere (180°).
    var isHalfEquirectangular: Bool?
    /// Guard counter preventing unbounded traversal on large or malformed files.
    var scannedBoxCount = 0
}

/// Per-frame measurements used to distinguish side-by-side stereo pairs from flat 2D scenes.
private struct FrameStereoMetrics {
    /// Pearson correlation between the left and right halves of the frame.
    let correlation: Float
    /// Ratio of center-seam column jump to mean interior column jump.
    let seamJumpRatio: Float
}
