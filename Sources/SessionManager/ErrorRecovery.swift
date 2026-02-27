import Foundation
import os

/// Handles error recovery: IDR requests, reconnection, graceful degradation,
/// and automatic session restart.
///
/// Phase 5: Full reconnection logic with exponential backoff, connection health
/// monitoring, and automatic quality degradation.
public final class ErrorRecovery: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "recovery")
    private let lock = NSLock()

    private var consecutiveErrors: Int = 0
    private var lastIDRRequest: UInt64 = 0
    private let idrCooldownNanos: UInt64 = 100_000_000 // 100ms between IDR requests

    // Reconnection state
    private var reconnectAttempts: Int = 0
    private let maxReconnectAttempts: Int = 5

    // Connection health
    private var successCount: Int = 0
    private var totalFrames: Int = 0
    private var healthCheckInterval: Int = 90 // frames (~1 second at 90Hz)

    // Quality degradation
    private var qualityLevel: QualityLevel = .full

    /// Called when a transport error occurs. Returns the recommended action.
    public func handleTransportError(_ error: Error) -> RecoveryAction {
        lock.lock()
        defer { lock.unlock() }

        consecutiveErrors += 1
        totalFrames += 1
        logger.warning("Transport error #\(self.consecutiveErrors): \(error.localizedDescription)")

        if consecutiveErrors < 3 {
            return .requestIDR
        } else if consecutiveErrors < 10 {
            return .reconnect
        } else if consecutiveErrors < 20 && reconnectAttempts < maxReconnectAttempts {
            reconnectAttempts += 1
            return .reconnectWithBackoff(delay: reconnectDelay())
        } else {
            return .abort
        }
    }

    /// Called when a frame is successfully delivered, resetting the error counter.
    public func reportSuccess() {
        lock.lock()
        defer { lock.unlock() }

        consecutiveErrors = 0
        successCount += 1
        totalFrames += 1

        if totalFrames % healthCheckInterval == 0 {
            updateHealthMetrics()
        }
    }

    /// Check if an IDR request should be sent (rate-limited).
    public func shouldRequestIDR() -> Bool {
        let now = mach_absolute_time()
        if now - lastIDRRequest > idrCooldownNanos {
            lastIDRRequest = now
            return true
        }
        return false
    }

    /// Reset reconnection state after a successful connection.
    public func resetReconnectionState() {
        lock.lock()
        defer { lock.unlock() }

        reconnectAttempts = 0
        consecutiveErrors = 0
        qualityLevel = .full
    }

    /// Connection health score (0.0 = terrible, 1.0 = perfect).
    public var healthScore: Double {
        lock.lock()
        defer { lock.unlock() }
        guard totalFrames > 0 else { return 1.0 }
        return Double(successCount) / Double(totalFrames)
    }

    /// Current quality level recommendation.
    public var currentQualityLevel: QualityLevel {
        lock.lock()
        defer { lock.unlock() }
        return qualityLevel
    }

    /// Number of consecutive errors.
    public var errorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return consecutiveErrors
    }

    // MARK: - Private

    private func reconnectDelay() -> TimeInterval {
        let base: TimeInterval = 1.0
        return base * pow(2.0, Double(min(reconnectAttempts - 1, 4)))
    }

    private func updateHealthMetrics() {
        let health = Double(successCount) / Double(totalFrames)

        if health < 0.90 && qualityLevel == .full {
            qualityLevel = .reduced
            logger.info("Quality degraded to reduced (health: \(health, format: .fixed(precision: 2)))")
        } else if health < 0.75 && qualityLevel == .reduced {
            qualityLevel = .minimal
            logger.info("Quality degraded to minimal (health: \(health, format: .fixed(precision: 2)))")
        } else if health > 0.98 && qualityLevel != .full {
            qualityLevel = .full
            logger.info("Quality restored to full (health: \(health, format: .fixed(precision: 2)))")
        }

        successCount = 0
        totalFrames = 0
    }

    // MARK: - Types

    public enum RecoveryAction: Sendable {
        case requestIDR
        case reconnect
        case reconnectWithBackoff(delay: TimeInterval)
        case abort
    }

    public enum QualityLevel: Sendable {
        case full
        case reduced
        case minimal

        public var bitrateMultiplier: Double {
            switch self {
            case .full: return 1.0
            case .reduced: return 0.65
            case .minimal: return 0.35
            }
        }
    }
}
