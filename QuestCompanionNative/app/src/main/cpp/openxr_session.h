#pragma once

/// OpenXR session management for Quest.
/// Handles the full XR lifecycle: instance, system, session, swapchains,
/// spaces, and the frame loop.

// Platform headers must be included BEFORE openxr_platform.h
#include <jni.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <android/native_activity.h>

#include <openxr/openxr.h>

// OpenXR platform-specific includes for Android + OpenGL ES
#define XR_USE_PLATFORM_ANDROID
#define XR_USE_GRAPHICS_API_OPENGL_ES
#include <openxr/openxr_platform.h>

#include <vector>

struct SwapchainInfo {
    XrSwapchain handle = XR_NULL_HANDLE;
    int32_t width = 0;
    int32_t height = 0;
    std::vector<XrSwapchainImageOpenGLESKHR> images;
    std::vector<GLuint> framebuffers;
    std::vector<GLuint> depth_buffers;
};

class OpenXRSession {
public:
    OpenXRSession();
    ~OpenXRSession();

    /// Initialize everything: instance, system, EGL, session, swapchains, spaces.
    bool init(struct android_app* app);

    /// Cleanup all resources.
    void shutdown();

    // -- Per-frame methods --

    /// Poll and handle OpenXR events. Returns false if app should exit.
    bool poll_events();

    /// Call xrWaitFrame. Returns false on error.
    bool wait_frame();

    /// Call xrBeginFrame. Returns false on error.
    bool begin_frame();

    /// Call xrEndFrame with projection layers using the current swapchains.
    /// Must be called after rendering to both eye swapchains.
    bool end_frame();

    /// Acquire a swapchain image for the given eye. Returns the image index.
    /// Returns -1 on error.
    int acquire_swapchain(int eye);

    /// Wait for a swapchain image to be ready.
    bool wait_swapchain(int eye);

    /// Release the swapchain image for the given eye.
    bool release_swapchain(int eye);

    // -- Getters --

    bool is_session_running() const { return session_running_; }
    bool should_render() const { return should_render_; }
    XrTime predicted_display_time() const { return frame_state_.predictedDisplayTime; }

    /// Get per-eye swapchain info.
    SwapchainInfo& swapchain(int eye) { return swapchains_[eye]; }

    int32_t eye_width() const;
    int32_t eye_height() const;

    /// Locate the head pose. Fills out_views with left and right eye views.
    /// Returns true on success.
    bool locate_views(XrView out_views[2]);

private:
    bool create_instance(struct android_app* app);
    bool get_system();
    bool init_egl();
    void destroy_egl();
    bool create_session();
    bool create_swapchains();
    bool create_spaces();
    bool create_framebuffers(SwapchainInfo& sc);
    void handle_session_state_change(XrSessionState new_state);

    XrInstance instance_ = XR_NULL_HANDLE;
    XrSystemId system_id_ = XR_NULL_SYSTEM_ID;
    XrSession session_ = XR_NULL_HANDLE;
    XrSpace local_space_ = XR_NULL_HANDLE;
    XrSpace view_space_ = XR_NULL_HANDLE;

    // View configuration
    std::vector<XrViewConfigurationView> view_config_views_;

    // Two swapchains (one per eye)
    SwapchainInfo swapchains_[2];
    uint32_t acquired_indices_[2] = {0, 0};

    // EGL context
    EGLDisplay egl_display_ = EGL_NO_DISPLAY;
    EGLContext egl_context_ = EGL_NO_CONTEXT;
    EGLSurface egl_surface_ = EGL_NO_SURFACE;
    EGLConfig egl_config_ = nullptr;

    // Frame state
    XrFrameState frame_state_ = {XR_TYPE_FRAME_STATE};
    bool session_running_ = false;
    bool should_render_ = false;
    XrSessionState session_state_ = XR_SESSION_STATE_UNKNOWN;
    bool exit_requested_ = false;

    // Views for this frame
    XrView views_[2];

    // Composition layer data (reused each frame)
    XrCompositionLayerProjectionView projection_views_[2];
};
