package com.unitydriver.quest

import android.media.MediaCodec
import android.media.MediaFormat
import android.util.Log
import android.view.Surface
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Hardware H.264/HEVC video decoder using Android MediaCodec.
 * Decodes Annex-B NAL units directly to a Surface for zero-copy display.
 */
class VideoDecoder(
    private val surface: Surface,
    private val listener: Listener
) {
    companion object {
        private const val TAG = "VideoDecoder"
        private const val DEQUEUE_TIMEOUT_US = 10_000L  // 10ms
    }

    interface Listener {
        fun onDecoderStarted()
        fun onDecodeError(message: String)
        fun onFrameRendered()
    }

    private var codec: MediaCodec? = null
    private var isStarted = false
    private var width = 0
    private var height = 0
    private var codecName = "video/avc"  // H.264 default

    // NAL unit queue for the decoder input thread
    private val nalQueue = LinkedBlockingQueue<NALUnit>(60)

    private data class NALUnit(val data: ByteArray, val isIDR: Boolean, val timestampUs: Long)

    private var inputThread: Thread? = null
    private var outputThread: Thread? = null

    // Stats
    @Volatile var decodedFrames: Long = 0; private set
    @Volatile var droppedFrames: Long = 0; private set

    /**
     * Configure and start the decoder for the given resolution and codec.
     * @param codecType 0 = H.264, 1 = HEVC
     */
    fun start(width: Int, height: Int, codecType: Int = 0) {
        this.width = width
        this.height = height
        this.codecName = if (codecType == 1) "video/hevc" else "video/avc"

        Log.i(TAG, "Starting decoder: ${width}x${height}, codec=$codecName")

        val format = MediaFormat.createVideoFormat(codecName, width, height).apply {
            // Low latency mode for real-time VR streaming
            setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            // Prioritize realtime decoding
            setInteger(MediaFormat.KEY_PRIORITY, 0)
        }

        val decoder = MediaCodec.createDecoderByType(codecName)
        decoder.configure(format, surface, null, 0)
        decoder.start()
        codec = decoder
        isStarted = true

        // Start input thread (feeds NAL units to decoder)
        inputThread = Thread({ inputLoop() }, "decoder-input").apply { start() }

        // Start output thread (releases decoded frames to surface)
        outputThread = Thread({ outputLoop() }, "decoder-output").apply { start() }

        Log.i(TAG, "Decoder started")
        listener.onDecoderStarted()
    }

    /**
     * Queue a NAL unit for decoding. Called from the network receive thread.
     * The NAL data should be Annex-B format (start code 00 00 00 01 + NAL).
     */
    fun queueNALUnit(data: ByteArray, isIDR: Boolean, timestampUs: Long) {
        if (!isStarted) return
        // Drop frames if queue is full (decoder can't keep up)
        if (!nalQueue.offer(NALUnit(data, isIDR, timestampUs))) {
            droppedFrames++
            Log.w(TAG, "NAL queue full, dropping frame")
        }
    }

    fun stop() {
        isStarted = false
        // Unblock the input thread
        nalQueue.clear()
        nalQueue.offer(NALUnit(ByteArray(0), false, -1))

        inputThread?.join(1000)
        outputThread?.join(1000)

        try {
            codec?.stop()
            codec?.release()
        } catch (e: Exception) {
            Log.w(TAG, "Error stopping decoder: ${e.message}")
        }
        codec = null
        Log.i(TAG, "Decoder stopped")
    }

    private fun inputLoop() {
        val decoder = codec ?: return
        Log.d(TAG, "Input loop started")

        while (isStarted) {
            val nal = try {
                nalQueue.poll(100, TimeUnit.MILLISECONDS) ?: continue
            } catch (_: InterruptedException) {
                break
            }

            // Sentinel to stop
            if (nal.timestampUs < 0) break

            try {
                val inputIndex = decoder.dequeueInputBuffer(DEQUEUE_TIMEOUT_US)
                if (inputIndex >= 0) {
                    val inputBuffer = decoder.getInputBuffer(inputIndex) ?: continue
                    inputBuffer.clear()
                    inputBuffer.put(nal.data)

                    var flags = 0
                    if (nal.isIDR) {
                        flags = flags or MediaCodec.BUFFER_FLAG_KEY_FRAME
                    }

                    decoder.queueInputBuffer(inputIndex, 0, nal.data.size, nal.timestampUs, flags)
                } else {
                    // Decoder busy — drop this NAL
                    droppedFrames++
                }
            } catch (e: MediaCodec.CodecException) {
                Log.e(TAG, "Decoder input error: ${e.message}")
                listener.onDecodeError("Decoder input error: ${e.message}")
            }
        }

        Log.d(TAG, "Input loop ended")
    }

    private fun outputLoop() {
        val decoder = codec ?: return
        val bufferInfo = MediaCodec.BufferInfo()
        Log.d(TAG, "Output loop started")

        while (isStarted) {
            try {
                val outputIndex = decoder.dequeueOutputBuffer(bufferInfo, DEQUEUE_TIMEOUT_US)
                when {
                    outputIndex >= 0 -> {
                        // Release to surface for display (render=true)
                        decoder.releaseOutputBuffer(outputIndex, true)
                        decodedFrames++
                        listener.onFrameRendered()
                    }
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val newFormat = decoder.outputFormat
                        Log.i(TAG, "Output format changed: $newFormat")
                    }
                    // INFO_TRY_AGAIN_LATER — just loop
                }
            } catch (e: MediaCodec.CodecException) {
                Log.e(TAG, "Decoder output error: ${e.message}")
                if (!e.isRecoverable) {
                    listener.onDecodeError("Fatal decoder error: ${e.message}")
                    break
                }
            }
        }

        Log.d(TAG, "Output loop ended")
    }
}
