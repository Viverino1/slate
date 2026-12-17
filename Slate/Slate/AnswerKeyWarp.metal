#include <metal_stdlib>
#include <SwiftUI/SwiftUI.h>

using namespace metal;

[[ stitchable ]] half4 answerKeyWarp(
    float2 position,
    SwiftUI::Layer layer,
    float4 panel,
    float2 launchPoint,
    float progress
) {
    if (progress <= 0.0) {
        return half4(0);
    }

    float left = mix(launchPoint.x, panel.x, progress);
    float width = panel.z * progress;
    float column = (position.x - left) / max(width, 0.001);
    if (column < 0.0 || column > 1.0) {
        return half4(0);
    }

    // The left edge opens first and the right edge stays pinched near the launch point.
    float taper = smoothstep(0.0, 1.0, column);
    float openness = mix(sqrt(progress), progress * progress, taper);
    float center = mix(launchPoint.y, panel.y + panel.w * 0.5, openness);
    float height = mix(2.0, panel.w, openness);
    float row = (position.y - center) / height + 0.5;
    if (row < 0.0 || row > 1.0) {
        return half4(0);
    }

    return layer.sample(panel.xy + float2(column, row) * panel.zw);
}
