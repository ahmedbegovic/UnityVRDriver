#pragma once

/// QLNK TCP client — C port of QuestCompanion/.../QLNKClient.kt
/// Connects to the Mac server via TCP, performs the QLNK handshake,
/// and handles video frame reassembly and keepalive.

#include "qlnk_protocol.h"
#include <cstdint>
#include <functional>
#include <thread>
#include <atomic>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

class QLNKClient {
public:
    struct Callbacks {
        std::function<void(const qlnk::ConfigPayload&)> on_connected;
        std::function<void(uint64_t frame_index, uint64_t encoded_timestamp_ns, bool is_idr,
                           const uint8_t* nal_data, size_t nal_len)> on_video_frame;
        std::function<void(const char* reason)> on_disconnected;
    };

    explicit QLNKClient(Callbacks callbacks);
    ~QLNKClient();

    /// Connect and perform the QLNK handshake. Blocks until connected or fails.
    /// Returns true on success.
    bool connect(const char* host = "127.0.0.1", uint16_t port = qlnk::DEFAULT_PORT);

    /// Disconnect from the server.
    void disconnect();

    /// Send a head pose packet to the Mac.
    void send_head_pose(const qlnk::HeadPosePayload& pose);

    /// Request an IDR frame (keyframe).
    void request_idr();

    /// Send a frame acknowledgment with credit-based flow control.
    void send_frame_ack(uint64_t last_rendered_frame, uint8_t available_credits);

    bool is_connected() const { return connected_.load(); }

    // Stats
    uint64_t video_packets_received() const { return video_packets_.load(); }
    uint64_t frames_decoded() const { return frames_decoded_.load(); }

private:
    void send_packet(qlnk::PacketType type, const void* payload, uint32_t payload_len);
    bool read_exact(uint8_t* buf, size_t count);
    bool read_packet(qlnk::PacketHeader* header, std::vector<uint8_t>* payload);
    void receive_loop();
    void keepalive_loop();
    void handle_video_frame(const uint8_t* payload, size_t len);
    void handle_time_sync(const uint8_t* payload, size_t len);
    void cleanup_old_frames(uint64_t current_frame);

    Callbacks callbacks_;
    int sockfd_ = -1;
    std::atomic<bool> connected_{false};
    std::atomic<uint32_t> seq_num_{0};
    std::mutex send_mutex_;

    std::thread receive_thread_;
    std::thread keepalive_thread_;

    // Frame reassembly
    struct FrameBuffer {
        std::unordered_map<int, std::vector<uint8_t>> fragments;
        int total_fragments = 0;
        bool is_idr = false;
        uint64_t encoded_timestamp_ns = 0;
    };
    std::mutex frame_mutex_;
    std::unordered_map<uint64_t, FrameBuffer> frame_buffers_;

    // Stats
    std::atomic<uint64_t> video_packets_{0};
    std::atomic<uint64_t> frames_decoded_{0};
};
