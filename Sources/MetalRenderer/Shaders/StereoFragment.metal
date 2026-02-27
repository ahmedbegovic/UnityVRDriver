#include <metal_stdlib>
using namespace metal;

struct FragmentIn {
    float4 position [[position]];
    float3 color;
};

fragment float4 stereo_fragment(FragmentIn in [[stage_in]]) {
    return float4(in.color, 1.0);
}
