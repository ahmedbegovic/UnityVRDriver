import Foundation
import simd

// MARK: - OpenXR Result Codes

/// XrResult — mirrors the OpenXR 1.0 result codes.
public typealias XrResult = Int32

public let XR_SUCCESS: XrResult = 0
public let XR_TIMEOUT_EXPIRED: XrResult = 1
public let XR_SESSION_LOSS_PENDING: XrResult = 3
public let XR_EVENT_UNAVAILABLE: XrResult = 4
public let XR_ERROR_VALIDATION_FAILURE: XrResult = -1
public let XR_ERROR_RUNTIME_FAILURE: XrResult = -2
public let XR_ERROR_OUT_OF_MEMORY: XrResult = -3
public let XR_ERROR_API_VERSION_UNSUPPORTED: XrResult = -4
public let XR_ERROR_HANDLE_INVALID: XrResult = -12
public let XR_ERROR_INSTANCE_LOST: XrResult = -13
public let XR_ERROR_SESSION_NOT_RUNNING: XrResult = -16
public let XR_ERROR_SESSION_LOST: XrResult = -17
public let XR_ERROR_SYSTEM_INVALID: XrResult = -18
public let XR_ERROR_PATH_INVALID: XrResult = -19
public let XR_ERROR_SWAPCHAIN_RECT_INVALID: XrResult = -25
public let XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED: XrResult = -26
public let XR_ERROR_ACTION_TYPE_MISMATCH: XrResult = -27
public let XR_ERROR_SESSION_NOT_READY: XrResult = -28
public let XR_ERROR_SESSION_NOT_STOPPING: XrResult = -29
public let XR_ERROR_REFERENCE_SPACE_UNSUPPORTED: XrResult = -37
public let XR_ERROR_ACTIONSET_NOT_ATTACHED: XrResult = -39
public let XR_ERROR_ACTIONSETS_ALREADY_ATTACHED: XrResult = -40
public let XR_ERROR_FUNCTION_UNSUPPORTED: XrResult = -7
public let XR_ERROR_LIMIT_REACHED: XrResult = -8
public let XR_ERROR_SIZE_INSUFFICIENT: XrResult = -11
public let XR_ERROR_CALL_ORDER_INVALID: XrResult = -44
public let XR_ERROR_LAYER_INVALID: XrResult = -45
public let XR_ERROR_LAYER_LIMIT_EXCEEDED: XrResult = -46

// MARK: - OpenXR Handles

/// Opaque handles are 64-bit identifiers.
public typealias XrInstance = UInt64
public typealias XrSession = UInt64
public typealias XrSpace = UInt64
public typealias XrSwapchain = UInt64
public typealias XrActionSet = UInt64
public typealias XrAction = UInt64
public typealias XrSystemId = UInt64
public typealias XrPath = UInt64
public typealias XrTime = Int64
public typealias XrDuration = Int64
public typealias XrBool32 = UInt32
public typealias XrFlags64 = UInt64

public let XR_NULL_HANDLE: UInt64 = 0
public let XR_NULL_SYSTEM_ID: XrSystemId = 0
public let XR_NULL_PATH: XrPath = 0
public let XR_TRUE: XrBool32 = 1
public let XR_FALSE: XrBool32 = 0
public let XR_NO_DURATION: XrDuration = 0
public let XR_INFINITE_DURATION: XrDuration = Int64.max

// MARK: - OpenXR Enumerations

/// XrFormFactor
public let XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY: Int32 = 1

/// XrViewConfigurationType
public let XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO: Int32 = 2

/// XrEnvironmentBlendMode
public let XR_ENVIRONMENT_BLEND_MODE_OPAQUE: Int32 = 1

/// XrReferenceSpaceType
public let XR_REFERENCE_SPACE_TYPE_VIEW: Int32 = 1
public let XR_REFERENCE_SPACE_TYPE_LOCAL: Int32 = 2
public let XR_REFERENCE_SPACE_TYPE_STAGE: Int32 = 3

/// XrSessionState
public let XR_SESSION_STATE_UNKNOWN: Int32 = 0
public let XR_SESSION_STATE_IDLE: Int32 = 1
public let XR_SESSION_STATE_READY: Int32 = 2
public let XR_SESSION_STATE_SYNCHRONIZED: Int32 = 3
public let XR_SESSION_STATE_VISIBLE: Int32 = 4
public let XR_SESSION_STATE_FOCUSED: Int32 = 5
public let XR_SESSION_STATE_STOPPING: Int32 = 6
public let XR_SESSION_STATE_LOSS_PENDING: Int32 = 7
public let XR_SESSION_STATE_EXITING: Int32 = 8

