#include "video_decoder.h"
#include "log.h"
#include <cstring>
#include <chrono>

VideoDecoder::VideoDecoder() {}

VideoDecoder::~VideoDecoder() {
    stop();
}

bool VideoDecoder::init(JavaVM* vm, uint32_t width, uint32_t height, int codec_type) {
    width_ = width;
    height_ = height;
    jvm_ = vm;
    mime_type_ = (codec_type == 1) ? "video/hevc" : "video/avc";

    LOGI("VideoDecoder: init %dx%d, codec=%s", width, height, mime_type_);

    // Create GL OES texture for decoded video output
    glGenTextures(1, &oes_texture_);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, oes_texture_);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);

    // Create SurfaceTexture via JNI (no pure NDK API to create one from a texture ID)
    JNIEnv* env = nullptr;
    bool attached = false;
    if (jvm_->GetEnv((void**)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
        jvm_->AttachCurrentThread(&env, nullptr);
        attached = true;
    }

    if (!env) {
        LOGE("VideoDecoder: failed to get JNIEnv");
        return false;
    }

    // new SurfaceTexture(texId) — use single-arg constructor for
    // maximum compatibility with Quest's Android fork.
    jclass stClass = env->FindClass("android/graphics/SurfaceTexture");
    jmethodID stCtor = env->GetMethodID(stClass, "<init>", "(I)V");
    jobject stLocal = env->NewObject(stClass, stCtor, (jint)oes_texture_);
    surface_texture_jni_ = env->NewGlobalRef(stLocal);
    env->DeleteLocalRef(stLocal);
    env->DeleteLocalRef(stClass);
    LOGI("VideoDecoder: SurfaceTexture created");

    // Wrap JNI SurfaceTexture with NDK ASurfaceTexture
    surface_texture_ = ASurfaceTexture_fromSurfaceTexture(env, surface_texture_jni_);
    if (!surface_texture_) {
        LOGE("VideoDecoder: failed to create ASurfaceTexture from JNI");
        if (attached) jvm_->DetachCurrentThread();
        return false;
    }

    // Get the ANativeWindow for the SurfaceTexture
    native_window_ = ASurfaceTexture_acquireANativeWindow(surface_texture_);
    if (!native_window_) {
        LOGE("VideoDecoder: failed to acquire ANativeWindow");
        ASurfaceTexture_release(surface_texture_);
        surface_texture_ = nullptr;
        if (attached) jvm_->DetachCurrentThread();
        return false;
    }

    if (attached) jvm_->DetachCurrentThread();

    // Create and configure the media decoder
    codec_ = AMediaCodec_createDecoderByType(mime_type_);
    if (!codec_) {
        LOGE("VideoDecoder: failed to create decoder for %s", mime_type_);
        return false;
    }

    AMediaFormat* format = AMediaFormat_new();
    AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, mime_type_);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
    // "low-latency" key — use string literal to avoid API 30 symbol requirement
    AMediaFormat_setInt32(format, "low-latency", 1);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_PRIORITY, 0); // Realtime
    // Request larger input buffers so IDR frames are less likely to be rejected.
    // Default codec buffers can be too small for high-bitrate keyframes.
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 1024 * 1024); // 1 MB

    media_status_t status = AMediaCodec_configure(codec_, format, native_window_,
                                                   nullptr, 0);
    AMediaFormat_delete(format);

    if (status != AMEDIA_OK) {
        LOGE("VideoDecoder: configure failed: %d", status);
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
        return false;
    }

    status = AMediaCodec_start(codec_);
    if (status != AMEDIA_OK) {
        LOGE("VideoDecoder: start failed: %d", status);
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
        return false;
    }

    running_.store(true);

    // Start input thread (feeds NAL units to decoder)
    input_thread_ = std::thread(&VideoDecoder::input_loop, this);

    // Start output thread (releases decoded frames to surface)
    output_thread_ = std::thread(&VideoDecoder::output_loop, this);

    LOGI("VideoDecoder: started");
    return true;
}

