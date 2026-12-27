#include <metal_stdlib>
using namespace metal;

struct CanvasUniforms {
    float2 viewportSize;
    float2 gridPhase;
    float zoom;
    float scale;
    float invScale;
    float gridSpacing;
    float gridRadius;
    uint backgroundStyle;
    float4 bgColor;
    float4 gridColor;
};

struct StrokeDrawUniforms {
    float2 originInView;
    float2 pad0;
    float4 color;
    float2 worldMatCol0;
    float2 worldMatCol1;
    float radius;
    float strokeID;
    float2 pad1;
};

struct PenSegmentGPU {
    float2 p0;
    float2 p1;
};

struct ActiveHighlighterUniforms {
    float2 originInView;
    float2 nibOriginInWorld;
    float2 nibFwdCol0;
    float2 nibFwdCol1;
    float2 worldMatCol0;
    float2 worldMatCol1;
    float4 color;
    float zoom;
    float scale;
    float nibRadius;
    float pad0;
};

struct IndicatorUniforms {
    float2 originInView;
    float2 worldMatCol0;
    float2 worldMatCol1;
    float2 center;
    float2 halfSize;
    float4 fillColor;
    float4 strokeColor;
    float radius;
    float strokeHalfWidth;
    float zoom;
    float scale;
};

inline float2 viewToNDC(float2 viewPt, float2 viewportSize) {
    return float2((viewPt.x / viewportSize.x) * 2.0 - 1.0,
                  1.0 - (viewPt.y / viewportSize.y) * 2.0);
}

inline float distanceToSegment(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    float lenSq = dot(ab, ab);
    if (lenSq <= 1e-10) {
        return length(p - a);
    }
    float t = clamp(dot(p - a, ab) / lenSq, 0.0, 1.0);
    return length(p - (a + t * ab));
}

// MARK: - Fullscreen Quad & Dot Grid

struct QuadVertexOut {
    float4 position [[position]];
};

vertex QuadVertexOut fullscreenQuadVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    QuadVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    return out;
}

inline float sdGeminiStar(float2 p, float R, float k) {
    // 8-way fold into octant 0 <= q.y <= q.x
    float2 a = abs(p);
    float2 q = (a.x >= a.y) ? a : float2(a.y, a.x);
    float C = k * R;
    float2 c = float2(C, C);
    float2 tip = float2(R, 0.0);
    float rc = length(tip - c);
    float2 tangent = float2(-C, C - R);
    if (dot(q - tip, tangent) < 0.0) {
        return length(q - tip);
    }
    return rc - length(q - c);
}

// Periodic value noise keeps the paper attached to the page across viewport rebases.
static float grainHash(int2 cell, uint2 mask) {
    uint2 p = uint2(cell) & mask;
    uint h = p.x * 0x9e3779b9u + p.y * 0x85ebca6bu;
    h = (h ^ (h >> 16)) * 0x7feb352du;
    h = (h ^ (h >> 15)) * 0x846ca68bu;
    return float(h ^ (h >> 16)) * (1.0 / 4294967296.0) - 0.5;
}

static float grain(float2 world, float2 frequency) {
    float2 p = world * frequency;
    uint2 mask = uint2(4096.0 * frequency) - 1u;
    int2 cell = int2(floor(p));
    float2 f = smoothstep(0.0, 1.0, fract(p));
    return mix(mix(grainHash(cell, mask), grainHash(cell + int2(1,0), mask), f.x),
               mix(grainHash(cell + int2(0,1), mask), grainHash(cell + int2(1,1), mask), f.x), f.y);
}

