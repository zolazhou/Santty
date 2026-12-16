#include <metal_stdlib>
using namespace metal;

// Measure from the bottom midpoint along one quadrant, then unfold the other three.
static float beamAngle(float2 p, float2 straight, float radius, float phase) {
    float quarter = straight.x + straight.y + M_PI_2_F * radius;
    float2 d = abs(p) - straight;
    float distance;
    if (d.x > 0 && d.y > 0) {
        distance = straight.x + radius * atan2(d.x, d.y);
    } else {
        distance = d.y >= d.x ? abs(p.x) : quarter - abs(p.y);
    }
    if (p.y < 0) distance = 2 * quarter - distance;
    if (p.x < 0) distance = -distance;
    float offset = fract(distance / (4 * quarter) + phase + 0.5) - 0.5;
    return offset * max(2 * M_PI_F, 4 * quarter / 80.0);
}

[[ stitchable ]] half4 borderBeam(float2 position, float4 bounds, float radius, float phase) {
    float2 p = position - bounds.xy - bounds.zw * 0.5;
    radius = clamp(radius, 0.0, min(bounds.z, bounds.w) * 0.5);
    float2 straight = bounds.zw * 0.5 - radius;
    float2 d = abs(p) - straight;
    float inset = radius - length(max(d, 0.0)) - min(max(d.x, d.y), 0.0);
    if (inset < -0.5 || inset > 10.0) return half4(0);
    float angle = beamAngle(p, straight, radius, phase);
    float rim = 1.0 - smoothstep(0.5, 1.15, inset);
    float glow = exp(-inset * 0.52);

    // A lavender highlight with a green leading edge and a longer pink tail.
    float green = smoothstep(0.35, 1.1, -angle);
    float pink = smoothstep(0.45, 1.4, angle);
    float3 tint = mix(float3(0.65, 0.58, 1.0), float3(0.15, 0.85, 0.48), green);
    tint = mix(tint, float3(0.99, 0.29, 0.86), pink);
    float core = exp(-angle * angle * 3.0);
    tint = mix(tint, float3(0.82, 0.77, 1.0), core * core * core);
    float arc = 1.0 - smoothstep(1.05, 2.4, abs(angle - 0.18));
    float strength = arc * (0.29 + 0.5 * core);
    float alpha = strength * (rim + (1.0 - rim) * glow * 0.32);
    alpha *= smoothstep(-0.5, 0.5, inset);
    return half4(half3(tint * alpha), half(alpha));
}
