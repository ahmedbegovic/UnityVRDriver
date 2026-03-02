package com.unitydriver.quest

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * QLNK wire protocol — mirrors Sources/QuestTransport/PacketTypes.swift exactly.
 *
 * Header (16 bytes, little-endian):
 *   magic:          u32  (0x514C4E4B = "QLNK")
 *   version:        u16  (1)
 *   type:           u16  (PacketType enum)
 *   payloadLength:  u32
 *   sequenceNumber: u32
 */
object QLNKProtocol {

    const val MAGIC: Int = 0x514C4E4B  // "QLNK"
    const val VERSION: Short = 1
    const val HEADER_SIZE = 16

    // Packet types
    const val TYPE_HANDSHAKE: Short       = 0x0001
    const val TYPE_HANDSHAKE_ACK: Short   = 0x0002
    const val TYPE_CONFIG: Short          = 0x0003
    const val TYPE_CONFIG_ACK: Short      = 0x0004
    const val TYPE_KEEPALIVE: Short       = 0x0005
    const val TYPE_DISCONNECT: Short      = 0x0006

    const val TYPE_VIDEO_CONFIG: Short    = 0x0100
    const val TYPE_VIDEO_FRAME: Short     = 0x0101
    const val TYPE_VIDEO_IDR_REQ: Short   = 0x0102

    const val TYPE_HEAD_POSE: Short       = 0x0200.toShort()
    const val TYPE_CONTROLLER: Short      = 0x0201.toShort()

    const val TYPE_AUDIO_DATA: Short      = 0x0300
    const val TYPE_TIME_SYNC: Short       = 0x0400
    const val TYPE_TIME_SYNC_REPLY: Short = 0x0401
    const val TYPE_FRAME_STATS: Short     = 0x0402

    // Video frame header size (before payload): 33 bytes
    const val VIDEO_FRAME_HEADER_SIZE = 33

    data class PacketHeader(
        val type: Short,
        val payloadLength: Int,
        val sequenceNumber: Int
    )

