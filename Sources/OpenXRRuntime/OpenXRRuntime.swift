import Foundation
import os
import simd
import Metal
import CoreMedia
import TrackingSystem
import MetalRenderer
import VideoEncoder
import QuestTransport

// MARK: - Handle Registry

/// Thread-safe handle allocator and object registry for OpenXR handles.
final class HandleRegistry: @unchecked Sendable {
    private var nextHandle: UInt64 = 1
    private var objects: [UInt64: AnyObject] = [:]
    private let lock = NSLock()

    func allocate<T: AnyObject>(_ object: T) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let handle = nextHandle
        nextHandle += 1
        objects[handle] = object
        return handle
    }

    func resolve<T: AnyObject>(_ handle: UInt64, as type: T.Type) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return objects[handle] as? T
    }

    func remove(_ handle: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        objects.removeValue(forKey: handle)
    }
}

// MARK: - Runtime Singleton

/// The UnityDriver OpenXR Runtime — bridges OpenXR 1.0 API calls to Swift subsystems.
///
/// This class manages the lifecycle of all OpenXR objects (instances, sessions,
/// spaces, swapchains, action sets) and routes calls to the underlying
/// TrackingManager, Renderer, and VRSession.
public final class OpenXRRuntimeEngine: @unchecked Sendable {
    static let shared = OpenXRRuntimeEngine()

    let logger = Logger(subsystem: "com.unitydriver", category: "openxr")
    let handles = HandleRegistry()

    // Path interning
    private var pathStrings: [String: XrPath] = [:]
    private var pathLookup: [XrPath: String] = [:]
    private var nextPathId: XrPath = 1
    private let pathLock = NSLock()

    // Event queue
    private var eventQueue: [OpenXREvent] = []
    private let eventLock = NSLock()

    // Metal graphics binding from Unity
    private(set) var metalCommandQueue: (any MTLCommandQueue)?

    private init() {}

    func setMetalCommandQueue(_ queue: any MTLCommandQueue) {
        metalCommandQueue = queue
        logger.info("Metal command queue set from graphics binding (device: \(queue.device.name))")
    }

    // MARK: - Path Interning

    func internPath(_ string: String) -> XrPath {
        pathLock.lock()
        defer { pathLock.unlock() }
        if let existing = pathStrings[string] { return existing }
        let path = nextPathId
        nextPathId += 1
        pathStrings[string] = path
        pathLookup[path] = string
        return path
    }

    func pathString(_ path: XrPath) -> String? {
        pathLock.lock()
        defer { pathLock.unlock() }
        return pathLookup[path]
    }

    // MARK: - Event Queue

    func enqueueEvent(_ event: OpenXREvent) {
        eventLock.lock()
        defer { eventLock.unlock() }
        eventQueue.append(event)
    }

    func dequeueEvent() -> OpenXREvent? {
        eventLock.lock()
        defer { eventLock.unlock() }
        return eventQueue.isEmpty ? nil : eventQueue.removeFirst()
    }
}

// MARK: - OpenXR Object Classes

/// Represents an XrInstance — the top-level OpenXR object.
final class OpenXRInstance {
    let applicationName: String
    let applicationVersion: UInt32
    var systemId: XrSystemId = XR_NULL_SYSTEM_ID
    var sessions: [UInt64] = []

    init(applicationName: String, applicationVersion: UInt32) {
        self.applicationName = applicationName
        self.applicationVersion = applicationVersion
    }
}

/// Represents an XrSession — an active VR session bound to a system.
final class OpenXRSession {
    let instance: OpenXRInstance
    var state: Int32 = XR_SESSION_STATE_IDLE
    var isRunning: Bool = false
    var frameActive: Bool = false

    // Underlying subsystems
    var trackingManager: TrackingManager?
    var renderer: Renderer?

    // Frame timing
    var frameIndex: UInt64 = 0
    var displayPeriodNanos: Int64 = 11_111_111 // ~90Hz

    // Transport and encoding for streaming to Quest
    var videoEncoder: VideoEncoderSession?
    var framePacketizer: FramePacketizer?
    var transportManager: TransportManager?

    // Attached action sets
    var attachedActionSets: [UInt64] = []
    var actionSetsAttached: Bool = false

    init(instance: OpenXRInstance) {
        self.instance = instance
    }

    var predictedDisplayTimeNanos: XrTime {
        // Current time + one frame period as prediction target
        Int64(mach_absolute_time()) + displayPeriodNanos
    }
}

