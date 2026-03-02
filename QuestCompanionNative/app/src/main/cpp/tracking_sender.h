#pragma once

/// Extracts head pose from OpenXR views and sends it to the Mac
/// via QLNK protocol.

#include "qlnk_client.h"
#include <openxr/openxr.h>

namespace tracking {

/// Extract pose from XrView pair and send via QLNK.
/// Uses the average of both eye positions as head center.
void send_pose(QLNKClient& client, const XrView views[2], XrTime display_time);

} // namespace tracking