void VideoDecoder::stop() {
    if (!running_.exchange(false)) return;

    LOGI("VideoDecoder: stopping...");

    // Unblock the input thread
    {
        std::lock_guard<std::mutex> lock(queue_mutex_);
        // Clear queue and push sentinel
        while (!nal_queue_.empty()) nal_queue_.pop();
        nal_queue_.push(NALUnit{{}, false, -1});
        queue_cv_.notify_all();
    }

    if (input_thread_.joinable()) input_thread_.join();
    if (output_thread_.joinable()) output_thread_.join();

    if (codec_) {
        AMediaCodec_stop(codec_);
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
    }

    if (native_window_) {
        ANativeWindow_release(native_window_);
        native_window_ = nullptr;
    }

    if (surface_texture_) {
        ASurfaceTexture_release(surface_texture_);
        surface_texture_ = nullptr;
    }

    // Clean up JNI global ref
    if (surface_texture_jni_ && jvm_) {
        JNIEnv* env = nullptr;
        bool attached = false;
        if (jvm_->GetEnv((void**)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
            jvm_->AttachCurrentThread(&env, nullptr);
            attached = true;
        }
        if (env) {
            env->DeleteGlobalRef(surface_texture_jni_);
            if (attached) jvm_->DetachCurrentThread();
        }
        surface_texture_jni_ = nullptr;
    }

    if (oes_texture_) {
        glDeleteTextures(1, &oes_texture_);
        oes_texture_ = 0;
    }

    LOGI("VideoDecoder: stopped (decoded=%llu, dropped=%llu)",
         (unsigned long long)decoded_frames_.load(),
         (unsigned long long)dropped_frames_.load());
}

void VideoDecoder::queue_nal(const uint8_t* data, size_t len,
                             bool is_idr, int64_t timestamp_us) {
    if (!running_.load()) return;

    std::lock_guard<std::mutex> lock(queue_mutex_);
    if (nal_queue_.size() >= MAX_QUEUE_SIZE) {
        dropped_frames_.fetch_add(1);
        // Don't request IDR here — when the queue is full it means the decoder
        // is behind, and a large IDR frame will only make things worse.
        // Just drop and let the decoder catch up.
        return;
    }

    nal_queue_.push(NALUnit{
        std::vector<uint8_t>(data, data + len),
        is_idr,
        timestamp_us
    });
    queue_cv_.notify_one();
}

bool VideoDecoder::update_texture() {
    if (!surface_texture_) {
        return false;
    }

    uint32_t pending = pending_surface_frames_.exchange(0);
    if (pending == 0) {
        return false;
    }

    // A single updateTexImage() call jumps to the most recent frame,
    // skipping any intermediate frames. Calling it in a loop wastes
    // frame budget and can amplify stalls when the client is behind.
    int result = ASurfaceTexture_updateTexImage(surface_texture_);
    if (result != 0) {
        LOGW("VideoDecoder: updateTexImage failed: %d (pending=%u)", result, pending);
        return false;
    }

    if (pending > 1 && (decoded_frames_.load() <= 10 || decoded_frames_.load() % 300 == 0)) {
        LOGI("VideoDecoder: skipped %u stale surface frames", pending - 1);
    }

    return true;
}

void VideoDecoder::input_loop() {
    LOGD("VideoDecoder: input loop started");

    while (running_.load()) {
        NALUnit nal;
        {
            std::unique_lock<std::mutex> lock(queue_mutex_);
            queue_cv_.wait_for(lock, std::chrono::milliseconds(100),
                               [this] { return !nal_queue_.empty(); });
            if (nal_queue_.empty()) continue;
            nal = std::move(nal_queue_.front());
            nal_queue_.pop();
        }

        // Sentinel to stop
        if (nal.timestamp_us < 0) break;

        // Wait for an input buffer with generous timeout.
        // Don't drop frames just because the decoder is transiently busy —
        // that creates a vicious cycle of IDR requests and queue overflow.
        ssize_t input_index = -1;
        for (int attempt = 0; attempt < 10 && running_.load(); ++attempt) {
            input_index = AMediaCodec_dequeueInputBuffer(codec_, 50000); // 50ms
            if (input_index >= 0) break;
        }

        if (input_index < 0) {
            // Decoder truly stuck after 500ms of retries — drop and request IDR
            dropped_frames_.fetch_add(1);
            if (!idr_requested_.exchange(true)) {
                if (idr_request_cb_) {
                    idr_request_cb_();
                    LOGI("VideoDecoder: requested IDR after 500ms decoder stall");
                }
            }
            continue;
        }

        {
            size_t buf_size = 0;
            uint8_t* buf = AMediaCodec_getInputBuffer(codec_, input_index, &buf_size);
            if (!buf) continue;

            // Reject oversized access units — truncated NALs corrupt the
            // decoder state and can freeze MediaCodec on large IDR frames.
            if (nal.data.size() > buf_size) {
                LOGW("VideoDecoder: NAL too large (%zu > %zu), rejecting",
                     nal.data.size(), buf_size);
                dropped_frames_.fetch_add(1);
                AMediaCodec_queueInputBuffer(codec_, input_index, 0, 0,
                                              nal.timestamp_us, 0);
                if (!idr_requested_.exchange(true)) {
                    if (idr_request_cb_) {
                        idr_request_cb_();
                        LOGI("VideoDecoder: requested IDR after oversized NAL");
                    }
                }
                continue;
            }

            memcpy(buf, nal.data.data(), nal.data.size());

            uint32_t flags = 0;
            if (nal.is_idr) {
                flags |= 1; // BUFFER_FLAG_KEY_FRAME (sync frame)
                idr_requested_.store(false);
            }

            AMediaCodec_queueInputBuffer(codec_, input_index, 0,
                                          nal.data.size(), nal.timestamp_us, flags);
        }
    }

    LOGD("VideoDecoder: input loop ended");
}

void VideoDecoder::output_loop() {
    LOGD("VideoDecoder: output loop started");

    AMediaCodecBufferInfo info;

    while (running_.load()) {
        ssize_t output_index = AMediaCodec_dequeueOutputBuffer(codec_, &info, 10000);

        if (output_index >= 0) {
            // Wait until the render thread has consumed the previous frame
            // via updateTexImage() before pushing a new one. Without this,
            // the SurfaceTexture BufferQueue fills up (~4 slots) and
            // releaseOutputBuffer blocks, which stalls the entire decoder.
            while (pending_surface_frames_.load() >= 2 && running_.load()) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }

            if (!running_.load()) break;

            AMediaCodec_releaseOutputBuffer(codec_, output_index, true);
            uint64_t count = decoded_frames_.fetch_add(1) + 1;
            pending_surface_frames_.fetch_add(1);
        } else if (output_index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
            AMediaFormat* new_format = AMediaCodec_getOutputFormat(codec_);
            if (new_format) {
                LOGI("VideoDecoder: output format changed");
                AMediaFormat_delete(new_format);
            }
        }
        // AMEDIACODEC_INFO_TRY_AGAIN_LATER — just loop
    }

    LOGD("VideoDecoder: output loop ended");
}
