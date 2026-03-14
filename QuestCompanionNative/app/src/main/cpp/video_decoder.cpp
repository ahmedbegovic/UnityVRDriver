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

    // new SurfaceTexture(texId)
    jclass stClass = env->FindClass("android/graphics/SurfaceTexture");
    jmethodID stCtor = env->GetMethodID(stClass, "<init>", "(I)V");
    jobject stLocal = env->NewObject(stClass, stCtor, (jint)oes_texture_);
    surface_texture_jni_ = env->NewGlobalRef(stLocal);
    env->DeleteLocalRef(stLocal);
    env->DeleteLocalRef(stClass);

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
        LOGW("VideoDecoder: NAL queue full, dropping frame");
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

    bool updated = false;
    for (uint32_t i = 0; i < pending; ++i) {
        int result = ASurfaceTexture_updateTexImage(surface_texture_);
        if (result != 0) {
            LOGW("VideoDecoder: updateTexImage failed: %d (pending=%u)", result, pending);
            return updated;
        }
        updated = true;
    }

    if (pending > 1 && (decoded_frames_.load() <= 10 || decoded_frames_.load() % 300 == 0)) {
        LOGI("VideoDecoder: drained %u pending surface frames", pending);
    }

    return updated;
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

        ssize_t input_index = AMediaCodec_dequeueInputBuffer(codec_, 10000); // 10ms
        if (input_index >= 0) {
            size_t buf_size = 0;
            uint8_t* buf = AMediaCodec_getInputBuffer(codec_, input_index, &buf_size);
            if (!buf) continue;

            size_t copy_size = std::min(nal.data.size(), buf_size);
            memcpy(buf, nal.data.data(), copy_size);

            uint32_t flags = 0;
            if (nal.is_idr) {
                flags |= 1; // BUFFER_FLAG_KEY_FRAME (sync frame)
            }

            AMediaCodec_queueInputBuffer(codec_, input_index, 0,
                                          copy_size, nal.timestamp_us, flags);
        } else {
            // Decoder busy — drop this NAL
            dropped_frames_.fetch_add(1);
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
            // Release to surface for display (render=true)
            AMediaCodec_releaseOutputBuffer(codec_, output_index, true);
            decoded_frames_.fetch_add(1);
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
