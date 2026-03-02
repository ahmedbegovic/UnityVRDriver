#include "openxr_session.h"
#include "log.h"
#include <android_native_app_glue.h>
#include <cstring>
#include <string>

// Helper macro for XR error checking
#define XR_CHECK(call) do { \
    XrResult _result = (call); \
    if (XR_FAILED(_result)) { \
        LOGE("OpenXR error at %s:%d: %s returned %d", __FILE__, __LINE__, #call, _result); \
        return false; \
    } \
} while(0)

OpenXRSession::OpenXRSession() {
    memset(views_, 0, sizeof(views_));
    views_[0].type = XR_TYPE_VIEW;
    views_[1].type = XR_TYPE_VIEW;
    memset(projection_views_, 0, sizeof(projection_views_));
    projection_views_[0].type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW;
    projection_views_[1].type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW;
}

OpenXRSession::~OpenXRSession() {
    shutdown();
}

bool OpenXRSession::init(struct android_app* app) {
    if (!create_instance(app)) return false;
    if (!get_system()) return false;
    if (!init_egl()) return false;
    if (!create_session()) return false;
    if (!create_swapchains()) return false;
    if (!create_spaces()) return false;

    LOGI("OpenXR: fully initialized, eye resolution: %dx%d",
         eye_width(), eye_height());
    return true;
}

void OpenXRSession::shutdown() {
    for (int eye = 0; eye < 2; eye++) {
        auto& sc = swapchains_[eye];
        for (auto fb : sc.framebuffers) {
            if (fb) glDeleteFramebuffers(1, &fb);
        }
        for (auto db : sc.depth_buffers) {
            if (db) glDeleteRenderbuffers(1, &db);
        }
        if (sc.handle != XR_NULL_HANDLE) {
            xrDestroySwapchain(sc.handle);
        }
        sc = {};
    }

    if (view_space_ != XR_NULL_HANDLE) { xrDestroySpace(view_space_); view_space_ = XR_NULL_HANDLE; }
    if (local_space_ != XR_NULL_HANDLE) { xrDestroySpace(local_space_); local_space_ = XR_NULL_HANDLE; }
    if (session_ != XR_NULL_HANDLE) { xrDestroySession(session_); session_ = XR_NULL_HANDLE; }
    if (instance_ != XR_NULL_HANDLE) { xrDestroyInstance(instance_); instance_ = XR_NULL_HANDLE; }

    destroy_egl();
}

bool OpenXRSession::create_instance(struct android_app* app) {
    // Initialize the OpenXR loader for Android
    PFN_xrInitializeLoaderKHR xrInitializeLoaderKHR = nullptr;
    xrGetInstanceProcAddr(XR_NULL_HANDLE, "xrInitializeLoaderKHR",
                          (PFN_xrVoidFunction*)&xrInitializeLoaderKHR);

    if (xrInitializeLoaderKHR) {
        XrLoaderInitInfoAndroidKHR loaderInfo = {XR_TYPE_LOADER_INIT_INFO_ANDROID_KHR};
        loaderInfo.applicationVM = app->activity->vm;
        loaderInfo.applicationContext = app->activity->clazz;
        XR_CHECK(xrInitializeLoaderKHR((XrLoaderInitInfoBaseHeaderKHR*)&loaderInfo));
        LOGI("OpenXR: loader initialized");
    }

    // Required extensions
    const char* extensions[] = {
        XR_KHR_OPENGL_ES_ENABLE_EXTENSION_NAME,
        XR_KHR_ANDROID_CREATE_INSTANCE_EXTENSION_NAME,
    };

    XrInstanceCreateInfoAndroidKHR androidInfo = {XR_TYPE_INSTANCE_CREATE_INFO_ANDROID_KHR};
    androidInfo.applicationVM = app->activity->vm;
    androidInfo.applicationActivity = app->activity->clazz;

    XrInstanceCreateInfo createInfo = {XR_TYPE_INSTANCE_CREATE_INFO};
    createInfo.next = &androidInfo;
    strncpy(createInfo.applicationInfo.applicationName, "UnityVR Receiver",
            XR_MAX_APPLICATION_NAME_SIZE);
    createInfo.applicationInfo.applicationVersion = 1;
    strncpy(createInfo.applicationInfo.engineName, "UnityVRDriver",
            XR_MAX_ENGINE_NAME_SIZE);
    createInfo.applicationInfo.engineVersion = 1;
    createInfo.applicationInfo.apiVersion = XR_CURRENT_API_VERSION;
    createInfo.enabledExtensionCount = sizeof(extensions) / sizeof(extensions[0]);
    createInfo.enabledExtensionNames = extensions;

    XR_CHECK(xrCreateInstance(&createInfo, &instance_));

    XrInstanceProperties props = {XR_TYPE_INSTANCE_PROPERTIES};
    xrGetInstanceProperties(instance_, &props);
    LOGI("OpenXR: instance created, runtime=%s", props.runtimeName);

    return true;
}

