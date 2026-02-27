import Foundation
import os

/// Handles error recovery: IDR requests, reconnection, and graceful degradation.
public final class ErrorRecovery: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "recovery")
    private var consecutiveErrors: Int = 0
    private var lastIDRRequest: UInt64 = 0
    private let idrCooldownNanos: UInt64 = 100_000_000 // 100ms between IDR requests

    /// Called when a transport error occurs. Returns the recommended action.
    public func handleTransportError(_ error: Error) -> RecoveryAction {
        consecutiveErrors += 1
        logger.warning("Transport error #\(self.consecutiveErrors): \(error.localizedDescription)")

        if consecutiveErrors < 3 {
            return .requestIDR
        } else if consecutiveErrors < 10 {
            return .reconnect
        } else {
            return .abort
        }
    }

    /// Called when a frame is successfully delivered, resetting the error counter.
    public func reportSuccess() {
        consecutiveErrors = 0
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

    public enum RecoveryAction: Sendable {
        case requestIDR
        case reconnect
        case abort
    }
}
