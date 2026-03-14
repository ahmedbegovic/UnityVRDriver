/// C-callable OpenXR 1.0 API exports via @_cdecl.
///
/// These functions form the ABI-stable C surface of `libunitydriver_openxr.dylib`.
/// All struct pointer parameters use `UnsafeMutableRawPointer?` because Swift structs
/// aren't directly representable in C — data is read/written via raw memory access.

import Foundation
import Dispatch
import Metal

private let logFile: FileHandle? = {
    let path = "/tmp/oxrt_debug.log"
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}()

private func oxlog(_ msg: String) {
    let line = "\(Date()) [OXRT] \(msg)\n"
    logFile?.write(line.data(using: .utf8)!)
    logFile?.synchronizeFile()
}

private func monotonicTimeNanos() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds)
}

private let runtime = OpenXRRuntimeEngine.shared

/// Handle to our own dylib for symbol lookup (avoids finding loader's symbols instead).
/// #dsohandle gives us the Mach-O header of this dylib at compile time.
private let selfDylibHandle: UnsafeMutableRawPointer? = {
    var info = Dl_info()
    guard dladdr(#dsohandle, &info) != 0, let fname = info.dli_fname else {
        oxlog("selfDylibHandle: dladdr failed")
        return nil
    }
    oxlog("selfDylibHandle: our dylib at \(String(cString: fname))")
    let h = dlopen(fname, RTLD_LAZY | RTLD_NOLOAD)
    if h == nil { oxlog("selfDylibHandle: dlopen failed") }
    else { oxlog("selfDylibHandle: OK") }
    return h
}()

// MARK: - Instance Lifecycle

@_cdecl("xrEnumerateInstanceExtensionProperties")
public func xrEnumerateInstanceExtensionProperties(
    _ layerName: UnsafePointer<CChar>?, _ propertyCapacityInput: UInt32,
    _ propertyCountOutput: UnsafeMutablePointer<UInt32>, _ properties: UnsafeMutableRawPointer?
) -> XrResult {
    oxlog("xrEnumerateInstanceExtensionProperties cap=\(propertyCapacityInput)")
    // Extensions we support
    let extensions: [(name: String, version: UInt32)] = [
        ("XR_KHR_metal_enable", 1),
        ("XR_KHRX2_metal_enable", 1),
    ]
    propertyCountOutput.pointee = UInt32(extensions.count)
    if propertyCapacityInput == 0 { return XR_SUCCESS }
    if let ptr = properties {
        // XrExtensionProperties layout: type(4) + pad(4) + next(8@8) + extensionName[128@16] + extensionVersion(4@144)
        // sizeof(XrExtensionProperties) = 152 (148 rounded up to 8-byte struct alignment)
        let stride = 152
        for i in 0..<min(Int(propertyCapacityInput), extensions.count) {
            let entry = ptr.advanced(by: i * stride)
            let namePtr = entry.advanced(by: 16).assumingMemoryBound(to: CChar.self)
            memset(namePtr, 0, 128)
            extensions[i].name.withCString { src in _ = strncpy(namePtr, src, 127) }
            entry.advanced(by: 144).storeBytes(of: extensions[i].version, as: UInt32.self)
        }
    }
    return XR_SUCCESS
}

@_cdecl("xrCreateInstance")
public func xrCreateInstance(
    _ createInfo: UnsafeRawPointer?,
    _ instance: UnsafeMutablePointer<XrInstance>
) -> XrResult {
    oxlog("xrCreateInstance ENTER")
    // XrInstanceCreateInfo layout:
    //   type(4) + pad(4) + next(8) + createFlags(8) + applicationInfo.applicationName[128](offset 24)
    //   applicationInfo.applicationVersion(offset 152) + engineName[128](offset 156)
    //   engineInfo.engineVersion(offset 284) + apiVersion(offset 288)
    var appName = "OpenXRApp"
    var appVersion: UInt32 = 1
    if let info = createInfo {
        // Read application name (null-terminated C string at offset 24)
        let namePtr = info.advanced(by: 24).assumingMemoryBound(to: CChar.self)
        appName = String(cString: namePtr)
        // Read application version at offset 152
        appVersion = info.advanced(by: 152).load(as: UInt32.self)
    }
    let (result, handle) = runtime.createInstance(applicationName: appName, applicationVersion: appVersion)
    instance.pointee = handle
    return result
}

@_cdecl("xrDestroyInstance")
public func xrDestroyInstance(_ instance: XrInstance) -> XrResult {
    runtime.destroyInstance(instance)
}

@_cdecl("xrGetInstanceProperties")
public func xrGetInstanceProperties(_ instance: XrInstance, _ properties: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrGetInstanceProperties")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    guard let ptr = properties else { return XR_ERROR_VALIDATION_FAILURE }
    // XrInstanceProperties layout: type(4) + pad(4) + next(8) + runtimeVersion(8) + runtimeName[128]
    // XR_MAKE_VERSION(1, 1, 0) = (1 << 48) | (1 << 32) | 0
    let runtimeVersion: UInt64 = (1 << 48) | (1 << 32) | 0
    ptr.advanced(by: 16).storeBytes(of: runtimeVersion, as: UInt64.self)
    let name = "UnityDriver OpenXR Runtime"
    let namePtr = ptr.advanced(by: 24).assumingMemoryBound(to: CChar.self)
    memset(namePtr, 0, 128)
    name.withCString { src in _ = strncpy(namePtr, src, 127) }
    return XR_SUCCESS
}

@_cdecl("xrResultToString")
public func xrResultToString(_ instance: XrInstance, _ result: XrResult, _ buffer: UnsafeMutablePointer<CChar>?) -> XrResult {
    let str: String
    switch result {
    case XR_SUCCESS: str = "XR_SUCCESS"
    case XR_ERROR_HANDLE_INVALID: str = "XR_ERROR_HANDLE_INVALID"
    case XR_ERROR_RUNTIME_FAILURE: str = "XR_ERROR_RUNTIME_FAILURE"
    case XR_ERROR_SESSION_NOT_RUNNING: str = "XR_ERROR_SESSION_NOT_RUNNING"
    case XR_EVENT_UNAVAILABLE: str = "XR_EVENT_UNAVAILABLE"
    default: str = "XR_UNKNOWN_\(result)"
    }
    if let buf = buffer { str.withCString { _ = strncpy(buf, $0, 64) } }
    return XR_SUCCESS
}

// MARK: - System

@_cdecl("xrGetSystem")
public func xrGetSystem(_ instance: XrInstance, _ getInfo: UnsafeRawPointer?, _ systemId: UnsafeMutablePointer<XrSystemId>) -> XrResult {
    oxlog("xrGetSystem ENTER")
    let (result, id) = runtime.getSystem(instanceHandle: instance, formFactor: XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY)
    systemId.pointee = id
    return result
}