/// Represents an XrSpace — a coordinate frame (VIEW, LOCAL, STAGE, or action space).
final class OpenXRSpace {
    enum SpaceType {
        case reference(Int32) // XR_REFERENCE_SPACE_TYPE_*
        case action(XrAction, XrPath) // pose action + subaction path
    }

    let session: OpenXRSession
    let spaceType: SpaceType
    let poseInReferenceSpace: XrPosef

    init(session: OpenXRSession, spaceType: SpaceType, pose: XrPosef = .identity) {
        self.session = session
        self.spaceType = spaceType
        self.poseInReferenceSpace = pose
    }
}

/// Represents an XrSwapchain — a queue of GPU images for rendering.
final class OpenXRSwapchain {
    let session: OpenXRSession
    let width: Int
    let height: Int
    let format: Int64
    let imageCount: Int

    var acquiredIndex: Int? = nil
    var waitedIndex: Int? = nil

    init(session: OpenXRSession, width: Int, height: Int, format: Int64, imageCount: Int) {
        self.session = session
        self.width = width
        self.height = height
        self.format = format
        self.imageCount = imageCount
    }
}

/// Represents an XrActionSet — a group of related input actions.
final class OpenXRActionSet {
    let name: String
    let localizedName: String
    let priority: UInt32
    var actions: [UInt64] = []

    init(name: String, localizedName: String, priority: UInt32) {
        self.name = name
        self.localizedName = localizedName
        self.priority = priority
    }
}

/// Represents an XrAction — a single input or output action.
final class OpenXRAction {
    let name: String
    let localizedName: String
    let actionType: Int32
    let subactionPaths: [XrPath]
    let actionSetHandle: UInt64

    init(name: String, localizedName: String, actionType: Int32,
         subactionPaths: [XrPath], actionSetHandle: UInt64) {
        self.name = name
        self.localizedName = localizedName
        self.actionType = actionType
        self.subactionPaths = subactionPaths
        self.actionSetHandle = actionSetHandle
    }
}

// MARK: - Events

enum OpenXREvent {
    case sessionStateChanged(session: UInt64, state: Int32)
    case instanceLossPending
}

// MARK: - Runtime API Implementation

extension OpenXRRuntimeEngine {

    // MARK: Instance

    func createInstance(applicationName: String, applicationVersion: UInt32) -> (XrResult, XrInstance) {
        let instance = OpenXRInstance(
            applicationName: applicationName,
            applicationVersion: applicationVersion
        )
        let handle = handles.allocate(instance)
        logger.info("OpenXR instance created: '\(applicationName)' v\(applicationVersion)")
        return (XR_SUCCESS, handle)
    }

    func destroyInstance(_ instanceHandle: XrInstance) -> XrResult {
        guard let instance = handles.resolve(instanceHandle, as: OpenXRInstance.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        // Destroy all child sessions
        for sessionHandle in instance.sessions {
            _ = destroySession(sessionHandle)
        }
        handles.remove(instanceHandle)
        logger.info("OpenXR instance destroyed")
        return XR_SUCCESS
    }

    // MARK: System

    func getSystem(instanceHandle: XrInstance, formFactor: Int32) -> (XrResult, XrSystemId) {
        guard handles.resolve(instanceHandle, as: OpenXRInstance.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_SYSTEM_ID)
        }
        guard formFactor == XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY else {
            return (XR_ERROR_SYSTEM_INVALID, XR_NULL_SYSTEM_ID)
        }
        // System ID 1 = Quest headset connected via UnityDriver
        let systemId: XrSystemId = 1
        return (XR_SUCCESS, systemId)
    }

    // MARK: Session

