#pragma once

/// QLNK wire protocol — C port of QuestCompanion/.../QLNKProtocol.kt
/// Mirrors Sources/QuestTransport/PacketTypes.swift exactly.
///
/// Header (16 bytes, little-endian):
///   magic:          u32  (0x514C4E4B = "QLNK")
///   version:        u16  (1)
///   type:           u16  (PacketType enum)
///   payloadLength:  u32
///   sequenceNumber: u32

#include <cstdint>
#include <cstring>
#include <vector>

namespace qlnk {

static constexpr uint32_t MAGIC = 0x514C4E4B; // "QLNK"
static constexpr uint16_t VERSION = 1;
static constexpr int HEADER_SIZE = 16;
static constexpr int VIDEO_FRAME_HEADER_SIZE = 33;
static constexpr int HEAD_POSE_SIZE = 72;
static constexpr int TIME_SYNC_SIZE = 32;
static constexpr int CONFIG_SIZE = 17;
static constexpr uint16_t DEFAULT_PORT = 9944;

// Packet types
enum PacketType : uint16_t {
    TYPE_HANDSHAKE       = 0x0001,
    TYPE_HANDSHAKE_ACK   = 0x0002,
    TYPE_CONFIG          = 0x0003,
    TYPE_CONFIG_ACK      = 0x0004,
    TYPE_KEEPALIVE       = 0x0005,
    TYPE_DISCONNECT      = 0x0006,
    TYPE_VIDEO_CONFIG    = 0x0100,
    TYPE_VIDEO_FRAME     = 0x0101,
    TYPE_VIDEO_IDR_REQ   = 0x0102,
    TYPE_HEAD_POSE       = 0x0200,
    TYPE_CONTROLLER      = 0x0201,
    TYPE_AUDIO_DATA      = 0x0300,
    TYPE_TIME_SYNC       = 0x0400,
    TYPE_TIME_SYNC_REPLY = 0x0401,
    TYPE_FRAME_STATS     = 0x0402,
};

#pragma pack(push, 1)

struct PacketHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t type;
    uint32_t payload_length;
    uint32_t sequence_number;
};
static_assert(sizeof(PacketHeader) == HEADER_SIZE, "PacketHeader must be 16 bytes");

struct ConfigPayload {
    uint32_t width;
    uint32_t height;
    uint32_t refresh_rate;
    uint8_t  codec;        // 0=H.264, 1=HEVC
    uint32_t bitrate_kbps;
};
static_assert(sizeof(ConfigPayload) == CONFIG_SIZE, "ConfigPayload must be 17 bytes");

struct VideoFrameHeader {
    uint32_t sequence_number;
    uint64_t frame_index;
    uint64_t pose_timestamp;
    uint64_t encoded_timestamp;
    uint8_t  is_idr;
    uint16_t total_fragments;
    uint16_t fragment_index;
};
static_assert(sizeof(VideoFrameHeader) == VIDEO_FRAME_HEADER_SIZE, "VideoFrameHeader must be 33 bytes");

struct HeadPosePayload {
    uint64_t timestamp;
    uint64_t local_timestamp;
    float pos_x, pos_y, pos_z;
    float ori_x, ori_y, ori_z, ori_w;
    float lin_vel_x, lin_vel_y, lin_vel_z;
    float ang_vel_x, ang_vel_y, ang_vel_z;
    float confidence;
};
static_assert(sizeof(HeadPosePayload) == HEAD_POSE_SIZE, "HeadPosePayload must be 72 bytes");

struct FrameAckPayload {
    uint64_t last_rendered_frame;
    uint8_t  available_credits;
};
static constexpr int FRAME_ACK_SIZE = 9;
static_assert(sizeof(FrameAckPayload) == FRAME_ACK_SIZE, "FrameAckPayload must be 9 bytes");

struct TimeSyncPayload {
    uint64_t t1, t2, t3, t4;
};
static_assert(sizeof(TimeSyncPayload) == TIME_SYNC_SIZE, "TimeSyncPayload must be 32 bytes");

#pragma pack(pop)

/// Build a complete QLNK packet (header + payload).
std::vector<uint8_t> build_packet(PacketType type, const void* payload,
                                   uint32_t payload_len, uint32_t seq);

/// Parse a QLNK header from buffer. Returns false if magic mismatch or insufficient data.
bool parse_header(const uint8_t* data, size_t len, PacketHeader* out);

/// Parse config from payload bytes.
bool parse_config(const uint8_t* data, size_t len, ConfigPayload* out);

/// Parse video frame header from payload bytes.
bool parse_video_frame_header(const uint8_t* data, size_t len, VideoFrameHeader* out);

/// Serialize a handshake ack payload.
std::vector<uint8_t> serialize_handshake_ack(const char* client_name = "Quest-OpenXR");

/// Serialize a time sync reply.
std::vector<uint8_t> serialize_time_sync_reply(uint64_t t1, uint64_t t2, uint64_t t3);

} // namespace qlnk