/// XrActionType
public let XR_ACTION_TYPE_BOOLEAN_INPUT: Int32 = 1
public let XR_ACTION_TYPE_FLOAT_INPUT: Int32 = 2
public let XR_ACTION_TYPE_VECTOR2F_INPUT: Int32 = 3
public let XR_ACTION_TYPE_POSE_INPUT: Int32 = 4
public let XR_ACTION_TYPE_VIBRATION_OUTPUT: Int32 = 100

/// XrStructureType — selected subset used by our runtime.
public let XR_TYPE_INSTANCE_CREATE_INFO: Int32 = 3
public let XR_TYPE_SESSION_CREATE_INFO: Int32 = 8
public let XR_TYPE_SWAPCHAIN_CREATE_INFO: Int32 = 9
public let XR_TYPE_REFERENCE_SPACE_CREATE_INFO: Int32 = 37
public let XR_TYPE_ACTION_SET_CREATE_INFO: Int32 = 28
public let XR_TYPE_ACTION_CREATE_INFO: Int32 = 29
public let XR_TYPE_FRAME_WAIT_INFO: Int32 = 33
public let XR_TYPE_FRAME_BEGIN_INFO: Int32 = 46
public let XR_TYPE_FRAME_END_INFO: Int32 = 12
public let XR_TYPE_FRAME_STATE: Int32 = 44
public let XR_TYPE_VIEW_LOCATE_INFO: Int32 = 6
public let XR_TYPE_VIEW: Int32 = 7
public let XR_TYPE_VIEW_STATE: Int32 = 11
public let XR_TYPE_VIEW_CONFIGURATION_VIEW: Int32 = 41
public let XR_TYPE_VIEW_CONFIGURATION_PROPERTIES: Int32 = 45
public let XR_TYPE_COMPOSITION_LAYER_PROJECTION: Int32 = 35
public let XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW: Int32 = 48
public let XR_TYPE_GRAPHICS_BINDING_METAL_KHR: Int32 = 1000029000
public let XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR: Int32 = 1000029001
public let XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR: Int32 = 1000029002
public let XR_TYPE_ACTIONS_SYNC_INFO: Int32 = 61
public let XR_TYPE_ACTION_STATE_BOOLEAN: Int32 = 23
public let XR_TYPE_ACTION_STATE_FLOAT: Int32 = 24
public let XR_TYPE_ACTION_STATE_POSE: Int32 = 27
public let XR_TYPE_ACTION_STATE_GET_INFO: Int32 = 58
public let XR_TYPE_SPACE_LOCATION: Int32 = 42
public let XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED: Int32 = 18

// MARK: - OpenXR Structures

/// Pose in 3D space (position + orientation).
public struct XrPosef {
    public var orientation: XrQuaternionf
    public var position: XrVector3f

    public init() {
        self.orientation = XrQuaternionf()
        self.position = XrVector3f()
    }

    public init(orientation: XrQuaternionf, position: XrVector3f) {
        self.orientation = orientation
        self.position = position
    }

    public static let identity = XrPosef(
        orientation: XrQuaternionf(x: 0, y: 0, z: 0, w: 1),
        position: XrVector3f(x: 0, y: 0, z: 0)
    )
}

public struct XrQuaternionf {
    public var x: Float
    public var y: Float
    public var z: Float
    public var w: Float

    public init(x: Float = 0, y: Float = 0, z: Float = 0, w: Float = 1) {
        self.x = x; self.y = y; self.z = z; self.w = w
    }
}

public struct XrVector3f {
    public var x: Float
    public var y: Float
    public var z: Float

    public init(x: Float = 0, y: Float = 0, z: Float = 0) {
        self.x = x; self.y = y; self.z = z
    }
}

public struct XrVector2f {
    public var x: Float
    public var y: Float

    public init(x: Float = 0, y: Float = 0) {
        self.x = x; self.y = y
    }
}

/// Field-of-view angles in radians.
public struct XrFovf {
    public var angleLeft: Float
    public var angleRight: Float
    public var angleUp: Float
    public var angleDown: Float

    public init(angleLeft: Float = 0, angleRight: Float = 0,
                angleUp: Float = 0, angleDown: Float = 0) {
        self.angleLeft = angleLeft
        self.angleRight = angleRight
        self.angleUp = angleUp
        self.angleDown = angleDown
    }
}

