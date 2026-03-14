#include "tracking_sender.h"
#include "log.h"
#include <cstring>

namespace tracking {

qlnk::HeadPosePayload build_pose(const XrView views[2], XrTime display_time) {
    // Use the midpoint of both eye positions as head center.
    // In OpenXR, each eye's pose represents the eye position/orientation.
    // The head pose is approximately the average of both eyes.
    const auto& left = views[0].pose;
    const auto& right = views[1].pose;

    float head_x = (left.position.x + right.position.x) * 0.5f;
    float head_y = (left.position.y + right.position.y) * 0.5f;
    float head_z = (left.position.z + right.position.z) * 0.5f;

    // Use the left eye's orientation as the head orientation
    // (both eyes have very similar orientation, differing only by IPD offset)
    float ori_x = left.orientation.x;
    float ori_y = left.orientation.y;
    float ori_z = left.orientation.z;
    float ori_w = left.orientation.w;

    qlnk::HeadPosePayload pose{};
    pose.timestamp = static_cast<uint64_t>(display_time);
    pose.local_timestamp = 0; // Mac fills this
    pose.pos_x = head_x;
    pose.pos_y = head_y;
    pose.pos_z = head_z;
    pose.ori_x = ori_x;
    pose.ori_y = ori_y;
    pose.ori_z = ori_z;
    pose.ori_w = ori_w;
    pose.lin_vel_x = 0.0f;
    pose.lin_vel_y = 0.0f;
    pose.lin_vel_z = 0.0f;
    pose.ang_vel_x = 0.0f;
    pose.ang_vel_y = 0.0f;
    pose.ang_vel_z = 0.0f;
    pose.confidence = 1.0f;

    return pose;
}

void send_pose(QLNKClient& client, const XrView views[2], XrTime display_time) {
    qlnk::HeadPosePayload pose = build_pose(views, display_time);
    client.send_head_pose(pose);
}

} // namespace tracking
