import Foundation
import CoreMedia
import os
import QuestTransport

/// Packetizes encoded video frames into ALVR-compatible UDP shards.
///
/// Flow: CMSampleBuffer → Annex-B NAL extraction → ALVRVideoHeader prepend → shard split
///
/// Each video "packet" on the wire is:
///   [ALVRVideoHeader (17 bytes)] + [Annex-B NAL data]
///
/// This assembled packet is then split into 1400-byte shards, each prefixed
/// with an ALVRStreamShardHeader for UDP transmission.
public final class ALVRVideoPacketizer: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "alvr-packetizer")

    /// Max payload per UDP shard (ALVR default: 1400 bytes).
    public let maxShardPayload: Int

    /// Monotonically increasing packet counter for the stream socket.
    private var packetCounter: UInt32 = 0
    private let counterLock = NSLock()

    /// Cached parameter sets (SPS/PPS/VPS) from the most recent IDR frame.
    private var cachedParameterSets: Data?

    public init(maxShardPayload: Int = ALVRConstants.maxShardPayload) {
        self.maxShardPayload = maxShardPayload
    }

    /// Extract and cache encoder parameter sets (SPS/PPS for H.264, VPS/SPS/PPS for HEVC).
    /// Returns the parameter set data in Annex-B format.
    public func extractParameterSets(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return nil
        }

        var parameterData = Data()
        let codec = CMFormatDescriptionGetMediaSubType(formatDescription)

        let paramSetCount: Int
        if codec == kCMVideoCodecType_HEVC {
            paramSetCount = getHEVCParameterSetCount(formatDescription)
        } else {
            paramSetCount = getH264ParameterSetCount(formatDescription)
        }

        for i in 0..<paramSetCount {
            let paramData: Data?
            if codec == kCMVideoCodecType_HEVC {
                paramData = getHEVCParameterSet(formatDescription, index: i)
            } else {
                paramData = getH264ParameterSet(formatDescription, index: i)
            }
            if let data = paramData {
                parameterData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                parameterData.append(data)
            }
        }

        if !parameterData.isEmpty {
            cachedParameterSets = parameterData
        }
        return parameterData
    }

    /// Get the cached parameter sets (SPS/PPS/VPS) in Annex-B format.
    /// Useful for sending decoder config to the client before streaming begins.
    public var encoderConfigData: Data {
        cachedParameterSets ?? Data()
    }

    /// Packetize a CMSampleBuffer into ALVR stream shards ready for UDP sending.
    ///
    /// Returns an array of complete UDP packets (shard header + payload).
    /// Each packet should be sent as a single UDP datagram.
    public func packetize(
        sampleBuffer: CMSampleBuffer,
        frameIndex: UInt64,
        poseTimestampNs: UInt64
    ) -> [Data] {
        let isIDR = isKeyFrame(sampleBuffer)

        // Extract NAL data in Annex-B format
        guard let nalData = extractNALData(from: sampleBuffer, isIDR: isIDR) else {
            logger.warning("Failed to extract NAL data")
            return []
        }

        // Build the assembled video packet: header + NAL data
        let videoHeader = ALVRVideoHeader(
            timestampNs: poseTimestampNs,
            isIDR: isIDR,
            frameIndex: frameIndex
        )

        var assembledPacket = videoHeader.serialize()
        assembledPacket.append(nalData)

        // Split into shards
        let packetIdx = nextPacketCounter()
        return buildShards(data: assembledPacket, packetIndex: packetIdx, streamID: .video)
    }

    /// Build UDP shard packets from assembled data.
    public func buildShards(data: Data, packetIndex: UInt32, streamID: ALVRStreamID) -> [Data] {
        let totalBytes = data.count
        let shardsCount = (totalBytes + maxShardPayload - 1) / maxShardPayload

        var shards: [Data] = []
        shards.reserveCapacity(shardsCount)

        for i in 0..<shardsCount {
            let start = i * maxShardPayload
            let end = min(start + maxShardPayload, totalBytes)
            let payload = data[data.startIndex + start ..< data.startIndex + end]

            let header = ALVRStreamShardHeader(
                packetIndex: packetIndex,
                streamID: streamID.rawValue,
                shardIndex: UInt32(i),
                shardsCount: UInt32(shardsCount)
            )

            var shard = header.serialize()
            shard.append(payload)
            shards.append(shard)
        }

        return shards
    }

    // MARK: - Private

    private func nextPacketCounter() -> UInt32 {
        counterLock.withLock {
            let c = packetCounter
            packetCounter &+= 1
            return c
        }
    }

    private func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false
        ) as? [[CFString: Any]], let first = attachments.first else {
            return true
        }
        let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }

    /// Extract NAL data from CMSampleBuffer, converting AVCC → Annex-B.
    /// For IDR frames, prepends parameter sets (SPS/PPS/VPS).
    private func extractNALData(from sampleBuffer: CMSampleBuffer, isIDR: Bool) -> Data? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return nil
        }

        // For IDR frames, prepend fresh parameter sets
        var nalData = Data()
        if isIDR {
            if let params = extractParameterSets(from: sampleBuffer) {
                nalData.append(params)
            }
        }

        // Get encoded data buffer
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &dataPointer
        )
        guard status == noErr, let ptr = dataPointer else { return nil }

        // Determine NAL length size
        let codec = CMFormatDescriptionGetMediaSubType(formatDescription)
        let nalLengthSize = getNALLengthSize(formatDescription, codec: codec)

        // Convert AVCC NAL units to Annex-B
        var offset = 0
        while offset < totalLength {
            var nalLength: UInt32 = 0
            memcpy(&nalLength, ptr + offset, nalLengthSize)
            nalLength = UInt32(bigEndian: nalLength)
            offset += nalLengthSize

            guard Int(nalLength) + offset <= totalLength else { break }

            nalData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            nalData.append(Data(bytes: ptr + offset, count: Int(nalLength)))
            offset += Int(nalLength)
        }

        return nalData.isEmpty ? nil : nalData
    }

    private func getNALLengthSize(_ formatDescription: CMFormatDescription, codec: FourCharCode) -> Int {
        var nalLengthSize: Int32 = 4
        if codec == kCMVideoCodecType_HEVC {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLengthSize
            )
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLengthSize
            )
        }
        return Int(nalLengthSize)
    }

    // MARK: - H.264 Parameter Sets

    private func getH264ParameterSetCount(_ formatDescription: CMFormatDescription) -> Int {
        var count: Int = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription, parameterSetIndex: 0,
            parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        return count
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

    // MARK: - HEVC Parameter Sets

    private func getHEVCParameterSetCount(_ formatDescription: CMFormatDescription) -> Int {
        var count: Int = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDescription, parameterSetIndex: 0,
            parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        return count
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
