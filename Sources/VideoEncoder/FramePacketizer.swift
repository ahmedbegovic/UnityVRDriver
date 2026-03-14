import Foundation
import CoreMedia
import os
import QuestTransport

/// Slices encoded CMSampleBuffers into transport-ready VideoFramePackets.
public final class FramePacketizer: Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "packetizer")
    public let maxPayloadSize: Int

    /// - Parameter maxPayloadSize: Max payload per packet. 16KB for USB, 1200 bytes for Wi-Fi/QUIC.
    public init(maxPayloadSize: Int = 16 * 1024) {
        self.maxPayloadSize = maxPayloadSize
    }

    /// Packetize a CMSampleBuffer into an array of VideoFramePackets.
    public func packetize(
        sampleBuffer: CMSampleBuffer,
        frameIndex: UInt64,
        poseTimestamp: UInt64,
        sequenceBase: UInt32
    ) -> [VideoFramePacket] {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let encodedTimestamp: UInt64
        if pts.isNumeric && pts.seconds.isFinite && pts.seconds >= 0 {
            encodedTimestamp = UInt64((pts.seconds * 1_000_000_000).rounded())
        } else {
            encodedTimestamp = mach_absolute_time()
        }

        // Check if this is an IDR frame
        let isIDR = isKeyFrame(sampleBuffer)

        // Extract NAL units from the sample buffer
        guard let nalData = extractNALData(from: sampleBuffer) else {
            logger.warning("Failed to extract NAL data from sample buffer")
            return []
        }

        // Fragment into packets
        let totalBytes = nalData.count
        let fragmentCount = (totalBytes + maxPayloadSize - 1) / maxPayloadSize

        var packets: [VideoFramePacket] = []
        packets.reserveCapacity(fragmentCount)

        for i in 0..<fragmentCount {
            let start = i * maxPayloadSize
            let end = min(start + maxPayloadSize, totalBytes)
            let fragment = nalData.subdata(in: start..<end)

            let packet = VideoFramePacket(
                sequenceNumber: sequenceBase &+ UInt32(i),
                frameIndex: frameIndex,
                poseTimestamp: poseTimestamp,
                encodedTimestamp: encodedTimestamp,
                isIDR: isIDR && i == 0,
                totalFragments: UInt16(fragmentCount),
                fragmentIndex: UInt16(i),
                payload: fragment
            )
            packets.append(packet)
        }

        return packets
    }

    // MARK: - Private

    private func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true // If no attachments, assume keyframe
        }
        // If kCMSampleAttachmentKey_NotSync is absent or false, it's a keyframe
        let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }

    /// Extract raw NAL unit data from CMSampleBuffer, converting from AVCC to Annex-B format.
    private func extractNALData(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return nil
        }

        let codec = CMFormatDescriptionGetMediaSubType(formatDescription)

        // Get parameter sets (SPS/PPS for H.264, VPS/SPS/PPS for HEVC)
        var parameterData = Data()
        let paramSetCount = getParameterSetCount(formatDescription, codec: codec)
        for i in 0..<paramSetCount {
            if let paramData = getParameterSet(formatDescription, codec: codec, index: i) {
                // Annex-B start code
                parameterData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                parameterData.append(paramData)
            }
        }

        // Get the encoded data
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let status = CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                                  totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard status == noErr, let ptr = dataPointer else {
            return nil
        }

        // Get NAL unit length size
        let nalLengthSize = getNALLengthSize(formatDescription, codec: codec)
        guard nalLengthSize > 0 else { return nil }

        // Convert AVCC NAL units to Annex-B format
        var nalData = parameterData
        var offset = 0

        while offset + nalLengthSize <= totalLength {
            // Read NAL unit length (big-endian, typically 4 bytes)
            var nalLength: UInt32 = 0
            memcpy(&nalLength, ptr + offset, nalLengthSize)
            nalLength = UInt32(bigEndian: nalLength)
            offset += nalLengthSize

            guard nalLength > 0, offset + Int(nalLength) <= totalLength else {
                break
            }

            // Add Annex-B start code + NAL unit data
            nalData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            nalData.append(Data(bytes: ptr + offset, count: Int(nalLength)))
            offset += Int(nalLength)
        }

        return nalData.isEmpty ? nil : nalData
    }

    private func getParameterSetCount(_ formatDescription: CMFormatDescription, codec: FourCharCode) -> Int {
        var count: Int = 0
        if codec == kCMVideoCodecType_HEVC {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
        }
        return count
    }

    private func getParameterSet(_ formatDescription: CMFormatDescription, codec: FourCharCode, index: Int) -> Data? {
        if codec == kCMVideoCodecType_HEVC {
            return getHEVCParameterSet(formatDescription, index: index)
        }
        return getH264ParameterSet(formatDescription, index: index)
    }

    private func getNALLengthSize(_ formatDescription: CMFormatDescription, codec: FourCharCode) -> Int {
        var nalLengthSize: Int32 = 4
        let status: OSStatus
        if codec == kCMVideoCodecType_HEVC {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLengthSize
            )
        } else {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLengthSize
            )
        }
        guard status == noErr else { return 0 }
        return Int(nalLengthSize)
    }

    private func getH264ParameterSet(_ formatDescription: CMFormatDescription, index: Int) -> Data? {
        var paramPtr: UnsafePointer<UInt8>?
        var paramSize: Int = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription, parameterSetIndex: index,
            parameterSetPointerOut: &paramPtr, parameterSetSizeOut: &paramSize,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard status == noErr, let ptr = paramPtr else { return nil }
        return Data(bytes: ptr, count: paramSize)
    }

    private func getHEVCParameterSet(_ formatDescription: CMFormatDescription, index: Int) -> Data? {
        var paramPtr: UnsafePointer<UInt8>?
        var paramSize: Int = 0
        let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDescription, parameterSetIndex: index,
            parameterSetPointerOut: &paramPtr, parameterSetSizeOut: &paramSize,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard status == noErr, let ptr = paramPtr else { return nil }
        return Data(bytes: ptr, count: paramSize)
    }
}