    func createSession(instanceHandle: XrInstance, systemId: XrSystemId) -> (XrResult, XrSession) {
        guard let instance = handles.resolve(instanceHandle, as: OpenXRInstance.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }
        guard systemId != XR_NULL_SYSTEM_ID else {
            return (XR_ERROR_SYSTEM_INVALID, XR_NULL_HANDLE)
        }

        let session = OpenXRSession(instance: instance)

        // Initialize subsystems
        do {
            session.trackingManager = TrackingManager()
            session.renderer = try Renderer()
        } catch {
            logger.error("Failed to initialize subsystems: \(error.localizedDescription)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        // Initialize transport and encoding pipeline
        let transport = TransportManager()
        session.transportManager = transport

        let encoder = VideoEncoderSession()
        session.videoEncoder = encoder

        let packetizer = FramePacketizer()
        session.framePacketizer = packetizer

        // Wire encoder output → packetize → send via transport
        var frameCounter: UInt64 = 0
        encoder.onEncodedFrame = { [weak session] sampleBuffer, presentationTime in
            guard let session = session,
                  let packetizer = session.framePacketizer,
                  let transport = session.transportManager else { return }

            frameCounter += 1
            let poseTimestamp = session.trackingManager?.currentHeadPose.timestamp ?? 0
            let packets = packetizer.packetize(
                sampleBuffer: sampleBuffer,
                frameIndex: frameCounter,
                poseTimestamp: poseTimestamp,
                sequenceBase: UInt32(frameCounter * 100)
            )

            Task {
                for packet in packets {
                    let wireData = packet.serialize()
                    do {
                        try await transport.sendPacket(
                            type: .videoFrame,
                            payload: wireData,
                            channel: .video,
                            priority: .normal
                        )
                    } catch {
                        // Transport error — request IDR on next opportunity
                        encoder.forceIDR()
                    }
                }
            }
        }

        // Start TCP server listening for Quest connection in background
        Task {
            do {
                self.logger.info("Starting TCP server for Quest connection...")
                try await transport.listenForConnection()
                try await transport.performHandshake()

                // Configure video encoder with transport-negotiated settings
                try encoder.configure()

                // Configure renderer for the connected Quest's resolution
                try session.renderer?.configure(
                    eyeWidth: 2064,
                    eyeHeight: 2208
                )

                // Start receiving tracking data from Quest
                self.startTrackingReceiver(session: session, transport: transport)

                self.logger.info("Quest connected — streaming pipeline ready")
            } catch {
                self.logger.error("Transport setup failed: \(error.localizedDescription)")
            }
        }

        let handle = handles.allocate(session)
        instance.sessions.append(handle)

        // Transition to IDLE → READY
        session.state = XR_SESSION_STATE_IDLE
        enqueueEvent(.sessionStateChanged(session: handle, state: XR_SESSION_STATE_IDLE))
        enqueueEvent(.sessionStateChanged(session: handle, state: XR_SESSION_STATE_READY))

        logger.info("OpenXR session created (handle: \(handle))")
        return (XR_SUCCESS, handle)
    }

    /// Receive tracking data from Quest and feed into TrackingManager.
    private func startTrackingReceiver(session: OpenXRSession, transport: TransportManager) {
        let trackingStream = transport.receiveChannel(.tracking)
        Task {
            for await data in trackingStream {
                // Channel data includes QLNK header (16 bytes) + payload
                guard data.count >= QuestPacketHeader.size else { continue }
                guard let header = QuestPacketHeader.deserialize(from: data) else { continue }
                let payloadStart = QuestPacketHeader.size
                let payload = data.subdata(in: payloadStart..<data.count)
                session.trackingManager?.processTrackingData(payload, packetType: header.type.rawValue)
            }
        }
    }

    func beginSession(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard session.state == XR_SESSION_STATE_READY else {
            return XR_ERROR_SESSION_NOT_READY
        }

        session.isRunning = true
        session.state = XR_SESSION_STATE_SYNCHRONIZED
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_SYNCHRONIZED))
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_VISIBLE))
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_FOCUSED))

        logger.info("OpenXR session begun")
        return XR_SUCCESS
    }

    func endSession(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard session.state == XR_SESSION_STATE_STOPPING else {
            return XR_ERROR_SESSION_NOT_STOPPING
        }

        session.isRunning = false
        session.state = XR_SESSION_STATE_IDLE
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_IDLE))

        logger.info("OpenXR session ended")
        return XR_SUCCESS
    }

    func requestExitSession(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }

        session.state = XR_SESSION_STATE_STOPPING
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_STOPPING))

        return XR_SUCCESS
    }

    func destroySession(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        // Tear down transport and encoder
        if let transport = session.transportManager {
            Task { await transport.disconnect() }
        }
        session.videoEncoder = nil
        session.framePacketizer = nil
        session.transportManager = nil
        handles.remove(sessionHandle)
        logger.info("OpenXR session destroyed")
        return XR_SUCCESS
    }

    // MARK: Frame Loop

    func waitFrame(_ sessionHandle: XrSession) -> (XrResult, XrFrameState) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrFrameState())
        }
        guard session.isRunning else {
            return (XR_ERROR_SESSION_NOT_RUNNING, XrFrameState())
        }

        var state = XrFrameState()
        state.predictedDisplayTime = session.predictedDisplayTimeNanos
        state.predictedDisplayPeriod = session.displayPeriodNanos
        state.shouldRender = session.state == XR_SESSION_STATE_VISIBLE ||
                              session.state == XR_SESSION_STATE_FOCUSED ? XR_TRUE : XR_FALSE

        return (XR_SUCCESS, state)
    }

    func beginFrame(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard session.isRunning else {
            return XR_ERROR_SESSION_NOT_RUNNING
        }
        session.frameActive = true
        session.frameIndex += 1
        return XR_SUCCESS
    }

    func endFrame(_ sessionHandle: XrSession) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard session.frameActive else {
            return XR_ERROR_CALL_ORDER_INVALID
        }
        session.frameActive = false
        return XR_SUCCESS
    }

    /// Called from xrEndFrame after parsing the submitted composition layers.
    /// Reads the swapchain texture and feeds it to the video encoder for streaming to Quest.
    func captureSubmittedFrame(sessionHandle: XrSession, swapchainHandle: XrSwapchain) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else { return }
        guard handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) != nil else { return }
        guard let renderer = session.renderer else { return }

        // Get the last released swapchain image index for capture
        let frameIndex = session.frameIndex
        let textureIndex = Int(frameIndex % 3) // Triple-buffered

        // Get the zero-copy CVPixelBuffer from the frame capture system
        let pixelBuffer = renderer.frameCapture.pixelBuffer(at: textureIndex)

        // Feed to the video encoder if the session has one configured
        if let encoder = session.videoEncoder {
            let pts = CMTime(value: Int64(frameIndex), timescale: CMTimeScale(90))
            let poseTimestamp = session.trackingManager?.currentHeadPose.timestamp ?? 0
            encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts, poseTimestamp: poseTimestamp)
        }
    }

    // MARK: Views

    func locateViews(sessionHandle: XrSession, displayTime: XrTime,
                     spaceHandle: XrSpace) -> (XrResult, XrFlags64, [XrView]) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, 0, [])
        }
        guard handles.resolve(spaceHandle, as: OpenXRSpace.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, 0, [])
        }

        let tracking = session.trackingManager ?? TrackingManager()
        let pose = tracking.predictedPose(displayTime: UInt64(bitPattern: displayTime))

        let ipd: Float = 0.063
        let halfFovRad = Float.pi / 4.0

        // Left eye view
        var leftView = XrView()
        leftView.pose = XrPosef(headPose: pose)
        leftView.pose.position.x -= ipd / 2.0
        leftView.fov = XrFovf(
            angleLeft: -halfFovRad, angleRight: halfFovRad,
            angleUp: halfFovRad, angleDown: -halfFovRad
        )

        // Right eye view
        var rightView = XrView()
        rightView.pose = XrPosef(headPose: pose)
        rightView.pose.position.x += ipd / 2.0
        rightView.fov = XrFovf(
            angleLeft: -halfFovRad, angleRight: halfFovRad,
            angleUp: halfFovRad, angleDown: -halfFovRad
        )

        let viewFlags = XR_VIEW_STATE_ORIENTATION_VALID_BIT |
                         XR_VIEW_STATE_POSITION_VALID_BIT |
                         XR_VIEW_STATE_ORIENTATION_TRACKED_BIT |
                         XR_VIEW_STATE_POSITION_TRACKED_BIT

        return (XR_SUCCESS, viewFlags, [leftView, rightView])
    }

    // MARK: Spaces

    func createReferenceSpace(sessionHandle: XrSession, referenceSpaceType: Int32,
                               poseInReferenceSpace: XrPosef) -> (XrResult, XrSpace) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }

        let supported: [Int32] = [
            XR_REFERENCE_SPACE_TYPE_VIEW,
            XR_REFERENCE_SPACE_TYPE_LOCAL,
            XR_REFERENCE_SPACE_TYPE_STAGE
        ]
        guard supported.contains(referenceSpaceType) else {
            return (XR_ERROR_REFERENCE_SPACE_UNSUPPORTED, XR_NULL_HANDLE)
        }

        let space = OpenXRSpace(
            session: session,
            spaceType: .reference(referenceSpaceType),
            pose: poseInReferenceSpace
        )
        let handle = handles.allocate(space)
        return (XR_SUCCESS, handle)
    }

    func createActionSpace(sessionHandle: XrSession, actionHandle: XrAction,
                            subactionPath: XrPath,
                            poseInActionSpace: XrPosef) -> (XrResult, XrSpace) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }
        guard handles.resolve(actionHandle, as: OpenXRAction.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }

        let space = OpenXRSpace(
            session: session,
            spaceType: .action(actionHandle, subactionPath),
            pose: poseInActionSpace
        )
        let handle = handles.allocate(space)
        return (XR_SUCCESS, handle)
    }

    func locateSpace(spaceHandle: XrSpace, baseSpaceHandle: XrSpace,
                     time: XrTime) -> (XrResult, XrSpaceLocation) {
        guard let space = handles.resolve(spaceHandle, as: OpenXRSpace.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrSpaceLocation())
        }
        guard handles.resolve(baseSpaceHandle, as: OpenXRSpace.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, XrSpaceLocation())
        }

        var location = XrSpaceLocation()

        switch space.spaceType {
        case .reference(let refType):
            switch refType {
            case XR_REFERENCE_SPACE_TYPE_VIEW:
                let tracking = space.session.trackingManager ?? TrackingManager()
                let pose = tracking.predictedPose(displayTime: UInt64(bitPattern: time))
                location.pose = XrPosef(headPose: pose)
                location.locationFlags = XR_SPACE_LOCATION_ORIENTATION_VALID_BIT |
                                          XR_SPACE_LOCATION_POSITION_VALID_BIT |
                                          XR_SPACE_LOCATION_ORIENTATION_TRACKED_BIT |
                                          XR_SPACE_LOCATION_POSITION_TRACKED_BIT

            case XR_REFERENCE_SPACE_TYPE_LOCAL, XR_REFERENCE_SPACE_TYPE_STAGE:
                location.pose = space.poseInReferenceSpace
                location.locationFlags = XR_SPACE_LOCATION_ORIENTATION_VALID_BIT |
                                          XR_SPACE_LOCATION_POSITION_VALID_BIT

            default:
                break
            }

        case .action(let actionHandle, let subactionPath):
            if let action = handles.resolve(actionHandle, as: OpenXRAction.self),
               action.actionType == XR_ACTION_TYPE_POSE_INPUT {
                let tracking = space.session.trackingManager ?? TrackingManager()
                let controllers = tracking.controllers
                let pathStr = pathString(subactionPath)

                let controller: ControllerState?
                if pathStr?.contains("left") == true {
                    controller = controllers.left
                } else {
                    controller = controllers.right
                }

                if let ctrl = controller, ctrl.isTracked {
                    location.pose = XrPosef(controller: ctrl)
                    location.locationFlags = XR_SPACE_LOCATION_ORIENTATION_VALID_BIT |
                                              XR_SPACE_LOCATION_POSITION_VALID_BIT |
                                              XR_SPACE_LOCATION_ORIENTATION_TRACKED_BIT |
                                              XR_SPACE_LOCATION_POSITION_TRACKED_BIT
                }
            }
        }

        return (XR_SUCCESS, location)
    }

    func destroySpace(_ spaceHandle: XrSpace) -> XrResult {
        guard handles.resolve(spaceHandle, as: OpenXRSpace.self) != nil else {
            return XR_ERROR_HANDLE_INVALID
        }
        handles.remove(spaceHandle)
        return XR_SUCCESS
    }

    // MARK: Swapchain

    func createSwapchain(sessionHandle: XrSession, width: Int, height: Int,
                          format: Int64, arraySize: Int,
                          sampleCount: Int) -> (XrResult, XrSwapchain) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }

        let imageCount = 3 // Triple-buffered
        let swapchain = OpenXRSwapchain(
            session: session,
            width: width,
            height: height,
            format: format,
            imageCount: imageCount
        )

        // Configure the renderer with swapchain dimensions
        do {
            try session.renderer?.configure(eyeWidth: width / 2, eyeHeight: height)
        } catch {
            logger.error("Failed to configure renderer for swapchain: \(error.localizedDescription)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        let handle = handles.allocate(swapchain)
        logger.info("Swapchain created: \(width)x\(height), \(imageCount) images")
        return (XR_SUCCESS, handle)
    }

    func acquireSwapchainImage(_ swapchainHandle: XrSwapchain) -> (XrResult, UInt32) {
        guard let swapchain = handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) else {
            return (XR_ERROR_HANDLE_INVALID, 0)
        }

        if let renderer = swapchain.session.renderer {
            let (_, index) = renderer.frameCapture.nextRenderTarget()
            swapchain.acquiredIndex = index
            return (XR_SUCCESS, UInt32(index))
        }

        return (XR_ERROR_RUNTIME_FAILURE, 0)
    }

    func waitSwapchainImage(_ swapchainHandle: XrSwapchain, timeout: XrDuration) -> XrResult {
        guard let swapchain = handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        swapchain.waitedIndex = swapchain.acquiredIndex
        return XR_SUCCESS
    }

    func releaseSwapchainImage(_ swapchainHandle: XrSwapchain) -> XrResult {
        guard let swapchain = handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) else {
            return XR_ERROR_HANDLE_INVALID
        }

        if let index = swapchain.waitedIndex {
            swapchain.session.renderer?.frameCapture.markAvailable(index: index)
        }
        swapchain.acquiredIndex = nil
        swapchain.waitedIndex = nil
        return XR_SUCCESS
    }

    func enumerateSwapchainFormats(_ sessionHandle: XrSession) -> (XrResult, [Int64]) {
        guard handles.resolve(sessionHandle, as: OpenXRSession.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, [])
        }
        // Metal pixel formats we support
        let formats: [Int64] = [
            80,  // MTLPixelFormat.bgra8Unorm
            81,  // MTLPixelFormat.bgra8Unorm_srgb
            70,  // MTLPixelFormat.rgba8Unorm
        ]
        return (XR_SUCCESS, formats)
    }

    func destroySwapchain(_ swapchainHandle: XrSwapchain) -> XrResult {
        guard handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) != nil else {
            return XR_ERROR_HANDLE_INVALID
        }
        handles.remove(swapchainHandle)
        return XR_SUCCESS
    }

    // MARK: Actions

    func createActionSet(name: String, localizedName: String,
                          priority: UInt32) -> (XrResult, XrActionSet) {
        let actionSet = OpenXRActionSet(name: name, localizedName: localizedName, priority: priority)
        let handle = handles.allocate(actionSet)
        return (XR_SUCCESS, handle)
    }

    func createAction(actionSetHandle: XrActionSet, name: String, localizedName: String,
                       actionType: Int32, subactionPaths: [XrPath]) -> (XrResult, XrAction) {
        guard let actionSet = handles.resolve(actionSetHandle, as: OpenXRActionSet.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }

        let action = OpenXRAction(
            name: name,
            localizedName: localizedName,
            actionType: actionType,
            subactionPaths: subactionPaths,
            actionSetHandle: actionSetHandle
        )
        let handle = handles.allocate(action)
        actionSet.actions.append(handle)
        return (XR_SUCCESS, handle)
    }

    func attachSessionActionSets(_ sessionHandle: XrSession,
                                   actionSetHandles: [XrActionSet]) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard !session.actionSetsAttached else {
            return XR_ERROR_ACTIONSETS_ALREADY_ATTACHED
        }
        session.attachedActionSets = actionSetHandles
        session.actionSetsAttached = true
        return XR_SUCCESS
    }

    func syncActions(_ sessionHandle: XrSession,
                      actionSetHandles: [XrActionSet]) -> XrResult {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return XR_ERROR_HANDLE_INVALID
        }
        guard session.actionSetsAttached else {
            return XR_ERROR_ACTIONSET_NOT_ATTACHED
        }
        // Tracking data is updated continuously by the transport layer;
        // syncActions is a no-op beyond validation
        _ = session
        return XR_SUCCESS
    }

    func getActionStateBoolean(sessionHandle: XrSession, actionHandle: XrAction,
                                subactionPath: XrPath) -> (XrResult, XrActionStateBoolean) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStateBoolean())
        }
        guard let action = handles.resolve(actionHandle, as: OpenXRAction.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStateBoolean())
        }
        guard action.actionType == XR_ACTION_TYPE_BOOLEAN_INPUT else {
            return (XR_ERROR_ACTION_TYPE_MISMATCH, XrActionStateBoolean())
        }

        var state = XrActionStateBoolean()
        let tracking = session.trackingManager ?? TrackingManager()
        let controllers = tracking.controllers
        let pathStr = pathString(subactionPath) ?? ""

        let controller: ControllerState?
        if pathStr.contains("left") {
            controller = controllers.left
        } else {
            controller = controllers.right
        }

        if let ctrl = controller {
            state.isActive = XR_TRUE
            let buttonState = resolveButton(actionName: action.name, controller: ctrl)
            state.currentState = buttonState ? XR_TRUE : XR_FALSE
            state.lastChangeTime = XrTime(ctrl.timestamp)
        }

        return (XR_SUCCESS, state)
    }

    func getActionStateFloat(sessionHandle: XrSession, actionHandle: XrAction,
                              subactionPath: XrPath) -> (XrResult, XrActionStateFloat) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStateFloat())
        }
        guard let action = handles.resolve(actionHandle, as: OpenXRAction.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStateFloat())
        }
        guard action.actionType == XR_ACTION_TYPE_FLOAT_INPUT else {
            return (XR_ERROR_ACTION_TYPE_MISMATCH, XrActionStateFloat())
        }

        var state = XrActionStateFloat()
        let tracking = session.trackingManager ?? TrackingManager()
        let controllers = tracking.controllers
        let pathStr = pathString(subactionPath) ?? ""

        let controller: ControllerState?
        if pathStr.contains("left") {
            controller = controllers.left
        } else {
            controller = controllers.right
        }

        if let ctrl = controller {
            state.isActive = XR_TRUE
            state.currentState = resolveFloat(actionName: action.name, controller: ctrl)
            state.lastChangeTime = XrTime(ctrl.timestamp)
        }

        return (XR_SUCCESS, state)
    }

    func getActionStatePose(sessionHandle: XrSession, actionHandle: XrAction,
                             subactionPath: XrPath) -> (XrResult, XrActionStatePose) {
        guard handles.resolve(sessionHandle, as: OpenXRSession.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStatePose())
        }
        guard let action = handles.resolve(actionHandle, as: OpenXRAction.self) else {
            return (XR_ERROR_HANDLE_INVALID, XrActionStatePose())
        }
        guard action.actionType == XR_ACTION_TYPE_POSE_INPUT else {
            return (XR_ERROR_ACTION_TYPE_MISMATCH, XrActionStatePose())
        }

        var state = XrActionStatePose()
        state.isActive = XR_TRUE
        return (XR_SUCCESS, state)
    }

    func destroyActionSet(_ handle: XrActionSet) -> XrResult {
        guard handles.resolve(handle, as: OpenXRActionSet.self) != nil else {
            return XR_ERROR_HANDLE_INVALID
        }
        handles.remove(handle)
        return XR_SUCCESS
    }

    func destroyAction(_ handle: XrAction) -> XrResult {
        guard handles.resolve(handle, as: OpenXRAction.self) != nil else {
            return XR_ERROR_HANDLE_INVALID
        }
        handles.remove(handle)
        return XR_SUCCESS
    }

    // MARK: Events

    func pollEvent() -> (XrResult, OpenXREvent?) {
        if let event = dequeueEvent() {
            return (XR_SUCCESS, event)
        }
        return (XR_EVENT_UNAVAILABLE, nil)
    }

    // MARK: - Private Helpers

    private func resolveButton(actionName: String, controller: ControllerState) -> Bool {
        let name = actionName.lowercased()
        if name.contains("trigger") { return controller.buttons.contains(.triggerL) || controller.buttons.contains(.triggerR) }
        if name.contains("grip") || name.contains("squeeze") { return controller.buttons.contains(.gripL) || controller.buttons.contains(.gripR) }
        if name.contains("menu") || name.contains("system") { return controller.buttons.contains(.menu) }
        if name.contains("a") || name.contains("primary") { return controller.buttons.contains(.a) }
        if name.contains("b") || name.contains("secondary") { return controller.buttons.contains(.b) }
        if name.contains("x") { return controller.buttons.contains(.x) }
        if name.contains("y") { return controller.buttons.contains(.y) }
        if name.contains("thumbstick") || name.contains("joystick") {
            return controller.buttons.contains(.thumbstickL) || controller.buttons.contains(.thumbstickR)
        }
        return false
    }

    private func resolveFloat(actionName: String, controller: ControllerState) -> Float {
        let name = actionName.lowercased()
        if name.contains("trigger") { return controller.triggerValue }
        if name.contains("grip") || name.contains("squeeze") { return controller.gripValue }
        return 0.0
    }
}
