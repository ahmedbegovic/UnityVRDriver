import Foundation
import AudioToolbox
import os

/// Opus audio encoding/decoding via AudioToolbox's AudioConverter.
/// Apple's AudioToolbox supports Opus natively on macOS 11+.
///
/// Phase 5: Complete encode() and decode() methods with proper
/// AudioConverterComplexInputDataProc callbacks.
public final class AudioCodec: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio-codec")
    private var encoder: AudioConverterRef?
    private var decoder: AudioConverterRef?

    private let sampleRate: Float64
    private let channels: UInt32
    private let bitrate: UInt32

    /// Opus frame size in samples per channel (10ms @ 48kHz = 480).
    private var opusFrameSize: UInt32 { UInt32(sampleRate * 0.010) }

    /// PCM bytes per frame: channels * 4 bytes (Float32) * opusFrameSize.
    private var pcmBytesPerFrame: Int { Int(channels) * 4 * Int(opusFrameSize) }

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
            mFramesPerPacket: opusFrameSize,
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
            mFramesPerPacket: opusFrameSize,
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

    // MARK: - Encoding (PCM → Opus)

    /// Encode PCM audio data to Opus.
    /// Input: interleaved 32-bit float PCM samples (10ms frames).
    /// Output: Opus-encoded packet, or nil on failure.
    public func encode(pcmData: Data) -> Data? {
        guard let encoder else {
            logger.warning("Encode called before setupEncoder()")
            return nil
        }

        // Prepare input buffer description
        var inputData = pcmData
        let inputFrameCount = UInt32(pcmData.count / (Int(channels) * MemoryLayout<Float>.size))

        // Output buffer (Opus packets are typically < 1500 bytes)
        let maxOutputSize = 4000
        var outputBuffer = Data(count: maxOutputSize)

        var outputPacketDescription = AudioStreamPacketDescription()
        var outputDataByteSize = UInt32(maxOutputSize)
        var numOutputPackets: UInt32 = 1

        // Use a struct to pass input data through the callback context
        var callbackState = EncoderCallbackState(
            inputData: &inputData,
            inputByteSize: UInt32(pcmData.count),
            inputFrameCount: inputFrameCount,
            channels: channels,
            consumed: false
        )

        let bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: channels,
                mDataByteSize: outputDataByteSize,
                mData: nil
            )
        )

        var outputBufferList = bufferList
        let result = outputBuffer.withUnsafeMutableBytes { outPtr -> OSStatus in
            outputBufferList.mBuffers.mData = outPtr.baseAddress
            outputBufferList.mBuffers.mDataByteSize = UInt32(maxOutputSize)

            return withUnsafeMutablePointer(to: &callbackState) { statePtr in
                AudioConverterFillComplexBuffer(
                    encoder,
                    encoderInputCallback,
                    statePtr,
                    &numOutputPackets,
                    &outputBufferList,
                    &outputPacketDescription
                )
            }
        }

        guard result == noErr || result == 1 else {
            if result != kAudioConverterErr_InvalidInputSize {
                logger.warning("Opus encode failed: \(result)")
            }
            return nil
        }

        let encodedSize = Int(outputBufferList.mBuffers.mDataByteSize)
        guard encodedSize > 0 else { return nil }

        return outputBuffer.prefix(encodedSize)
    }

    // MARK: - Decoding (Opus → PCM)

    /// Decode Opus data to PCM audio.
    /// Input: Opus-encoded packet.
    /// Output: interleaved 32-bit float PCM samples, or nil on failure.
    public func decode(opusData: Data) -> Data? {
        guard let decoder else {
            logger.warning("Decode called before setupDecoder()")
            return nil
        }

        var inputData = opusData
        let outputByteSize = pcmBytesPerFrame
        var outputBuffer = Data(count: outputByteSize)

        var numOutputPackets: UInt32 = opusFrameSize
        var outputPacketDescription = AudioStreamPacketDescription()

        var callbackState = DecoderCallbackState(
            inputData: &inputData,
            inputByteSize: UInt32(opusData.count),
            consumed: false
        )

        let bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: channels,
                mDataByteSize: UInt32(outputByteSize),
                mData: nil
            )
        )

        var outputBufferList = bufferList
        let result = outputBuffer.withUnsafeMutableBytes { outPtr -> OSStatus in
            outputBufferList.mBuffers.mData = outPtr.baseAddress
            outputBufferList.mBuffers.mDataByteSize = UInt32(outputByteSize)

            return withUnsafeMutablePointer(to: &callbackState) { statePtr in
                AudioConverterFillComplexBuffer(
                    decoder,
                    decoderInputCallback,
                    statePtr,
                    &numOutputPackets,
                    &outputBufferList,
                    &outputPacketDescription
                )
            }
        }

        guard result == noErr else {
            logger.warning("Opus decode failed: \(result)")
            return nil
        }

        let decodedSize = Int(outputBufferList.mBuffers.mDataByteSize)
        guard decodedSize > 0 else { return nil }

        return outputBuffer.prefix(decodedSize)
    }
}