bool OpenXRSession::get_system() {
    XrSystemGetInfo systemInfo = {XR_TYPE_SYSTEM_GET_INFO};
    systemInfo.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
    XR_CHECK(xrGetSystem(instance_, &systemInfo, &system_id_));

    // Get view configuration
    uint32_t view_count = 0;
    XR_CHECK(xrEnumerateViewConfigurationViews(instance_, system_id_,
                                                XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                                                0, &view_count, nullptr));

    view_config_views_.resize(view_count, {XR_TYPE_VIEW_CONFIGURATION_VIEW});
    XR_CHECK(xrEnumerateViewConfigurationViews(instance_, system_id_,
                                                XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                                                view_count, &view_count,
                                                view_config_views_.data()));

    LOGI("OpenXR: system acquired, %d views", view_count);
    for (uint32_t i = 0; i < view_count; i++) {
        LOGI("  View %d: recommended %dx%d, max %dx%d", i,
             view_config_views_[i].recommendedImageRectWidth,
             view_config_views_[i].recommendedImageRectHeight,
             view_config_views_[i].maxImageRectWidth,
             view_config_views_[i].maxImageRectHeight);
    }

    return true;
}

bool OpenXRSession::init_egl() {
    egl_display_ = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (egl_display_ == EGL_NO_DISPLAY) {
        LOGE("OpenXR: eglGetDisplay failed");
        return false;
    }

    EGLint major, minor;
    if (!eglInitialize(egl_display_, &major, &minor)) {
        LOGE("OpenXR: eglInitialize failed");
        return false;
    }

    EGLint config_attribs[] = {
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_DEPTH_SIZE, 0,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_NONE
    };

    EGLint num_configs = 0;
    eglChooseConfig(egl_display_, config_attribs, &egl_config_, 1, &num_configs);
    if (num_configs == 0) {
        LOGE("OpenXR: no EGL config found");
        return false;
    }

    EGLint context_attribs[] = {
        EGL_CONTEXT_MAJOR_VERSION, 3,
        EGL_CONTEXT_MINOR_VERSION, 0,
        EGL_NONE
    };

    egl_context_ = eglCreateContext(egl_display_, egl_config_, EGL_NO_CONTEXT,
                                     context_attribs);
    if (egl_context_ == EGL_NO_CONTEXT) {
        LOGE("OpenXR: eglCreateContext failed");
        return false;
    }

    // Create a tiny pbuffer surface (required for making context current)
    EGLint surface_attribs[] = {
        EGL_WIDTH, 16,
        EGL_HEIGHT, 16,
        EGL_NONE
    };
    egl_surface_ = eglCreatePbufferSurface(egl_display_, egl_config_, surface_attribs);

    if (!eglMakeCurrent(egl_display_, egl_surface_, egl_surface_, egl_context_)) {
        LOGE("OpenXR: eglMakeCurrent failed");
        return false;
    }

    LOGI("OpenXR: EGL initialized (version %d.%d)", major, minor);
    return true;
}

