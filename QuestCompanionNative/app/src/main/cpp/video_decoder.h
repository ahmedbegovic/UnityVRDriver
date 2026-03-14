#pragma once

/// Hardware H.264/HEVC video decoder using AMediaCodec (NDK C API).
/// Decodes Annex-B NAL units to a GL_TEXTURE_EXTERNAL_OES via SurfaceTexture
/// for zero-copy rendering into OpenXR swapchain.

#include <media/NdkMediaCodec.h>
#include <media/NdkMediaFormat.h>
#include <android/surface_texture.h>
#include <android/surface_texture_jni.h>
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <jni.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <atomic>
#include <functional>
#include <mutex>
#include <thread>
#include <queue>
#include <condition_variable>
#include <vector>

class VideoDecoder {
public:
    /// Callback invoked when decoder drops frames and needs a fresh keyframe.
    using IDRRequestCallback = std::function<void()>;

    VideoDecoder();
    ~VideoDecoder();

    /// Set callback for requesting IDR frames from the encoder.
    void set_idr_request_callback(IDRRequestCallback cb) { idr_request_cb_ = std::move(cb); }

    /// Initialize the decoder. Must be called from the GL thread.
    /// vm: JavaVM pointer for JNI SurfaceTexture creation
    /// codec_type: 0=H.264, 1=HEVC
    bool init(JavaVM* vm, uint32_t width, uint32_t height, int codec_type);

    /// Stop and release all resources.
    void stop();

    /// Queue NAL data for decoding (thread-safe, called from network thread).
    /// Data must be Annex-B format (0x00 0x00 0x00 0x01 start codes).
    void queue_nal(const uint8_t* data, size_t len, bool is_idr, int64_t timestamp_us);

    /// Update the OES texture with the latest decoded frame.
    /// Must be called on the GL thread. Returns true if a new frame was rendered.
    bool update_texture();

    /// Get the GL texture name for the decoded video.
    GLuint texture() const { return oes_texture_; }

    // Stats
    uint64_t decoded_frames() const { return decoded_frames_.load(); }
    uint64_t dropped_frames() const { return dropped_frames_.load(); }

private:
    struct NALUnit {
        std::vector<uint8_t> data;
        bool is_idr;
        int64_t timestamp_us;
    };

    void input_loop();
    void output_loop();

    AMediaCodec* codec_ = nullptr;
    ASurfaceTexture* surface_texture_ = nullptr;
    ANativeWindow* native_window_ = nullptr;
    GLuint oes_texture_ = 0;

    // JNI refs for SurfaceTexture creation
    JavaVM* jvm_ = nullptr;
    jobject surface_texture_jni_ = nullptr;

    uint32_t width_ = 0;
    uint32_t height_ = 0;
    const char* mime_type_ = "video/avc";

    // NAL input queue
    std::queue<NALUnit> nal_queue_;
    std::mutex queue_mutex_;
    std::condition_variable queue_cv_;
    static constexpr size_t MAX_QUEUE_SIZE = 10;

    std::thread input_thread_;
    std::thread output_thread_;
    std::atomic<bool> running_{false};
    std::atomic<uint32_t> pending_surface_frames_{0};
    std::atomic<uint64_t> decoded_frames_{0};
    std::atomic<uint64_t> dropped_frames_{0};

    // IDR recovery
    IDRRequestCallback idr_request_cb_;
    std::atomic<bool> idr_requested_{false};
};
