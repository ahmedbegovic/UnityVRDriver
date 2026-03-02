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

#include "log.h"
#include "openxr_session.h"
#include "qlnk_client.h"
#include "video_decoder.h"
#include "video_renderer.h"
#include "tracking_sender.h"

struct AppState {
    OpenXRSession xr;
    QLNKClient* client = nullptr;
    VideoDecoder decoder;
    VideoRenderer renderer;

    JavaVM* jvm = nullptr;
    std::atomic<bool> connected{false};
    std::atomic<bool> decoder_ready{false};
    std::atomic<bool> should_quit{false};

    // Connection config received from Mac
    qlnk::ConfigPayload config{};
};

static void connect_to_mac(AppState* state) {
    LOGI("Connecting to Mac...");

    QLNKClient::Callbacks callbacks;

    callbacks.on_connected = [state](const qlnk::ConfigPayload& config) {
        LOGI("Connected to Mac: %dx%d @ %dHz", config.width, config.height,
             config.refresh_rate);
        state->config = config;
        state->connected.store(true);
    };

    callbacks.on_video_frame = [state](uint64_t frame_index, bool is_idr,
                                       const uint8_t* nal_data, size_t nal_len) {
        if (!state->decoder_ready.load()) return;
        int64_t ts = static_cast<int64_t>(frame_index);
        state->decoder.queue_nal(nal_data, nal_len, is_idr, ts);
    };

    callbacks.on_disconnected = [state](const char* reason) {
        LOGI("Disconnected: %s", reason);
        state->connected.store(false);
        state->decoder_ready.store(false);
    };

    state->client = new QLNKClient(std::move(callbacks));

    // Retry connection loop
    while (!state->should_quit.load()) {
        if (state->client->connect("127.0.0.1", qlnk::DEFAULT_PORT)) {
            break;
        }
        LOGW("Connection failed, retrying in 3 seconds...");
        std::this_thread::sleep_for(std::chrono::seconds(3));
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

        // Initialize decoder once connected and we have config
        if (state.connected.load() && !state.decoder_ready.load()) {
            LOGI("Initializing decoder: %dx%d, codec=%d",
                 state.config.width, state.config.height, state.config.codec);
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
                state.decoder.update_texture();
            }

            // Get head pose
            XrView views[2] = {{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
            if (state.xr.locate_views(views)) {
                // Send head pose to Mac
                if (state.client && state.client->is_connected()) {
                    tracking::send_pose(*state.client, views,
                                        state.xr.predicted_display_time());
                }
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

    if (state.client) {
        state.client->disconnect();
    }

    if (connect_thread.joinable()) {
        connect_thread.join();
    }

    state.decoder.stop();
    state.renderer.destroy();
    state.xr.shutdown();

    delete state.client;

    LOGI("=== Quest OpenXR Companion App Exited ===");
}