void OpenXRSession::destroy_egl() {
    if (egl_display_ != EGL_NO_DISPLAY) {
        eglMakeCurrent(egl_display_, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (egl_context_ != EGL_NO_CONTEXT) eglDestroyContext(egl_display_, egl_context_);
        if (egl_surface_ != EGL_NO_SURFACE) eglDestroySurface(egl_display_, egl_surface_);
        eglTerminate(egl_display_);
        egl_display_ = EGL_NO_DISPLAY;
        egl_context_ = EGL_NO_CONTEXT;
        egl_surface_ = EGL_NO_SURFACE;
    }
}

bool OpenXRSession::create_session() {
    // Must call xrGetOpenGLESGraphicsRequirementsKHR before xrCreateSession
    PFN_xrGetOpenGLESGraphicsRequirementsKHR xrGetOpenGLESGraphicsRequirementsKHR = nullptr;
    xrGetInstanceProcAddr(instance_, "xrGetOpenGLESGraphicsRequirementsKHR",
                          (PFN_xrVoidFunction*)&xrGetOpenGLESGraphicsRequirementsKHR);
    if (xrGetOpenGLESGraphicsRequirementsKHR) {
        XrGraphicsRequirementsOpenGLESKHR gfxReqs = {XR_TYPE_GRAPHICS_REQUIREMENTS_OPENGL_ES_KHR};
        XR_CHECK(xrGetOpenGLESGraphicsRequirementsKHR(instance_, system_id_, &gfxReqs));
        LOGI("OpenXR: graphics requirements - min GLES %d.%d, max %d.%d",
             XR_VERSION_MAJOR(gfxReqs.minApiVersionSupported),
             XR_VERSION_MINOR(gfxReqs.minApiVersionSupported),
             XR_VERSION_MAJOR(gfxReqs.maxApiVersionSupported),
             XR_VERSION_MINOR(gfxReqs.maxApiVersionSupported));
    }

    XrGraphicsBindingOpenGLESAndroidKHR gfxBinding = {
        XR_TYPE_GRAPHICS_BINDING_OPENGL_ES_ANDROID_KHR
    };
    gfxBinding.display = egl_display_;
    gfxBinding.config = egl_config_;
    gfxBinding.context = egl_context_;

    XrSessionCreateInfo sessionInfo = {XR_TYPE_SESSION_CREATE_INFO};
    sessionInfo.next = &gfxBinding;
    sessionInfo.systemId = system_id_;

    XR_CHECK(xrCreateSession(instance_, &sessionInfo, &session_));
    LOGI("OpenXR: session created");
    return true;
}

bool OpenXRSession::create_swapchains() {
    if (view_config_views_.size() < 2) {
        LOGE("OpenXR: need at least 2 views for stereo");
        return false;
    }

    // Get supported swapchain formats
    uint32_t format_count = 0;
    xrEnumerateSwapchainFormats(session_, 0, &format_count, nullptr);
    std::vector<int64_t> formats(format_count);
    xrEnumerateSwapchainFormats(session_, format_count, &format_count, formats.data());

    // Prefer GL_SRGB8_ALPHA8 (0x8C43), fall back to GL_RGBA8 (0x8058)
    int64_t chosen_format = formats[0];
    for (auto fmt : formats) {
        if (fmt == GL_SRGB8_ALPHA8) { chosen_format = fmt; break; }
        if (fmt == GL_RGBA8) { chosen_format = fmt; }
    }
    LOGI("OpenXR: chosen swapchain format: 0x%llX", (long long)chosen_format);

    for (int eye = 0; eye < 2; eye++) {
        auto& vcv = view_config_views_[eye];
        auto& sc = swapchains_[eye];

        XrSwapchainCreateInfo swapchainInfo = {XR_TYPE_SWAPCHAIN_CREATE_INFO};
        swapchainInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                                   XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
        swapchainInfo.format = chosen_format;
        swapchainInfo.sampleCount = vcv.recommendedSwapchainSampleCount;
        swapchainInfo.width = vcv.recommendedImageRectWidth;
        swapchainInfo.height = vcv.recommendedImageRectHeight;
        swapchainInfo.faceCount = 1;
        swapchainInfo.arraySize = 1;
        swapchainInfo.mipCount = 1;

        XR_CHECK(xrCreateSwapchain(session_, &swapchainInfo, &sc.handle));
        sc.width = vcv.recommendedImageRectWidth;
        sc.height = vcv.recommendedImageRectHeight;

        // Enumerate swapchain images
        uint32_t image_count = 0;
        xrEnumerateSwapchainImages(sc.handle, 0, &image_count, nullptr);
        sc.images.resize(image_count, {XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR});
        xrEnumerateSwapchainImages(sc.handle, image_count, &image_count,
                                   (XrSwapchainImageBaseHeader*)sc.images.data());

        LOGI("OpenXR: eye %d swapchain: %dx%d, %d images", eye,
             sc.width, sc.height, image_count);

        // Create framebuffers for each swapchain image
        if (!create_framebuffers(sc)) return false;
    }

    return true;
}

bool OpenXRSession::create_framebuffers(SwapchainInfo& sc) {
    sc.framebuffers.resize(sc.images.size());
    sc.depth_buffers.resize(sc.images.size());

    for (size_t i = 0; i < sc.images.size(); i++) {
        // Create depth renderbuffer
        glGenRenderbuffers(1, &sc.depth_buffers[i]);
        glBindRenderbuffer(GL_RENDERBUFFER, sc.depth_buffers[i]);
        glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24, sc.width, sc.height);

        // Create framebuffer
        glGenFramebuffers(1, &sc.framebuffers[i]);
        glBindFramebuffer(GL_FRAMEBUFFER, sc.framebuffers[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                               sc.images[i].image, 0);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER,
                                  sc.depth_buffers[i]);

        GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
        if (status != GL_FRAMEBUFFER_COMPLETE) {
            LOGE("OpenXR: framebuffer incomplete: 0x%X", status);
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            return false;
        }
    }

    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    return true;
}

