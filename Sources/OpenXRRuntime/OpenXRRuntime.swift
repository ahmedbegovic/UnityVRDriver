import Foundation
import Dispatch
import os
import simd
import Metal
import CoreMedia
import CoreImage
import CoreGraphics
import TrackingSystem
import MetalRenderer
import VideoEncoder
import QuestTransport

enum RuntimeDefaults {
    static let eyeWidth = 1280
    static let eyeHeight = 1408
    static let refreshRate = 72
    static let bitrateKbps = 50_000
    static let supportedSwapchainFormats: [Int64] = [
        115, // MTLPixelFormat.rgba16Float
        81,  // MTLPixelFormat.bgra8Unorm_srgb
        71,  // MTLPixelFormat.rgba8Unorm_srgb
        80,  // MTLPixelFormat.bgra8Unorm
        70,  // MTLPixelFormat.rgba8Unorm
        90,  // MTLPixelFormat.rgb10a2Unorm
        92,  // MTLPixelFormat.rg11b10Float
    ]

    static var totalWidth: Int { eyeWidth * 2 }

    static var effectiveCodec: EncoderConfiguration.VideoCodec {
        totalWidth > 4096 || eyeHeight > 4096 ? .hevc : .h264
    }

    static var configPacket: ConfigPacket {
        ConfigPacket(
            width: UInt32(totalWidth),
            height: UInt32(eyeHeight),
            refreshRate: UInt32(refreshRate),
            codec: effectiveCodec == .h264 ? 0 : 1,
            bitrateKbps: UInt32(bitrateKbps)
        )
    }

    static var encoderConfiguration: EncoderConfiguration {
        EncoderConfiguration(
            width: totalWidth,
            height: eyeHeight,
            frameRate: refreshRate,
            bitrate: bitrateKbps * 1000,
            codec: effectiveCodec,
            profile: .high,
            sliceMode: .perEye
        )
    }
}

private func monotonicTimeNanos() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds)
}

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

    // Cached timebase for mach_absolute_time conversions
    let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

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
    var waitFrameCallCount: UInt64 = 0
    var submittedFrameCount: UInt64 = 0
    var encodedFrameCount: UInt64 = 0
    var locateViewsCallCount: UInt64 = 0
    var acquireSwapchainCallCount: UInt64 = 0
    var releaseSwapchainCallCount: UInt64 = 0
    var streamReady: Bool = false
    var lastEncodeTime: UInt64 = 0  // mach_absolute_time of last encode

    // Underlying subsystems
    var trackingManager: TrackingManager?
    var renderer: Renderer?

    // Frame timing
    var frameIndex: UInt64 = 0
    var displayPeriodNanos: Int64 = 13_888_889 // ~72Hz
    var nextPredictedDisplayTimeNanos: XrTime = 0

    // Transport and encoding for streaming to Quest
    var videoEncoder: VideoEncoderSession?
    var framePacketizer: FramePacketizer?
    var transportManager: TransportManager?
    var compositorContext: CIContext?
    var frameDispatcher: FrameDispatcher?

    // Attached action sets
    var attachedActionSets: [UInt64] = []
    var actionSetsAttached: Bool = false

    init(instance: OpenXRInstance) {
        self.instance = instance
    }

    var predictedDisplayTimeNanos: XrTime {
        nextPredictedDisplayTimeNanos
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
    let arraySize: Int
    let textures: [MTLTexture]

    var nextAcquireIndex: Int = 0
    var acquiredIndex: Int? = nil
    var waitedIndex: Int? = nil
    var lastReleasedIndex: Int? = nil

    init(session: OpenXRSession, width: Int, height: Int, format: Int64, imageCount: Int, arraySize: Int, textures: [MTLTexture]) {
        self.session = session
        self.width = width
        self.height = height
        self.format = format
        self.imageCount = imageCount
        self.arraySize = arraySize
        self.textures = textures
    }
}