@_cdecl("xrGetSystemProperties")
public func xrGetSystemProperties(_ instance: XrInstance, _ systemId: XrSystemId, _ properties: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrGetSystemProperties")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    guard systemId != XR_NULL_SYSTEM_ID else { return XR_ERROR_SYSTEM_INVALID }
    guard let ptr = properties else { return XR_ERROR_VALIDATION_FAILURE }
    // XrSystemProperties layout:
    //   type(4) + pad(4) + next(8) + systemId(8@16) + vendorId(4@24) + systemName[256@28]
    //   graphicsProperties(12@284): maxSwapchainImageHeight(4), maxSwapchainImageWidth(4), maxLayerCount(4)
    //   trackingProperties(8@296): orientationTracking(4), positionTracking(4)
    ptr.advanced(by: 16).storeBytes(of: systemId, as: XrSystemId.self)
    ptr.advanced(by: 24).storeBytes(of: UInt32(0), as: UInt32.self) // vendorId
    let sysName = "UnityDriver Quest Streaming"
    let namePtr = ptr.advanced(by: 28).assumingMemoryBound(to: CChar.self)
    memset(namePtr, 0, 256)
    sysName.withCString { src in _ = strncpy(namePtr, src, 255) }
    // Graphics properties
    ptr.advanced(by: 284).storeBytes(of: UInt32(4096), as: UInt32.self) // maxSwapchainImageHeight
    ptr.advanced(by: 288).storeBytes(of: UInt32(4096), as: UInt32.self) // maxSwapchainImageWidth
    ptr.advanced(by: 292).storeBytes(of: UInt32(16), as: UInt32.self)   // maxLayerCount
    // Tracking properties
    ptr.advanced(by: 296).storeBytes(of: XR_TRUE, as: XrBool32.self)    // orientationTracking
    ptr.advanced(by: 300).storeBytes(of: XR_TRUE, as: XrBool32.self)    // positionTracking
    return XR_SUCCESS
}

// MARK: - Session

@_cdecl("xrCreateSession")
public func xrCreateSession(_ instance: XrInstance, _ createInfo: UnsafeRawPointer?, _ session: UnsafeMutablePointer<XrSession>) -> XrResult {
    oxlog("xrCreateSession ENTER")
    // XrSessionCreateInfo layout: type(4) + pad(4) + next(8@8) + createFlags(8@16) + systemId(8@24)
    var systemId: XrSystemId = 1
    if let info = createInfo {
        systemId = info.advanced(by: 24).load(as: XrSystemId.self)
        // Walk the next chain to find XrGraphicsBindingMetal (KHR or KHRX2 variant)
        var nextPtr = info.advanced(by: 8).load(as: UnsafeRawPointer?.self)
        while let next = nextPtr {
            let structType = next.load(as: Int32.self)
            oxlog("xrCreateSession next chain structType=\(structType)")
            // Accept both KHR (1000093000) and KHRX2 variants — same layout
            if structType == XR_TYPE_GRAPHICS_BINDING_METAL_KHR || structType == 1000175001 {
                // XrGraphicsBindingMetal: type(4) + pad(4) + next(8@8) + commandQueue(8@16)
                let cmdQueuePtr = next.advanced(by: 16).load(as: UnsafeRawPointer?.self)
                if let ptr = cmdQueuePtr {
                    let cmdQueue = Unmanaged<MTLCommandQueue>.fromOpaque(ptr).takeUnretainedValue()
                    runtime.setMetalCommandQueue(cmdQueue as any MTLCommandQueue)
                    oxlog("xrCreateSession: got Metal command queue from graphics binding")
                }
                break
            }
            nextPtr = next.advanced(by: 8).load(as: UnsafeRawPointer?.self)
        }
    }
    oxlog("xrCreateSession calling runtime.createSession")
    let (result, handle) = runtime.createSession(instanceHandle: instance, systemId: systemId)
    session.pointee = handle
    oxlog("xrCreateSession EXIT result=\(result)")
    return result
}

@_cdecl("xrDestroySession")
public func xrDestroySession(_ session: XrSession) -> XrResult { runtime.destroySession(session) }

@_cdecl("xrBeginSession")
public func xrBeginSession(_ session: XrSession, _ beginInfo: UnsafeRawPointer?) -> XrResult {
    oxlog("xrBeginSession")
    let r = runtime.beginSession(session)
    oxlog("xrBeginSession result=\(r)")
    return r
}

@_cdecl("xrEndSession")
public func xrEndSession(_ session: XrSession) -> XrResult { runtime.endSession(session) }

@_cdecl("xrRequestExitSession")
public func xrRequestExitSession(_ session: XrSession) -> XrResult { runtime.requestExitSession(session) }

// MARK: - Frame Loop

@_cdecl("xrWaitFrame")
public func xrWaitFrame(_ session: XrSession, _ frameWaitInfo: UnsafeRawPointer?, _ frameStateOut: UnsafeMutableRawPointer?) -> XrResult {
    let (result, state) = runtime.waitFrame(session)
    if let sess = runtime.handles.resolve(session, as: OpenXRSession.self) {
        sess.waitFrameCallCount += 1
        if sess.waitFrameCallCount <= 5 || sess.waitFrameCallCount.isMultiple(of: 300) {
            oxlog(
                "xrWaitFrame result=\(result) sessionState=\(sess.state) " +
                "shouldRender=\(state.shouldRender) predictedDisplayTime=\(state.predictedDisplayTime) " +
                "predictedDisplayPeriod=\(state.predictedDisplayPeriod)"
            )
        }
    }
    guard let ptr = frameStateOut else { return result }
    // XrFrameState layout: type(4) + pad(4) + next(8@8) + predictedDisplayTime(8@16) + predictedDisplayPeriod(8@24) + shouldRender(4@32)
    memset(ptr, 0, MemoryLayout<XrFrameState>.size)
    ptr.storeBytes(of: state.type, as: Int32.self)
    ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self)
    ptr.advanced(by: 16).storeBytes(of: state.predictedDisplayTime, as: XrTime.self)
    ptr.advanced(by: 24).storeBytes(of: state.predictedDisplayPeriod, as: XrDuration.self)
    ptr.advanced(by: 32).storeBytes(of: state.shouldRender, as: XrBool32.self)
    return result
}

@_cdecl("xrBeginFrame")
public func xrBeginFrame(_ session: XrSession, _ frameBeginInfo: UnsafeRawPointer?) -> XrResult {
    let result = runtime.beginFrame(session)
    if let sess = runtime.handles.resolve(session, as: OpenXRSession.self),
       sess.frameIndex <= 5 || sess.frameIndex.isMultiple(of: 300) {
        oxlog("xrBeginFrame result=\(result) frameIndex=\(sess.frameIndex) frameActive=\(sess.frameActive)")
    }
    return result
}