fragment float4 dotGridFragment(QuadVertexOut in [[stage_in]],
                                constant CanvasUniforms &u [[buffer(0)]]) {
    float2 viewPt = in.position.xy * u.invScale;
    float2 worldRel = u.gridPhase + viewPt / u.zoom;
    // CanvasBackground raw values. Fade the faint fibers before they become subpixel speckle.
    if (u.backgroundStyle == 4u) {
        float fiber = grain(worldRel, float2(0.125, 0.5));
        float mottling = grain(worldRel, float2(0.03125));
        float detail = smoothstep(0.5, 1.5, u.zoom * u.scale);
        float gray = 0.115 + mottling * 0.012 + fiber * 0.010 * detail;
        return float4(gray, gray, gray * 1.04, 1.0);
    }
    float2 d = worldRel - round(worldRel / u.gridSpacing) * u.gridSpacing;
    float distWorld;
    switch (u.backgroundStyle) {
        case 0u: distWorld = length(d) - 1.5; break;
        case 2u: distWorld = abs(d.y) - 0.34; break;
        case 3u: distWorld = min(abs(d.x), abs(d.y)) - 0.30; break;
        default: distWorld = sdGeminiStar(d, u.gridRadius, 1.05); break;
    }
    float distPx = distWorld * u.zoom * u.scale;
    float cov = clamp(0.5 - distPx, 0.0, 1.0);
    float3 rgb = mix(u.bgColor.rgb, u.gridColor.rgb, u.gridColor.a * cov);
    return float4(rgb, 1.0);
}

fragment float4 blitTextureFragment(QuadVertexOut in [[stage_in]],
                                    texture2d<float, access::read> tex [[texture(0)]]) {
    uint2 coord = uint2(in.position.xy);
    return tex.read(coord);
}

// MARK: - Pen Capsule Shaders

struct CapsuleVertexOut {
    float4 position [[position]];
    float2 localPos;
    float2 tp0 [[flat]];
    float2 tp1 [[flat]];
};

vertex CapsuleVertexOut penCapsuleVertex(uint vid [[vertex_id]],
                                         uint iid [[instance_id]],
                                         constant CanvasUniforms &cu [[buffer(0)]],
                                         constant StrokeDrawUniforms &su [[buffer(1)]],
                                         const device PenSegmentGPU *segments [[buffer(2)]]) {
    PenSegmentGPU seg = segments[iid];
    float2 tp0 = su.worldMatCol0 * seg.p0.x + su.worldMatCol1 * seg.p0.y;
    float2 tp1 = su.worldMatCol0 * seg.p1.x + su.worldMatCol1 * seg.p1.y;

    float2 delta = tp1 - tp0;
    float len = length(delta);
    float2 dir = len > 1e-6 ? (delta / len) : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x);
    float padWorld = su.radius + 1.5 / (cu.zoom * cu.scale);

    // 2 triangles covering oriented capsule bounding box
    constexpr float2 corners[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 c = corners[vid];
    float2 anchor = (c.x < 0.0) ? tp0 : tp1;
    float2 localPos = anchor + dir * (c.x * padWorld) + perp * (c.y * padWorld);
    float2 viewPt = su.originInView + localPos * cu.zoom;

    CapsuleVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    out.localPos = localPos;
    out.tp0 = tp0;
    out.tp1 = tp1;
    return out;
}

struct ProgrammableBlendOut {
    float4 color0 [[color(0)]];
    float4 color1 [[color(1)]];
    float2 color2 [[color(2)]];
};

struct ProgrammableBlendIn {
    float4 color0 [[color(0)]];
    float4 color1 [[color(1)]];
    float2 color2 [[color(2)]];
};

fragment ProgrammableBlendOut penCapsuleProgrammableFragment(CapsuleVertexOut in [[stage_in]],
                                                             constant CanvasUniforms &cu [[buffer(0)]],
                                                             constant StrokeDrawUniforms &su [[buffer(1)]],
                                                             ProgrammableBlendIn fb) {
    float distWorld = distanceToSegment(in.localPos, in.tp0, in.tp1);
    float distPx = (distWorld - su.radius) * cu.zoom * cu.scale;
    float cov = clamp(0.5 - distPx, 0.0, 1.0);
    if (cov <= 0.0) {
        discard_fragment();
    }

    float2 stateCov = fb.color2;
    float4 stateBg = fb.color1;
    if (stateCov.x != su.strokeID) {
        stateBg = fb.color0;
        stateCov.x = su.strokeID;
        stateCov.y = cov;
    } else if (cov > stateCov.y) {
        stateCov.y = cov;
    } else {
        discard_fragment();
    }

    ProgrammableBlendOut out;
    out.color0 = float4(mix(stateBg.rgb, su.color.rgb, stateCov.y * su.color.a), 1.0);
    out.color1 = stateBg;
    out.color2 = stateCov;
    return out;
}

