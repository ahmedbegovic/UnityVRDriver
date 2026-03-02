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
/// - In-flight semaphore pacing (prevents CPU from getting too far ahead of GPU)
/// - Mac-side timewarp reprojection via compute shader
public final class Renderer: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "renderer")
    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var depthStencilState: MTLDepthStencilState?

    // Timewarp compute pipeline
    private var timewarpPipelineState: MTLComputePipelineState?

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

    // In-flight semaphore: limits how many frames the CPU can queue ahead of GPU
    private let maxInFlightFrames = 3
    private let inFlightSemaphore: DispatchSemaphore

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

    /// The most recently submitted command buffer, for synchronization before encoding.
    private var lastCommandBuffer: MTLCommandBuffer?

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
        self.inFlightSemaphore = DispatchSemaphore(value: maxInFlightFrames)
    }

    /// Configure the renderer for given eye resolution.
    public func configure(eyeWidth: Int, eyeHeight: Int) throws {
        self.eyeWidth = eyeWidth
        self.eyeHeight = eyeHeight

        // Allocate shared render targets (stereo side-by-side: 2x eye width)
        try frameCapture.allocate(width: eyeWidth * 2, height: eyeHeight)

        // Build render pipeline
        try buildPipeline()

        // Build timewarp compute pipeline
        try buildTimewarpPipeline()

        // Create test scene geometry
        createTestScene()

        // Projection matrix (90-degree FOV, typical for Quest)
        let fovY: Float = Float.pi / 2.0
        let aspect = Float(eyeWidth) / Float(eyeHeight)
        projectionMatrix = perspectiveMatrix(fovY: fovY, aspect: aspect, near: 0.01, far: 100.0)

        logger.info("Renderer configured: \(eyeWidth)x\(eyeHeight) per eye, \(self.maxInFlightFrames) in-flight buffers")
    }

    /// Render a stereo frame asynchronously. Returns immediately after GPU submission.
    ///
    /// The returned `FrameResult` contains the texture index and view matrices
    /// needed for timewarp correction. The GPU may still be rendering when this returns.
    /// Use `onGPUComplete` to know when the texture is safe to read.
    public func renderStereoFrame(pose: HeadPose, frameIndex: UInt64 = 0) throws -> FrameResult {
        // Wait for an in-flight slot (blocks if GPU is maxInFlightFrames behind)
        inFlightSemaphore.wait()

        let (target, index) = frameCapture.nextRenderTarget()

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            inFlightSemaphore.signal()
            throw RendererError.commandBufferFailed
        }

        let renderPassDesc = MTLRenderPassDescriptor()
        renderPassDesc.colorAttachments[0].texture = target
        renderPassDesc.colorAttachments[0].loadAction = .clear
        renderPassDesc.colorAttachments[0].storeAction = .store
        renderPassDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1.0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            inFlightSemaphore.signal()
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

        // Async completion handler — no GPU stall; signals semaphore for next frame
        let gpuCallback = onGPUComplete
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { buffer in
            let gpuTimeNs = UInt64((buffer.gpuEndTime - buffer.gpuStartTime) * 1_000_000_000)
            gpuCallback?(frameIndex, gpuTimeNs)
            semaphore.signal()
        }

        commandBuffer.commit()

        // Store for GPU synchronization before encoding
        lastCommandBuffer = commandBuffer

        return FrameResult(
            textureIndex: index,
            renderPoseTimestamp: pose.timestamp,
            leftViewMatrix: leftViewMatrix,
            rightViewMatrix: rightViewMatrix,
            projectionMatrix: projectionMatrix
        )
    }

    /// Apply timewarp reprojection to correct for head rotation between render time and display time.
    /// This is the single most impactful latency reduction technique for VR streaming.
    public func applyTimewarp(frameResult: FrameResult, currentPose: HeadPose) throws {
        guard let timewarpPipeline = timewarpPipelineState else { return }

        let inputTexture = frameCapture.texture(at: frameResult.textureIndex)
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.commandBufferFailed
        }

        let currentViewMatrix = currentPose.viewMatrix
        let leftEyeOffset = SIMD3<Float>(-ipd / 2.0, 0, 0)
        let currentLeftView = translationMatrix(leftEyeOffset) * currentViewMatrix
        let rightEyeOffset = SIMD3<Float>(ipd / 2.0, 0, 0)
        let currentRightView = translationMatrix(rightEyeOffset) * currentViewMatrix

        var uniforms = StereoTimewarpUniforms(
            renderViewMatrixL: frameResult.leftViewMatrix,
            renderViewMatrixR: frameResult.rightViewMatrix,
            currentViewMatrixL: currentLeftView,
            currentViewMatrixR: currentRightView,
            projectionMatrix: frameResult.projectionMatrix,
            eyeResolution: SIMD2<Float>(Float(eyeWidth), Float(eyeHeight)),
            edgeFadeWidth: 0.05
        )

        computeEncoder.setComputePipelineState(timewarpPipeline)
        computeEncoder.setTexture(inputTexture, index: 0)
        computeEncoder.setTexture(inputTexture, index: 1)
        computeEncoder.setBytes(&uniforms, length: MemoryLayout<StereoTimewarpUniforms>.size, index: 0)

        let threadGroupSize = MTLSize(width: 16, height: 16, depth: 1)
        let gridSize = MTLSize(width: eyeWidth * 2, height: eyeHeight, depth: 1)
        computeEncoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadGroupSize)

        computeEncoder.endEncoding()
        commandBuffer.commit()
    }

    /// Block until the most recently submitted render command buffer completes.
    /// Must be called before reading the pixel buffer for encoding.
    public func waitForLastRender() {
        lastCommandBuffer?.waitUntilCompleted()
        lastCommandBuffer = nil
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

    private func buildTimewarpPipeline() throws {
        let timewarpSource = timewarpShaderSource()
        let library = try device.makeLibrary(source: timewarpSource, options: nil)
        guard let function = library.makeFunction(name: "stereo_timewarp_reprojection") else {
            logger.warning("Timewarp shader function not found — timewarp disabled")
            return
        }
        timewarpPipelineState = try device.makeComputePipelineState(function: function)
        logger.info("Timewarp compute pipeline ready")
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

    // MARK: - Timewarp Shader Source

    private func timewarpShaderSource() -> String {
        return """
        #include <metal_stdlib>
        using namespace metal;

        float4x4 tw_inverse4x4(float4x4 m) {
            float4 c0=m[0],c1=m[1],c2=m[2],c3=m[3];
            float4 s0=float4(
                c1.y*(c2.z*c3.w-c2.w*c3.z)-c2.y*(c1.z*c3.w-c1.w*c3.z)+c3.y*(c1.z*c2.w-c1.w*c2.z),
               -(c0.y*(c2.z*c3.w-c2.w*c3.z)-c2.y*(c0.z*c3.w-c0.w*c3.z)+c3.y*(c0.z*c2.w-c0.w*c2.z)),
                c0.y*(c1.z*c3.w-c1.w*c3.z)-c1.y*(c0.z*c3.w-c0.w*c3.z)+c3.y*(c0.z*c1.w-c0.w*c1.z),
               -(c0.y*(c1.z*c2.w-c1.w*c2.z)-c1.y*(c0.z*c2.w-c0.w*c2.z)+c2.y*(c0.z*c1.w-c0.w*c1.z)));
            float det=c0.x*s0.x+c1.x*s0.y+c2.x*s0.z+c3.x*s0.w;
            if(abs(det)<1e-10) return float4x4(1.0);
            float invDet=1.0/det;
            float4 s1=float4(
               -(c1.x*(c2.z*c3.w-c2.w*c3.z)-c2.x*(c1.z*c3.w-c1.w*c3.z)+c3.x*(c1.z*c2.w-c1.w*c2.z)),
                c0.x*(c2.z*c3.w-c2.w*c3.z)-c2.x*(c0.z*c3.w-c0.w*c3.z)+c3.x*(c0.z*c2.w-c0.w*c2.z),
               -(c0.x*(c1.z*c3.w-c1.w*c3.z)-c1.x*(c0.z*c3.w-c0.w*c3.z)+c3.x*(c0.z*c1.w-c0.w*c1.z)),
                c0.x*(c1.z*c2.w-c1.w*c2.z)-c1.x*(c0.z*c2.w-c0.w*c2.z)+c2.x*(c0.z*c1.w-c0.w*c1.z));
            float4 s2=float4(
                c1.x*(c2.y*c3.w-c2.w*c3.y)-c2.x*(c1.y*c3.w-c1.w*c3.y)+c3.x*(c1.y*c2.w-c1.w*c2.y),
               -(c0.x*(c2.y*c3.w-c2.w*c3.y)-c2.x*(c0.y*c3.w-c0.w*c3.y)+c3.x*(c0.y*c2.w-c0.w*c2.y)),
                c0.x*(c1.y*c3.w-c1.w*c3.y)-c1.x*(c0.y*c3.w-c0.w*c3.y)+c3.x*(c0.y*c1.w-c0.w*c1.y),
               -(c0.x*(c1.y*c2.w-c1.w*c2.y)-c1.x*(c0.y*c2.w-c0.w*c2.y)+c2.x*(c0.y*c1.w-c0.w*c1.y)));
            float4 s3=float4(
               -(c1.x*(c2.y*c3.z-c2.z*c3.y)-c2.x*(c1.y*c3.z-c1.z*c3.y)+c3.x*(c1.y*c2.z-c1.z*c2.y)),
                c0.x*(c2.y*c3.z-c2.z*c3.y)-c2.x*(c0.y*c3.z-c0.z*c3.y)+c3.x*(c0.y*c2.z-c0.z*c2.y),
               -(c0.x*(c1.y*c3.z-c1.z*c3.y)-c1.x*(c0.y*c3.z-c0.z*c3.y)+c3.x*(c0.y*c1.z-c0.z*c1.y)),
                c0.x*(c1.y*c2.z-c1.z*c2.y)-c1.x*(c0.y*c2.z-c0.z*c2.y)+c2.x*(c0.y*c1.z-c0.z*c1.y));
            return float4x4(s0*invDet,s1*invDet,s2*invDet,s3*invDet);
        }

        struct StereoTimewarpUniforms {
            float4x4 renderViewMatrixL;
            float4x4 renderViewMatrixR;
            float4x4 currentViewMatrixL;
            float4x4 currentViewMatrixR;
            float4x4 projectionMatrix;
            float2 eyeResolution;
            float edgeFadeWidth;
        };

        kernel void stereo_timewarp_reprojection(
            texture2d<float, access::read> inputTexture [[texture(0)]],
            texture2d<float, access::write> outputTexture [[texture(1)]],
            constant StereoTimewarpUniforms &uniforms [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]])
        {
            float2 eyeRes=uniforms.eyeResolution;
            float totalWidth=eyeRes.x*2.0;
            if(float(gid.x)>=totalWidth||float(gid.y)>=eyeRes.y) return;
            bool isRightEye=float(gid.x)>=eyeRes.x;
            float eyeOffsetX=isRightEye?eyeRes.x:0.0;
            float4x4 renderView=isRightEye?uniforms.renderViewMatrixR:uniforms.renderViewMatrixL;
            float4x4 currentView=isRightEye?uniforms.currentViewMatrixR:uniforms.currentViewMatrixL;
            float2 localPos=float2(float(gid.x)-eyeOffsetX,float(gid.y));
            float2 uv=(localPos+0.5)/eyeRes;
            float2 ndc=uv*2.0-1.0;
            float4 clipPos=float4(ndc.x,-ndc.y,1.0,1.0);
            float4x4 invProj=tw_inverse4x4(uniforms.projectionMatrix);
            float4 viewDir=invProj*clipPos;
            viewDir/=viewDir.w;
            float4x4 renderInv=tw_inverse4x4(renderView);
            float4x4 deltaRotation=currentView*renderInv;
            float4 correctedDir=deltaRotation*viewDir;
            float4 correctedClip=uniforms.projectionMatrix*correctedDir;
            float2 correctedNDC=correctedClip.xy/correctedClip.w;
            float2 correctedUV=correctedNDC*0.5+0.5;
            correctedUV.y=1.0-correctedUV.y;
            float fadeWidth=max(uniforms.edgeFadeWidth,0.001);
            float fadeX=min(smoothstep(0.0,fadeWidth,correctedUV.x),smoothstep(0.0,fadeWidth,1.0-correctedUV.x));
            float fadeY=min(smoothstep(0.0,fadeWidth,correctedUV.y),smoothstep(0.0,fadeWidth,1.0-correctedUV.y));
            float fade=fadeX*fadeY;
            if(correctedUV.x>=0.0&&correctedUV.x<=1.0&&correctedUV.y>=0.0&&correctedUV.y<=1.0){
                float2 srcUV=float2((correctedUV.x*eyeRes.x+eyeOffsetX)/totalWidth,correctedUV.y);
                uint2 srcPos=uint2(clamp(srcUV*float2(totalWidth,eyeRes.y),float2(0),float2(totalWidth-1,eyeRes.y-1)));
                float4 color=inputTexture.read(srcPos);
                color.rgb*=fade;
                outputTexture.write(color,gid);
            } else {
                outputTexture.write(float4(0,0,0,1),gid);
            }
        }
        """
    }
}

// MARK: - Types

struct Uniforms {
    var viewProjectionMatrix: simd_float4x4
    var modelMatrix: simd_float4x4
}

struct StereoTimewarpUniforms {
    var renderViewMatrixL: simd_float4x4
    var renderViewMatrixR: simd_float4x4
    var currentViewMatrixL: simd_float4x4
    var currentViewMatrixR: simd_float4x4
    var projectionMatrix: simd_float4x4
    var eyeResolution: SIMD2<Float>
    var edgeFadeWidth: Float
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