@_cdecl("xrEndFrame")
public func xrEndFrame(_ session: XrSession, _ frameEndInfo: UnsafeRawPointer?) -> XrResult {
    // Parse XrFrameEndInfo to intercept submitted layers for video encoding
    // XrFrameEndInfo layout: type(4) + pad(4) + next(8@8) + displayTime(8@16) +
    //   environmentBlendMode(4@24) + layerCount(4@28) + layers(8@32)
    var capturedViewCount = 0
    var layerCount: UInt32 = 0
    if let info = frameEndInfo {
        layerCount = info.advanced(by: 28).load(as: UInt32.self)
        if layerCount > 0 {
            let layersPtr = info.advanced(by: 32).load(as: UnsafePointer<UnsafeRawPointer?>.self)
            // Look through layers for projection layer to get swapchain handles
            for i in 0..<Int(layerCount) {
                guard let layerPtr = layersPtr[i] else { continue }
                let layerType = layerPtr.load(as: Int32.self)
                if layerType == XR_TYPE_COMPOSITION_LAYER_PROJECTION {
                    // XrCompositionLayerProjection:
                    //   type(4) + pad(4) + next(8@8) + layerFlags(8@16) + space(8@24) +
                    //   viewCount(4@32) + pad(4) + views(8@40)
                    let viewCount = layerPtr.advanced(by: 32).load(as: UInt32.self)
                    if viewCount > 0 {
                        let viewsPtr = layerPtr.advanced(by: 40).load(as: UnsafeRawPointer.self)
                        // XrCompositionLayerProjectionView layout (64-bit):
                        //   type(4@0) + pad(4) + next(8@8) + pose(28@16) + fov(16@44) + pad(4@60) +
                        //   subImage.swapchain(8@64) + subImage.imageRect(16@72) + subImage.imageArrayIndex(4@88)
                        //   Total stride: 96 (padded to 8-byte alignment)
                        let projectionViewStride = 96
                        var submittedViews: [SubmittedProjectionView] = []
                        submittedViews.reserveCapacity(Int(viewCount))
                        for viewIndex in 0..<Int(viewCount) {
                            let viewPtr = viewsPtr.advanced(by: viewIndex * projectionViewStride)
                            let swapchainHandle = viewPtr.advanced(by: 64).load(as: XrSwapchain.self)
                            let imageArrayIndex = Int(viewPtr.advanced(by: 88).load(as: UInt32.self))
                            submittedViews.append(
                                SubmittedProjectionView(
                                    swapchainHandle: swapchainHandle,
                                    imageArrayIndex: imageArrayIndex
                                )
                            )
                        }
                        capturedViewCount = submittedViews.count
                        runtime.captureSubmittedFrame(sessionHandle: session, submittedViews: submittedViews)
                    }
                    break
                }
            }
        }
    }
    let result = runtime.endFrame(session)
    if let sess = runtime.handles.resolve(session, as: OpenXRSession.self),
       sess.frameIndex <= 5 || sess.frameIndex.isMultiple(of: 300) {
        oxlog(
            "xrEndFrame result=\(result) frameIndex=\(sess.frameIndex) frameActive=\(sess.frameActive) " +
            "layerCount=\(layerCount) capturedViews=\(capturedViewCount)"
        )
    }
    return result
}

// MARK: - Views

@_cdecl("xrEnumerateViewConfigurationViews")
public func xrEnumerateViewConfigurationViews(
    _ instance: XrInstance, _ systemId: XrSystemId, _ viewConfigType: Int32,
    _ viewCapacityInput: UInt32, _ viewCountOutput: UnsafeMutablePointer<UInt32>,
    _ views: UnsafeMutableRawPointer?
) -> XrResult {
    oxlog("xrEnumerateViewConfigurationViews cap=\(viewCapacityInput)")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    viewCountOutput.pointee = 2
    if viewCapacityInput == 0 { return XR_SUCCESS }
    if let viewsPtr = views {
        // XrViewConfigurationView: type(4) + pad(4) + next(8@8) + recommendedImageRectWidth(4@16)
        //   + maxImageRectWidth(4@20) + recommendedImageRectHeight(4@24) + maxImageRectHeight(4@28)
        //   + recommendedSwapchainSampleCount(4@32) + maxSwapchainSampleCount(4@36) = 40 bytes
        let stride = 40
        for i in 0..<min(Int(viewCapacityInput), 2) {
            let p = viewsPtr.advanced(by: i * stride)
            p.storeBytes(of: XR_TYPE_VIEW_CONFIGURATION_VIEW, as: Int32.self)
            p.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
            p.advanced(by: 16).storeBytes(of: UInt32(RuntimeDefaults.eyeWidth), as: UInt32.self) // recommendedImageRectWidth
            p.advanced(by: 20).storeBytes(of: UInt32(RuntimeDefaults.eyeWidth), as: UInt32.self) // maxImageRectWidth
            p.advanced(by: 24).storeBytes(of: UInt32(RuntimeDefaults.eyeHeight), as: UInt32.self) // recommendedImageRectHeight
            p.advanced(by: 28).storeBytes(of: UInt32(RuntimeDefaults.eyeHeight), as: UInt32.self) // maxImageRectHeight
            p.advanced(by: 32).storeBytes(of: UInt32(1), as: UInt32.self)    // recommendedSwapchainSampleCount
            p.advanced(by: 36).storeBytes(of: UInt32(1), as: UInt32.self)    // maxSwapchainSampleCount
        }
    }
    return XR_SUCCESS
}

