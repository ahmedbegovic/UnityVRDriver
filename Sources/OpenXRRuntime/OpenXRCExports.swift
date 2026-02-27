/// C-callable OpenXR 1.0 API exports via @_cdecl.
///
/// These functions form the ABI-stable C surface of `libunitydriver_openxr.dylib`.
/// All struct pointer parameters use `UnsafeMutableRawPointer?` because Swift structs
/// aren't directly representable in C — data is read/written via raw memory access.

import Foundation

private let runtime = OpenXRRuntimeEngine.shared

// MARK: - Instance Lifecycle

@_cdecl("xrCreateInstance")
public func xrCreateInstance(
    _ createInfo: UnsafeRawPointer?,
    _ instance: UnsafeMutablePointer<XrInstance>
) -> XrResult {
    let appName = "OpenXRApp"
    let appVersion: UInt32 = 1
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
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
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
    let (result, id) = runtime.getSystem(instanceHandle: instance, formFactor: XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY)
    systemId.pointee = id
    return result
}

@_cdecl("xrGetSystemProperties")
public func xrGetSystemProperties(_ instance: XrInstance, _ systemId: XrSystemId, _ properties: UnsafeMutableRawPointer?) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    guard systemId != XR_NULL_SYSTEM_ID else { return XR_ERROR_SYSTEM_INVALID }
    return XR_SUCCESS
}

// MARK: - Session

@_cdecl("xrCreateSession")
public func xrCreateSession(_ instance: XrInstance, _ createInfo: UnsafeRawPointer?, _ session: UnsafeMutablePointer<XrSession>) -> XrResult {
    let systemId: XrSystemId = 1
    let (result, handle) = runtime.createSession(instanceHandle: instance, systemId: systemId)
    session.pointee = handle
    return result
}

@_cdecl("xrDestroySession")
public func xrDestroySession(_ session: XrSession) -> XrResult { runtime.destroySession(session) }

@_cdecl("xrBeginSession")
public func xrBeginSession(_ session: XrSession, _ beginInfo: UnsafeRawPointer?) -> XrResult { runtime.beginSession(session) }

@_cdecl("xrEndSession")
public func xrEndSession(_ session: XrSession) -> XrResult { runtime.endSession(session) }

@_cdecl("xrRequestExitSession")
public func xrRequestExitSession(_ session: XrSession) -> XrResult { runtime.requestExitSession(session) }

// MARK: - Frame Loop

@_cdecl("xrWaitFrame")
public func xrWaitFrame(_ session: XrSession, _ frameWaitInfo: UnsafeRawPointer?, _ frameStateOut: UnsafeMutableRawPointer?) -> XrResult {
    let (result, state) = runtime.waitFrame(session)
    guard let ptr = frameStateOut else { return result }
    // XrFrameState layout: type(4) + next(8) + predictedDisplayTime(8) + predictedDisplayPeriod(8) + shouldRender(4)
    ptr.storeBytes(of: state.type, as: Int32.self)
    ptr.advanced(by: 12).storeBytes(of: state.predictedDisplayTime, as: XrTime.self)
    ptr.advanced(by: 20).storeBytes(of: state.predictedDisplayPeriod, as: XrDuration.self)
    ptr.advanced(by: 28).storeBytes(of: state.shouldRender, as: XrBool32.self)
    return result
}

@_cdecl("xrBeginFrame")
public func xrBeginFrame(_ session: XrSession, _ frameBeginInfo: UnsafeRawPointer?) -> XrResult { runtime.beginFrame(session) }

@_cdecl("xrEndFrame")
public func xrEndFrame(_ session: XrSession, _ frameEndInfo: UnsafeRawPointer?) -> XrResult { runtime.endFrame(session) }

// MARK: - Views

