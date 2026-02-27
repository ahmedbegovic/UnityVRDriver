#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 viewProjectionMatrix;
    float4x4 modelMatrix;
};

struct VertexIn {
    float3 position [[attribute(0)]];
    float3 color    [[attribute(1)]];
};

struct VertexOut {
    float4 position [[position]];
    float3 color;
};

vertex VertexOut stereo_vertex(VertexIn in [[stage_in]],
                                constant Uniforms &uniforms [[buffer(1)]]) {
    VertexOut out;
    float4 worldPos = uniforms.modelMatrix * float4(in.position, 1.0);
    out.position = uniforms.viewProjectionMatrix * worldPos;
    out.color = in.color;
    return out;
}