bool OpenXRSession::create_spaces() {
    XrReferenceSpaceCreateInfo localSpaceInfo = {XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
    localSpaceInfo.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_LOCAL;
    localSpaceInfo.poseInReferenceSpace.orientation = {0, 0, 0, 1};
    localSpaceInfo.poseInReferenceSpace.position = {0, 0, 0};
    XR_CHECK(xrCreateReferenceSpace(session_, &localSpaceInfo, &local_space_));

    XrReferenceSpaceCreateInfo viewSpaceInfo = {XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
    viewSpaceInfo.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_VIEW;
    viewSpaceInfo.poseInReferenceSpace.orientation = {0, 0, 0, 1};
    viewSpaceInfo.poseInReferenceSpace.position = {0, 0, 0};
    XR_CHECK(xrCreateReferenceSpace(session_, &viewSpaceInfo, &view_space_));

    LOGI("OpenXR: spaces created");
    return true;
}

bool OpenXRSession::poll_events() {
    XrEventDataBuffer event = {XR_TYPE_EVENT_DATA_BUFFER};

    while (true) {
        event.type = XR_TYPE_EVENT_DATA_BUFFER;
        XrResult result = xrPollEvent(instance_, &event);
        if (result == XR_EVENT_UNAVAILABLE) break;
        if (XR_FAILED(result)) return false;

        switch (event.type) {
            case XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED: {
                auto* sce = (XrEventDataSessionStateChanged*)&event;
                handle_session_state_change(sce->state);
                break;
            }
            case XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING:
                LOGW("OpenXR: instance loss pending");
                return false;
            default:
                LOGD("OpenXR: unhandled event type %d", event.type);
                break;
        }
    }

    return !exit_requested_;
}

void OpenXRSession::handle_session_state_change(XrSessionState new_state) {
    LOGI("OpenXR: session state: %d -> %d", session_state_, new_state);
    session_state_ = new_state;

    switch (new_state) {
        case XR_SESSION_STATE_READY: {
            XrSessionBeginInfo beginInfo = {XR_TYPE_SESSION_BEGIN_INFO};
            beginInfo.primaryViewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
            XrResult result = xrBeginSession(session_, &beginInfo);
            if (XR_SUCCEEDED(result)) {
                session_running_ = true;
                LOGI("OpenXR: session started");
            }
            break;
        }
        case XR_SESSION_STATE_STOPPING:
            xrEndSession(session_);
            session_running_ = false;
            LOGI("OpenXR: session stopped");
            break;
        case XR_SESSION_STATE_EXITING:
        case XR_SESSION_STATE_LOSS_PENDING:
            exit_requested_ = true;
            session_running_ = false;
            break;
        default:
            break;
    }
}

bool OpenXRSession::wait_frame() {
    XrFrameWaitInfo waitInfo = {XR_TYPE_FRAME_WAIT_INFO};
    frame_state_ = {XR_TYPE_FRAME_STATE};
    XR_CHECK(xrWaitFrame(session_, &waitInfo, &frame_state_));
    should_render_ = frame_state_.shouldRender;
    return true;
}

bool OpenXRSession::begin_frame() {
    XrFrameBeginInfo beginInfo = {XR_TYPE_FRAME_BEGIN_INFO};
    XR_CHECK(xrBeginFrame(session_, &beginInfo));
    return true;
}

bool OpenXRSession::end_frame() {
    if (!should_render_) {
        // Submit empty frame
        XrFrameEndInfo endInfo = {XR_TYPE_FRAME_END_INFO};
        endInfo.displayTime = frame_state_.predictedDisplayTime;
        endInfo.environmentBlendMode = XR_ENVIRONMENT_BLEND_MODE_OPAQUE;
        endInfo.layerCount = 0;
        endInfo.layers = nullptr;
        XR_CHECK(xrEndFrame(session_, &endInfo));
        return true;
    }

    // Set up projection views for each eye
    for (int eye = 0; eye < 2; eye++) {
        projection_views_[eye].type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW;
        projection_views_[eye].next = nullptr;
        projection_views_[eye].pose = views_[eye].pose;
        projection_views_[eye].fov = views_[eye].fov;
        projection_views_[eye].subImage.swapchain = swapchains_[eye].handle;
        projection_views_[eye].subImage.imageRect.offset = {0, 0};
        projection_views_[eye].subImage.imageRect.extent = {
            swapchains_[eye].width,
            swapchains_[eye].height
        };
        projection_views_[eye].subImage.imageArrayIndex = 0;
    }

    XrCompositionLayerProjection projection_layer = {XR_TYPE_COMPOSITION_LAYER_PROJECTION};
    projection_layer.space = local_space_;
    projection_layer.viewCount = 2;
    projection_layer.views = projection_views_;

    const XrCompositionLayerBaseHeader* layers[] = {
        (XrCompositionLayerBaseHeader*)&projection_layer
    };

    XrFrameEndInfo endInfo = {XR_TYPE_FRAME_END_INFO};
    endInfo.displayTime = frame_state_.predictedDisplayTime;
    endInfo.environmentBlendMode = XR_ENVIRONMENT_BLEND_MODE_OPAQUE;
    endInfo.layerCount = 1;
    endInfo.layers = layers;

    XR_CHECK(xrEndFrame(session_, &endInfo));
    return true;
}

int OpenXRSession::acquire_swapchain(int eye) {
    XrSwapchainImageAcquireInfo acquireInfo = {XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
    uint32_t index = 0;
    XrResult result = xrAcquireSwapchainImage(swapchains_[eye].handle, &acquireInfo, &index);
    if (XR_FAILED(result)) return -1;
    acquired_indices_[eye] = index;
    return (int)index;
}

bool OpenXRSession::wait_swapchain(int eye) {
    XrSwapchainImageWaitInfo waitInfo = {XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO};
    waitInfo.timeout = XR_INFINITE_DURATION;
    XR_CHECK(xrWaitSwapchainImage(swapchains_[eye].handle, &waitInfo));
    return true;
}

bool OpenXRSession::release_swapchain(int eye) {
    XrSwapchainImageReleaseInfo releaseInfo = {XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
    XR_CHECK(xrReleaseSwapchainImage(swapchains_[eye].handle, &releaseInfo));
    return true;
}

bool OpenXRSession::locate_views(XrView out_views[2]) {
    XrViewLocateInfo locateInfo = {XR_TYPE_VIEW_LOCATE_INFO};
    locateInfo.viewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
    locateInfo.displayTime = frame_state_.predictedDisplayTime;
    locateInfo.space = local_space_;

    XrViewState viewState = {XR_TYPE_VIEW_STATE};
    uint32_t view_count = 2;
    views_[0].type = XR_TYPE_VIEW;
    views_[1].type = XR_TYPE_VIEW;

    XrResult result = xrLocateViews(session_, &locateInfo, &viewState,
                                     2, &view_count, views_);
    if (XR_FAILED(result)) return false;

    out_views[0] = views_[0];
    out_views[1] = views_[1];
    return true;
}

int32_t OpenXRSession::eye_width() const {
    if (view_config_views_.empty()) return 0;
    return view_config_views_[0].recommendedImageRectWidth;
}

int32_t OpenXRSession::eye_height() const {
    if (view_config_views_.empty()) return 0;
    return view_config_views_[0].recommendedImageRectHeight;
}
