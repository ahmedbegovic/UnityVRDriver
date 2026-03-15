import SwiftUI
import Combine
import SessionManager

@MainActor
final class AppViewModel: ObservableObject {
    @Published var connectionState: String = "Disconnected"
    @Published var fps: Double = 0
    @Published var renderLatencyMs: Double = 0
    @Published var encodeLatencyMs: Double = 0
    @Published var endToEndLatencyMs: Double = 0
    @Published var bitrateKbps: Double = 0
    @Published var frameCount: UInt64 = 0
    @Published var isStreaming = false
    @Published var errorMessage: String?

    // Error recovery stats
    @Published var connectionHealthScore: Double = 1.0
    @Published var qualityLevelLabel: String = "Full"
    @Published var consecutiveErrors: Int = 0

    // Pipeline diagnostics
    @Published var framesEncoded: UInt64 = 0
    @Published var framesSent: UInt64 = 0
    @Published var renderErrors: UInt64 = 0

    // Audio stats
    @Published var audioActive: Bool = false

    // Settings
    @Published var selectedRefreshRate: Int = 72
    @Published var selectedResolution: Resolution = .quest2
    @Published var selectedCodec: String = "HEVC"
    @Published var preferUSB: Bool = true
    @Published var audioEnabled: Bool = true
    @Published var selectedBitrateKbps: Int = 60_000

    private var session: VRSession?
    private var statsTimer: Timer?

    enum Resolution: String, CaseIterable {
        case quest2 = "Quest 2 (1832x1920)"
        case quest3 = "Quest 3 (2064x2208)"
        case custom = "Custom"

        var eyeWidth: Int {
            switch self {
            case .quest2: return 1832
            case .quest3: return 2064
            case .custom: return 2064
            }
        }

        var eyeHeight: Int {
            switch self {
            case .quest2: return 1920
            case .quest3: return 2208
            case .custom: return 2208
            }
        }
    }

    func startSession() {
        Task {
            do {
                let config = SessionConfiguration(
                    eyeWidth: selectedResolution.eyeWidth,
                    eyeHeight: selectedResolution.eyeHeight,
                    refreshRate: selectedRefreshRate,
                    bitrateKbps: selectedBitrateKbps,
                    codec: selectedCodec == "HEVC" ? .hevc : .h264,
                    preferUSB: preferUSB
                )

                let vrSession = try VRSession(configuration: config)
                self.session = vrSession

                connectionState = "Connecting..."
                isStreaming = true
                errorMessage = nil

                startStatsUpdater()

                try await vrSession.start()
                connectionState = "Streaming"
            } catch {
                connectionState = "Error"
                errorMessage = error.localizedDescription
                isStreaming = false
            }
        }
    }

    func startTCPServer() {
        Task {
            do {
                let config = SessionConfiguration(
                    eyeWidth: selectedResolution.eyeWidth,
                    eyeHeight: selectedResolution.eyeHeight,
                    refreshRate: selectedRefreshRate,
                    bitrateKbps: selectedBitrateKbps,
                    codec: selectedCodec == "HEVC" ? .hevc : .h264,
                    preferUSB: preferUSB
                )

                let vrSession = try VRSession(configuration: config)
                self.session = vrSession

                connectionState = "Waiting for Quest..."
                isStreaming = true
                errorMessage = nil

                startStatsUpdater()

                try await vrSession.startTCPServer()
                connectionState = "Streaming"
            } catch {
                connectionState = "Error"
                errorMessage = error.localizedDescription
                isStreaming = false
            }
        }
    }

    func startLoopbackTest() {
        Task {
            do {
                let config = SessionConfiguration(
                    eyeWidth: selectedResolution.eyeWidth,
                    eyeHeight: selectedResolution.eyeHeight,
                    refreshRate: selectedRefreshRate,
                    bitrateKbps: selectedBitrateKbps,
                    codec: selectedCodec == "HEVC" ? .hevc : .h264,
                    preferUSB: preferUSB
                )

                let vrSession = try VRSession(configuration: config)
                self.session = vrSession

                connectionState = "Loopback Test"
                isStreaming = true
                errorMessage = nil

                startStatsUpdater()

                try await vrSession.startLoopback()
            } catch {
                connectionState = "Error"
                errorMessage = error.localizedDescription
                isStreaming = false
            }
        }
    }

    func stopSession() {
        Task {
            await session?.stop()
            session = nil
            connectionState = "Disconnected"
            isStreaming = false
            statsTimer?.invalidate()
            statsTimer = nil
            fps = 0
            renderLatencyMs = 0
            encodeLatencyMs = 0
            endToEndLatencyMs = 0
            connectionHealthScore = 1.0
            qualityLevelLabel = "Full"
            consecutiveErrors = 0
            framesEncoded = 0
            framesSent = 0
            renderErrors = 0
            audioActive = false
        }
    }

    private func startStatsUpdater() {
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session else { return }
                let stats = session.statistics

                // Update connection state from session (fixes "Waiting for Quest..." bug)
                let sessionState = session.stateDescription
                if sessionState != self.connectionState {
                    self.connectionState = sessionState
                }

                self.fps = stats.fps
                self.renderLatencyMs = stats.renderLatencyMs
                self.encodeLatencyMs = stats.encodeLatencyMs
                self.endToEndLatencyMs = stats.endToEndLatencyMs
                self.bitrateKbps = stats.bitrateKbps
                self.frameCount = stats.frameIndex
                self.framesEncoded = stats.framesEncoded
                self.framesSent = stats.framesSent
                self.renderErrors = stats.renderErrors
                self.connectionHealthScore = stats.connectionHealthScore
                self.consecutiveErrors = stats.consecutiveErrors
                self.audioActive = stats.audioEnabled && self.audioEnabled

                switch stats.qualityLevel {
                case .full: self.qualityLevelLabel = "Full"
                case .reduced: self.qualityLevelLabel = "Reduced"
                case .minimal: self.qualityLevelLabel = "Minimal"
                }
            }
        }
    }
}
