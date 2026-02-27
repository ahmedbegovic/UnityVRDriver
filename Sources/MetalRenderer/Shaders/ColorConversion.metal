#include <metal_stdlib>
using namespace metal;

/// BGRA to NV12 (YUV 4:2:0) conversion using BT.709 color space.
/// Used when VideoToolbox requires NV12 input rather than BGRA.
/// On Apple Silicon, it's generally better to let VideoToolbox handle
/// the conversion internally via the dedicated media engine.
kernel void bgra_to_nv12(
    texture2d<float, access::read> inTexture [[texture(0)]],
    texture2d<float, access::write> yPlane [[texture(1)]],
    texture2d<float, access::write> uvPlane [[texture(2)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= inTexture.get_width() || gid.y >= inTexture.get_height()) {
        return;
    }

    float4 color = inTexture.read(gid);

    // BT.709 RGB to YCbCr
    float y  =  0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b;
    float cb = -0.1146 * color.r - 0.3854 * color.g + 0.5000 * color.b + 0.5;
    float cr =  0.5000 * color.r - 0.4542 * color.g - 0.0458 * color.b + 0.5;

    // Write Y plane at full resolution
    yPlane.write(float4(y, 0, 0, 1), gid);

    // Write UV plane at half resolution (2x2 block -> 1 UV sample)
    if (gid.x % 2 == 0 && gid.y % 2 == 0) {
        uint2 uvPos = gid / 2;
        uvPlane.write(float4(cb, cr, 0, 1), uvPos);
    }
}
