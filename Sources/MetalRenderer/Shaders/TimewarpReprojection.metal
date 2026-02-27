#include <metal_stdlib>
using namespace metal;

/// Asynchronous timewarp reprojection shader.
/// Corrects a rendered frame for head rotation that occurred between
/// render time and display time. This is the single most impactful
/// latency reduction technique for VR streaming.
///
/// This shader can run either:
/// - On the Mac side before encoding (Mac-side timewarp)
/// - On the Quest side after decoding (Quest-side timewarp)
/// Both paths are supported. Mac-side avoids encoding latency for the correction.

// --- 4x4 matrix inverse via cofactors ---
// Metal stdlib does not provide float4x4 inverse, so we implement it.

float4x4 inverse4x4(float4x4 m) {
    float4 c0 = m[0], c1 = m[1], c2 = m[2], c3 = m[3];

    float4 s0 = float4(
        c1.y * (c2.z * c3.w - c2.w * c3.z) - c2.y * (c1.z * c3.w - c1.w * c3.z) + c3.y * (c1.z * c2.w - c1.w * c2.z),
       -(c0.y * (c2.z * c3.w - c2.w * c3.z) - c2.y * (c0.z * c3.w - c0.w * c3.z) + c3.y * (c0.z * c2.w - c0.w * c2.z)),
        c0.y * (c1.z * c3.w - c1.w * c3.z) - c1.y * (c0.z * c3.w - c0.w * c3.z) + c3.y * (c0.z * c1.w - c0.w * c1.z),
       -(c0.y * (c1.z * c2.w - c1.w * c2.z) - c1.y * (c0.z * c2.w - c0.w * c2.z) + c2.y * (c0.z * c1.w - c0.w * c1.z))
    );

    float det = c0.x * s0.x + c1.x * s0.y + c2.x * s0.z + c3.x * s0.w;
    if (abs(det) < 1e-10) {
        return float4x4(1.0); // Fallback to identity for singular matrices
    }
    float invDet = 1.0 / det;

    float4 s1 = float4(
       -(c1.x * (c2.z * c3.w - c2.w * c3.z) - c2.x * (c1.z * c3.w - c1.w * c3.z) + c3.x * (c1.z * c2.w - c1.w * c2.z)),
        c0.x * (c2.z * c3.w - c2.w * c3.z) - c2.x * (c0.z * c3.w - c0.w * c3.z) + c3.x * (c0.z * c2.w - c0.w * c2.z),
       -(c0.x * (c1.z * c3.w - c1.w * c3.z) - c1.x * (c0.z * c3.w - c0.w * c3.z) + c3.x * (c0.z * c1.w - c0.w * c1.z)),
        c0.x * (c1.z * c2.w - c1.w * c2.z) - c1.x * (c0.z * c2.w - c0.w * c2.z) + c2.x * (c0.z * c1.w - c0.w * c1.z)
    );

    float4 s2 = float4(
        c1.x * (c2.y * c3.w - c2.w * c3.y) - c2.x * (c1.y * c3.w - c1.w * c3.y) + c3.x * (c1.y * c2.w - c1.w * c2.y),
       -(c0.x * (c2.y * c3.w - c2.w * c3.y) - c2.x * (c0.y * c3.w - c0.w * c3.y) + c3.x * (c0.y * c2.w - c0.w * c2.y)),
        c0.x * (c1.y * c3.w - c1.w * c3.y) - c1.x * (c0.y * c3.w - c0.w * c3.y) + c3.x * (c0.y * c1.w - c0.w * c1.y),
       -(c0.x * (c1.y * c2.w - c1.w * c2.y) - c1.x * (c0.y * c2.w - c0.w * c2.y) + c2.x * (c0.y * c1.w - c0.w * c1.y))
    );

    float4 s3 = float4(
       -(c1.x * (c2.y * c3.z - c2.z * c3.y) - c2.x * (c1.y * c3.z - c1.z * c3.y) + c3.x * (c1.y * c2.z - c1.z * c2.y)),
        c0.x * (c2.y * c3.z - c2.z * c3.y) - c2.x * (c0.y * c3.z - c0.z * c3.y) + c3.x * (c0.y * c2.z - c0.z * c2.y),
       -(c0.x * (c1.y * c3.z - c1.z * c3.y) - c1.x * (c0.y * c3.z - c0.z * c3.y) + c3.x * (c0.y * c1.z - c0.z * c1.y)),
        c0.x * (c1.y * c2.z - c1.z * c2.y) - c1.x * (c0.y * c2.z - c0.z * c2.y) + c2.x * (c0.y * c1.z - c0.z * c1.y)
    );

    return float4x4(s0 * invDet, s1 * invDet, s2 * invDet, s3 * invDet);
}

