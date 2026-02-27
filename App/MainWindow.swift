import SwiftUI

struct MainWindow: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Header
            headerSection

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    // Connection status
                    statusSection

                    // Settings
                    if !viewModel.isStreaming {
                        settingsSection
                    }

                    // Statistics
                    if viewModel.isStreaming {
                        statisticsSection
                    }

                    // Error display
                    if let error = viewModel.errorMessage {
                        errorSection(error)
                    }
                }
                .padding()
            }

            Divider()

            // Action button
            actionSection
        }
        .frame(minWidth: 400, minHeight: 500)
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("UnityDriver")
                    .font(.title2.bold())
                Text("Quest Link for macOS")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Circle()
                .fill(statusColor)
                .frame(width: 12, height: 12)
            Text(viewModel.connectionState)
                .font(.caption.bold())
                .foregroundColor(.secondary)
        }
        .padding()
    }

    private var statusSection: some View {
        GroupBox("Connection") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Status", systemImage: "circle.fill")
                        .foregroundColor(statusColor)
                    Spacer()
                    Text(viewModel.connectionState)
                        .foregroundColor(.secondary)
                }
                if viewModel.isStreaming {
                    HStack {
                        Label("Frames", systemImage: "film")
                        Spacer()
                        Text("\(viewModel.frameCount)")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var settingsSection: some View {
        GroupBox("Settings") {
            VStack(alignment: .leading, spacing: 12) {
                // Resolution
                Picker("Resolution", selection: $viewModel.selectedResolution) {
                    ForEach(AppViewModel.Resolution.allCases, id: \.self) { res in
                        Text(res.rawValue).tag(res)
                    }
                }

                // Refresh Rate
                Picker("Refresh Rate", selection: $viewModel.selectedRefreshRate) {
                    Text("72 Hz").tag(72)
                    Text("90 Hz").tag(90)
                    Text("120 Hz").tag(120)
                }

                // Codec
                Picker("Codec", selection: $viewModel.selectedCodec) {
                    Text("H.264").tag("H.264")
                    Text("HEVC").tag("HEVC")
                }

                // Transport preference
                Toggle("Prefer USB over Wi-Fi", isOn: $viewModel.preferUSB)
            }
            .padding(.vertical, 4)
        }
    }

    private var statisticsSection: some View {
        GroupBox("Performance") {
            VStack(spacing: 8) {
                statRow("FPS", value: String(format: "%.0f", viewModel.fps), unit: "fps")
                statRow("Render", value: String(format: "%.1f", viewModel.renderLatencyMs), unit: "ms")
                statRow("Encode", value: String(format: "%.1f", viewModel.encodeLatencyMs), unit: "ms")
                statRow("End-to-End", value: String(format: "%.1f", viewModel.endToEndLatencyMs), unit: "ms")
                statRow("Bitrate", value: String(format: "%.0f", viewModel.bitrateKbps / 1000), unit: "Mbps")
            }
            .padding(.vertical, 4)
        }
    }

    private func errorSection(_ message: String) -> some View {
        GroupBox {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
    }

    private var actionSection: some View {
        HStack {
            Spacer()
            if viewModel.isStreaming {
                Button("Stop Streaming") {
                    viewModel.stopSession()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Button("Start Streaming") {
                    viewModel.startSession()
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .padding()
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch viewModel.connectionState {
        case "Streaming": return .green
        case "Connecting...": return .orange
        case "Error": return .red
        default: return .gray
        }
    }

    private func statRow(_ label: String, value: String, unit: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .monospacedDigit()
                .bold()
            Text(unit)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}