@_cdecl("xrLocateViews")
public func xrLocateViews(
    _ session: XrSession, _ viewLocateInfo: UnsafeRawPointer?,
    _ viewState: UnsafeMutableRawPointer?, _ viewCapacityInput: UInt32,
    _ viewCountOutput: UnsafeMutablePointer<UInt32>, _ views: UnsafeMutableRawPointer?
) -> XrResult {
    var displayTime: XrTime = 0
    var spaceHandle: XrSpace = XR_NULL_HANDLE
    if let info = viewLocateInfo {
        // XrViewLocateInfo: type(4@0) + pad(4) + next(8@8) +
        //   viewConfigurationType(4@16) + pad(4) + displayTime(8@24) + space(8@32)
        displayTime = info.advanced(by: 24).load(as: XrTime.self)
        spaceHandle = info.advanced(by: 32).load(as: XrSpace.self)
    }

    let (result, flags, viewArray) = runtime.locateViews(
        sessionHandle: session, displayTime: displayTime, spaceHandle: spaceHandle
    )
    viewCountOutput.pointee = UInt32(viewArray.count)

    if let sess = runtime.handles.resolve(session, as: OpenXRSession.self) {
        sess.locateViewsCallCount += 1
        if sess.locateViewsCallCount <= 5 || sess.locateViewsCallCount.isMultiple(of: 300) {
            oxlog(
                "xrLocateViews result=\(result) viewCount=\(viewArray.count) flags=\(flags) " +
                "displayTime=\(displayTime) capacity=\(viewCapacityInput)"
            )
        }
    }

    if let viewStatePtr = viewState {
        viewStatePtr.storeBytes(of: XR_TYPE_VIEW_STATE, as: Int32.self)
        viewStatePtr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self)
        viewStatePtr.advanced(by: 16).storeBytes(of: flags, as: XrFlags64.self)
    }

    // Write XrView structs via raw memory
    // XrView layout: type(4@0) + pad(4) + next(8@8) + pose.orientation(16@16) + pose.position(12@32) + fov(16@44)
    // Total: 60, padded to 64 for 8-byte struct alignment
    if viewCapacityInput > 0, let viewsPtr = views {
        let viewStride = 64
        for i in 0..<min(Int(viewCapacityInput), viewArray.count) {
            let v = viewArray[i]
            let p = viewsPtr.advanced(by: i * viewStride)
            p.storeBytes(of: XR_TYPE_VIEW, as: Int32.self)
            p.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
            // pose.orientation (xyzw) @ 16
            p.advanced(by: 16).storeBytes(of: v.pose.orientation.x, as: Float.self)
            p.advanced(by: 20).storeBytes(of: v.pose.orientation.y, as: Float.self)
            p.advanced(by: 24).storeBytes(of: v.pose.orientation.z, as: Float.self)
            p.advanced(by: 28).storeBytes(of: v.pose.orientation.w, as: Float.self)
            // pose.position (xyz) @ 32
            p.advanced(by: 32).storeBytes(of: v.pose.position.x, as: Float.self)
            p.advanced(by: 36).storeBytes(of: v.pose.position.y, as: Float.self)
            p.advanced(by: 40).storeBytes(of: v.pose.position.z, as: Float.self)
            // fov (left, right, up, down) @ 44
            p.advanced(by: 44).storeBytes(of: v.fov.angleLeft, as: Float.self)
            p.advanced(by: 48).storeBytes(of: v.fov.angleRight, as: Float.self)
            p.advanced(by: 52).storeBytes(of: v.fov.angleUp, as: Float.self)
            p.advanced(by: 56).storeBytes(of: v.fov.angleDown, as: Float.self)
        }
    }

    return result
}

// MARK: - Reference Spaces

