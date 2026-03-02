package com.unitydriver.quest

import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import kotlinx.coroutines.*

/**
 * Main activity for the Quest companion app.
 *
 * Phase 2 (MVP): Connects to Mac over USB (ADB forward), receives QLNK video stream,
 * decodes H.264 via MediaCodec, and displays on a flat SurfaceView.
 *
 * Usage:
 *   1. Connect Quest to Mac via USB
 *   2. Run: adb forward tcp:9944 tcp:9944
 *   3. Start the Mac app and click "Start Streaming"
 *   4. Launch this Quest app
 */
class MainActivity : AppCompatActivity(),
    QLNKClient.Listener,
    VideoDecoder.Listener,
    SurfaceHolder.Callback {

    companion object {
        private const val TAG = "MainActivity"
    }

    private lateinit var surfaceView: SurfaceView
    private lateinit var statusText: TextView
    private lateinit var fpsText: TextView
    private lateinit var latencyText: TextView
    private lateinit var resolutionText: TextView
    private lateinit var statusOverlay: View

    private var client: QLNKClient? = null
    private var decoder: VideoDecoder? = null
    private var trackingSender: TrackingSender? = null
    private var surfaceReady = false

    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())
    private var statsJob: Job? = null

    // FPS calculation
    private var lastFpsTime = 0L
    private var fpsFrameCount = 0
    private var currentFps = 0.0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Keep screen on and immersive mode
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        setContentView(R.layout.activity_main)

        surfaceView = findViewById(R.id.videoSurface)
        statusText = findViewById(R.id.statusText)
        fpsText = findViewById(R.id.fpsText)
        latencyText = findViewById(R.id.latencyText)
        resolutionText = findViewById(R.id.resolutionText)
        statusOverlay = findViewById(R.id.statusOverlay)

        surfaceView.holder.addCallback(this)

        updateStatus("Waiting for surface...")
    }

    override fun onDestroy() {
        super.onDestroy()
        scope.cancel()
        statsJob?.cancel()
        trackingSender?.stop()
        decoder?.stop()
        client?.disconnect("App closing")
    }

    // -- SurfaceHolder.Callback --

    override fun surfaceCreated(holder: SurfaceHolder) {
        Log.i(TAG, "Surface created")
        surfaceReady = true
        updateStatus("Connecting to Mac...")
        startConnection()
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        Log.i(TAG, "Surface changed: ${width}x${height}")
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        Log.i(TAG, "Surface destroyed")
        surfaceReady = false
        trackingSender?.stop()
        decoder?.stop()
        client?.disconnect("Surface destroyed")
    }

    // -- Connection --

    private fun startConnection() {
        val qlnkClient = QLNKClient(this)
        client = qlnkClient

        scope.launch(Dispatchers.IO) {
            // Connect via ADB forward (localhost)
            qlnkClient.connect("127.0.0.1", QLNKClient.DEFAULT_PORT)
        }
    }

    // -- QLNKClient.Listener --

    override fun onConnected(config: QLNKProtocol.ConfigPayload) {
        Log.i(TAG, "Connected! Starting decoder: ${config.width}x${config.height}")
        updateStatus("Connected - starting decoder")
        resolutionText.text = "Resolution: ${config.width}x${config.height} @ ${config.refreshRate}Hz"

        // Start video decoder
        val videoDecoder = VideoDecoder(surfaceView.holder.surface, this)
        decoder = videoDecoder
        videoDecoder.start(config.width, config.height, config.codec)

        // Start tracking sender
        val sender = TrackingSender(this, client!!, config.refreshRate)
        trackingSender = sender
        sender.start()

        // Start stats updater
        startStatsUpdater()
    }

    override fun onVideoFrame(frameIndex: Long, isIDR: Boolean, nalData: ByteArray) {
        // Feed NAL data to the hardware decoder
        val timestampUs = SystemClock.elapsedRealtimeNanos() / 1000
        decoder?.queueNALUnit(nalData, isIDR, timestampUs)
    }

    override fun onDisconnected(reason: String) {
        Log.i(TAG, "Disconnected: $reason")
        updateStatus("Disconnected: $reason")
        statsJob?.cancel()
        trackingSender?.stop()

        // Auto-reconnect after 3 seconds
        scope.launch {
            delay(3000)
            if (surfaceReady) {
                updateStatus("Reconnecting...")
                startConnection()
            }
        }
    }

    override fun onError(message: String) {
        Log.e(TAG, "Error: $message")
        updateStatus("Error: $message")
    }

    // -- VideoDecoder.Listener --

    override fun onDecoderStarted() {
        runOnUiThread {
            updateStatus("Streaming")
            // Hide overlay after a few seconds once streaming
            statusOverlay.postDelayed({
                if (statusText.text == "Streaming") {
                    statusOverlay.alpha = 0.3f
                }
            }, 5000)
        }
    }

    override fun onDecodeError(message: String) {
        Log.e(TAG, "Decode error: $message")
        // Request IDR on decode errors
        client?.requestIDR()
    }

    override fun onFrameRendered() {
        fpsFrameCount++
    }

    // -- Stats --

    private fun startStatsUpdater() {
        lastFpsTime = SystemClock.elapsedRealtimeNanos()
        fpsFrameCount = 0

        statsJob = scope.launch {
            while (isActive) {
                delay(500)
                updateStats()
            }
        }
    }

    private fun updateStats() {
        val now = SystemClock.elapsedRealtimeNanos()
        val elapsed = (now - lastFpsTime) / 1_000_000_000.0
        if (elapsed > 0) {
            currentFps = fpsFrameCount / elapsed
            fpsFrameCount = 0
            lastFpsTime = now
        }

        fpsText.text = "FPS: ${String.format("%.0f", currentFps)}"

        val decoded = decoder?.decodedFrames ?: 0
        val dropped = decoder?.droppedFrames ?: 0
        val videoPkts = client?.videoPacketsReceived ?: 0
        val otherPkts = client?.otherPacketsReceived ?: 0
        latencyText.text = "Decoded: $decoded | Dropped: $dropped | VidPkts: $videoPkts | Other: $otherPkts"
    }

    private fun updateStatus(status: String) {
        runOnUiThread {
            statusText.text = status
        }
    }
}
