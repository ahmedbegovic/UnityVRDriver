#ifndef QuestUSBProtocol_h
#define QuestUSBProtocol_h

#include <stdint.h>

// Magic bytes "QLNK" identifying UnityDriver packets
#define QUEST_PACKET_MAGIC 0x514C4E4B

// Current wire protocol version
#define QUEST_PROTOCOL_VERSION 1

// Meta Quest USB Vendor ID
#define QUEST_USB_VENDOR_ID 0x2833

// ADB interface identifiers
#define ADB_INTERFACE_CLASS    0xFF  // Vendor-specific
#define ADB_INTERFACE_SUBCLASS 0x42  // ADB
#define ADB_INTERFACE_PROTOCOL 0x01

// Buffer sizes
#define READ_BUFFER_SIZE  (16 * 1024)   // 16KB per read buffer
#define WRITE_BUFFER_SIZE (4 * 1024 * 1024)  // 4MB per write buffer
#define READ_BUFFER_COUNT  8
#define WRITE_BUFFER_COUNT 4

// Packet header - 16 bytes, always precedes payload
struct QuestPacketHeader {
    uint32_t magic;           // QUEST_PACKET_MAGIC
    uint16_t version;         // Protocol version
    uint16_t type;            // PacketType enum value
    uint32_t payloadLength;   // Bytes following this header
    uint32_t sequenceNumber;  // Monotonically increasing
} __attribute__((packed));

// Packet types
enum PacketType : uint16_t {
    // Control channel
    kPacketTypeHandshake       = 0x0001,
    kPacketTypeHandshakeAck    = 0x0002,
    kPacketTypeConfig          = 0x0003,
    kPacketTypeConfigAck       = 0x0004,
    kPacketTypeKeepAlive       = 0x0005,
    kPacketTypeDisconnect      = 0x0006,

    // Video channel
    kPacketTypeVideoConfig     = 0x0100,
    kPacketTypeVideoFrame      = 0x0101,
    kPacketTypeVideoIDRRequest = 0x0102,

    // Tracking channel
    kPacketTypeHeadPose        = 0x0200,
    kPacketTypeControllerState = 0x0201,
    kPacketTypeHandTracking    = 0x0202,
    kPacketTypeBoundaryData    = 0x0203,

    // Audio channel
    kPacketTypeAudioData       = 0x0300,
    kPacketTypeMicData         = 0x0301,

    // Timing
    kPacketTypeTimeSync        = 0x0400,
    kPacketTypeTimeSyncReply   = 0x0401,
    kPacketTypeFrameStats      = 0x0402,
};

#endif /* QuestUSBProtocol_h */