@_cdecl("xrEnumerateReferenceSpaces")
public func xrEnumerateReferenceSpaces(
    _ session: XrSession, _ spaceCapacityInput: UInt32,
    _ spaceCountOutput: UnsafeMutablePointer<UInt32>, _ spaces: UnsafeMutablePointer<Int32>?
) -> XrResult {
    oxlog("xrEnumerateReferenceSpaces")
    guard runtime.handles.resolve(session, as: OpenXRSession.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    let supported: [Int32] = [XR_REFERENCE_SPACE_TYPE_VIEW, XR_REFERENCE_SPACE_TYPE_LOCAL, XR_REFERENCE_SPACE_TYPE_STAGE]
    spaceCountOutput.pointee = UInt32(supported.count)
    if spaceCapacityInput > 0, let spacesPtr = spaces {
        for i in 0..<min(Int(spaceCapacityInput), supported.count) { spacesPtr[i] = supported[i] }
    }
    return XR_SUCCESS
}

@_cdecl("xrCreateReferenceSpace")
public func xrCreateReferenceSpace(_ session: XrSession, _ createInfo: UnsafeRawPointer?, _ space: UnsafeMutablePointer<XrSpace>) -> XrResult {
    oxlog("xrCreateReferenceSpace")
    var refSpaceType: Int32 = XR_REFERENCE_SPACE_TYPE_LOCAL
    if let info = createInfo { refSpaceType = info.advanced(by: 16).load(as: Int32.self) }
    let (result, handle) = runtime.createReferenceSpace(sessionHandle: session, referenceSpaceType: refSpaceType, poseInReferenceSpace: .identity)
    space.pointee = handle
    return result
}

@_cdecl("xrDestroySpace")
public func xrDestroySpace(_ space: XrSpace) -> XrResult { runtime.destroySpace(space) }

@_cdecl("xrLocateSpace")
public func xrLocateSpace(_ space: XrSpace, _ baseSpace: XrSpace, _ time: XrTime, _ locationOut: UnsafeMutableRawPointer?) -> XrResult {
    let (result, loc) = runtime.locateSpace(spaceHandle: space, baseSpaceHandle: baseSpace, time: time)
    guard let ptr = locationOut else { return result }
    // XrSpaceLocation layout: type(4@0) + pad(4) + next(8@8) + locationFlags(8@16) + pose.orientation(16@24) + pose.position(12@40)
    ptr.storeBytes(of: XR_TYPE_SPACE_LOCATION, as: Int32.self)
    ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
    ptr.advanced(by: 16).storeBytes(of: loc.locationFlags, as: XrFlags64.self)
    ptr.advanced(by: 24).storeBytes(of: loc.pose.orientation.x, as: Float.self)
    ptr.advanced(by: 28).storeBytes(of: loc.pose.orientation.y, as: Float.self)
    ptr.advanced(by: 32).storeBytes(of: loc.pose.orientation.z, as: Float.self)
    ptr.advanced(by: 36).storeBytes(of: loc.pose.orientation.w, as: Float.self)
    ptr.advanced(by: 40).storeBytes(of: loc.pose.position.x, as: Float.self)
    ptr.advanced(by: 44).storeBytes(of: loc.pose.position.y, as: Float.self)
    ptr.advanced(by: 48).storeBytes(of: loc.pose.position.z, as: Float.self)
    return result
}

// MARK: - Swapchain

@_cdecl("xrEnumerateSwapchainFormats")
public func xrEnumerateSwapchainFormats(
    _ session: XrSession, _ formatCapacityInput: UInt32,
    _ formatCountOutput: UnsafeMutablePointer<UInt32>, _ formats: UnsafeMutablePointer<Int64>?
) -> XrResult {
    oxlog("xrEnumerateSwapchainFormats cap=\(formatCapacityInput)")
    let (result, fmts) = runtime.enumerateSwapchainFormats(session)
    formatCountOutput.pointee = UInt32(fmts.count)
    if formatCapacityInput > 0, let ptr = formats {
        for i in 0..<min(Int(formatCapacityInput), fmts.count) { ptr[i] = fmts[i] }
    }
    return result
}

@_cdecl("xrCreateSwapchain")
public func xrCreateSwapchain(_ session: XrSession, _ createInfo: UnsafeRawPointer?, _ swapchain: UnsafeMutablePointer<XrSwapchain>) -> XrResult {
    oxlog("xrCreateSwapchain")
    // XrSwapchainCreateInfo: type(4@0) + pad(4) + next(8@8) + createFlags(8@16) + usageFlags(8@24)
    //   + format(8@32) + sampleCount(4@40) + width(4@44) + height(4@48) + faceCount(4@52) + arraySize(4@56) + mipCount(4@60)
    var width: UInt32 = UInt32(RuntimeDefaults.eyeWidth), height: UInt32 = UInt32(RuntimeDefaults.eyeHeight), format: Int64 = 115
    var sampleCount: UInt32 = 1
    var arraySize: UInt32 = 1
    if let info = createInfo {
        format = info.advanced(by: 32).load(as: Int64.self)
        sampleCount = info.advanced(by: 40).load(as: UInt32.self)
        width = info.advanced(by: 44).load(as: UInt32.self)
        height = info.advanced(by: 48).load(as: UInt32.self)
        arraySize = info.advanced(by: 56).load(as: UInt32.self)
    }
    oxlog("xrCreateSwapchain format=\(format) width=\(width) height=\(height) arraySize=\(arraySize) sampleCount=\(sampleCount)")
    let (result, handle) = runtime.createSwapchain(
        sessionHandle: session,
        width: Int(width),
        height: Int(height),
        format: format,
        arraySize: Int(arraySize),
        sampleCount: Int(sampleCount)
    )
    swapchain.pointee = handle
    return result
}

@_cdecl("xrDestroySwapchain")
public func xrDestroySwapchain(_ swapchain: XrSwapchain) -> XrResult { runtime.destroySwapchain(swapchain) }

@_cdecl("xrAcquireSwapchainImage")
public func xrAcquireSwapchainImage(_ swapchain: XrSwapchain, _ acquireInfo: UnsafeRawPointer?, _ index: UnsafeMutablePointer<UInt32>) -> XrResult {
    let (result, idx) = runtime.acquireSwapchainImage(swapchain)
    index.pointee = idx
    if let sc = runtime.handles.resolve(swapchain, as: OpenXRSwapchain.self) {
        sc.session.acquireSwapchainCallCount += 1
        let count = sc.session.acquireSwapchainCallCount
        if count <= 5 || count.isMultiple(of: 300) {
            oxlog("xrAcquireSwapchainImage result=\(result) index=\(idx)")
        }
    }
    return result
}

@_cdecl("xrWaitSwapchainImage")
public func xrWaitSwapchainImage(_ swapchain: XrSwapchain, _ waitInfo: UnsafeRawPointer?) -> XrResult {
    let result = runtime.waitSwapchainImage(swapchain, timeout: XR_INFINITE_DURATION)
    if let sc = runtime.handles.resolve(swapchain, as: OpenXRSwapchain.self) {
        let count = sc.session.acquireSwapchainCallCount
        if count <= 5 || count.isMultiple(of: 300) {
            oxlog("xrWaitSwapchainImage result=\(result)")
        }
    }
    return result
}

@_cdecl("xrReleaseSwapchainImage")
public func xrReleaseSwapchainImage(_ swapchain: XrSwapchain, _ releaseInfo: UnsafeRawPointer?) -> XrResult {
    let result = runtime.releaseSwapchainImage(swapchain)
    if let sc = runtime.handles.resolve(swapchain, as: OpenXRSwapchain.self) {
        sc.session.releaseSwapchainCallCount += 1
        let count = sc.session.releaseSwapchainCallCount
        if count <= 5 || count.isMultiple(of: 300) {
            oxlog("xrReleaseSwapchainImage result=\(result)")
        }
    }
    return result
}

@_cdecl("xrEnumerateSwapchainImages")
public func xrEnumerateSwapchainImages(_ swapchain: XrSwapchain, _ imageCapacityInput: UInt32, _ imageCountOutput: UnsafeMutablePointer<UInt32>, _ images: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrEnumerateSwapchainImages cap=\(imageCapacityInput)")
    guard let sc = runtime.handles.resolve(swapchain, as: OpenXRSwapchain.self) else { return XR_ERROR_HANDLE_INVALID }
    imageCountOutput.pointee = UInt32(sc.imageCount)
    if imageCapacityInput > 0, let imagesPtr = images {
        // XrSwapchainImageMetalKHR: type(4@0) + pad(4) + next(8@8) + texture(8@16) = 24 bytes
        let stride = 24
        for i in 0..<min(Int(imageCapacityInput), sc.imageCount) {
            let texture = sc.textures[i]
            let entryPtr = imagesPtr.advanced(by: i * stride)
            entryPtr.storeBytes(of: XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR, as: Int32.self)
            entryPtr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
            let texturePtr = Unmanaged.passUnretained(texture as AnyObject).toOpaque()
            entryPtr.advanced(by: 16).storeBytes(of: texturePtr, as: UnsafeRawPointer.self)
        }
    }
    return XR_SUCCESS
}

// MARK: - Actions

@_cdecl("xrCreateActionSet")
public func xrCreateActionSet(_ instance: XrInstance, _ createInfo: UnsafeRawPointer?, _ actionSet: UnsafeMutablePointer<XrActionSet>) -> XrResult {
    oxlog("xrCreateActionSet")
    // XrActionSetCreateInfo: type(4) + pad(4) + next(8@8) + actionSetName[64@16] +
    //   localizedActionSetName[128@80] + priority(4@208)
    var name = "default"
    var localizedName = "Default Action Set"
    var priority: UInt32 = 0
    if let info = createInfo {
        name = String(cString: info.advanced(by: 16).assumingMemoryBound(to: CChar.self))
        localizedName = String(cString: info.advanced(by: 80).assumingMemoryBound(to: CChar.self))
        priority = info.advanced(by: 208).load(as: UInt32.self)
    }
    let (result, handle) = runtime.createActionSet(name: name, localizedName: localizedName, priority: priority)
    actionSet.pointee = handle
    return result
}

@_cdecl("xrDestroyActionSet")
public func xrDestroyActionSet(_ actionSet: XrActionSet) -> XrResult { runtime.destroyActionSet(actionSet) }

@_cdecl("xrCreateAction")
public func xrCreateAction(_ actionSet: XrActionSet, _ createInfo: UnsafeRawPointer?, _ action: UnsafeMutablePointer<XrAction>) -> XrResult {
    // XrActionCreateInfo: type(4) + pad(4) + next(8@8) + actionName[64@16] + actionType(4@80) +
    //   countSubactionPaths(4@84) + subactionPaths(8@88) + localizedActionName[128@96]
    var name = "action"
    var localizedName = "Action"
    var actionType: Int32 = XR_ACTION_TYPE_BOOLEAN_INPUT
    var subactionPaths: [XrPath] = []
    if let info = createInfo {
        name = String(cString: info.advanced(by: 16).assumingMemoryBound(to: CChar.self))
        actionType = info.advanced(by: 80).load(as: Int32.self)
        localizedName = String(cString: info.advanced(by: 96).assumingMemoryBound(to: CChar.self))
        let subCount = info.advanced(by: 84).load(as: UInt32.self)
        if subCount > 0 {
            let pathsPtr = info.advanced(by: 88).load(as: UnsafePointer<XrPath>.self)
            for i in 0..<Int(subCount) { subactionPaths.append(pathsPtr[i]) }
        }
    }
    let (result, handle) = runtime.createAction(actionSetHandle: actionSet, name: name, localizedName: localizedName, actionType: actionType, subactionPaths: subactionPaths)
    action.pointee = handle
    return result
}

@_cdecl("xrDestroyAction")
public func xrDestroyAction(_ action: XrAction) -> XrResult { runtime.destroyAction(action) }

@_cdecl("xrAttachSessionActionSets")
public func xrAttachSessionActionSets(_ session: XrSession, _ attachInfo: UnsafeRawPointer?) -> XrResult {
    oxlog("xrAttachSessionActionSets")
    var actionSets: [XrActionSet] = []
    if let info = attachInfo {
        let count = info.advanced(by: 16).load(as: UInt32.self)
        let setsPtr = info.advanced(by: 24).load(as: UnsafePointer<XrActionSet>.self)
        for i in 0..<Int(count) { actionSets.append(setsPtr[i]) }
    }
    return runtime.attachSessionActionSets(session, actionSetHandles: actionSets)
}

@_cdecl("xrSyncActions")
public func xrSyncActions(_ session: XrSession, _ syncInfo: UnsafeRawPointer?) -> XrResult {
    runtime.syncActions(session, actionSetHandles: [])
}

@_cdecl("xrGetActionStateBoolean")
public func xrGetActionStateBoolean(_ session: XrSession, _ getInfo: UnsafeRawPointer?, _ stateOut: UnsafeMutableRawPointer?) -> XrResult {
    var actionHandle: XrAction = XR_NULL_HANDLE
    var subactionPath: XrPath = XR_NULL_PATH
    if let info = getInfo {
        actionHandle = info.advanced(by: 16).load(as: XrAction.self)
        subactionPath = info.advanced(by: 24).load(as: XrPath.self)
    }
    let (result, state) = runtime.getActionStateBoolean(sessionHandle: session, actionHandle: actionHandle, subactionPath: subactionPath)
    if let ptr = stateOut {
        // XrActionStateBoolean: type(4@0) + pad(4) + next(8@8) + currentState(4@16) +
        //   changedSinceLastSync(4@20) + lastChangeTime(8@24) + isActive(4@32)
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_BOOLEAN, as: Int32.self)
        ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
        ptr.advanced(by: 16).storeBytes(of: state.currentState, as: XrBool32.self)
        ptr.advanced(by: 20).storeBytes(of: state.changedSinceLastSync, as: XrBool32.self)
        ptr.advanced(by: 24).storeBytes(of: state.lastChangeTime, as: XrTime.self)
        ptr.advanced(by: 32).storeBytes(of: state.isActive, as: XrBool32.self)
    }
    return result
}

