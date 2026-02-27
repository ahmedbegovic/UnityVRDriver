import Foundation
import AudioToolbox
import os

/// Opus audio encoding/decoding via AudioToolbox's AudioConverter.
/// Apple's AudioToolbox supports Opus natively on macOS 11+.
public final class AudioCodec: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio-codec")
    private var encoder: AudioConverterRef?
    private var decoder: AudioConverterRef?

    private let sampleRate: Float64
    private let channels: UInt32
    private let bitrate: UInt32

    public init(sampleRate: Float64 = 48000, channels: UInt32 = 2, bitrate: UInt32 = 128_000) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitrate = bitrate
    }

    deinit {
        if let encoder { AudioConverterDispose(encoder) }
        if let decoder { AudioConverterDispose(decoder) }
    }

    // MARK: - Setup

    public func setupEncoder() throws {
        var inputFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var outputFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(sampleRate * 0.010), // 10ms = 480 frames at 48kHz
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inputFormat, &outputFormat, &converter)
        guard status == noErr, let conv = converter else {
            throw AudioCodecError.encoderCreationFailed(status)
        }

        var bitrateValue = bitrate
        AudioConverterSetProperty(
            conv,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitrateValue
        )

        self.encoder = conv
        logger.info("Opus encoder created: \(self.sampleRate)Hz, \(self.channels)ch, \(self.bitrate)bps")
    }

    public func setupDecoder() throws {
        var inputFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(sampleRate * 0.010),
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outputFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inputFormat, &outputFormat, &converter)
        guard status == noErr, let conv = converter else {
            throw AudioCodecError.decoderCreationFailed(status)
        }

        self.decoder = conv
        logger.info("Opus decoder created")
    }
}

public enum AudioCodecError: Error, LocalizedError {
    case encoderCreationFailed(OSStatus)
    case decoderCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case decodingFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encoderCreationFailed(let s): return "Opus encoder creation failed: \(s)"
        case .decoderCreationFailed(let s): return "Opus decoder creation failed: \(s)"
        case .encodingFailed(let s): return "Opus encoding failed: \(s)"
        case .decodingFailed(let s): return "Opus decoding failed: \(s)"
        }
    }
}