    /**
     * Serialize a QLNK packet header.
     */
    fun serializeHeader(type: Short, payloadLength: Int, sequenceNumber: Int): ByteArray {
        val buf = ByteBuffer.allocate(HEADER_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(MAGIC)
        buf.putShort(VERSION)
        buf.putShort(type)
        buf.putInt(payloadLength)
        buf.putInt(sequenceNumber)
        return buf.array()
    }

    /**
     * Parse a 16-byte QLNK header. Returns null if magic doesn't match.
     */
    fun parseHeader(data: ByteArray, offset: Int = 0): PacketHeader? {
        if (data.size - offset < HEADER_SIZE) return null
        val buf = ByteBuffer.wrap(data, offset, HEADER_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        val magic = buf.int
        if (magic != MAGIC) return null
        buf.short // version (skip)
        val type = buf.short
        val payloadLength = buf.int
        val sequenceNumber = buf.int
        return PacketHeader(type, payloadLength, sequenceNumber)
    }

    // -- Handshake payload --

    data class HandshakePayload(
        val protocolVersion: Short,
        val capabilities: Int,
        val clientName: String
    )

    fun parseHandshake(payload: ByteArray): HandshakePayload? {
        if (payload.size < 8) return null
        val buf = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        val version = buf.short
        val caps = buf.int
        val nameLen = buf.short.toInt() and 0xFFFF
        if (buf.remaining() < nameLen) return null
        val nameBytes = ByteArray(nameLen)
        buf.get(nameBytes)
        return HandshakePayload(version, caps, String(nameBytes, Charsets.UTF_8))
    }

    fun serializeHandshakeAck(clientName: String = "Quest-Companion"): ByteArray {
        val nameBytes = clientName.toByteArray(Charsets.UTF_8)
        val buf = ByteBuffer.allocate(8 + nameBytes.size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putShort(VERSION)
        buf.putInt(0xFFFF)  // capabilities
        buf.putShort(nameBytes.size.toShort())
        buf.put(nameBytes)
        return buf.array()
    }

    // -- Config payload (17 bytes) --

    data class ConfigPayload(
        val width: Int,
        val height: Int,
        val refreshRate: Int,
        val codec: Int,     // 0=H.264, 1=HEVC
        val bitrateKbps: Int
    )

    fun parseConfig(payload: ByteArray): ConfigPayload? {
        if (payload.size < 17) return null
        val buf = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        return ConfigPayload(
            width = buf.int,
            height = buf.int,
            refreshRate = buf.int,
            codec = buf.get().toInt() and 0xFF,
            bitrateKbps = buf.int
        )
    }

    fun serializeConfigAck(): ByteArray {
        // Empty ack — Mac only checks that the ack arrives
        return ByteArray(0)
    }

    // -- Video frame header (33 bytes) --

    data class VideoFrameHeader(
        val sequenceNumber: Int,
        val frameIndex: Long,
        val poseTimestamp: Long,
        val encodedTimestamp: Long,
        val isIDR: Boolean,
        val totalFragments: Short,
        val fragmentIndex: Short
    )

    fun parseVideoFrameHeader(payload: ByteArray, offset: Int = 0): VideoFrameHeader? {
        if (payload.size - offset < VIDEO_FRAME_HEADER_SIZE) return null
        val buf = ByteBuffer.wrap(payload, offset, VIDEO_FRAME_HEADER_SIZE)
            .order(ByteOrder.LITTLE_ENDIAN)
        return VideoFrameHeader(
            sequenceNumber = buf.int,
            frameIndex = buf.long,
            poseTimestamp = buf.long,
            encodedTimestamp = buf.long,
            isIDR = buf.get() != 0.toByte(),
            totalFragments = buf.short,
            fragmentIndex = buf.short
        )
    }

    // -- Time sync (32 bytes) --

    data class TimeSyncPayload(
        val t1: Long,
        val t2: Long,
        val t3: Long,
        val t4: Long
    )

    fun parseTimeSync(payload: ByteArray): TimeSyncPayload? {
        if (payload.size < 32) return null
        val buf = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        return TimeSyncPayload(buf.long, buf.long, buf.long, buf.long)
    }

    fun serializeTimeSyncReply(t1: Long, t2: Long, t3: Long, t4: Long): ByteArray {
        val buf = ByteBuffer.allocate(32).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(t1)
        buf.putLong(t2)
        buf.putLong(t3)
        buf.putLong(t4)
        return buf.array()
    }

    // -- Head pose (72 bytes) --

    fun serializeHeadPose(
        timestamp: Long,
        posX: Float, posY: Float, posZ: Float,
        oriX: Float, oriY: Float, oriZ: Float, oriW: Float,
        linVelX: Float = 0f, linVelY: Float = 0f, linVelZ: Float = 0f,
        angVelX: Float = 0f, angVelY: Float = 0f, angVelZ: Float = 0f,
        confidence: Float = 1.0f
    ): ByteArray {
        val buf = ByteBuffer.allocate(72).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(timestamp)       // timestamp
        buf.putLong(0)               // localTimestamp (Mac fills this)
        buf.putFloat(posX)
        buf.putFloat(posY)
        buf.putFloat(posZ)
        buf.putFloat(oriX)
        buf.putFloat(oriY)
        buf.putFloat(oriZ)
        buf.putFloat(oriW)
        buf.putFloat(linVelX)
        buf.putFloat(linVelY)
        buf.putFloat(linVelZ)
        buf.putFloat(angVelX)
        buf.putFloat(angVelY)
        buf.putFloat(angVelZ)
        buf.putFloat(confidence)
        return buf.array()
    }

    /**
     * Build a complete packet: header + payload.
     */
    fun buildPacket(type: Short, payload: ByteArray, sequenceNumber: Int): ByteArray {
        val header = serializeHeader(type, payload.size, sequenceNumber)
        return header + payload
    }
}