struct SubmittedProjectionView {
    let swapchainHandle: XrSwapchain
    let imageArrayIndex: Int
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
        let streamConfig = RuntimeDefaults.configPacket
        session.displayPeriodNanos = Int64(1_000_000_000 / RuntimeDefaults.refreshRate)

        // Initialize subsystems
        do {
            session.trackingManager = TrackingManager()
            session.renderer = try Renderer()
            if let device = metalCommandQueue?.device ?? session.renderer?.device {
                session.compositorContext = CIContext(mtlDevice: device)
            }
        } catch {
            logger.error("Failed to initialize subsystems: \(error.localizedDescription)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        // Initialize transport and encoding pipeline
        let transport = TransportManager()
        session.transportManager = transport

        let encoder = VideoEncoderSession(config: RuntimeDefaults.encoderConfiguration)
        session.videoEncoder = encoder

        // Configure encoder synchronously during session creation so it's
        // ready before the render loop starts calling encode(). Configuring
        // it later from an async Task deadlocks with encode() calls on the
        // GfxThread (both go through VideoToolbox XPC).
        do {
            try encoder.configure()
            try session.renderer?.configure(
                eyeWidth: RuntimeDefaults.eyeWidth,
                eyeHeight: RuntimeDefaults.eyeHeight
            )
        } catch {
            logger.error("Encoder/renderer configure failed: \(error.localizedDescription)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        // ADB-reversed TCP can carry large payloads, so avoid fragment reassembly
        // on the Quest companion app until that path is proven stable.
        let packetizer = FramePacketizer(maxPayloadSize: 512 * 1024)
        session.framePacketizer = packetizer

        // Frame dispatcher: handles IDR gating, backpressure, and sending
        // on a dedicated GCD serial queue. No async/await in the hot path.
        let dispatcher = FrameDispatcher(encoder: encoder, packetizer: packetizer)
        session.frameDispatcher = dispatcher

        encoder.onEncodedFrame = { [weak session, weak dispatcher] sampleBuffer, presentationTime in
            guard let session, let dispatcher else { return }
            session.encodedFrameCount += 1
            let poseTimestamp = session.trackingManager?.currentHeadPose.timestamp ?? 0
            dispatcher.dispatch(sampleBuffer: sampleBuffer, poseTimestamp: poseTimestamp)
        }

        // Connection loop: listen → handshake → stream → reconnect on failure
        Task {
            while true {
                let currentTransport = TransportManager()
                session.transportManager = currentTransport

                do {
                    NSLog("[UnityVRDriver] Waiting for Quest connection on TCP:9944...")
                    try await currentTransport.listenForConnection()
                    try await currentTransport.performHandshake()
                    _ = try await currentTransport.negotiate(config: streamConfig)

                    session.streamReady = true
                    dispatcher.setTransport(currentTransport)
                    self.startTrackingReceiver(session: session, transport: currentTransport)
                    self.startVideoCommandReceiver(session: session, transport: currentTransport, dispatcher: dispatcher)
                    self.startFrameAckReceiver(transport: currentTransport, dispatcher: dispatcher)

                    NSLog("[UnityVRDriver] Quest connected — streaming")

                    // Poll for connection health
                    while session.streamReady {
                        try await Task.sleep(nanoseconds: 500_000_000)
                        let state = currentTransport.connectionState
                        if case .disconnected = state {
                            session.streamReady = false
                            NSLog("[UnityVRDriver] Health poll: transport disconnected")
                        } else if case .error(let msg) = state {
                            session.streamReady = false
                            NSLog("[UnityVRDriver] Health poll: transport error: %@", msg)
                        }
                    }
                } catch {
                    NSLog("[UnityVRDriver] Transport error: %@", error.localizedDescription)
                }

                session.streamReady = false
                dispatcher.clearTransport()
                session.transportManager = nil
                await currentTransport.disconnect()
                NSLog("[UnityVRDriver] Quest disconnected, will retry in 2s...")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }

        let handle = handles.allocate(session)
        instance.sessions.append(handle)

        // Transition to IDLE → READY (must update session.state so xrBeginSession check passes)
        session.state = XR_SESSION_STATE_IDLE
        enqueueEvent(.sessionStateChanged(session: handle, state: XR_SESSION_STATE_IDLE))
        session.state = XR_SESSION_STATE_READY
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

    /// Listen for IDR request packets from the Quest's decoder.
    private func startVideoCommandReceiver(session: OpenXRSession,
                                            transport: TransportManager,
                                            dispatcher: FrameDispatcher) {
        let videoStream = transport.receiveChannel(.video)
        Task {
            for await data in videoStream {
                guard let header = QuestPacketHeader.deserialize(from: data),
                      header.type == .videoIDRRequest else { continue }
                NSLog("[UnityVRDriver] Received IDR request from Quest")
                dispatcher.handleIDRRequest()
            }
        }
    }

    /// Listen for frame acknowledgment packets (credit-based flow control).
    private func startFrameAckReceiver(transport: TransportManager,
                                        dispatcher: FrameDispatcher) {
        let statsStream = transport.receiveChannel(.stats)
        Task {
            for await data in statsStream {
                guard let header = QuestPacketHeader.deserialize(from: data),
                      header.type == .frameStats else { continue }
                let payloadStart = QuestPacketHeader.size
                let payload = data.subdata(in: payloadStart..<data.count)
                guard let ack = FrameAckPacket.deserialize(from: payload) else { continue }
                dispatcher.receiveFrameAck(
                    lastRenderedFrame: ack.lastRenderedFrame,
                    availableCredits: ack.availableCredits
                )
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
        session.nextPredictedDisplayTimeNanos = monotonicTimeNanos() + session.displayPeriodNanos
        session.state = XR_SESSION_STATE_SYNCHRONIZED
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_SYNCHRONIZED))
        session.state = XR_SESSION_STATE_VISIBLE
        enqueueEvent(.sessionStateChanged(session: sessionHandle, state: XR_SESSION_STATE_VISIBLE))
        session.state = XR_SESSION_STATE_FOCUSED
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
        session.nextPredictedDisplayTimeNanos = 0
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
        session.streamReady = false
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

        let now = monotonicTimeNanos()
        if session.nextPredictedDisplayTimeNanos == 0 {
            session.nextPredictedDisplayTimeNanos = now + session.displayPeriodNanos
        }
        let sleepNanos = session.nextPredictedDisplayTimeNanos - now
        if sleepNanos > 1_000_000 {
            Thread.sleep(forTimeInterval: Double(sleepNanos) / 1_000_000_000.0)
        }

        var state = XrFrameState()
        state.predictedDisplayTime = session.predictedDisplayTimeNanos
        state.predictedDisplayPeriod = session.displayPeriodNanos
        state.shouldRender = session.state == XR_SESSION_STATE_VISIBLE ||
                              session.state == XR_SESSION_STATE_FOCUSED ? XR_TRUE : XR_FALSE

        session.nextPredictedDisplayTimeNanos = state.predictedDisplayTime + session.displayPeriodNanos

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
    /// Composites the submitted eye textures into the BGRA encoder surface.
    func captureSubmittedFrame(sessionHandle: XrSession, submittedViews: [SubmittedProjectionView]) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else { return }
        guard !submittedViews.isEmpty else { return }
        // Don't burn GPU cycles on composition + encode when no Quest is connected
        guard session.streamReady else { return }

        // Pace encode to the Quest's refresh rate. If Unity runs faster than 72fps,
        // skip frames to avoid flooding the decoder with frames it will just drop.
        let now = mach_absolute_time()
        let minIntervalTicks = UInt64(session.displayPeriodNanos) * UInt64(timebaseInfo.denom) / UInt64(timebaseInfo.numer)
        if session.lastEncodeTime > 0 && (now - session.lastEncodeTime) < minIntervalTicks {
            return
        }
        session.lastEncodeTime = now

        session.submittedFrameCount += 1
        encodeEyeTextures(submittedViews, session: session)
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

    private func metalPixelFormat(for rawValue: Int64) -> MTLPixelFormat? {
        switch rawValue {
        case 115: return .rgba16Float
        case 81: return .bgra8Unorm_srgb
        case 71: return .rgba8Unorm_srgb
        case 80: return .bgra8Unorm
        case 70: return .rgba8Unorm
        case 90: return .rgb10a2Unorm
        case 92: return .rg11b10Float
        default: return nil
        }
    }

    private func createSwapchainTextures(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        imageCount: Int,
        arraySize: Int
    ) -> [MTLTexture]? {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = arraySize > 1 ? .type2DArray : .type2D
        descriptor.pixelFormat = pixelFormat
        descriptor.width = width
        descriptor.height = height
        descriptor.arrayLength = max(arraySize, 1)
        descriptor.mipmapLevelCount = 1
        descriptor.sampleCount = 1
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]

        var textures: [MTLTexture] = []
        textures.reserveCapacity(imageCount)
        for _ in 0..<imageCount {
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }
            textures.append(texture)
        }
        return textures
    }

    private func encodeEyeTextures(
        _ submittedViews: [SubmittedProjectionView],
        session: OpenXRSession
    ) {
        guard let renderer = session.renderer,
              let encoder = session.videoEncoder,
              let compositorContext = session.compositorContext,
              let commandQueue = metalCommandQueue else {
            if session.frameIndex <= 5 || session.frameIndex.isMultiple(of: 300) {
                logger.error("Skipping encode for frame \(session.frameIndex): renderer/encoder/compositor/commandQueue unavailable")
            }
            return
        }

        let (destinationTexture, captureIndex) = renderer.frameCapture.nextRenderTarget()
        renderer.frameCapture.markInFlight(index: captureIndex)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            renderer.frameCapture.markAvailable(index: captureIndex)
            return
        }

        let destinationRect = CGRect(
            x: 0,
            y: 0,
            width: destinationTexture.width,
            height: destinationTexture.height
        )
        let outputEyeWidth = CGFloat(destinationTexture.width / 2)
        let outputEyeHeight = CGFloat(destinationTexture.height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        var composedImage = CIImage(color: .black).cropped(to: destinationRect)

        var copiedEyeCount = 0
        for (eyeIndex, submittedView) in submittedViews.prefix(2).enumerated() {
            guard let swapchain = handles.resolve(submittedView.swapchainHandle, as: OpenXRSwapchain.self),
                  let releasedIndex = swapchain.lastReleasedIndex ?? swapchain.waitedIndex ?? swapchain.acquiredIndex,
                  releasedIndex < swapchain.textures.count else {
                continue
            }

            let baseTexture = swapchain.textures[releasedIndex]
            let sourceTexture: MTLTexture
            if swapchain.arraySize > 1 {
                guard submittedView.imageArrayIndex < swapchain.arraySize,
                      let sliceTexture = baseTexture.makeTextureView(
                        pixelFormat: baseTexture.pixelFormat,
                        textureType: .type2D,
                        levels: 0..<1,
                        slices: submittedView.imageArrayIndex..<(submittedView.imageArrayIndex + 1)
                      ) else {
                    continue
                }
                sourceTexture = sliceTexture
            } else {
                sourceTexture = baseTexture
            }

            guard let sourceImage = CIImage(mtlTexture: sourceTexture, options: nil) else {
                continue
            }

            let scaleX = outputEyeWidth / CGFloat(sourceTexture.width)
            let scaleY = outputEyeHeight / CGFloat(sourceTexture.height)
            let scaledImage = sourceImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            let translatedImage = scaledImage.transformed(
                by: CGAffineTransform(translationX: CGFloat(eyeIndex) * outputEyeWidth, y: 0)
            )
            composedImage = translatedImage.composited(over: composedImage)
            copiedEyeCount += 1
        }

        if copiedEyeCount == 0 {
            renderer.frameCapture.markAvailable(index: captureIndex)
            if session.frameIndex <= 5 || session.frameIndex.isMultiple(of: 300) {
                logger.warning("No submitted eye textures were available for frame \(session.frameIndex)")
            }
            return
        }

        compositorContext.render(
            composedImage,
            to: destinationTexture,
            commandBuffer: commandBuffer,
            bounds: destinationRect,
            colorSpace: colorSpace
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        renderer.frameCapture.markAvailable(index: captureIndex)

        let pixelBuffer = renderer.frameCapture.pixelBuffer(at: captureIndex)
        let pts = CMTime(value: Int64(session.frameIndex), timescale: CMTimeScale(RuntimeDefaults.refreshRate))
        let poseTimestamp = session.trackingManager?.currentHeadPose.timestamp ?? 0
        encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts, poseTimestamp: poseTimestamp)
    }

    // MARK: Swapchain

    func createSwapchain(sessionHandle: XrSession, width: Int, height: Int,
                          format: Int64, arraySize: Int,
                          sampleCount: Int) -> (XrResult, XrSwapchain) {
        guard let session = handles.resolve(sessionHandle, as: OpenXRSession.self) else {
            return (XR_ERROR_HANDLE_INVALID, XR_NULL_HANDLE)
        }
        guard RuntimeDefaults.supportedSwapchainFormats.contains(format) else {
            logger.error("Unsupported swapchain format requested: \(format)")
            return (XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED, XR_NULL_HANDLE)
        }
        if sampleCount != 1 {
            logger.warning("Swapchain sampleCount \(sampleCount) is not supported; expected 1")
        }
        guard let renderer = session.renderer,
              let pixelFormat = metalPixelFormat(for: format),
              let textures = createSwapchainTextures(
                device: metalCommandQueue?.device ?? renderer.device,
                pixelFormat: pixelFormat,
                width: width,
                height: height,
                imageCount: 3,
                arraySize: arraySize
              ) else {
            logger.error("Failed to allocate Metal textures for swapchain format \(format)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        let imageCount = 3 // Triple-buffered
        let swapchain = OpenXRSwapchain(
            session: session,
            width: width,
            height: height,
            format: format,
            imageCount: imageCount,
            arraySize: arraySize,
            textures: textures
        )

        // Configure the encoder output as side-by-side stereo. Unity typically creates per-eye swapchains.
        let outputEyeWidth = width == RuntimeDefaults.totalWidth ? width / 2 : width
        do {
            try renderer.configure(eyeWidth: outputEyeWidth, eyeHeight: height)
        } catch {
            logger.error("Failed to configure renderer for swapchain: \(error.localizedDescription)")
            return (XR_ERROR_RUNTIME_FAILURE, XR_NULL_HANDLE)
        }

        let handle = handles.allocate(swapchain)
        logger.info("Swapchain created: \(width)x\(height), format=\(format), arraySize=\(arraySize), images=\(imageCount)")
        return (XR_SUCCESS, handle)
    }

    func acquireSwapchainImage(_ swapchainHandle: XrSwapchain) -> (XrResult, UInt32) {
        guard let swapchain = handles.resolve(swapchainHandle, as: OpenXRSwapchain.self) else {
            return (XR_ERROR_HANDLE_INVALID, 0)
        }
        let index = swapchain.nextAcquireIndex
        swapchain.nextAcquireIndex = (swapchain.nextAcquireIndex + 1) % swapchain.imageCount
        swapchain.acquiredIndex = index
        return (XR_SUCCESS, UInt32(index))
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
            swapchain.lastReleasedIndex = index
        }
        swapchain.acquiredIndex = nil
        swapchain.waitedIndex = nil
        return XR_SUCCESS
    }

    func enumerateSwapchainFormats(_ sessionHandle: XrSession) -> (XrResult, [Int64]) {
        guard handles.resolve(sessionHandle, as: OpenXRSession.self) != nil else {
            return (XR_ERROR_HANDLE_INVALID, [])
        }
        // FrameCapture currently exposes IOSurface-backed BGRA8 textures only.
        return (XR_SUCCESS, RuntimeDefaults.supportedSwapchainFormats)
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
