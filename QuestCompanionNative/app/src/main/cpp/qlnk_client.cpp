#include "qlnk_client.h"
#include "log.h"

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>
#include <chrono>

QLNKClient::QLNKClient(Callbacks callbacks)
    : callbacks_(std::move(callbacks)) {}

QLNKClient::~QLNKClient() {
    disconnect();
}

bool QLNKClient::connect(const char* host, uint16_t port) {
    LOGI("Connecting to %s:%d...", host, port);

    sockfd_ = socket(AF_INET, SOCK_STREAM, 0);
    if (sockfd_ < 0) {
        LOGE("Failed to create socket: %s", strerror(errno));
        return false;
    }

    // Set TCP_NODELAY for low latency
    int flag = 1;
    setsockopt(sockfd_, IPPROTO_TCP, TCP_NODELAY, &flag, sizeof(flag));

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    inet_pton(AF_INET, host, &addr.sin_addr);

    if (::connect(sockfd_, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
        LOGE("Connect failed: %s", strerror(errno));
        close(sockfd_);
        sockfd_ = -1;
        return false;
    }

    LOGI("TCP connected");

    // Wait for handshake from Mac
    qlnk::PacketHeader header;
    std::vector<uint8_t> payload;

    if (!read_packet(&header, &payload) || header.type != qlnk::TYPE_HANDSHAKE) {
        LOGE("Expected handshake, got type: 0x%04X", header.type);
        close(sockfd_);
        sockfd_ = -1;
        return false;
    }
    LOGI("Received handshake from Mac");

    // Send handshake ack
    auto ack = qlnk::serialize_handshake_ack("Quest-OpenXR");
    send_packet(qlnk::TYPE_HANDSHAKE_ACK, ack.data(), ack.size());
    LOGI("Sent handshake ack");

    // Wait for config
    if (!read_packet(&header, &payload) || header.type != qlnk::TYPE_CONFIG) {
        LOGE("Expected config, got type: 0x%04X", header.type);
        close(sockfd_);
        sockfd_ = -1;
        return false;
    }

    qlnk::ConfigPayload config;
    if (!qlnk::parse_config(payload.data(), payload.size(), &config)) {
        LOGE("Failed to parse config");
        close(sockfd_);
        sockfd_ = -1;
        return false;
    }

    LOGI("Config: %dx%d @ %dHz, codec=%s, bitrate=%dkbps",
         config.width, config.height, config.refresh_rate,
         config.codec == 0 ? "H.264" : "HEVC", config.bitrate_kbps);

    // Send config ack (empty payload)
    send_packet(qlnk::TYPE_CONFIG_ACK, nullptr, 0);
    LOGI("Sent config ack — handshake complete");

    connected_.store(true);

    // Notify listener
    if (callbacks_.on_connected) {
        callbacks_.on_connected(config);
    }

    // Start receive loop
    receive_thread_ = std::thread(&QLNKClient::receive_loop, this);

    // Start keepalive loop
    keepalive_thread_ = std::thread(&QLNKClient::keepalive_loop, this);

    return true;
}

void QLNKClient::disconnect() {
    if (!connected_.exchange(false) && sockfd_ < 0) return;

    LOGI("Disconnecting...");

    // Send disconnect packet (best effort)
    if (sockfd_ >= 0) {
        send_packet(qlnk::TYPE_DISCONNECT, nullptr, 0);
        close(sockfd_);
        sockfd_ = -1;
    }

    if (receive_thread_.joinable()) receive_thread_.join();
    if (keepalive_thread_.joinable()) keepalive_thread_.join();

    {
        std::lock_guard<std::mutex> lock(frame_mutex_);
        frame_buffers_.clear();
    }
}

void QLNKClient::send_head_pose(const qlnk::HeadPosePayload& pose) {
    send_packet(qlnk::TYPE_HEAD_POSE, &pose, sizeof(pose));
}

void QLNKClient::request_idr() {
    send_packet(qlnk::TYPE_VIDEO_IDR_REQ, nullptr, 0);
    LOGD("Requested IDR");
}

void QLNKClient::send_frame_ack(uint64_t last_rendered_frame, uint8_t available_credits) {
    qlnk::FrameAckPayload ack{};
    ack.last_rendered_frame = last_rendered_frame;
    ack.available_credits = available_credits;
    send_packet(qlnk::TYPE_FRAME_STATS, &ack, sizeof(ack));
}

void QLNKClient::send_packet(qlnk::PacketType type, const void* payload, uint32_t payload_len) {
    if (sockfd_ < 0) return;

    uint32_t seq = seq_num_.fetch_add(1);
    auto packet = qlnk::build_packet(type, payload, payload_len, seq);

    std::lock_guard<std::mutex> lock(send_mutex_);
    size_t total = packet.size();
    size_t sent = 0;
    while (sent < total) {
        ssize_t n = ::send(sockfd_, packet.data() + sent, total - sent, MSG_NOSIGNAL);
        if (n <= 0) {
            LOGE("Send failed: %s", strerror(errno));
            return;
        }
        sent += n;
    }
}

bool QLNKClient::read_exact(uint8_t* buf, size_t count) {
    size_t offset = 0;
    while (offset < count) {
        ssize_t n = recv(sockfd_, buf + offset, count - offset, 0);
        if (n <= 0) return false;
        offset += n;
    }
    return true;
}

bool QLNKClient::read_packet(qlnk::PacketHeader* header, std::vector<uint8_t>* payload) {
    uint8_t header_buf[qlnk::HEADER_SIZE];
    if (!read_exact(header_buf, qlnk::HEADER_SIZE)) return false;
    if (!qlnk::parse_header(header_buf, qlnk::HEADER_SIZE, header)) return false;

    if (header->payload_length > 0) {
        payload->resize(header->payload_length);
        if (!read_exact(payload->data(), header->payload_length)) return false;
    } else {
        payload->clear();
    }

    return true;
}

void QLNKClient::receive_loop() {
    LOGI("Receive loop started");

    while (connected_.load()) {
        qlnk::PacketHeader header;
        std::vector<uint8_t> payload;

        if (!read_packet(&header, &payload)) {
            LOGI("Connection lost");
            break;
        }

        switch (header.type) {
            case qlnk::TYPE_KEEPALIVE:
                send_packet(qlnk::TYPE_KEEPALIVE, nullptr, 0);
                break;

            case qlnk::TYPE_VIDEO_FRAME:
                video_packets_.fetch_add(1);
                if (video_packets_.load() == 1) {
                    LOGI("First video packet! payload=%zu bytes", payload.size());
                }
                handle_video_frame(payload.data(), payload.size());
                break;

            case qlnk::TYPE_TIME_SYNC:
                handle_time_sync(payload.data(), payload.size());
                break;

            case qlnk::TYPE_DISCONNECT:
                LOGI("Server disconnected");
                connected_.store(false);
                if (callbacks_.on_disconnected) {
                    callbacks_.on_disconnected("Server disconnected");
                }
                return;

            default:
                LOGD("Unhandled packet type: 0x%04X, payload=%zu bytes",
                     header.type, payload.size());
                break;
        }
    }

    connected_.store(false);
    if (callbacks_.on_disconnected) {
        callbacks_.on_disconnected("Connection lost");
    }

    LOGI("Receive loop ended");
}

void QLNKClient::keepalive_loop() {
    while (connected_.load()) {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        if (!connected_.load()) break;
        send_packet(qlnk::TYPE_KEEPALIVE, nullptr, 0);
    }
}

void QLNKClient::handle_video_frame(const uint8_t* payload, size_t len) {
    qlnk::VideoFrameHeader vfh;
    if (!qlnk::parse_video_frame_header(payload, len, &vfh)) return;

    const uint8_t* nal_data = payload + qlnk::VIDEO_FRAME_HEADER_SIZE;
    size_t nal_len = len - qlnk::VIDEO_FRAME_HEADER_SIZE;

    uint64_t frame_idx = vfh.frame_index;
    int total_frags = vfh.total_fragments & 0xFFFF;
    int frag_idx = vfh.fragment_index & 0xFFFF;

    if (total_frags == 1) {
        // Single fragment — deliver immediately
        frames_decoded_.fetch_add(1);
        if (callbacks_.on_video_frame) {
            callbacks_.on_video_frame(frame_idx, vfh.encoded_timestamp, vfh.is_idr != 0,
                                      nal_data, nal_len);
        }
        return;
    }

    // Multi-fragment: accumulate
    {
        std::lock_guard<std::mutex> lock(frame_mutex_);

        auto& fb = frame_buffers_[frame_idx];
        fb.total_fragments = total_frags;
        if (vfh.is_idr) fb.is_idr = true;
        fb.encoded_timestamp_ns = vfh.encoded_timestamp;
        fb.fragments[frag_idx] = std::vector<uint8_t>(nal_data, nal_data + nal_len);

        if (static_cast<int>(fb.fragments.size()) == total_frags) {
            // All fragments received — reassemble in order
            size_t total_size = 0;
            for (auto& [idx, frag] : fb.fragments) {
                total_size += frag.size();
            }

            std::vector<uint8_t> assembled(total_size);
            size_t offset = 0;
            for (int i = 0; i < total_frags; i++) {
                auto it = fb.fragments.find(i);
                if (it == fb.fragments.end()) {
                    // Missing fragment — request IDR and discard
                    request_idr();
                    frame_buffers_.erase(frame_idx);
                    return;
                }
                memcpy(assembled.data() + offset, it->second.data(), it->second.size());
                offset += it->second.size();
            }

            bool is_idr = fb.is_idr;
            uint64_t encoded_timestamp_ns = fb.encoded_timestamp_ns;
            frame_buffers_.erase(frame_idx);
            cleanup_old_frames(frame_idx);

            frames_decoded_.fetch_add(1);
            if (callbacks_.on_video_frame) {
                callbacks_.on_video_frame(frame_idx, encoded_timestamp_ns, is_idr,
                                          assembled.data(), assembled.size());
            }
        }
    }
}

void QLNKClient::handle_time_sync(const uint8_t* payload, size_t len) {
    if (len < qlnk::TIME_SYNC_SIZE) return;

    qlnk::TimeSyncPayload sync;
    memcpy(&sync, payload, sizeof(sync));

    // Get current time as t2 and t3
    auto now = std::chrono::steady_clock::now().time_since_epoch();
    uint64_t now_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(now).count();

    auto reply = qlnk::serialize_time_sync_reply(sync.t1, now_ns, now_ns);
    send_packet(qlnk::TYPE_TIME_SYNC_REPLY, reply.data(), reply.size());
}

void QLNKClient::cleanup_old_frames(uint64_t current_frame) {
    // Remove frames older than 10 behind current
    std::vector<uint64_t> to_remove;
    for (auto& [idx, _] : frame_buffers_) {
        if (idx + 10 < current_frame) {
            to_remove.push_back(idx);
        }
    }
    for (auto idx : to_remove) {
        frame_buffers_.erase(idx);
    }
}