@_cdecl("xrGetActionStateFloat")
public func xrGetActionStateFloat(_ session: XrSession, _ getInfo: UnsafeRawPointer?, _ stateOut: UnsafeMutableRawPointer?) -> XrResult {
    var actionHandle: XrAction = XR_NULL_HANDLE
    var subactionPath: XrPath = XR_NULL_PATH
    if let info = getInfo {
        actionHandle = info.advanced(by: 16).load(as: XrAction.self)
        subactionPath = info.advanced(by: 24).load(as: XrPath.self)
    }
    let (result, state) = runtime.getActionStateFloat(sessionHandle: session, actionHandle: actionHandle, subactionPath: subactionPath)
    if let ptr = stateOut {
        // XrActionStateFloat: type(4@0) + pad(4) + next(8@8) + currentState(4@16) +
        //   changedSinceLastSync(4@20) + lastChangeTime(8@24) + isActive(4@32)
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_FLOAT, as: Int32.self)
        ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
        ptr.advanced(by: 16).storeBytes(of: state.currentState, as: Float.self)
        ptr.advanced(by: 20).storeBytes(of: state.changedSinceLastSync, as: XrBool32.self)
        ptr.advanced(by: 24).storeBytes(of: state.lastChangeTime, as: XrTime.self)
        ptr.advanced(by: 32).storeBytes(of: state.isActive, as: XrBool32.self)
    }
    return result
}

@_cdecl("xrGetActionStatePose")
public func xrGetActionStatePose(_ session: XrSession, _ getInfo: UnsafeRawPointer?, _ stateOut: UnsafeMutableRawPointer?) -> XrResult {
    var actionHandle: XrAction = XR_NULL_HANDLE
    var subactionPath: XrPath = XR_NULL_PATH
    if let info = getInfo {
        actionHandle = info.advanced(by: 16).load(as: XrAction.self)
        subactionPath = info.advanced(by: 24).load(as: XrPath.self)
    }
    let (result, state) = runtime.getActionStatePose(sessionHandle: session, actionHandle: actionHandle, subactionPath: subactionPath)
    if let ptr = stateOut {
        // XrActionStatePose: type(4@0) + pad(4) + next(8@8) + isActive(4@16)
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_POSE, as: Int32.self)
        ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
        ptr.advanced(by: 16).storeBytes(of: state.isActive, as: XrBool32.self)
    }
    return result
}

@_cdecl("xrSuggestInteractionProfileBindings")
public func xrSuggestInteractionProfileBindings(_ instance: XrInstance, _ suggestedBindings: UnsafeRawPointer?) -> XrResult {
    oxlog("xrSuggestInteractionProfileBindings")
    // Accept and store interaction profile bindings — we support any profile
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    return XR_SUCCESS
}

