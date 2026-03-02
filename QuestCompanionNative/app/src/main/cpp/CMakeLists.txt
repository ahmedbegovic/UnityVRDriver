cmake_minimum_required(VERSION 3.22)
project(QuestCompanionNative C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# OpenXR headers (vendored from Khronos OpenXR-SDK)
set(OPENXR_INCLUDE_DIR "${CMAKE_SOURCE_DIR}/../../../../third_party/openxr/include")

# OpenXR loader (pre-built from Khronos OpenXR Android Loader)
add_library(openxr_loader SHARED IMPORTED)
set_target_properties(openxr_loader PROPERTIES
    IMPORTED_LOCATION "${CMAKE_SOURCE_DIR}/../../../../third_party/openxr/libs/${ANDROID_ABI}/libopenxr_loader.so"
)

# Native app glue from Android NDK
add_library(native_app_glue STATIC
    ${ANDROID_NDK}/sources/android/native_app_glue/android_native_app_glue.c
)
target_include_directories(native_app_glue PUBLIC
    ${ANDROID_NDK}/sources/android/native_app_glue
)

# Our native library
add_library(quest_companion SHARED
    main.cpp
    openxr_session.cpp
    qlnk_client.cpp
    qlnk_protocol.cpp
    video_decoder.cpp
    video_renderer.cpp
    tracking_sender.cpp
)

target_include_directories(quest_companion PRIVATE
    ${CMAKE_SOURCE_DIR}
    ${OPENXR_INCLUDE_DIR}
    ${ANDROID_NDK}/sources/android/native_app_glue
)

target_link_libraries(quest_companion
    native_app_glue
    android
    log
    EGL
    GLESv3
    mediandk
    openxr_loader
)

# Ensure ANativeActivity_onCreate is not stripped
set_target_properties(quest_companion PROPERTIES
    LINK_FLAGS "-u ANativeActivity_onCreate"
)
