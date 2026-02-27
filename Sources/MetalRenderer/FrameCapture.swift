import Metal
import CoreVideo
import IOSurface
import os

/// Zero-copy bridge from Metal textures to CVPixelBuffers via IOSurface.
/// VideoToolbox reads the CVPixelBuffer backed by the same IOSurface that Metal renders to.
///
/// Phase 3 improvements:
/// - In-flight tracking to prevent encoding a frame the GPU is still rendering
/// - Buffer availability query for pipeline stall detection
public final class FrameCapture: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "capture")
    private let device: MTLDevice
    private let pixelFormat: MTLPixelFormat

    // Triple-buffered for pipelining
    private var textures: [MTLTexture] = []
    private var pixelBuffers: [CVPixelBuffer] = []
    private var currentIndex: Int = 0
    private let bufferCount = 3

    /// Tracks which buffer indices are currently being rendered by the GPU.
    private var inFlightFlags: [Bool] = []
    private let lock = NSLock()

    public init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        self.device = device
        self.pixelFormat = pixelFormat
    }

    /// Allocate the shared texture/pixel-buffer pairs.
    public func allocate(width: Int, height: Int) throws {
        textures.removeAll()
        pixelBuffers.removeAll()
        inFlightFlags = Array(repeating: false, count: bufferCount)

        for _ in 0..<bufferCount {
            let (texture, pixelBuffer) = try createSharedPair(width: width, height: height)
            textures.append(texture)
            pixelBuffers.append(pixelBuffer)
        }

        logger.info("Allocated \(self.bufferCount) shared texture/pixelBuffer pairs (\(width)x\(height))")
    }

    /// Get the next available texture to render into.
    /// Skips buffers that are still in-flight on the GPU.
    public func nextRenderTarget() -> (texture: MTLTexture, index: Int) {
        lock.withLock {
            // Try to find a non-in-flight buffer starting from currentIndex
            for offset in 0..<bufferCount {
                let idx = (currentIndex + offset) % bufferCount
                if !inFlightFlags[idx] {
                    currentIndex = (idx + 1) % bufferCount
                    return (textures[idx], idx)
                }
            }
            // All in-flight — fall back to oldest (likely done by now)
            let idx = currentIndex
            currentIndex = (currentIndex + 1) % bufferCount
            return (textures[idx], idx)
        }
    }

    /// Mark a buffer as in-flight (GPU is rendering into it).
    public func markInFlight(index: Int) {
        lock.withLock { inFlightFlags[index] = true }
    }

    /// Mark a buffer as available (GPU finished rendering).
    public func markAvailable(index: Int) {
        lock.withLock { inFlightFlags[index] = false }
    }

    /// Check if a buffer is currently in-flight.
    public func isInFlight(index: Int) -> Bool {
        lock.withLock { inFlightFlags[index] }
    }

    /// Get the CVPixelBuffer corresponding to a rendered texture index.
    /// This pixel buffer can be passed directly to VideoToolbox — zero copy.
    public func pixelBuffer(at index: Int) -> CVPixelBuffer {
        pixelBuffers[index]
    }

    /// Get the MTLTexture at the given index (for timewarp compute shader access).
    public func texture(at index: Int) -> MTLTexture {
        textures[index]
    }

    /// Number of buffers currently in-flight (being rendered by GPU).
    public var inFlightCount: Int {
        lock.withLock { inFlightFlags.filter { $0 }.count }
    }

    // MARK: - Private

    private func createSharedPair(width: Int, height: Int) throws -> (MTLTexture, CVPixelBuffer) {
        let pixelBufferAttrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            pixelBufferAttrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw FrameCaptureError.pixelBufferCreationFailed(status)
        }

        guard let ioSurface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else {
            throw FrameCaptureError.noIOSurface
        }

        let textureDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        textureDesc.usage = [.renderTarget, .shaderRead, .shaderWrite]
        textureDesc.storageMode = .shared

        guard let texture = device.makeTexture(
            descriptor: textureDesc,
            iosurface: ioSurface,
            plane: 0
        ) else {
            throw FrameCaptureError.textureCreationFailed
        }

        return (texture, pb)
    }
}

public enum FrameCaptureError: Error, LocalizedError {
    case pixelBufferCreationFailed(CVReturn)
    case noIOSurface
    case textureCreationFailed

    public var errorDescription: String? {
        switch self {
        case .pixelBufferCreationFailed(let status): return "CVPixelBuffer creation failed: \(status)"
        case .noIOSurface: return "No IOSurface backing the pixel buffer"
        case .textureCreationFailed: return "Metal texture creation from IOSurface failed"
        }
    }
}
