#include "qlnk_protocol.h"
#include <cstring>

namespace qlnk {

std::vector<uint8_t> build_packet(PacketType type, const void* payload,
                                   uint32_t payload_len, uint32_t seq) {
    std::vector<uint8_t> packet(HEADER_SIZE + payload_len);

    PacketHeader header;
    header.magic = MAGIC;
    header.version = VERSION;
    header.type = static_cast<uint16_t>(type);
    header.payload_length = payload_len;
    header.sequence_number = seq;

    memcpy(packet.data(), &header, HEADER_SIZE);
    if (payload && payload_len > 0) {
        memcpy(packet.data() + HEADER_SIZE, payload, payload_len);
    }

    return packet;
}

bool parse_header(const uint8_t* data, size_t len, PacketHeader* out) {
    if (len < HEADER_SIZE) return false;

    memcpy(out, data, HEADER_SIZE);
    return out->magic == MAGIC;
}

bool parse_config(const uint8_t* data, size_t len, ConfigPayload* out) {
    if (len < CONFIG_SIZE) return false;
    memcpy(out, data, CONFIG_SIZE);
    return true;
}

bool parse_video_frame_header(const uint8_t* data, size_t len, VideoFrameHeader* out) {
    if (len < VIDEO_FRAME_HEADER_SIZE) return false;
    memcpy(out, data, VIDEO_FRAME_HEADER_SIZE);
    return true;
}

std::vector<uint8_t> serialize_handshake_ack(const char* client_name) {
    size_t name_len = strlen(client_name);
    // Format: version(2) + capabilities(4) + nameLen(2) + name(variable)
    std::vector<uint8_t> payload(8 + name_len);
    uint8_t* p = payload.data();

    uint16_t version = VERSION;
    memcpy(p, &version, 2); p += 2;

    uint32_t caps = 0xFFFF;
    memcpy(p, &caps, 4); p += 4;

    uint16_t nlen = static_cast<uint16_t>(name_len);
    memcpy(p, &nlen, 2); p += 2;

    memcpy(p, client_name, name_len);

    return payload;
}

std::vector<uint8_t> serialize_time_sync_reply(uint64_t t1, uint64_t t2, uint64_t t3) {
    std::vector<uint8_t> payload(TIME_SYNC_SIZE);
    uint8_t* p = payload.data();

    memcpy(p, &t1, 8); p += 8;
    memcpy(p, &t2, 8); p += 8;
    memcpy(p, &t3, 8); p += 8;

    uint64_t t4 = 0;
    memcpy(p, &t4, 8);

    return payload;
}

} // namespace qlnk
