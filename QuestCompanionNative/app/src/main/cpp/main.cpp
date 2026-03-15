/// Quest OpenXR companion app entry point.
///
/// Receives H.264/HEVC video from the Mac via QLNK protocol,
/// decodes with hardware MediaCodec, and renders into OpenXR
/// swapchains for stereo VR display. Sends head tracking back
/// to the Mac.

#include <android_native_app_glue.h>
#include <android/log.h>
#include <thread>
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <condition_variable>
#include <sys/system_properties.h>

#include "log.h"
#include "openxr_session.h"
#include "qlnk_client.h"
#include "video_decoder.h"
#include "video_renderer.h"
#include "tracking_sender.h"

struct AppState {
    OpenXRSession xr;
    std::shared_ptr<QLNKClient> client;
    std::mutex client_mutex;
    VideoDecoder decoder;
    VideoRenderer renderer;

    JavaVM* jvm = nullptr;
    std::atomic<bool> connected{false};
    std::atomic<bool> decoder_ready{false};
    std::atomic<bool> decoder_reset_requested{false};
    std::atomic<bool> should_quit{false};

    std::mutex tracking_mutex;
    std::condition_variable tracking_cv;
    bool tracking_pose_pending = false;
    qlnk::HeadPosePayload pending_tracking_pose{};

    // Connection config received from Mac
    qlnk::ConfigPayload config{};
};

static void connect_to_mac(AppState* state) {
    LOGI("Connecting to Mac...");
    while (!state->should_quit.load()) {
        QLNKClient::Callbacks callbacks;

        callbacks.on_connected = [state](const qlnk::ConfigPayload& config) {
            LOGI("Connected to Mac: %dx%d @ %dHz", config.width, config.height,
                 config.refresh_rate);
            state->config = config;
            state->connected.store(true);
        };

        callbacks.on_video_frame = [state](uint64_t frame_index, uint64_t encoded_timestamp_ns, bool is_idr,
                                           const uint8_t* nal_data, size_t nal_len) {
            if (!state->decoder_ready.load()) return;
            // Use real encoder timestamp (nanoseconds → microseconds) when available.
            // Fall back to monotonic frame_index-based timestamps for initial frames
            // before tracking is active (MediaCodec stalls on duplicate timestamps).
            int64_t ts;
            if (encoded_timestamp_ns > 0) {
                ts = static_cast<int64_t>(encoded_timestamp_ns / 1000);
            } else {
                ts = static_cast<int64_t>(frame_index) * 13889; // ~72fps fallback
            }
            state->decoder.queue_nal(nal_data, nal_len, is_idr, ts);
        };

        callbacks.on_disconnected = [state](const char* reason) {
            LOGI("Disconnected: %s", reason);
            state->connected.store(false);
            state->decoder_ready.store(false);
            state->decoder_reset_requested.store(true);
            {
                std::lock_guard<std::mutex> lock(state->tracking_mutex);
                state->tracking_pose_pending = false;
            }
            state->tracking_cv.notify_one();
        };

        auto client = std::make_shared<QLNKClient>(std::move(callbacks));
        {
            std::lock_guard<std::mutex> lock(state->client_mutex);
            state->client = client;
        }

        // Read server host from system property (set via: adb shell setprop debug.questlink.host <ip>)
        // Falls back to 127.0.0.1 for ADB reverse port forwarding (USB) when not set.
        char host_prop[PROP_VALUE_MAX] = {};
        __system_property_get("debug.questlink.host", host_prop);
        const char* host = (host_prop[0] != '\0') ? host_prop : "127.0.0.1";
        LOGI("Connecting to %s:%d", host, qlnk::DEFAULT_PORT);

        if (!client->connect(host, qlnk::DEFAULT_PORT)) {
            {
                std::lock_guard<std::mutex> lock(state->client_mutex);
                if (state->client.get() == client.get()) {
                    state->client.reset();
                }
            }
            client->disconnect();
            LOGW("Connection failed, retrying in 3 seconds...");
            std::this_thread::sleep_for(std::chrono::seconds(3));
            continue;
        }

        while (!state->should_quit.load() && client->is_connected()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
        }

        client->disconnect();
        {
            std::lock_guard<std::mutex> lock(state->client_mutex);
            if (state->client.get() == client.get()) {
                state->client.reset();
            }
        }

        if (!state->should_quit.load()) {
            LOGI("Reconnect loop: retrying in 1 second...");
            std::this_thread::sleep_for(std::chrono::seconds(1));
        }
    }
}

static void tracking_loop(AppState* state) {
    while (!state->should_quit.load()) {
        qlnk::HeadPosePayload pose{};
        {
            std::unique_lock<std::mutex> lock(state->tracking_mutex);
            state->tracking_cv.wait_for(
                lock,
                std::chrono::milliseconds(10),
                [state] {
                    return state->should_quit.load() || state->tracking_pose_pending;
                }
            );
            if (state->should_quit.load()) {
                break;
            }
            if (!state->tracking_pose_pending) {
                continue;
            }
            pose = state->pending_tracking_pose;
            state->tracking_pose_pending = false;
        }

        std::shared_ptr<QLNKClient> client;
        {
            std::lock_guard<std::mutex> lock(state->client_mutex);
            client = state->client;
        }
        if (client && client->is_connected()) {
            client->send_head_pose(pose);
        }
    }
}