/// View (pose + FoV) for a single eye.
public struct XrView {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var pose: XrPosef
    public var fov: XrFovf

    public init() {
        self.type = XR_TYPE_VIEW
        self.next = nil
        self.pose = .identity
        self.fov = XrFovf()
    }
}

/// Frame timing state returned by xrWaitFrame.
public struct XrFrameState {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var predictedDisplayTime: XrTime
    public var predictedDisplayPeriod: XrDuration
    public var shouldRender: XrBool32

    public init() {
        self.type = XR_TYPE_FRAME_STATE
        self.next = nil
        self.predictedDisplayTime = 0
        self.predictedDisplayPeriod = 0
        self.shouldRender = XR_TRUE
    }
}

/// Space location with position and orientation flags.
public struct XrSpaceLocation {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var locationFlags: XrFlags64
    public var pose: XrPosef

    public init() {
        self.type = XR_TYPE_SPACE_LOCATION
        self.next = nil
        self.locationFlags = 0
        self.pose = .identity
    }
}

// Space location flags
public let XR_SPACE_LOCATION_ORIENTATION_VALID_BIT: XrFlags64 = 0x00000001
public let XR_SPACE_LOCATION_POSITION_VALID_BIT: XrFlags64 = 0x00000002
public let XR_SPACE_LOCATION_ORIENTATION_TRACKED_BIT: XrFlags64 = 0x00000004
public let XR_SPACE_LOCATION_POSITION_TRACKED_BIT: XrFlags64 = 0x00000008

// View state flags
public let XR_VIEW_STATE_ORIENTATION_VALID_BIT: XrFlags64 = 0x00000001
public let XR_VIEW_STATE_POSITION_VALID_BIT: XrFlags64 = 0x00000002
public let XR_VIEW_STATE_ORIENTATION_TRACKED_BIT: XrFlags64 = 0x00000004
public let XR_VIEW_STATE_POSITION_TRACKED_BIT: XrFlags64 = 0x00000008

/// Action state for boolean (button) inputs.
public struct XrActionStateBoolean {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var currentState: XrBool32
    public var changedSinceLastSync: XrBool32
    public var lastChangeTime: XrTime
    public var isActive: XrBool32

    public init() {
        self.type = XR_TYPE_ACTION_STATE_BOOLEAN
        self.next = nil
        self.currentState = XR_FALSE
        self.changedSinceLastSync = XR_FALSE
        self.lastChangeTime = 0
        self.isActive = XR_FALSE
    }
}

/// Action state for float (trigger/grip) inputs.
public struct XrActionStateFloat {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var currentState: Float
    public var changedSinceLastSync: XrBool32
    public var lastChangeTime: XrTime
    public var isActive: XrBool32

    public init() {
        self.type = XR_TYPE_ACTION_STATE_FLOAT
        self.next = nil
        self.currentState = 0
        self.changedSinceLastSync = XR_FALSE
        self.lastChangeTime = 0
        self.isActive = XR_FALSE
    }
}

/// Action state for pose inputs (controller grip/aim).
public struct XrActionStatePose {
    public var type: Int32
    public var next: UnsafeMutableRawPointer?
    public var isActive: XrBool32

    public init() {
        self.type = XR_TYPE_ACTION_STATE_POSE
        self.next = nil
        self.isActive = XR_FALSE
    }
}

// MARK: - Conversion Helpers

extension XrPosef {
    /// Convert from TrackingSystem HeadPose.
    init(headPose: HeadPose) {
        self.orientation = XrQuaternionf(
            x: headPose.orientation.imag.x,
            y: headPose.orientation.imag.y,
            z: headPose.orientation.imag.z,
            w: headPose.orientation.real
        )
        self.position = XrVector3f(
            x: headPose.position.x,
            y: headPose.position.y,
            z: headPose.position.z
        )
    }

    /// Convert from TrackingSystem ControllerState.
    init(controller: ControllerState) {
        self.orientation = XrQuaternionf(
            x: controller.orientation.imag.x,
            y: controller.orientation.imag.y,
            z: controller.orientation.imag.z,
            w: controller.orientation.real
        )
        self.position = XrVector3f(
            x: controller.position.x,
            y: controller.position.y,
            z: controller.position.z
        )
    }
}

// We import TrackingSystem types used by the conversion helpers above.
import TrackingSystem