@_cdecl("xrGetCurrentInteractionProfile")
public func xrGetCurrentInteractionProfile(_ session: XrSession, _ topLevelUserPath: XrPath, _ interactionProfile: UnsafeMutableRawPointer?) -> XrResult {
    guard runtime.handles.resolve(session, as: OpenXRSession.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    if let ptr = interactionProfile {
        // XrInteractionProfileState: type(4) + pad(4) + next(8@8) + interactionProfile(8@16)
        // Return Oculus Touch profile path
        let profilePath = runtime.internPath("/interaction_profiles/oculus/touch_controller")
        ptr.advanced(by: 16).storeBytes(of: profilePath, as: XrPath.self)
    }
    return XR_SUCCESS
}

@_cdecl("xrGetActionStateVector2f")
public func xrGetActionStateVector2f(_ session: XrSession, _ getInfo: UnsafeRawPointer?, _ stateOut: UnsafeMutableRawPointer?) -> XrResult {
    guard runtime.handles.resolve(session, as: OpenXRSession.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    // XrActionStateVector2f: type(4) + pad(4) + next(8@8) + currentState.x(4@16) + currentState.y(4@20)
    //   + changedSinceLastSync(4@24) + lastChangeTime(8@28) + isActive(4@36)
    if let ptr = stateOut {
        // XrActionStateVector2f: type(4@0) + pad(4) + next(8@8) + currentState.x(4@16) + currentState.y(4@20)
        //   + changedSinceLastSync(4@24) + pad(4@28) + lastChangeTime(8@32) + isActive(4@40)
        let typeVal: Int32 = 55 // XR_TYPE_ACTION_STATE_VECTOR2F
        ptr.storeBytes(of: typeVal, as: Int32.self)
        ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
        ptr.advanced(by: 16).storeBytes(of: Float(0), as: Float.self) // x
        ptr.advanced(by: 20).storeBytes(of: Float(0), as: Float.self) // y
        ptr.advanced(by: 24).storeBytes(of: XR_FALSE, as: XrBool32.self) // changedSinceLastSync
        ptr.advanced(by: 32).storeBytes(of: XrTime(0), as: XrTime.self) // lastChangeTime (8-byte aligned)
        ptr.advanced(by: 40).storeBytes(of: XR_FALSE, as: XrBool32.self) // isActive
    }
    return XR_SUCCESS
}

@_cdecl("xrApplyHapticFeedback")
public func xrApplyHapticFeedback(_ session: XrSession, _ hapticActionInfo: UnsafeRawPointer?, _ hapticFeedback: UnsafeRawPointer?) -> XrResult {
    // No haptics over streaming — accept silently
    guard runtime.handles.resolve(session, as: OpenXRSession.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    return XR_SUCCESS
}

@_cdecl("xrStopHapticFeedback")
public func xrStopHapticFeedback(_ session: XrSession, _ hapticActionInfo: UnsafeRawPointer?) -> XrResult {
    guard runtime.handles.resolve(session, as: OpenXRSession.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    return XR_SUCCESS
}

@_cdecl("xrCreateActionSpace")
public func xrCreateActionSpace(_ session: XrSession, _ createInfo: UnsafeRawPointer?, _ space: UnsafeMutablePointer<XrSpace>) -> XrResult {
    var actionHandle: XrAction = XR_NULL_HANDLE
    var subactionPath: XrPath = XR_NULL_PATH
    if let info = createInfo {
        actionHandle = info.advanced(by: 16).load(as: XrAction.self)
        subactionPath = info.advanced(by: 24).load(as: XrPath.self)
    }
    let (result, handle) = runtime.createActionSpace(sessionHandle: session, actionHandle: actionHandle, subactionPath: subactionPath, poseInActionSpace: .identity)
    space.pointee = handle
    return result
}

// MARK: - Events

@_cdecl("xrPollEvent")
public func xrPollEvent(_ instance: XrInstance, _ eventData: UnsafeMutableRawPointer?) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    let (result, event) = runtime.pollEvent()
    if let event = event, let dataPtr = eventData {
        switch event {
        case .sessionStateChanged(let sessionHandle, let state):
            oxlog("xrPollEvent: sessionStateChanged state=\(state)")
            dataPtr.storeBytes(of: XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED, as: Int32.self)
            // XrEventDataSessionStateChanged: type(4) + pad(4) + next(8@8) + session(8@16) + state(4@24) + pad(4) + time(8@32)
            dataPtr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self) // next = NULL
            dataPtr.advanced(by: 16).storeBytes(of: sessionHandle, as: XrSession.self)
            dataPtr.advanced(by: 24).storeBytes(of: state, as: Int32.self)
            dataPtr.advanced(by: 32).storeBytes(of: monotonicTimeNanos(), as: XrTime.self)
        case .instanceLossPending:
            dataPtr.storeBytes(of: Int32(66), as: Int32.self)
        }
    }
    return result
}

// MARK: - Path

@_cdecl("xrStringToPath")
public func xrStringToPath(_ instance: XrInstance, _ pathString: UnsafePointer<CChar>, _ path: UnsafeMutablePointer<XrPath>) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    let str = String(cString: pathString)
    oxlog("xrStringToPath: \(str)")
    guard str.hasPrefix("/") else { return XR_ERROR_PATH_INVALID }
    path.pointee = runtime.internPath(str)
    return XR_SUCCESS
}

@_cdecl("xrPathToString")
public func xrPathToString(_ instance: XrInstance, _ path: XrPath, _ bufferCapacityInput: UInt32, _ bufferCountOutput: UnsafeMutablePointer<UInt32>, _ buffer: UnsafeMutablePointer<CChar>?) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    guard let str = runtime.pathString(path) else { return XR_ERROR_PATH_INVALID }
    bufferCountOutput.pointee = UInt32(str.utf8.count + 1)
    if bufferCapacityInput > 0, let buf = buffer { str.withCString { _ = strncpy(buf, $0, Int(bufferCapacityInput)) } }
    return XR_SUCCESS
}

// MARK: - View Configuration

// MARK: - Missing Function Stubs

@_cdecl("xrGetReferenceSpaceBoundsRect")
public func xrGetReferenceSpaceBoundsRect(_ session: XrSession, _ referenceSpaceType: Int32, _ bounds: UnsafeMutableRawPointer?) -> XrResult {
    // Return STAGE bounds as 2m x 2m
    if let ptr = bounds {
        ptr.storeBytes(of: Float(2.0), as: Float.self) // width
        ptr.advanced(by: 4).storeBytes(of: Float(2.0), as: Float.self) // height
    }
    return XR_SUCCESS
}

@_cdecl("xrGetViewConfigurationProperties")
public func xrGetViewConfigurationProperties(_ instance: XrInstance, _ systemId: XrSystemId, _ viewConfigurationType: Int32, _ configurationProperties: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrGetViewConfigurationProperties type=\(viewConfigurationType)")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    if let ptr = configurationProperties {
        // XrViewConfigurationProperties: type(4) + pad(4) + next(8) + viewConfigurationType(4@16) + fovMutable(4@20)
        ptr.storeBytes(of: XR_TYPE_VIEW_CONFIGURATION_PROPERTIES, as: Int32.self)
        ptr.advanced(by: 8).storeBytes(of: UInt64(0), as: UInt64.self)
        ptr.advanced(by: 16).storeBytes(of: XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, as: Int32.self)
        ptr.advanced(by: 20).storeBytes(of: XR_TRUE, as: XrBool32.self) // fovMutable
    }
    return XR_SUCCESS
}

@_cdecl("xrStructureTypeToString")
public func xrStructureTypeToString(_ instance: XrInstance, _ value: Int32, _ buffer: UnsafeMutablePointer<CChar>?) -> XrResult {
    if let buf = buffer {
        let str = "XR_TYPE_\(value)"
        str.withCString { _ = strncpy(buf, $0, 63) }
    }
    return XR_SUCCESS
}

@_cdecl("xrEnumerateBoundSourcesForAction")
public func xrEnumerateBoundSourcesForAction(_ session: XrSession, _ enumerateInfo: UnsafeRawPointer?, _ sourceCapacityInput: UInt32, _ sourceCountOutput: UnsafeMutablePointer<UInt32>, _ sources: UnsafeMutablePointer<XrPath>?) -> XrResult {
    sourceCountOutput.pointee = 0
    return XR_SUCCESS
}