@_cdecl("xrEnumerateViewConfigurationViews")
public func xrEnumerateViewConfigurationViews(
    _ instance: XrInstance, _ systemId: XrSystemId, _ viewConfigType: Int32,
    _ viewCapacityInput: UInt32, _ viewCountOutput: UnsafeMutablePointer<UInt32>,
    _ views: UnsafeMutableRawPointer?
) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    viewCountOutput.pointee = 2
    if viewCapacityInput == 0 { return XR_SUCCESS }
    if let viewsPtr = views {
        let stride = 36
        for i in 0..<min(Int(viewCapacityInput), 2) {
            let p = viewsPtr.advanced(by: i * stride)
            p.storeBytes(of: XR_TYPE_VIEW_CONFIGURATION_VIEW, as: Int32.self)
            p.advanced(by: 12).storeBytes(of: UInt32(2064), as: UInt32.self)
            p.advanced(by: 16).storeBytes(of: UInt32(2064), as: UInt32.self)
            p.advanced(by: 20).storeBytes(of: UInt32(2208), as: UInt32.self)
            p.advanced(by: 24).storeBytes(of: UInt32(2208), as: UInt32.self)
            p.advanced(by: 28).storeBytes(of: UInt32(1), as: UInt32.self)
            p.advanced(by: 32).storeBytes(of: UInt32(1), as: UInt32.self)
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
        displayTime = info.advanced(by: 16).load(as: XrTime.self)
        spaceHandle = info.advanced(by: 24).load(as: XrSpace.self)
    }

    let (result, flags, viewArray) = runtime.locateViews(
        sessionHandle: session, displayTime: displayTime, spaceHandle: spaceHandle
    )
    viewCountOutput.pointee = UInt32(viewArray.count)

    if let viewStatePtr = viewState {
        viewStatePtr.advanced(by: 16).storeBytes(of: flags, as: XrFlags64.self)
    }

    // Write XrView structs via raw memory
    // XrView layout: type(4) + next(8) + pose.orientation(16) + pose.position(12) + fov(16)
    if viewCapacityInput > 0, let viewsPtr = views {
        let viewStride = 56
        for i in 0..<min(Int(viewCapacityInput), viewArray.count) {
            let v = viewArray[i]
            let p = viewsPtr.advanced(by: i * viewStride)
            p.storeBytes(of: XR_TYPE_VIEW, as: Int32.self)
            // pose.orientation (xyzw)
            p.advanced(by: 12).storeBytes(of: v.pose.orientation.x, as: Float.self)
            p.advanced(by: 16).storeBytes(of: v.pose.orientation.y, as: Float.self)
            p.advanced(by: 20).storeBytes(of: v.pose.orientation.z, as: Float.self)
            p.advanced(by: 24).storeBytes(of: v.pose.orientation.w, as: Float.self)
            // pose.position (xyz)
            p.advanced(by: 28).storeBytes(of: v.pose.position.x, as: Float.self)
            p.advanced(by: 32).storeBytes(of: v.pose.position.y, as: Float.self)
            p.advanced(by: 36).storeBytes(of: v.pose.position.z, as: Float.self)
            // fov (left, right, up, down)
            p.advanced(by: 40).storeBytes(of: v.fov.angleLeft, as: Float.self)
            p.advanced(by: 44).storeBytes(of: v.fov.angleRight, as: Float.self)
            p.advanced(by: 48).storeBytes(of: v.fov.angleUp, as: Float.self)
            p.advanced(by: 52).storeBytes(of: v.fov.angleDown, as: Float.self)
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
    // XrSpaceLocation layout: type(4) + next(8) + locationFlags(8) + pose.orientation(16) + pose.position(12)
    ptr.storeBytes(of: XR_TYPE_SPACE_LOCATION, as: Int32.self)
    ptr.advanced(by: 12).storeBytes(of: loc.locationFlags, as: XrFlags64.self)
    ptr.advanced(by: 20).storeBytes(of: loc.pose.orientation.x, as: Float.self)
    ptr.advanced(by: 24).storeBytes(of: loc.pose.orientation.y, as: Float.self)
    ptr.advanced(by: 28).storeBytes(of: loc.pose.orientation.z, as: Float.self)
    ptr.advanced(by: 32).storeBytes(of: loc.pose.orientation.w, as: Float.self)
    ptr.advanced(by: 36).storeBytes(of: loc.pose.position.x, as: Float.self)
    ptr.advanced(by: 40).storeBytes(of: loc.pose.position.y, as: Float.self)
    ptr.advanced(by: 44).storeBytes(of: loc.pose.position.z, as: Float.self)
    return result
}

// MARK: - Swapchain

@_cdecl("xrEnumerateSwapchainFormats")
public func xrEnumerateSwapchainFormats(
    _ session: XrSession, _ formatCapacityInput: UInt32,
    _ formatCountOutput: UnsafeMutablePointer<UInt32>, _ formats: UnsafeMutablePointer<Int64>?
) -> XrResult {
    let (result, fmts) = runtime.enumerateSwapchainFormats(session)
    formatCountOutput.pointee = UInt32(fmts.count)
    if formatCapacityInput > 0, let ptr = formats {
        for i in 0..<min(Int(formatCapacityInput), fmts.count) { ptr[i] = fmts[i] }
    }
    return result
}

@_cdecl("xrCreateSwapchain")
public func xrCreateSwapchain(_ session: XrSession, _ createInfo: UnsafeRawPointer?, _ swapchain: UnsafeMutablePointer<XrSwapchain>) -> XrResult {
    var width: UInt32 = 2064, height: UInt32 = 2208, format: Int64 = 80
    if let info = createInfo {
        format = info.advanced(by: 28).load(as: Int64.self)
        width = info.advanced(by: 40).load(as: UInt32.self)
        height = info.advanced(by: 44).load(as: UInt32.self)
    }
    let (result, handle) = runtime.createSwapchain(sessionHandle: session, width: Int(width), height: Int(height), format: format, arraySize: 1, sampleCount: 1)
    swapchain.pointee = handle
    return result
}

@_cdecl("xrDestroySwapchain")
public func xrDestroySwapchain(_ swapchain: XrSwapchain) -> XrResult { runtime.destroySwapchain(swapchain) }

@_cdecl("xrAcquireSwapchainImage")
public func xrAcquireSwapchainImage(_ swapchain: XrSwapchain, _ acquireInfo: UnsafeRawPointer?, _ index: UnsafeMutablePointer<UInt32>) -> XrResult {
    let (result, idx) = runtime.acquireSwapchainImage(swapchain)
    index.pointee = idx
    return result
}

@_cdecl("xrWaitSwapchainImage")
public func xrWaitSwapchainImage(_ swapchain: XrSwapchain, _ waitInfo: UnsafeRawPointer?) -> XrResult {
    runtime.waitSwapchainImage(swapchain, timeout: XR_INFINITE_DURATION)
}

@_cdecl("xrReleaseSwapchainImage")
public func xrReleaseSwapchainImage(_ swapchain: XrSwapchain, _ releaseInfo: UnsafeRawPointer?) -> XrResult {
    runtime.releaseSwapchainImage(swapchain)
}

@_cdecl("xrEnumerateSwapchainImages")
public func xrEnumerateSwapchainImages(_ swapchain: XrSwapchain, _ imageCapacityInput: UInt32, _ imageCountOutput: UnsafeMutablePointer<UInt32>, _ images: UnsafeMutableRawPointer?) -> XrResult {
    guard let sc = runtime.handles.resolve(swapchain, as: OpenXRSwapchain.self) else { return XR_ERROR_HANDLE_INVALID }
    imageCountOutput.pointee = UInt32(sc.imageCount)
    if imageCapacityInput > 0, let imagesPtr = images {
        for i in 0..<min(Int(imageCapacityInput), sc.imageCount) {
            if let renderer = sc.session.renderer {
                let texture = renderer.frameCapture.texture(at: i)
                let entryPtr = imagesPtr.advanced(by: i * 20)
                entryPtr.storeBytes(of: XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR, as: Int32.self)
                let texturePtr = Unmanaged.passUnretained(texture as AnyObject).toOpaque()
                entryPtr.advanced(by: 12).storeBytes(of: texturePtr, as: UnsafeRawPointer.self)
            }
        }
    }
    return XR_SUCCESS
}

// MARK: - Actions

@_cdecl("xrCreateActionSet")
public func xrCreateActionSet(_ instance: XrInstance, _ createInfo: UnsafeRawPointer?, _ actionSet: UnsafeMutablePointer<XrActionSet>) -> XrResult {
    let (result, handle) = runtime.createActionSet(name: "default", localizedName: "Default Action Set", priority: 0)
    actionSet.pointee = handle
    return result
}

@_cdecl("xrDestroyActionSet")
public func xrDestroyActionSet(_ actionSet: XrActionSet) -> XrResult { runtime.destroyActionSet(actionSet) }

@_cdecl("xrCreateAction")
public func xrCreateAction(_ actionSet: XrActionSet, _ createInfo: UnsafeRawPointer?, _ action: UnsafeMutablePointer<XrAction>) -> XrResult {
    var actionType: Int32 = XR_ACTION_TYPE_BOOLEAN_INPUT
    if let info = createInfo { actionType = info.advanced(by: 16).load(as: Int32.self) }
    let (result, handle) = runtime.createAction(actionSetHandle: actionSet, name: "action", localizedName: "Action", actionType: actionType, subactionPaths: [])
    action.pointee = handle
    return result
}

@_cdecl("xrDestroyAction")
public func xrDestroyAction(_ action: XrAction) -> XrResult { runtime.destroyAction(action) }

@_cdecl("xrAttachSessionActionSets")
public func xrAttachSessionActionSets(_ session: XrSession, _ attachInfo: UnsafeRawPointer?) -> XrResult {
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
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_BOOLEAN, as: Int32.self)
        ptr.advanced(by: 12).storeBytes(of: state.currentState, as: XrBool32.self)
        ptr.advanced(by: 16).storeBytes(of: state.changedSinceLastSync, as: XrBool32.self)
        ptr.advanced(by: 20).storeBytes(of: state.lastChangeTime, as: XrTime.self)
        ptr.advanced(by: 28).storeBytes(of: state.isActive, as: XrBool32.self)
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
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_FLOAT, as: Int32.self)
        ptr.advanced(by: 12).storeBytes(of: state.currentState, as: Float.self)
        ptr.advanced(by: 16).storeBytes(of: state.changedSinceLastSync, as: XrBool32.self)
        ptr.advanced(by: 20).storeBytes(of: state.lastChangeTime, as: XrTime.self)
        ptr.advanced(by: 28).storeBytes(of: state.isActive, as: XrBool32.self)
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
        ptr.storeBytes(of: XR_TYPE_ACTION_STATE_POSE, as: Int32.self)
        ptr.advanced(by: 12).storeBytes(of: state.isActive, as: XrBool32.self)
    }
    return result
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
            dataPtr.storeBytes(of: XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED, as: Int32.self)
            dataPtr.advanced(by: 12).storeBytes(of: sessionHandle, as: XrSession.self)
            dataPtr.advanced(by: 20).storeBytes(of: state, as: Int32.self)
            dataPtr.advanced(by: 24).storeBytes(of: Int64(mach_absolute_time()), as: XrTime.self)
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

