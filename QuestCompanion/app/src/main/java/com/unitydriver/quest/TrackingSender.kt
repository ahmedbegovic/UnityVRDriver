package com.unitydriver.quest

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.*
import kotlin.math.sqrt

/**
 * Reads Quest head pose from Android sensors and sends it to the Mac
 * at the configured refresh rate via QLNK protocol.
 *
 * For Phase 2 (flat display), this uses the rotation vector sensor.
 * Phase 3 will replace this with OpenXR xrLocateSpace() for full 6DoF.
 */
class TrackingSender(
    private val context: Context,
    private val client: QLNKClient,
    private val refreshRate: Int = 72
) : SensorEventListener {

    companion object {
        private const val TAG = "TrackingSender"
    }

    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private var sendJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())

    // Current orientation from sensor
    @Volatile private var quatX = 0f
    @Volatile private var quatY = 0f
    @Volatile private var quatZ = 0f
    @Volatile private var quatW = 1f

    // Simulated position (Phase 2: stationary, Phase 3: from OpenXR)
    @Volatile private var posX = 0f
    @Volatile private var posY = 1.6f  // ~eye height
    @Volatile private var posZ = 0f

    fun start() {
        Log.i(TAG, "Starting tracking sender at ${refreshRate}Hz")

        // Register rotation vector sensor
        val rotationSensor = sensorManager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
        if (rotationSensor != null) {
            // SENSOR_DELAY_GAME ≈ 20ms, good enough for now
            sensorManager.registerListener(this, rotationSensor, SensorManager.SENSOR_DELAY_GAME)
        } else {
            Log.w(TAG, "No rotation vector sensor available")
        }

        // Start periodic send loop
        val intervalMs = 1000L / refreshRate
        sendJob = scope.launch {
            while (isActive) {
                sendCurrentPose()
                delay(intervalMs)
            }
        }
    }

    fun stop() {
        sendJob?.cancel()
        sensorManager.unregisterListener(this)
        Log.i(TAG, "Tracking sender stopped")
    }

    private fun sendCurrentPose() {
        val timestamp = SystemClock.elapsedRealtimeNanos()
        client.sendHeadPose(
            timestamp = timestamp,
            posX = posX, posY = posY, posZ = posZ,
            oriX = quatX, oriY = quatY, oriZ = quatZ, oriW = quatW,
            confidence = 1.0f
        )
    }

    // -- SensorEventListener --

    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type == Sensor.TYPE_ROTATION_VECTOR) {
            // Rotation vector gives quaternion values
            val q = FloatArray(4)
            SensorManager.getQuaternionFromVector(q, event.values)
            // Android quaternion: [w, x, y, z]
            quatW = q[0]
            quatX = q[1]
            quatY = q[2]
            quatZ = q[3]

            // Normalize
            val len = sqrt(quatX * quatX + quatY * quatY + quatZ * quatZ + quatW * quatW)
            if (len > 0.001f) {
                quatX /= len; quatY /= len; quatZ /= len; quatW /= len
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        // Not used
    }
}
