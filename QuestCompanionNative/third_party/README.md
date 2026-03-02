# Third-Party Dependencies

## OpenXR SDK

### Headers (included)
OpenXR 1.1 headers from the Khronos OpenXR-SDK repository.

### Loader (included)
Pre-built `libopenxr_loader.so` (v1.1.43) from the Khronos OpenXR Android Loader AAR.
Downloaded from: `org.khronos.openxr:openxr_loader_for_android:1.1.43`

The Quest's Meta OpenXR runtime is discovered by this loader automatically at runtime.

## Build Requirements

- Android NDK (r26+)
- CMake 3.22+
- Android Studio or Gradle CLI
