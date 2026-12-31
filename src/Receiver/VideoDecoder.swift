import CoreMedia
import Foundation
import VideoToolbox

/// Decodes H.265 frames with the decoder of macOS. Used by one thread only.
nonisolated final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: [[UInt8]] = []

    deinit { close() }

    private func close() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
    }

    /// Returns the picture of the frame, or nil as long as no key frame with its parameters has come.
    /// Waits for the decoder, so the picture is there when the call returns.
    func decode(_ frame: ReceivedFrame) throws -> CVPixelBuffer? {
        // VPS, SPS and PPS are types 32 to 34.
        let new = frame.units.filter { (32...34).contains(Self.type(of: $0)) }
        if Set(new.map(Self.type)).count == 3, new != parameters { try open(new) }
        guard let session, let format else { return nil }

        // The decoder wants the length of each unit in front of it.
        var data: [UInt8] = []
        data.reserveCapacity(frame.size + frame.units.count * 4)
        for unit in frame.units where Self.type(of: unit) < 32 {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: unit)
        }

        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw RTSPError("The video decoder got no memory (\(status))") }
        CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)

        var sample: CMSampleBuffer?
        var size = data.count
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw RTSPError("The frame could not be prepared for the decoder (\(status))") }

        // Without the flag for asynchronous decoding, the handler is called before the call returns.
        nonisolated(unsafe) var picture: CVPixelBuffer?
        nonisolated(unsafe) var result = noErr
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { error, _, image, _, _ in
            result = error
            picture = image
        }
        if status == noErr { status = result }
        if status == kVTInvalidSessionErr {
            // macOS took the decoder away, for example after sleep: open it again at the next key frame.
            close()
            parameters = []
        }
        guard status == noErr else { throw RTSPError("The video decoder failed (\(status))") }
        return picture
    }

    private func open(_ units: [[UInt8]]) throws {
        close()
        let sorted = units.sorted { Self.type(of: $0) < Self.type(of: $1) }
        let joined = sorted.flatMap { $0 }
        var status = joined.withUnsafeBufferPointer { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            var offset = 0
            let starts = sorted.map { unit in
                defer { offset += unit.count }
                return base + offset
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sorted.count, parameterSetPointers: starts,
                parameterSetSizes: sorted.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw RTSPError("The parameters of the video are not valid (\(status))") }

        let picture: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        ]
        status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: picture as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw RTSPError("macOS has no decoder for this video (\(status))") }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        parameters = units
    }

    private static func type(of unit: [UInt8]) -> UInt8 { (unit[0] >> 1) & 0x3F }
}