// --- Uniforms ---

struct TimewarpUniforms {
    float4x4 renderViewMatrix;    // View matrix used when frame was rendered
    float4x4 currentViewMatrix;   // View matrix at display time (latest tracking)
    float4x4 projectionMatrix;    // Perspective projection matrix
    float2 resolution;            // Output resolution in pixels
    float edgeFadeWidth;          // Width of edge fade zone (0..1), e.g. 0.05 for 5%
};

// --- Timewarp kernel ---

kernel void timewarp_reprojection(
    texture2d<float, access::read> inputTexture [[texture(0)]],
    texture2d<float, access::write> outputTexture [[texture(1)]],
    constant TimewarpUniforms &uniforms [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(uniforms.resolution.x) || gid.y >= uint(uniforms.resolution.y)) {
        return;
    }

    // Convert pixel position to normalized device coordinates [-1, 1]
    float2 uv = (float2(gid) + 0.5) / uniforms.resolution;  // +0.5 for pixel center
    float2 ndc = uv * 2.0 - 1.0;

    // Unproject from screen space through the render-time projection
    float4 clipPos = float4(ndc.x, -ndc.y, 1.0, 1.0);
    float4x4 invProj = inverse4x4(uniforms.projectionMatrix);
    float4 viewDir = invProj * clipPos;
    viewDir /= viewDir.w;

    // Compute rotation delta between render time and display time.
    // For rotation-only timewarp, we only need the rotation component
    // of the view matrices. Translation is ignored (no parallax correction).
    float4x4 renderInv = inverse4x4(uniforms.renderViewMatrix);
    float4x4 deltaRotation = uniforms.currentViewMatrix * renderInv;

    // Apply rotation correction and reproject
    float4 correctedDir = deltaRotation * viewDir;
    float4 correctedClip = uniforms.projectionMatrix * correctedDir;

    // Perspective divide to get new UV coordinates
    float2 correctedNDC = correctedClip.xy / correctedClip.w;
    float2 correctedUV = correctedNDC * 0.5 + 0.5;
    correctedUV.y = 1.0 - correctedUV.y;  // Flip Y for texture coordinates

    // Bounds check with smooth edge fade
    float fadeWidth = max(uniforms.edgeFadeWidth, 0.001);
    float fadeX = min(
        smoothstep(0.0, fadeWidth, correctedUV.x),
        smoothstep(0.0, fadeWidth, 1.0 - correctedUV.x)
    );
    float fadeY = min(
        smoothstep(0.0, fadeWidth, correctedUV.y),
        smoothstep(0.0, fadeWidth, 1.0 - correctedUV.y)
    );
    float fade = fadeX * fadeY;

    if (correctedUV.x >= 0.0 && correctedUV.x <= 1.0 &&
        correctedUV.y >= 0.0 && correctedUV.y <= 1.0) {
        // Bilinear interpolation via integer texel coordinates
        // (for higher quality, use a sampler-based approach)
        float2 texCoord = correctedUV * uniforms.resolution;

        // Nearest-neighbor for compute shader reads (Metal read access)
        uint2 srcPos = uint2(clamp(texCoord, float2(0), uniforms.resolution - 1.0));
        float4 color = inputTexture.read(srcPos);

        // Apply edge fade to avoid hard borders
        color.rgb *= fade;
        outputTexture.write(color, gid);
    } else {
        outputTexture.write(float4(0, 0, 0, 1), gid);
    }
}