struct CapsuleFallbackVertexOut {
    float4 position [[position]];
    float2 localPos [[sample_perspective]];
    float2 tp0 [[flat]];
    float2 tp1 [[flat]];
};

vertex CapsuleFallbackVertexOut penCapsuleFallbackVertex(uint vid [[vertex_id]],
                                                         uint iid [[instance_id]],
                                                         constant CanvasUniforms &cu [[buffer(0)]],
                                                         constant StrokeDrawUniforms &su [[buffer(1)]],
                                                         const device PenSegmentGPU *segments [[buffer(2)]]) {
    PenSegmentGPU seg = segments[iid];
    float2 tp0 = su.worldMatCol0 * seg.p0.x + su.worldMatCol1 * seg.p0.y;
    float2 tp1 = su.worldMatCol0 * seg.p1.x + su.worldMatCol1 * seg.p1.y;

    float2 delta = tp1 - tp0;
    float len = length(delta);
    float2 dir = len > 1e-6 ? (delta / len) : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x);
    float padWorld = su.radius + 0.5 / (cu.zoom * cu.scale);

    constexpr float2 corners[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 c = corners[vid];
    float2 anchor = (c.x < 0.0) ? tp0 : tp1;
    float2 localPos = anchor + dir * (c.x * padWorld) + perp * (c.y * padWorld);
    float2 viewPt = su.originInView + localPos * cu.zoom;

    CapsuleFallbackVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    out.localPos = localPos;
    out.tp0 = tp0;
    out.tp1 = tp1;
    return out;
}

fragment float4 penCapsuleFallbackFragment(CapsuleFallbackVertexOut in [[stage_in]],
                                           constant StrokeDrawUniforms &su [[buffer(1)]]) {
    float distWorld = distanceToSegment(in.localPos, in.tp0, in.tp1);
    if (distWorld > su.radius) {
        discard_fragment();
    }
    return float4(su.color.rgb * su.color.a, su.color.a);
}

// MARK: - Highlighter Stencil-Then-Cover Shaders

struct PathVertexOut {
    float4 position [[position]];
};

vertex PathVertexOut highlighterStencilVertex(uint vid [[vertex_id]],
                                              constant CanvasUniforms &cu [[buffer(0)]],
                                              constant StrokeDrawUniforms &su [[buffer(1)]],
                                              const device float2 *vertices [[buffer(2)]]) {
    float2 p = vertices[vid];
    float2 tp = su.worldMatCol0 * p.x + su.worldMatCol1 * p.y;
    float2 viewPt = su.originInView + tp * cu.zoom;
    PathVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    return out;
}

vertex PathVertexOut highlighterCoverVertex(uint vid [[vertex_id]],
                                            constant CanvasUniforms &cu [[buffer(0)]],
                                            constant StrokeDrawUniforms &su [[buffer(1)]],
                                            constant float4 &localBounds [[buffer(2)]]) {
    // localBounds = (minX, minY, maxX, maxY) in stroke-local space before worldMat
    float2 p00 = float2(localBounds.x, localBounds.y);
    float2 p10 = float2(localBounds.z, localBounds.y);
    float2 p01 = float2(localBounds.x, localBounds.w);
    float2 p11 = float2(localBounds.z, localBounds.w);
    float2 corners[6] = { p00, p10, p01, p01, p10, p11 };
    float2 p = corners[vid];
    float2 tp = su.worldMatCol0 * p.x + su.worldMatCol1 * p.y;
    float2 viewPt = su.originInView + tp * cu.zoom;

    PathVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    return out;
}

fragment float4 highlighterCoverFragment(PathVertexOut in [[stage_in]],
                                         constant StrokeDrawUniforms &su [[buffer(1)]]) {
    return float4(su.color.rgb * su.color.a, su.color.a);
}

// Active highlighter: nib-space capsules written into MSAA stencil
struct ActiveHighlighterVertexOut {
    float4 position [[position]];
    float2 nibPos [[sample_perspective]];
    float2 n0 [[flat]];
    float2 n1 [[flat]];
};

