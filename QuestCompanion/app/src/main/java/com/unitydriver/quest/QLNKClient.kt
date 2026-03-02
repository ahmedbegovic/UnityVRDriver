package com.unitydriver.quest

import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.*
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * QLNK protocol client. Connects to the Mac server over TCP and handles
 * the full handshake → config → streaming lifecycle.
 *
 * For USB: connect to localhost:9944 (after `adb forward tcp:9944 tcp:9944`).
 * For WiFi: connect to the Mac's IP:9944.
 */
class QLNKClient(
    private val listener: Listener
) {
    companion object {
        private const val TAG = "QLNKClient"
        const val DEFAULT_PORT = 9944
    }

    interface Listener {
        fun onConnected(config: QLNKProtocol.ConfigPayload)
        fun onVideoFrame(frameIndex: Long, isIDR: Boolean, nalData: ByteArray)
        fun onDisconnected(reason: String)
        fun onError(message: String)
    }

    private var socket: Socket? = null
    private var input: InputStream? = null
    private var output: OutputStream? = null
    private var receiveJob: Job? = null
    private var keepAliveJob: Job? = null
    private var trackingJob: Job? = null

    private val seqNum = AtomicInteger(0)
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())

    // Frame reassembly: frameIndex -> (fragmentIndex -> payload)
    private val frameBuffer = ConcurrentHashMap<Long, ConcurrentHashMap<Int, ByteArray>>()
    private val frameTotalFragments = ConcurrentHashMap<Long, Int>()
    private val frameIsIDR = ConcurrentHashMap<Long, Boolean>()

    // Stats
    @Volatile var framesDecoded: Long = 0; private set
    @Volatile var lastFrameTimeNs: Long = 0; private set
    @Volatile var videoPacketsReceived: Long = 0; private set
    @Volatile var otherPacketsReceived: Long = 0; private set

    /**
     * Connect to the Mac server and perform the QLNK handshake.
     */
    suspend fun connect(host: String = "127.0.0.1", port: Int = DEFAULT_PORT) {
        withContext(Dispatchers.IO) {
            try {
                Log.i(TAG, "Connecting to $host:$port...")
                val sock = Socket(host, port)
                sock.tcpNoDelay = true
                sock.soTimeout = 0  // blocking reads
                socket = sock
                input = sock.getInputStream()
                output = sock.getOutputStream()
                Log.i(TAG, "TCP connected")

                // Wait for handshake from Mac
                val handshakeResult = readPacket()
                if (handshakeResult == null || handshakeResult.first.type != QLNKProtocol.TYPE_HANDSHAKE) {
                    throw Exception("Expected handshake, got: ${handshakeResult?.first?.type}")
                }

                val handshake = QLNKProtocol.parseHandshake(handshakeResult.second)
                Log.i(TAG, "Received handshake from: ${handshake?.clientName}")

                // Send handshake ack
                sendPacket(QLNKProtocol.TYPE_HANDSHAKE_ACK, QLNKProtocol.serializeHandshakeAck())
                Log.i(TAG, "Sent handshake ack")

                // Wait for config
                val configResult = readPacket()
                if (configResult == null || configResult.first.type != QLNKProtocol.TYPE_CONFIG) {
                    throw Exception("Expected config, got: ${configResult?.first?.type}")
                }

                val config = QLNKProtocol.parseConfig(configResult.second)
                    ?: throw Exception("Failed to parse config")
                Log.i(TAG, "Config: ${config.width}x${config.height} @ ${config.refreshRate}Hz, " +
                        "codec=${if (config.codec == 0) "H.264" else "HEVC"}, bitrate=${config.bitrateKbps}kbps")

                // Send config ack
                sendPacket(QLNKProtocol.TYPE_CONFIG_ACK, QLNKProtocol.serializeConfigAck())
                Log.i(TAG, "Sent config ack — handshake complete")

                // Notify listener
                withContext(Dispatchers.Main) {
                    listener.onConnected(config)
                }

                // Start receive loop
                receiveJob = scope.launch { receiveLoop() }

                // Start keepalive sender
                keepAliveJob = scope.launch { keepAliveLoop() }

            } catch (e: Exception) {
                Log.e(TAG, "Connection failed: ${e.message}")
                withContext(Dispatchers.Main) {
                    listener.onError("Connection failed: ${e.message}")
                }
                disconnect("Connection failed")
            }
        }
    }

    fun disconnect(reason: String = "Client disconnect") {
        Log.i(TAG, "Disconnecting: $reason")
        receiveJob?.cancel()
        keepAliveJob?.cancel()
        trackingJob?.cancel()

        try {
            // Send disconnect packet (best effort)
            sendPacket(QLNKProtocol.TYPE_DISCONNECT, ByteArray(0))
        } catch (_: Exception) {}

        try { socket?.close() } catch (_: Exception) {}
        socket = null
        input = null
        output = null
        frameBuffer.clear()

        listener.onDisconnected(reason)
    }

    /**
     * Send a video IDR request (keyframe request) to the Mac.
     */
    fun requestIDR() {
        try {
            sendPacket(QLNKProtocol.TYPE_VIDEO_IDR_REQ, ByteArray(0))
            Log.d(TAG, "Requested IDR")
        } catch (e: Exception) {
            Log.w(TAG, "Failed to send IDR request: ${e.message}")
        }
    }

    /**
     * Send head pose tracking data to the Mac.
     */
    fun sendHeadPose(
        timestamp: Long,
        posX: Float, posY: Float, posZ: Float,
        oriX: Float, oriY: Float, oriZ: Float, oriW: Float,
        linVelX: Float = 0f, linVelY: Float = 0f, linVelZ: Float = 0f,
        angVelX: Float = 0f, angVelY: Float = 0f, angVelZ: Float = 0f,
        confidence: Float = 1.0f
    ) {
        try {
            val payload = QLNKProtocol.serializeHeadPose(
                timestamp, posX, posY, posZ, oriX, oriY, oriZ, oriW,
                linVelX, linVelY, linVelZ, angVelX, angVelY, angVelZ, confidence
            )
            sendPacket(QLNKProtocol.TYPE_HEAD_POSE, payload)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to send head pose: ${e.message}")
        }
    }

    // -- Internal --

    private fun sendPacket(type: Short, payload: ByteArray) {
        val packet = QLNKProtocol.buildPacket(type, payload, seqNum.getAndIncrement())
        synchronized(output ?: return) {
            output?.write(packet)
            output?.flush()
        }
    }

    /**
     * Read one complete QLNK packet (header + payload) from the stream.
     */
    private fun readPacket(): Pair<QLNKProtocol.PacketHeader, ByteArray>? {
        val headerBuf = readExact(QLNKProtocol.HEADER_SIZE) ?: return null
        val header = QLNKProtocol.parseHeader(headerBuf) ?: return null

        val payload = if (header.payloadLength > 0) {
            readExact(header.payloadLength) ?: return null
        } else {
            ByteArray(0)
        }

        return Pair(header, payload)
    }

    /**
     * Read exactly `count` bytes from the input stream.
     */
    private fun readExact(count: Int): ByteArray? {
        val buf = ByteArray(count)
        var offset = 0
        val stream = input ?: return null
        while (offset < count) {
            val n = stream.read(buf, offset, count - offset)
            if (n <= 0) return null
            offset += n
        }
        return buf
    }

    private suspend fun receiveLoop() {
        try {
            while (isActive) {
                val packet = readPacket() ?: break
                handlePacket(packet.first, packet.second)
            }
        } catch (e: Exception) {
            if (isActive) {
                Log.e(TAG, "Receive error: ${e.message}")
            }
        }
        withContext(Dispatchers.Main) {
            listener.onDisconnected("Connection lost")
        }
    }

    private val isActive: Boolean
        get() = socket?.isConnected == true && socket?.isClosed == false

    private suspend fun handlePacket(header: QLNKProtocol.PacketHeader, payload: ByteArray) {
        when (header.type) {
            QLNKProtocol.TYPE_KEEPALIVE -> {
                otherPacketsReceived++
                // Respond with keepalive
                sendPacket(QLNKProtocol.TYPE_KEEPALIVE, ByteArray(0))
            }

            QLNKProtocol.TYPE_VIDEO_FRAME -> {
                videoPacketsReceived++
                if (videoPacketsReceived == 1L) {
                    Log.i(TAG, "First video packet received! payload=${payload.size} bytes")
                }
                handleVideoFrame(payload)
            }

            QLNKProtocol.TYPE_TIME_SYNC -> {
                otherPacketsReceived++
                handleTimeSync(payload)
            }

            QLNKProtocol.TYPE_DISCONNECT -> {
                withContext(Dispatchers.Main) {
                    listener.onDisconnected("Server disconnected")
                }
            }

            else -> {
                otherPacketsReceived++
                Log.d(TAG, "Unhandled packet type: 0x${String.format("%04X", header.type)}, payload=${payload.size} bytes")
            }
        }
    }

    private suspend fun handleVideoFrame(payload: ByteArray) {
        val header = QLNKProtocol.parseVideoFrameHeader(payload) ?: return
        val nalData = payload.copyOfRange(QLNKProtocol.VIDEO_FRAME_HEADER_SIZE, payload.size)

        val frameIdx = header.frameIndex
        val totalFrags = header.totalFragments.toInt() and 0xFFFF
        val fragIdx = header.fragmentIndex.toInt() and 0xFFFF

        if (totalFrags == 1) {
            // Single fragment — deliver immediately
            framesDecoded++
            lastFrameTimeNs = SystemClock.elapsedRealtimeNanos()
            withContext(Dispatchers.Main) {
                listener.onVideoFrame(frameIdx, header.isIDR, nalData)
            }
            return
        }

        // Multi-fragment: accumulate
        frameBuffer.getOrPut(frameIdx) { ConcurrentHashMap() }[fragIdx] = nalData
        frameTotalFragments[frameIdx] = totalFrags
        if (header.isIDR) frameIsIDR[frameIdx] = true

        val fragments = frameBuffer[frameIdx] ?: return
        if (fragments.size == totalFrags) {
            // All fragments received — reassemble in order
            val assembled = ByteArray(fragments.values.sumOf { it.size })
            var offset = 0
            for (i in 0 until totalFrags) {
                val frag = fragments[i] ?: run {
                    // Missing fragment — request IDR and discard
                    requestIDR()
                    cleanupFrame(frameIdx)
                    return
                }
                System.arraycopy(frag, 0, assembled, offset, frag.size)
                offset += frag.size
            }

            cleanupFrame(frameIdx)
            framesDecoded++
            lastFrameTimeNs = SystemClock.elapsedRealtimeNanos()

            val isIDR = frameIsIDR[frameIdx] == true
            withContext(Dispatchers.Main) {
                listener.onVideoFrame(frameIdx, isIDR, assembled)
            }
        }
    }

    private fun cleanupFrame(frameIndex: Long) {
        frameBuffer.remove(frameIndex)
        frameTotalFragments.remove(frameIndex)
        frameIsIDR.remove(frameIndex)

        // Clean up old frames (keep last 10)
        val oldFrames = frameBuffer.keys().toList().filter { it < frameIndex - 10 }
        oldFrames.forEach {
            frameBuffer.remove(it)
            frameTotalFragments.remove(it)
            frameIsIDR.remove(it)
        }
    }

    private fun handleTimeSync(payload: ByteArray) {
        val sync = QLNKProtocol.parseTimeSync(payload) ?: return
        val t2 = SystemClock.elapsedRealtimeNanos()
        val t3 = SystemClock.elapsedRealtimeNanos()
        val reply = QLNKProtocol.serializeTimeSyncReply(sync.t1, t2, t3, 0)
        sendPacket(QLNKProtocol.TYPE_TIME_SYNC_REPLY, reply)
    }

    private suspend fun keepAliveLoop() {
        while (isActive) {
            delay(1000)
            try {
                sendPacket(QLNKProtocol.TYPE_KEEPALIVE, ByteArray(0))
            } catch (_: Exception) {
                break
            }
        }
    }
}