@_cdecl("xrGetInputSourceLocalizedName")
public func xrGetInputSourceLocalizedName(_ session: XrSession, _ getInfo: UnsafeRawPointer?, _ bufferCapacityInput: UInt32, _ bufferCountOutput: UnsafeMutablePointer<UInt32>, _ buffer: UnsafeMutablePointer<CChar>?) -> XrResult {
    let name = "UnityDriver Input"
    bufferCountOutput.pointee = UInt32(name.utf8.count + 1)
    if bufferCapacityInput > 0, let buf = buffer { name.withCString { _ = strncpy(buf, $0, Int(bufferCapacityInput)) } }
    return XR_SUCCESS
}

@_cdecl("xrLocateSpaces")
public func xrLocateSpaces(_ session: XrSession, _ locateInfo: UnsafeRawPointer?, _ spaceLocations: UnsafeMutableRawPointer?) -> XrResult {
    return XR_ERROR_FUNCTION_UNSUPPORTED
}

@_cdecl("xrEnumerateViewConfigurations")
public func xrEnumerateViewConfigurations(_ instance: XrInstance, _ systemId: XrSystemId, _ capIn: UInt32, _ countOut: UnsafeMutablePointer<UInt32>, _ types: UnsafeMutablePointer<Int32>?) -> XrResult {
    oxlog("xrEnumerateViewConfigurations cap=\(capIn)")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    countOut.pointee = 1
    if capIn > 0, let p = types { p.pointee = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO }
    return XR_SUCCESS
}

@_cdecl("xrEnumerateEnvironmentBlendModes")
public func xrEnumerateEnvironmentBlendModes(_ instance: XrInstance, _ systemId: XrSystemId, _ viewConfigType: Int32, _ capIn: UInt32, _ countOut: UnsafeMutablePointer<UInt32>, _ modes: UnsafeMutablePointer<Int32>?) -> XrResult {
    oxlog("xrEnumerateEnvironmentBlendModes cap=\(capIn)")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    countOut.pointee = 1
    if capIn > 0, let p = modes { p.pointee = XR_ENVIRONMENT_BLEND_MODE_OPAQUE }
    return XR_SUCCESS
}

// MARK: - Graphics Requirements

@_cdecl("xrGetGraphicsRequirementsMetalKHR")
public func xrGetGraphicsRequirementsMetalKHR(_ instance: XrInstance, _ systemId: XrSystemId, _ graphicsRequirements: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrGetGraphicsRequirementsMetalKHR")
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    guard systemId != XR_NULL_SYSTEM_ID else { return XR_ERROR_SYSTEM_INVALID }
    if let ptr = graphicsRequirements {
        // XrGraphicsRequirementsMetalKHR: type(4) + pad(4) + next(8@8) + metalDevice(8@16)
        ptr.storeBytes(of: XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR, as: Int32.self)
        // Write the default Metal device pointer
        if let device = MTLCreateSystemDefaultDevice() {
            let devicePtr = Unmanaged.passUnretained(device as AnyObject).toOpaque()
            ptr.advanced(by: 16).storeBytes(of: devicePtr, as: UnsafeRawPointer.self)
        }
    }
    return XR_SUCCESS
}

/// KHRX2 variant — same implementation as KHR, Unity on macOS requests this name.
@_cdecl("xrGetMetalGraphicsRequirementsKHRX2")
public func xrGetMetalGraphicsRequirementsKHRX2(_ instance: XrInstance, _ systemId: XrSystemId, _ graphicsRequirements: UnsafeMutableRawPointer?) -> XrResult {
    xrGetGraphicsRequirementsMetalKHR(instance, systemId, graphicsRequirements)
}

// MARK: - Function Loader

/// xrGetInstanceProcAddr — the core OpenXR function loader.
/// Returns raw function pointers by name using dlsym on our own dylib.
@_cdecl("xrGetInstanceProcAddr")
public func xrGetInstanceProcAddr(_ instance: XrInstance, _ name: UnsafePointer<CChar>, _ function: UnsafeMutablePointer<UnsafeRawPointer?>) -> XrResult {
    oxlog("xrGetInstanceProcAddr: \(String(cString: name))")
    // Look up symbols in our own dylib (not global namespace, which would find the loader's trampolines)
    guard let handle = selfDylibHandle else {
        function.pointee = nil
        return XR_ERROR_RUNTIME_FAILURE
    }

    let funcPtr = dlsym(handle, name)
    if let ptr = funcPtr {
        function.pointee = UnsafeRawPointer(ptr)
        return XR_SUCCESS
    }

    function.pointee = nil
    return XR_ERROR_FUNCTION_UNSUPPORTED
}

/// xrNegotiateLoaderRuntimeInterface — called by the OpenXR loader to verify
/// runtime compatibility and get the xrGetInstanceProcAddr function pointer.
@_cdecl("xrNegotiateLoaderRuntimeInterface")
public func xrNegotiateLoaderRuntimeInterface(_ loaderInfo: UnsafeRawPointer?, _ runtimeRequest: UnsafeMutableRawPointer?) -> XrResult {
    oxlog("xrNegotiateLoaderRuntimeInterface ENTER")
    // XrNegotiateRuntimeRequest layout:
    //   structType(4@0) + structVersion(4@4) + structSize(8@8) +
    //   runtimeInterfaceVersion(8@16) + runtimeApiVersion(8@24) + getInstanceProcAddr(8@32)
    guard let request = runtimeRequest else { return XR_ERROR_RUNTIME_FAILURE }

    // Set runtime interface version (1 = current)
    request.advanced(by: 16).storeBytes(of: UInt64(1), as: UInt64.self)
    // Set runtime API version: XR_MAKE_VERSION(1, 1, 0)
    let apiVersion: UInt64 = (1 << 48) | (1 << 32) | 0
    request.advanced(by: 24).storeBytes(of: apiVersion, as: UInt64.self)

    // Set getInstanceProcAddr function pointer at offset 32
    // Use our own dylib handle to avoid finding the loader's trampoline
    guard let ourHandle = selfDylibHandle else {
        oxlog("xrNegotiate: selfDylibHandle is nil!")
        return XR_ERROR_RUNTIME_FAILURE
    }
    guard let funcPtr = dlsym(ourHandle, "xrGetInstanceProcAddr") else {
        oxlog("xrNegotiate: dlsym for xrGetInstanceProcAddr failed")
        return XR_ERROR_RUNTIME_FAILURE
    }
    request.advanced(by: 32).storeBytes(of: UnsafeRawPointer(funcPtr), as: UnsafeRawPointer.self)

    oxlog("xrNegotiateLoaderRuntimeInterface EXIT OK")
    return XR_SUCCESS
}