@_cdecl("xrEnumerateViewConfigurations")
public func xrEnumerateViewConfigurations(_ instance: XrInstance, _ systemId: XrSystemId, _ capIn: UInt32, _ countOut: UnsafeMutablePointer<UInt32>, _ types: UnsafeMutablePointer<Int32>?) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    countOut.pointee = 1
    if capIn > 0, let p = types { p.pointee = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO }
    return XR_SUCCESS
}

@_cdecl("xrEnumerateEnvironmentBlendModes")
public func xrEnumerateEnvironmentBlendModes(_ instance: XrInstance, _ systemId: XrSystemId, _ viewConfigType: Int32, _ capIn: UInt32, _ countOut: UnsafeMutablePointer<UInt32>, _ modes: UnsafeMutablePointer<Int32>?) -> XrResult {
    guard runtime.handles.resolve(instance, as: OpenXRInstance.self) != nil else { return XR_ERROR_HANDLE_INVALID }
    countOut.pointee = 1
    if capIn > 0, let p = modes { p.pointee = XR_ENVIRONMENT_BLEND_MODE_OPAQUE }
    return XR_SUCCESS
}

// MARK: - Function Loader

/// xrGetInstanceProcAddr — the core OpenXR function loader.
/// Returns raw function pointers by name using dlsym on our own dylib.
@_cdecl("xrGetInstanceProcAddr")
public func xrGetInstanceProcAddr(_ instance: XrInstance, _ name: UnsafePointer<CChar>, _ function: UnsafeMutablePointer<UnsafeRawPointer?>) -> XrResult {
    // Use dlsym to look up our @_cdecl-exported functions by name
    guard let handle = dlopen(nil, RTLD_LAZY) else {
        function.pointee = nil
        return XR_ERROR_RUNTIME_FAILURE
    }
    defer { dlclose(handle) }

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
    if let request = runtimeRequest {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return XR_ERROR_RUNTIME_FAILURE }
        defer { dlclose(handle) }
        if let funcPtr = dlsym(handle, "xrGetInstanceProcAddr") {
            request.advanced(by: 24).storeBytes(of: UnsafeRawPointer(funcPtr), as: UnsafeRawPointer.self)
        }
    }
    return XR_SUCCESS
}