void android_main(struct android_app* app) {
    LOGI("=== Quest OpenXR Companion App Starting ===");

    AppState state;
    state.jvm = app->activity->vm;
    app->userData = &state;

    // Handle app lifecycle events
    app->onAppCmd = [](struct android_app* app, int32_t cmd) {
        auto* state = (AppState*)app->userData;
        switch (cmd) {
            case APP_CMD_DESTROY:
                LOGI("APP_CMD_DESTROY");
                state->should_quit.store(true);
                break;
            default:
                break;
        }
    };

    // --- Phase 1: Initialize OpenXR ---
    LOGI("Initializing OpenXR...");
    if (!state.xr.init(app)) {
        LOGE("Failed to initialize OpenXR");
        return;
    }

    // --- Phase 2: Initialize GL renderer ---
    if (!state.renderer.init()) {
        LOGE("Failed to initialize video renderer");
        return;
    }

    // --- Phase 3: Connect to Mac (in background thread for initial retry) ---
    std::thread connect_thread(connect_to_mac, &state);
    std::thread tracking_thread(tracking_loop, &state);

    // --- Phase 4: Main loop ---
    LOGI("Entering main loop...");

    while (!state.should_quit.load()) {
        // Process Android events
        int events;
        struct android_poll_source* source;
        while (ALooper_pollAll(0, nullptr, &events, (void**)&source) >= 0) {
            if (source) source->process(app, source);
        }
        if (app->destroyRequested) {
            state.should_quit.store(true);
            break;
        }

        // Poll OpenXR events
        if (!state.xr.poll_events()) {
            state.should_quit.store(true);
            break;
        }

        if (!state.xr.is_session_running()) {
            // Session not running yet, wait a bit
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
            continue;
        }

        if (state.decoder_reset_requested.exchange(false)) {
            state.decoder.stop();
        }

        // Initialize decoder once connected and we have config
        if (state.connected.load() && !state.decoder_ready.load()) {
            LOGI("Initializing decoder: %dx%d, codec=%d",
                 state.config.width, state.config.height, state.config.codec);

            // Wire IDR request callback so decoder drops trigger keyframe recovery
            state.decoder.set_idr_request_callback([&state]() {
                std::shared_ptr<QLNKClient> client;
                {
                    std::lock_guard<std::mutex> lock(state.client_mutex);
                    client = state.client;
                }
                if (client && client->is_connected()) {
                    client->request_idr();
                }
            });

            if (state.decoder.init(state.jvm, state.config.width, state.config.height,
                                    state.config.codec)) {
                state.decoder_ready.store(true);
                LOGI("Decoder initialized");
            } else {
                LOGE("Failed to initialize decoder");
            }
        }

        // Wait for frame timing from OpenXR
        if (!state.xr.wait_frame()) continue;
        if (!state.xr.begin_frame()) continue;

        if (state.xr.should_render()) {
            // Update decoded video texture (makes latest frame available on OES texture)
            if (state.decoder_ready.load()) {
                if (state.decoder.update_texture()) {
                    // Send credit-based ack to Mac: we rendered a frame, allow 2 in-flight
                    std::shared_ptr<QLNKClient> ack_client;
                    {
                        std::lock_guard<std::mutex> lock(state.client_mutex);
                        ack_client = state.client;
                    }
                    if (ack_client && ack_client->is_connected()) {
                        ack_client->send_frame_ack(state.decoder.decoded_frames(), 3);
                    }
                }
            }

            // Get head pose
            XrView views[2] = {{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
            if (state.xr.locate_views(views)) {
                qlnk::HeadPosePayload pose = tracking::build_pose(
                    views,
                    state.xr.predicted_display_time()
                );
                {
                    std::lock_guard<std::mutex> lock(state.tracking_mutex);
                    state.pending_tracking_pose = pose;
                    state.tracking_pose_pending = true;
                }
                state.tracking_cv.notify_one();
            }

            // Render each eye
            for (int eye = 0; eye < 2; eye++) {
                int img_idx = state.xr.acquire_swapchain(eye);
                if (img_idx < 0) continue;

                state.xr.wait_swapchain(eye);

                auto& sc = state.xr.swapchain(eye);
                GLuint fbo = sc.framebuffers[img_idx];

                if (state.decoder_ready.load() && state.decoder.texture() != 0) {
                    // Render decoded video frame (SBS, selecting correct eye half)
                    state.renderer.render_eye(eye, state.decoder.texture(),
                                               fbo, sc.width, sc.height);
                } else {
                    // No video yet — render a dark blue "waiting" screen
                    state.renderer.render_solid(0.0f, 0.0f, 0.15f,
                                                fbo, sc.width, sc.height);
                }

                state.xr.release_swapchain(eye);
            }
        }

        // Submit frame
        state.xr.end_frame();
    }

    // --- Cleanup ---
    LOGI("Shutting down...");

    state.should_quit.store(true);
    state.tracking_cv.notify_one();

    std::shared_ptr<QLNKClient> client;
    {
        std::lock_guard<std::mutex> lock(state.client_mutex);
        client = state.client;
        state.client.reset();
    }
    if (client) {
        client->disconnect();
    }

    if (connect_thread.joinable()) {
        connect_thread.join();
    }
    if (tracking_thread.joinable()) {
        tracking_thread.join();
    }

    state.decoder.stop();
    state.renderer.destroy();
    state.xr.shutdown();

    LOGI("=== Quest OpenXR Companion App Exited ===");
}