vertex ActiveHighlighterVertexOut activeHighlighterStencilVertex(uint vid [[vertex_id]],
                                                                 uint iid [[instance_id]],
                                                                 constant CanvasUniforms &cu [[buffer(0)]],
                                                                 constant ActiveHighlighterUniforms &au [[buffer(1)]],
                                                                 const device PenSegmentGPU *nibSegments [[buffer(2)]]) {
    PenSegmentGPU seg = nibSegments[iid];
    float2 delta = seg.p1 - seg.p0;
    float len = length(delta);
    float2 dir = len > 1e-6 ? (delta / len) : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x);
    float padNib = au.nibRadius + 1.0;

    constexpr float2 corners[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 c = corners[vid];
    float2 anchor = (c.x < 0.0) ? seg.p0 : seg.p1;
    float2 nibPos = anchor + dir * (c.x * padNib) + perp * (c.y * padNib);
    float2 localWorld = au.nibOriginInWorld + au.nibFwdCol0 * nibPos.x + au.nibFwdCol1 * nibPos.y;
    float2 tp = au.worldMatCol0 * localWorld.x + au.worldMatCol1 * localWorld.y;
    float2 viewPt = au.originInView + tp * cu.zoom;

    ActiveHighlighterVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    out.nibPos = nibPos;
    out.n0 = seg.p0;
    out.n1 = seg.p1;
    return out;
}

fragment void activeHighlighterStencilFragment(ActiveHighlighterVertexOut in [[stage_in]],
                                             constant ActiveHighlighterUniforms &au [[buffer(1)]]) {
    float distNib = distanceToSegment(in.nibPos, in.n0, in.n1);
    if (distNib > au.nibRadius) {
        discard_fragment();
    }
}

fragment float4 activeHighlighterCoverFragment(QuadVertexOut in [[stage_in]],
                                               constant ActiveHighlighterUniforms &au [[buffer(1)]]) {
    return float4(au.color.rgb * au.color.a, au.color.a);
}

// MARK: - Eraser Indicator & Selection UI Shaders

struct IndicatorVertexOut {
    float4 position [[position]];
    float2 localPos;
};

vertex IndicatorVertexOut indicatorVertex(uint vid [[vertex_id]],
                                          constant CanvasUniforms &cu [[buffer(0)]],
                                          constant IndicatorUniforms &iu [[buffer(1)]]) {
    float padWorld = iu.strokeHalfWidth + 2.0 / (iu.zoom * iu.scale);
    float2 ext = iu.halfSize + float2(padWorld);
    constexpr float2 corners[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 localPos = iu.center + corners[vid] * ext;
    float2 tp = iu.worldMatCol0 * localPos.x + iu.worldMatCol1 * localPos.y;
    float2 viewPt = iu.originInView + tp * cu.zoom;

    IndicatorVertexOut out;
    out.position = float4(viewToNDC(viewPt, cu.viewportSize), 0.0, 1.0);
    out.localPos = localPos;
    return out;
}

fragment float4 circleIndicatorFragment(IndicatorVertexOut in [[stage_in]],
                                        constant IndicatorUniforms &iu [[buffer(1)]]) {
    float distWorld = length(in.localPos - iu.center) - iu.radius;
    float pxPerWorld = iu.zoom * iu.scale;
    float distPx = distWorld * pxPerWorld;
    float fillCov = clamp(0.5 - distPx, 0.0, 1.0);
    float strokeHalfPx = iu.strokeHalfWidth * pxPerWorld;
    float strokeCov = clamp(0.5 - (abs(distPx) - strokeHalfPx), 0.0, 1.0);

    float fa = iu.fillColor.a * fillCov;
    float4 f = float4(iu.fillColor.rgb * fa, fa);
    float sa = iu.strokeColor.a * strokeCov;
    float4 s = float4(iu.strokeColor.rgb * sa, sa);
    return s + f * (1.0 - s.a);
}

fragment float4 roundedRectFillFragment(IndicatorVertexOut in [[stage_in]],
                                        constant IndicatorUniforms &iu [[buffer(1)]]) {
    float2 q = abs(in.localPos - iu.center) - (iu.halfSize - float2(iu.radius));
    float distWorld = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - iu.radius;
    float distPx = distWorld * iu.zoom * iu.scale;
    float cov = clamp(0.5 - distPx, 0.0, 1.0);
    float a = iu.fillColor.a * cov;
    return float4(iu.fillColor.rgb * a, a);
}