// MARK: - AudioConverter Callbacks

private struct EncoderCallbackState {
    var inputData: UnsafeMutablePointer<Data>
    var inputByteSize: UInt32
    var inputFrameCount: UInt32
    var channels: UInt32
    var consumed: Bool
}

private struct DecoderCallbackState {
    var inputData: UnsafeMutablePointer<Data>
    var inputByteSize: UInt32
    var consumed: Bool
    var packetDescription: AudioStreamPacketDescription = AudioStreamPacketDescription()
}

/// Callback that provides PCM input data to the Opus encoder.
private let encoderInputCallback: AudioConverterComplexInputDataProc = { (
    converter,
    ioNumberDataPackets,
    ioData,
    outDataPacketDescription,
    inUserData
) -> OSStatus in
    guard let statePtr = inUserData?.assumingMemoryBound(to: EncoderCallbackState.self) else {
        ioNumberDataPackets.pointee = 0
        return kAudioConverterErr_UnspecifiedError
    }

    let state = statePtr.pointee

    if state.consumed {
        ioNumberDataPackets.pointee = 0
        return kAudioConverterErr_UnspecifiedError
    }

    // Provide the PCM data to the converter
    state.inputData.pointee.withUnsafeMutableBytes { rawBuf in
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = state.channels
        ioData.pointee.mBuffers.mDataByteSize = state.inputByteSize
        ioData.pointee.mBuffers.mData = rawBuf.baseAddress
    }

    ioNumberDataPackets.pointee = state.inputFrameCount
    statePtr.pointee.consumed = true

    return noErr
}

/// Callback that provides Opus input data to the decoder.
private let decoderInputCallback: AudioConverterComplexInputDataProc = { (
    converter,
    ioNumberDataPackets,
    ioData,
    outDataPacketDescription,
    inUserData
) -> OSStatus in
    guard let statePtr = inUserData?.assumingMemoryBound(to: DecoderCallbackState.self) else {
        ioNumberDataPackets.pointee = 0
        return kAudioConverterErr_UnspecifiedError
    }

    let state = statePtr.pointee

    if state.consumed {
        ioNumberDataPackets.pointee = 0
        return kAudioConverterErr_UnspecifiedError
    }

    state.inputData.pointee.withUnsafeMutableBytes { rawBuf in
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = 2
        ioData.pointee.mBuffers.mDataByteSize = state.inputByteSize
        ioData.pointee.mBuffers.mData = rawBuf.baseAddress
    }

    // Provide packet description for variable-size Opus packets
    if let descPtr = outDataPacketDescription {
        statePtr.pointee.packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: state.inputByteSize
        )
        descPtr.pointee = withUnsafeMutablePointer(to: &statePtr.pointee.packetDescription) { $0 }
    }

    ioNumberDataPackets.pointee = 1
    statePtr.pointee.consumed = true

    return noErr
}

// MARK: - Errors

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