// --- Stereo timewarp: processes left and right eye in a single dispatch ---

struct StereoTimewarpUniforms {
    float4x4 renderViewMatrixL;
    float4x4 renderViewMatrixR;
    float4x4 currentViewMatrixL;
    float4x4 currentViewMatrixR;
    float4x4 projectionMatrix;
    float2 eyeResolution;       // Per-eye resolution (total width / 2)
    float edgeFadeWidth;
};

kernel void stereo_timewarp_reprojection(
    texture2d<float, access::read> inputTexture [[texture(0)]],
    texture2d<float, access::write> outputTexture [[texture(1)]],
    constant StereoTimewarpUniforms &uniforms [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    float2 eyeRes = uniforms.eyeResolution;
    float totalWidth = eyeRes.x * 2.0;

    if (float(gid.x) >= totalWidth || float(gid.y) >= eyeRes.y) {
        return;
    }

    // Determine which eye this pixel belongs to
    bool isRightEye = float(gid.x) >= eyeRes.x;
    float eyeOffsetX = isRightEye ? eyeRes.x : 0.0;

    float4x4 renderView = isRightEye ? uniforms.renderViewMatrixR : uniforms.renderViewMatrixL;
    float4x4 currentView = isRightEye ? uniforms.currentViewMatrixR : uniforms.currentViewMatrixL;

    // Local pixel position within this eye
    float2 localPos = float2(float(gid.x) - eyeOffsetX, float(gid.y));
    float2 uv = (localPos + 0.5) / eyeRes;
    float2 ndc = uv * 2.0 - 1.0;

    float4 clipPos = float4(ndc.x, -ndc.y, 1.0, 1.0);
    float4x4 invProj = inverse4x4(uniforms.projectionMatrix);
    float4 viewDir = invProj * clipPos;
    viewDir /= viewDir.w;

    float4x4 renderInv = inverse4x4(renderView);
    float4x4 deltaRotation = currentView * renderInv;
    float4 correctedDir = deltaRotation * viewDir;
    float4 correctedClip = uniforms.projectionMatrix * correctedDir;

    float2 correctedNDC = correctedClip.xy / correctedClip.w;
    float2 correctedUV = correctedNDC * 0.5 + 0.5;
    correctedUV.y = 1.0 - correctedUV.y;

    float fadeWidth = max(uniforms.edgeFadeWidth, 0.001);
    float fadeX = min(smoothstep(0.0, fadeWidth, correctedUV.x), smoothstep(0.0, fadeWidth, 1.0 - correctedUV.x));
    float fadeY = min(smoothstep(0.0, fadeWidth, correctedUV.y), smoothstep(0.0, fadeWidth, 1.0 - correctedUV.y));
    float fade = fadeX * fadeY;

    if (correctedUV.x >= 0.0 && correctedUV.x <= 1.0 &&
        correctedUV.y >= 0.0 && correctedUV.y <= 1.0) {
        // Map back to the correct eye region in the side-by-side texture
        float2 srcUV = float2(
            (correctedUV.x * eyeRes.x + eyeOffsetX) / totalWidth,
            correctedUV.y
        );
        uint2 srcPos = uint2(clamp(srcUV * float2(totalWidth, eyeRes.y), float2(0), float2(totalWidth - 1, eyeRes.y - 1)));
        float4 color = inputTexture.read(srcPos);
        color.rgb *= fade;
        outputTexture.write(color, gid);
    } else {
        outputTexture.write(float4(0, 0, 0, 1), gid);
    }
}
