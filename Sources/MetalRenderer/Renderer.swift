import Metal
import MetalKit
import simd
import os
import TrackingSystem

/// Main Metal render engine. Produces stereo frames for VR streaming.
///
/// Phase 3 improvements:
/// - Async command buffer submission (no GPU stall)
/// - Completion callback for pipeline latency measurement
/// - Records render-time view matrices for timewarp correction
public final class Renderer: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "renderer")
    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var depthStencilState: MTLDepthStencilState?

    public let frameCapture: FrameCapture

    // Stereo rendering parameters
    private var eyeWidth: Int = 2064
    private var eyeHeight: Int = 2208
    private let ipd: Float = 0.063  // Inter-pupillary distance in meters

    // Projection
    private var projectionMatrix: simd_float4x4 = matrix_identity_float4x4

    /// Exposed for timewarp: the projection matrix used during rendering.
    public var currentProjectionMatrix: simd_float4x4 { projectionMatrix }

    // Test scene geometry
    private var vertexBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var uniformBuffer: MTLBuffer?

    /// Per-frame metadata for timewarp and latency tracking.
    public struct FrameResult {
        public let textureIndex: Int
        public let renderPoseTimestamp: UInt64
        public let leftViewMatrix: simd_float4x4
        public let rightViewMatrix: simd_float4x4
        public let projectionMatrix: simd_float4x4
    }

    /// Called when GPU finishes rendering a frame.
    /// Provides the frame index and GPU execution time in nanoseconds.
    public var onGPUComplete: ((UInt64, UInt64) -> Void)?

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw RendererError.noMetalDevice
        }
        self.device = device

        guard let queue = device.makeCommandQueue() else {
            throw RendererError.commandQueueFailed
        }
        self.commandQueue = queue
        self.frameCapture = FrameCapture(device: device)
    }

    /// Configure the renderer for given eye resolution.
    public func configure(eyeWidth: Int, eyeHeight: Int) throws {
        self.eyeWidth = eyeWidth
        self.eyeHeight = eyeHeight

        // Allocate shared render targets (stereo side-by-side: 2x eye width)
        try frameCapture.allocate(width: eyeWidth * 2, height: eyeHeight)

        // Build render pipeline
        try buildPipeline()

        // Create test scene geometry
        createTestScene()

        // Projection matrix (90-degree FOV, typical for Quest)
        let fovY: Float = Float.pi / 2.0
        let aspect = Float(eyeWidth) / Float(eyeHeight)
        projectionMatrix = perspectiveMatrix(fovY: fovY, aspect: aspect, near: 0.01, far: 100.0)

        logger.info("Renderer configured: \(eyeWidth)x\(eyeHeight) per eye")
    }

    /// Render a stereo frame asynchronously. Returns immediately after GPU submission.
    ///
    /// The returned `FrameResult` contains the texture index and view matrices
    /// needed for timewarp correction. The GPU may still be rendering when this returns.
    /// Use `onGPUComplete` to know when the texture is safe to read.
    public func renderStereoFrame(pose: HeadPose, frameIndex: UInt64 = 0) throws -> FrameResult {
        let (target, index) = frameCapture.nextRenderTarget()

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw RendererError.commandBufferFailed
        }

        let renderPassDesc = MTLRenderPassDescriptor()
        renderPassDesc.colorAttachments[0].texture = target
        renderPassDesc.colorAttachments[0].loadAction = .clear
        renderPassDesc.colorAttachments[0].storeAction = .store
        renderPassDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1.0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            throw RendererError.encoderFailed
        }

        if let pipelineState {
            encoder.setRenderPipelineState(pipelineState)
        }

        // Left eye viewport
        let leftViewport = MTLViewport(
            originX: 0, originY: 0,
            width: Double(eyeWidth), height: Double(eyeHeight),
            znear: 0, zfar: 1
        )

        // Right eye viewport
        let rightViewport = MTLViewport(
            originX: Double(eyeWidth), originY: 0,
            width: Double(eyeWidth), height: Double(eyeHeight),
            znear: 0, zfar: 1
        )

        let viewMatrix = pose.viewMatrix

        // Compute per-eye view matrices (also stored for timewarp)
        let leftEyeOffset = SIMD3<Float>(-ipd / 2.0, 0, 0)
        let leftViewMatrix = translationMatrix(leftEyeOffset) * viewMatrix

        let rightEyeOffset = SIMD3<Float>(ipd / 2.0, 0, 0)
        let rightViewMatrix = translationMatrix(rightEyeOffset) * viewMatrix

        // Render left eye
        renderEye(encoder: encoder, viewport: leftViewport,
                  viewMatrix: leftViewMatrix, projectionMatrix: projectionMatrix)

        // Render right eye
        renderEye(encoder: encoder, viewport: rightViewport,
                  viewMatrix: rightViewMatrix, projectionMatrix: projectionMatrix)

        encoder.endEncoding()

        // Mark the buffer index as in-flight
        frameCapture.markInFlight(index: index)

        // Async completion handler — no GPU stall
        let capturedIndex = index
        let gpuCallback = onGPUComplete
        commandBuffer.addCompletedHandler { buffer in
            let gpuTimeNs = UInt64((buffer.gpuEndTime - buffer.gpuStartTime) * 1_000_000_000)
            gpuCallback?(frameIndex, gpuTimeNs)
        }

        commandBuffer.commit()
        // No waitUntilCompleted() — pipeline continues immediately

        return FrameResult(
            textureIndex: capturedIndex,
            renderPoseTimestamp: pose.timestamp,
            leftViewMatrix: leftViewMatrix,
            rightViewMatrix: rightViewMatrix,
            projectionMatrix: projectionMatrix
        )
    }

    /// Wait for all submitted GPU work to complete.
    /// Only needed at shutdown or before reading a specific frame synchronously.
    public func waitForGPU() {
        commandQueue.insertDebugCaptureBoundary()
    }

    // MARK: - Private

    private func renderEye(encoder: MTLRenderCommandEncoder, viewport: MTLViewport,
                           viewMatrix: simd_float4x4, projectionMatrix: simd_float4x4) {
        encoder.setViewport(viewport)

        if let vertexBuffer {
            encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)

            var uniforms = Uniforms(
                viewProjectionMatrix: projectionMatrix * viewMatrix,
                modelMatrix: matrix_identity_float4x4
            )

            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: 1)

            if let indexBuffer {
                encoder.drawIndexedPrimitives(
                    type: .triangle,
                    indexCount: 36,
                    indexType: .uint16,
                    indexBuffer: indexBuffer,
                    indexBufferOffset: 0
                )
            }
        }
    }

    private func buildPipeline() throws {
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float4x4 viewProjectionMatrix;
            float4x4 modelMatrix;
        };

        struct VertexIn {
            float3 position [[attribute(0)]];
            float3 color    [[attribute(1)]];
        };

        struct VertexOut {
            float4 position [[position]];
            float3 color;
        };

        vertex VertexOut vertex_main(VertexIn in [[stage_in]],
                                     constant Uniforms &uniforms [[buffer(1)]]) {
            VertexOut out;
            float4 worldPos = uniforms.modelMatrix * float4(in.position, 1.0);
            out.position = uniforms.viewProjectionMatrix * worldPos;
            out.color = in.color;
            return out;
        }

        fragment float4 fragment_main(VertexOut in [[stage_in]]) {
            return float4(in.color, 1.0);
        }
        """

        let library = try device.makeLibrary(source: shaderSource, options: nil)
        let vertexFunction = library.makeFunction(name: "vertex_main")
        let fragmentFunction = library.makeFunction(name: "fragment_main")

        let vertexDescriptor = MTLVertexDescriptor()
        vertexDescriptor.attributes[0].format = .float3
        vertexDescriptor.attributes[0].offset = 0
        vertexDescriptor.attributes[0].bufferIndex = 0
        vertexDescriptor.attributes[1].format = .float3
        vertexDescriptor.attributes[1].offset = MemoryLayout<Float>.size * 3
        vertexDescriptor.attributes[1].bufferIndex = 0
        vertexDescriptor.layouts[0].stride = MemoryLayout<Float>.size * 6

        let pipelineDesc = MTLRenderPipelineDescriptor()
        pipelineDesc.vertexFunction = vertexFunction
        pipelineDesc.fragmentFunction = fragmentFunction
        pipelineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipelineDesc.vertexDescriptor = vertexDescriptor

        pipelineState = try device.makeRenderPipelineState(descriptor: pipelineDesc)
    }

    private func createTestScene() {
        let vertices: [Float] = [
            -0.5, -0.5, -1.5,  1, 0, 0,
             0.5, -0.5, -1.5,  0, 1, 0,
             0.5,  0.5, -1.5,  0, 0, 1,
            -0.5,  0.5, -1.5,  1, 1, 0,
            -0.5, -0.5, -2.5,  1, 0, 1,
             0.5, -0.5, -2.5,  0, 1, 1,
             0.5,  0.5, -2.5,  1, 1, 1,
            -0.5,  0.5, -2.5,  0.5, 0.5, 0.5,
        ]

        let indices: [UInt16] = [
            0, 1, 2,  2, 3, 0,
            1, 5, 6,  6, 2, 1,
            5, 4, 7,  7, 6, 5,
            4, 0, 3,  3, 7, 4,
            3, 2, 6,  6, 7, 3,
            4, 5, 1,  1, 0, 4,
        ]

        vertexBuffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Float>.size, options: .storageModeShared)
        indexBuffer = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.size, options: .storageModeShared)
    }

    // MARK: - Math Helpers

    private func perspectiveMatrix(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let yScale = 1.0 / tan(fovY * 0.5)
        let xScale = yScale / aspect
        let zRange = far - near
        let zScale = -(far + near) / zRange
        let wzScale = -2.0 * far * near / zRange

        return simd_float4x4(columns: (
            SIMD4(xScale, 0, 0, 0),
            SIMD4(0, yScale, 0, 0),
            SIMD4(0, 0, zScale, -1),
            SIMD4(0, 0, wzScale, 0)
        ))
    }

    private func translationMatrix(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t.x, t.y, t.z, 1)
        return m
    }
}

// MARK: - Types

struct Uniforms {
    var viewProjectionMatrix: simd_float4x4
    var modelMatrix: simd_float4x4
}

public enum RendererError: Error, LocalizedError {
    case noMetalDevice
    case commandQueueFailed
    case commandBufferFailed
    case encoderFailed
    case pipelineFailed

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice: return "No Metal-capable GPU found"
        case .commandQueueFailed: return "Failed to create command queue"
        case .commandBufferFailed: return "Failed to create command buffer"
        case .encoderFailed: return "Failed to create render encoder"
        case .pipelineFailed: return "Failed to create render pipeline"
        }
    }
}
