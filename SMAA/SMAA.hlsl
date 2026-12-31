/*=============================================================================

    SMAA 1x - standalone HLSL implementation for D3D12, Vulkan, and SM5/DXBC

    The SMAA algorithm, area texture and search texture were created by
    Jorge Jimenez, Jose I. Echevarria, Tiago Sousa and Diego Gutierrez, and
    are distributed under the MIT license. See the LICENSE file at the
    root of this repository for the original notice; include it when copying
    this folder into another project.

    Original SMAA project:
        https://github.com/iryoku/smaa

    The pixel-shader path in this file follows the original SMAA reference
    shader. The compute pipeline (edge mask, active-pixel compaction, blend
    dispatch) is an independent implementation written for this project.

    This file is a self-contained shader library with no host/API code.
    The application owns all resources, descriptor sets/root signatures,
    barriers, clears, stencil state and presentation.

    -------------------------------------------------------------------------
    PIPELINE OVERVIEW
    -------------------------------------------------------------------------

    Compute path (recommended):

        1. SMAAEdgeDetectionCS
           - 16x8 group, one 2x2 quad per thread, 32x16 pixels per group.
           - Writes EdgesTex (RG8) only where an edge is present.
           - Packs a 2-bit edge code per pixel into a per-tile mask and
             writes that mask to EdgeMask (R32I).
           - No clear is required for EdgeMask. The host must clear EdgesTex
             and BlendTex each frame: the blend searches sample neighboring
             non-edge texels, and the edge pass writes only edge pixels.

        2. SMAABlendWeightsCS
           - Reads the per-tile mask, compacts every active edge pixel and
             processes only those. Uses 128 threads per 32x32 tile.
           - Writes BlendTex (RGBA8).

        3. SMAAResolvePS
           - Reads BlendTex and the color input, and always writes a result.
             The no-blend path returns the center color instead of discarding.

    Optional low-contrast edge mode:

        SMAAEdgeDetectionLowContrastCS
           - Drop-in replacement for SMAAEdgeDetectionCS. Same dispatch and
             resources, but uses a luma-adaptive threshold plus CMAA-style
             local contrast suppression to catch low-contrast edges.
           - Enable with LowContrastParams and Options.z bits, and compile the
             entry point only when the mode is used. The canonical entry point
             does not reference this code, so DXC removes it entirely for the
             default path.
           - Costs roughly 42-48% more than the optimized path in the demo at
             3D resolutions, mostly in edge detection.

    Pixel fallback:

        1. SMAAEdgeDetectionPS with stencil REPLACE, ref 1.
           - Writes EdgesTex and discards pixels with no edge.
        2. SMAABlendWeightsPS with stencil EQUAL, ref 1.
           - Reads EdgesTex and writes BlendTex.
        3. SMAAResolvePS.
           - The application must clear EdgesTex and BlendTex before use.

    -------------------------------------------------------------------------
    COMPILE-TIME OPTIONS
    -------------------------------------------------------------------------

        SMAA_VULKAN=1           Emit Vulkan bindings for DXC SPIR-V.
        SMAA_VULKAN=0           Emit D3D12 registers (default).
        SMAA_ENABLE_COMPUTE=0   Exclude compute entry points.
        SMAA_ENABLE_PIXEL=0     Exclude pixel-shader entry points.

    D3D12 examples:
        dxc -T cs_6_0 -E SMAAEdgeDetectionCS  SMAA.hlsl
        dxc -T cs_6_0 -E SMAABlendWeightsCS   SMAA.hlsl
        dxc -T ps_6_0 -E SMAAResolvePS        SMAA.hlsl
        dxc -T vs_6_0 -E SMAAFullscreenVS     SMAA.hlsl

        SM5/DXBC (FXC; DXC does not accept SM5 profiles):
        fxc /T vs_5_0 /E SMAAFullscreenVS     SMAA.hlsl
        fxc /T cs_5_0 /E SMAAEdgeDetectionCS  SMAA.hlsl
        fxc /T cs_5_0 /E SMAABlendWeightsCS   SMAA.hlsl
        fxc /T ps_5_0 /E SMAAResolvePS        SMAA.hlsl

    Vulkan examples:
        dxc -T cs_6_0 -E SMAAEdgeDetectionCS -spirv -DSMAA_VULKAN=1 SMAA.hlsl
        dxc -T cs_6_0 -E SMAABlendWeightsCS  -spirv -DSMAA_VULKAN=1 SMAA.hlsl
        dxc -T ps_6_0 -E SMAAResolvePS       -spirv -DSMAA_VULKAN=1 SMAA.hlsl

        No subgroup operations are used, so no Vulkan subgroup support is
        required. Hosts that still define SMAA_USE_SM6 can keep doing so; it
        no longer has any effect.

    -------------------------------------------------------------------------
    RESOURCES
    -------------------------------------------------------------------------

    D3D12 registers (space 0):
        b0  SMAAParams
        t0  ColorTexGamma       non-sRGB SRV for edge detection
        t1  ColorTexLinear      sRGB SRV for resolve
        t2  EdgesTex            R8G8_UNORM SRV
        t3  BlendTex            R8G8B8A8_UNORM SRV
        t4  AreaLUT             R8G8_UNORM SRV
        t5  (unused)            search texture in earlier versions
        t6  EdgeMaskTex         R32_SINT SRV
        u0  EdgesTexRW          R8G8_UNORM UAV
        u1  BlendTexRW          R8G8B8A8_UNORM UAV
        u2  EdgeMaskTexRW       R32_SINT UAV
        s0  ColorLinearSampler  linear, clamp
        s1  EdgesSampler        linear, clamp
        s2  AreaSampler         linear, clamp

    Vulkan set 0 bindings:
        0 params, 1 colorGamma, 2 colorLinear, 3 edges, 4 blend,
        5 area, 6 unused, 7 edgeMask, 8 edgesRW, 9 blendRW,
        10 edgeMaskRW, 11 colorLinearSampler, 12 edgesSampler,
        13 areaSampler.

    Formats:
        Color input      RGBA8_UNORM_SRGB for resolve, RGBA8_UNORM for edges
                         (or R10G10B10A2_UNORM for 10-bit input; create both
                         views from the same resource)
        EdgesTex         R8G8_UNORM
        BlendTex         R8G8B8A8_UNORM
        EdgeMaskTex      R32_SINT (one 32-bit word per 16 pixels)
        AreaLUT          R8G8_UNORM, 160x560, no sRGB

    Recommended parameters:
        ScreenParams = (width, height, 1 / width, 1 / height)
        SearchParams = (0.10, 32, 16, 25)
        Options      = (0, 0, 0, 0)

    Edge detection (Options.x):
        0  max-channel metric on the exact-center SMAA taps (default)
        1  luma-weighted metric on the same taps

    Low-contrast edge mode (Options.z):
        0     off; use the canonical detector
        bit 1 adaptive threshold, using LowContrastParams.xyz
        bit 4 CMAA circumferential local contrast
        bit 8 CMAA/SMAA LCA synergy, using LowContrastParams.w
        The tuned demo setting is 13 (1 | 4 | 8).

    Vulkan note: the compute path uses storage images. R8G8_UNORM storage
    support is optional on some older devices; if unavailable, use RGBA8 for
    EdgesTex and change the UAV type/image format in this file to match.

    LUTs:
        AreaTex.rg8 is supplied alongside this file. It uses linear
        filtering; do not enable sRGB on it. SearchTex.r8 is only needed by
        the demo's copy of the original SMAA.

    Dispatch:
        Edge pass:   ((width + 31) / 32, (height + 15) / 16, 1)
        Blend pass:  ((width + 31) / 32, (height + 31) / 32, 1)
        EdgeMask width  = ((width + 31) / 32) * 32
        EdgeMask height = (height + 15) / 16

    Barriers:
        After SMAAEdgeDetectionCS, transition EdgesTex and EdgeMask from UAV
        to sampled SRV state for SMAABlendWeightsCS. BlendTex stays a UAV for
        the blend-weight write. A UAV barrier is sufficient on D3D12 for the
        write/read dependencies; use appropriate image/buffer memory barriers
        on Vulkan. After SMAABlendWeightsCS, transition BlendTex to a sampled
        SRV for SMAAResolvePS.

    Pixel fallback:
        EdgesTex and BlendTex must be cleared. The edge pass uses stencil
        REPLACE with ref 1; the blend pass uses stencil EQUAL with ref 1.
        The resolve pass writes the final image. If the output is an sRGB
        target, bind an sRGB render-target view; this shader returns linear
        values from the sRGB color SRV. The fullscreen triangle assumes
        culling is disabled (or that the host uses a matching winding).

=============================================================================*/

/*=============================================================================
    Configuration
=============================================================================*/

#ifndef SMAA_VULKAN
#define SMAA_VULKAN 0
#endif

#ifndef SMAA_ENABLE_COMPUTE
#define SMAA_ENABLE_COMPUTE 1
#endif

#ifndef SMAA_ENABLE_PIXEL
#define SMAA_ENABLE_PIXEL 1
#endif

// When the output target is UNORM rather than sRGB, set this to 1 so the
// resolve pass performs the linear-to-sRGB transfer itself.
#ifndef SMAA_OUTPUT_SRGB
#define SMAA_OUTPUT_SRGB 0
#endif

// Optional compile-time specialization. Leave both at -1 to read Options.x
// and Options.y at runtime, or set them to the values the host will use so the
// compiler can fold the branches.
#ifndef SMAA_EDGE_MODE
#define SMAA_EDGE_MODE -1
#endif

#ifndef SMAA_DEBUG_MODE
#define SMAA_DEBUG_MODE -1
#endif

#if SMAA_EDGE_MODE >= 0
#define SMAA_EDGE_OPTION SMAA_EDGE_MODE
#else
#define SMAA_EDGE_OPTION (Options.x)
#endif

#if SMAA_DEBUG_MODE >= 0
#define SMAA_DEBUG_OPTION SMAA_DEBUG_MODE
#else
#define SMAA_DEBUG_OPTION (Options.y)
#endif

// Low-contrast edge mode feature bits. These are intentionally opt-in so the
// canonical edge detector remains the default.
#define SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD 1
#define SMAA_LOW_CONTRAST_CMAA_LCA           4
#define SMAA_LOW_CONTRAST_CMAA_SYNERGY       8

#define SMAA_AREATEX_MAX_DISTANCE       16
#define SMAA_AREATEX_MAX_DISTANCE_DIAG  20
#define SMAA_AREATEX_PIXEL_SIZE         (1.0 / float2(160.0, 560.0))

// D3D12 uses registers; Vulkan uses explicit descriptor set bindings.
#if SMAA_VULKAN
#define SMAA_BINDING(b, s) [[vk::binding(b, s)]]
#define SMAA_IMAGE_FORMAT(format)  [[vk::image_format(format)]]
#define SMAA_REGISTER(type, reg)
#else
#define SMAA_BINDING(binding, set)
#define SMAA_IMAGE_FORMAT(format)
#define SMAA_REGISTER(type, reg) : register(type##reg)
#endif

/*=============================================================================
    Constant buffer

    SearchParams.x is the edge threshold. These are recommended starting
    points, not code or hard limits:

    // #######################################################################
    // 720p    : 0.080 Low  | 0.090 Medium | 0.100 High
    // 1080p  : 0.070 Low  | 0.075 Medium | 0.080 High
    // 1440p  : 0.055 Low  | 0.065 Medium | 0.075 High
    // 2160p  : 0.050 Low  | 0.060 Medium | 0.070 High
    // Universal: 0.07 - 0.08
    // #######################################################################
=============================================================================*/

SMAA_BINDING(0, 0)
cbuffer SMAAParams SMAA_REGISTER(b, 0)
{
    // xy = screen size in pixels, zw = 1 / screen size.
    float4 ScreenParams;

    // x = edge threshold (see recommended starting points above),
    // y = max search steps, z = max diagonal steps,
    // w = corner rounding percentage (0..100).
    float4 SearchParams;

    // x = edge detection mode (0 = max channel, 1 = luma weighted),
    // y = debug output (0 = none, 1 = edges, 2 = blend weights),
    // z = low-contrast edge feature flags (1 = adaptive threshold,
    //     4 = CMAA local contrast, 8 = CMAA/SMAA LCA synergy),
    // w = 1 enables the luma-adaptive threshold in the canonical edge pass.
    int4 Options;

    // x = adaptive threshold in dark areas, y = in bright areas,
    // z = adaptive threshold floor, w = CMAA/SMAA LCA synergy.
    float4 LowContrastParams;

    // Canonical-path luma adaptation: x = dark threshold, y = bright
    // threshold, z = dark-end luma, w = bright-end luma.
    float4 AdaptiveParams;
};

/*=============================================================================
    Resources
=============================================================================*/

SMAA_BINDING(1, 0)
Texture2D<float4> ColorTexGamma SMAA_REGISTER(t, 0);

SMAA_BINDING(2, 0)
Texture2D<float4> ColorTexLinear SMAA_REGISTER(t, 1);

SMAA_BINDING(3, 0)
Texture2D<float2> EdgesTex SMAA_REGISTER(t, 2);

SMAA_BINDING(4, 0)
Texture2D<float4> BlendTex SMAA_REGISTER(t, 3);

SMAA_BINDING(5, 0)
Texture2D<float4> AreaLUT SMAA_REGISTER(t, 4);

SMAA_BINDING(7, 0)
Texture2D<int> EdgeMaskTex SMAA_REGISTER(t, 6);

SMAA_BINDING(8, 0)
SMAA_IMAGE_FORMAT("rg8")
RWTexture2D<float2> EdgesTexRW SMAA_REGISTER(u, 0);

SMAA_BINDING(9, 0)
SMAA_IMAGE_FORMAT("rgba8")
RWTexture2D<float4> BlendTexRW SMAA_REGISTER(u, 1);

SMAA_BINDING(10, 0)
SMAA_IMAGE_FORMAT("r32i")
RWTexture2D<int> EdgeMaskTexRW SMAA_REGISTER(u, 2);

SMAA_BINDING(11, 0)
SamplerState ColorLinearSampler SMAA_REGISTER(s, 0);

SMAA_BINDING(12, 0)
SamplerState EdgesSampler SMAA_REGISTER(s, 1);

SMAA_BINDING(13, 0)
SamplerState AreaSampler SMAA_REGISTER(s, 2);

/*=============================================================================
    SMAA constants
=============================================================================*/

#define SMAA_AREATEX_SUBTEX_SIZE        (1.0 / 7.0)
#define SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR 2.0

// The edge pass works on 32x16 pixel tiles.
#define SMAA_TILE_SIZE_X        32
#define SMAA_TILE_SIZE_Y        16
#define SMAA_EDGE_MASK_WORDS    32
// The blend pass takes two edge tiles at once, one above the other. Most tiles
// are empty, so launching threads is a large part of the cost of a sparse frame.
#define SMAA_BLEND_TILE_SIZE    32
#define SMAA_BLEND_MASK_WORDS   (SMAA_EDGE_MASK_WORDS * 2)
#define SMAA_BLEND_THREADS      128
// Upper bound on compacted entries: one slot per pixel of the blend tile.
#define SMAA_ACTIVE_SLOTS       (SMAA_BLEND_TILE_SIZE * SMAA_BLEND_TILE_SIZE)


/*=============================================================================
    Common helpers
=============================================================================*/

// Selects per component because HLSL 2021 rejects ?: on vectors, and select()
// does not exist in older compilers.
void SMAAMovc(bool2 cond, inout float2 variable, float2 value)
{
    variable.x = cond.x ? value.x : variable.x;
    variable.y = cond.y ? value.y : variable.y;
}

void SMAAMovc(bool4 cond, inout float4 variable, float4 value)
{
    SMAAMovc(cond.xy, variable.xy, value.xy);
    SMAAMovc(cond.zw, variable.zw, value.zw);
}

void SMAABlendingWeightCalculationOffsets(float2 texcoord, out float4 offset[3])
{
    float2 pixelSize = ScreenParams.zw;

    // Offsets used by the searches (see @PSEUDO_GATHER4).
    offset[0] = mad(pixelSize.xyxy, float4(-0.25, -0.125, 1.25, -0.125), texcoord.xyxy);
    offset[1] = mad(pixelSize.xyxy, float4(-0.125, -0.25, -0.125, 1.25), texcoord.xyxy);

    // End points for the searches.
    offset[2] = mad(pixelSize.xxyy,
                    float4(-2.0, 2.0, -2.0, 2.0) * SearchParams.y,
                    float4(offset[0].xz, offset[1].yw));
}

float SMAACornerRoundingNorm()
{
    return SearchParams.w / 100.0;
}

/*=============================================================================
    Edge detection
=============================================================================*/

float SMAAMetric(float3 a, float3 b)
{
    float3 t = abs(a - b);

    if (SMAA_EDGE_OPTION == 1)
    {
        return dot(t, float3(0.229, 0.587, 0.114) * 1.33);
    }

    return max(max(t.r, t.g), t.b);
}

// Local threshold for the canonical edge pass. The center sample is enough
// because the threshold changes slowly across a smooth luminance ramp; using
// it avoids the extra taps that the low-contrast path needs.
float SMAAAdaptiveThreshold(float3 center)
{
    if (Options.w == 0)
    {
        return SearchParams.x;
    }

    float luma = dot(center, float3(0.2126, 0.7152, 0.0722));
    float range = max(AdaptiveParams.w - AdaptiveParams.z, 1e-4);
    float t = saturate((luma - AdaptiveParams.z) / range);
    t = t * t * (3.0 - 2.0 * t);
    return lerp(AdaptiveParams.x, AdaptiveParams.y, t);
}

// Low-contrast edge detection. Uses a full 3x3 neighborhood so it can apply a
// luma-adaptive threshold and CMAA-style local contrast suppression. The
// canonical path below is left untouched for the default mode.
//
// block holds the 4x4 pixels around a 2x2 quad, row by row, starting one pixel
// up and left of it. q is the pixel inside the quad, p its screen position.
float2 SMAAColorEdgeDetectionLowContrastCore(int2 p, int2 q, float3 block[16], Texture2D<float4> colorTex)
{
    int center = (q.y + 1) * 4 + q.x + 1;
    float3 cC = block[center];
    float3 cW = block[center - 1];
    float3 cN = block[center - 4];
    float3 cE = block[center + 1];
    float3 cS = block[center + 4];

    float dLeft = SMAAMetric(cC, cW);
    float dTop = SMAAMetric(cC, cN);
    float dRight = SMAAMetric(cC, cE);
    float dBottom = SMAAMetric(cC, cS);
    float3 maxColor = max(max(max(cC, cW), max(cN, cE)), cS);

    // The diagonals are only used by CMAA.
    float2 cmaa = float2(0.0, 0.0);
    if ((Options.z & SMAA_LOW_CONTRAST_CMAA_LCA) != 0)
    {
        float3 cNW = block[center - 5];
        maxColor = max(maxColor, cNW);
        float3 cNE = block[center - 3];
        maxColor = max(maxColor, cNE);
        float3 cSW = block[center + 3];
        maxColor = max(maxColor, cSW);
        float3 cSE = block[center + 5];
        maxColor = max(maxColor, cSE);

        float dLeftN  = SMAAMetric(cN, cNW);
        float dLeftNE = SMAAMetric(cNE, cN);
        float dTopS   = SMAAMetric(cS, cC);
        float dTopW   = SMAAMetric(cW, cNW);
        float dTopSW  = SMAAMetric(cSW, cW);
        float dLeftE  = SMAAMetric(cE, cC);

        float localLuma = saturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));
        float cmaaFactor = lerp(0.22, 0.15, localLuma);
        cmaa.x = max(max(dLeftN, dLeftNE), max(dLeft, dTopS)) * cmaaFactor;
        cmaa.y = max(max(dTopW, dTop), max(dTopSW, dLeftE)) * cmaaFactor;
    }

    float localLuma = saturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));

    float threshold = SearchParams.x;
    if ((Options.z & SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD) != 0)
    {
        threshold = max(lerp(LowContrastParams.x, LowContrastParams.y, localLuma), LowContrastParams.z);
    }

    float2 centerDeltas = float2(dLeft, dTop) - cmaa;
    float2 edges = step(float2(threshold, threshold), centerDeltas);

    [branch]
    if (edges.x + edges.y <= 0.0)
    {
        return float2(0.0, 0.0);
    }

    // Neighboring deltas, not center-to-far deltas, are used for the local
    // contrast adaptation in this path.
    float3 cWW;
    float3 cNN;
    if (q.x == 0) cWW = colorTex.Load(int3(max(p + int2(-2, 0), 0), 0)).rgb; else cWW = block[center - 2];
    if (q.y == 0) cNN = colorTex.Load(int3(max(p + int2(0, -2), 0), 0)).rgb; else cNN = block[center - 8];
    float dLeftLeft = SMAAMetric(cW, cWW);
    float dTopTop = SMAAMetric(cN, cNN);

    float finalDelta = max(max(max(dLeft, dTop), max(dRight, dBottom)),
                           max(dLeftLeft, dTopTop));

    float2 lcaDeltas = float2(dLeft, dTop);
    if ((Options.z & SMAA_LOW_CONTRAST_CMAA_SYNERGY) != 0)
    {
        lcaDeltas += cmaa * LowContrastParams.w;
    }

    edges *= step(finalDelta, SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * lcaDeltas);
    return edges;
}

// Exact-center edge detection. Use a non-sRGB view of the color input.
// Returns 0 when there is no edge; hasEdges reports the early-out result so
// the pixel-shader wrapper can discard for stencil while the compute shader
// can store zeros without branching on a discard.
float2 SMAAColorEdgeDetectionCore(int2 pixel, Texture2D<float4> colorTex, out bool hasEdges)
{
    int2 size = int2(ScreenParams.xy);
    // Callers only pass in-bounds pixels, so each tap needs one bound at most.
    int2 p = pixel;

    float4 delta;
    float3 c = colorTex.Load(int3(p, 0)).rgb;
    const float threshold = SMAAAdaptiveThreshold(c);

    float3 cLeft = colorTex.Load(int3(max(p + int2(-1, 0), 0), 0)).rgb;
    delta.x = SMAAMetric(c, cLeft);

    float3 cTop = colorTex.Load(int3(max(p + int2(0, -1), 0), 0)).rgb;
    delta.y = SMAAMetric(c, cTop);

    float2 edges = step(float2(threshold, threshold), delta.xy);
    hasEdges = (edges.x + edges.y) > 0.0;

    if (!hasEdges)
    {
        return float2(0.0, 0.0);
    }

    float3 cRight = colorTex.Load(int3(min(p + int2(1, 0), size - 1), 0)).rgb;
    delta.z = SMAAMetric(c, cRight);

    float3 cBottom = colorTex.Load(int3(min(p + int2(0, 1), size - 1), 0)).rgb;
    delta.w = SMAAMetric(c, cBottom);

    float2 maxDelta = max(delta.xy, delta.zw);

    // The far deltas use the center sample, matching the reference shader.
    float3 cLeftLeft = colorTex.Load(int3(max(p + int2(-2, 0), 0), 0)).rgb;
    delta.z = SMAAMetric(c, cLeftLeft);

    float3 cTopTop = colorTex.Load(int3(max(p + int2(0, -2), 0), 0)).rgb;
    delta.w = SMAAMetric(c, cTopTop);

    maxDelta = max(maxDelta.xy, delta.zw);

    float finalDelta = max(maxDelta.x, maxDelta.y);
    edges.xy *= step(finalDelta, SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * delta.xy);

    return edges;
}

// Same detector for the compute pass, which processes 2x2 quads so that
// neighboring pixels share their fetches. block holds the 3x3 pixels that start
// one pixel up and left of the quad, row by row; its first entry is unused.
// q is the pixel inside the quad, p its screen position. delta holds the pixel's
// left and top differences, at least one of which reached the threshold.
float2 SMAAColorEdgeDetectionQuad(int2 p, int2 q, float3 block[9], float2 delta, float threshold, Texture2D<float4> colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    float3 c = block[center];
    float2 edges = step(float2(threshold, threshold), delta);

    // One of each opposing pair is already in the block.
    int2 last = int2(ScreenParams.xy) - 1;
    float3 cLeftLeft, cRight, cTopTop, cBottom;
    if (q.x == 0)
    {
        cLeftLeft = colorTex.Load(int3(max(p + int2(-2, 0), 0), 0)).rgb;
        cRight = block[center + 1];
    }
    else
    {
        cLeftLeft = block[center - 2];
        cRight = colorTex.Load(int3(min(p + int2(1, 0), last), 0)).rgb;
    }
    if (q.y == 0)
    {
        cTopTop = colorTex.Load(int3(max(p + int2(0, -2), 0), 0)).rgb;
        cBottom = block[center + 3];
    }
    else
    {
        cTopTop = block[center - 6];
        cBottom = colorTex.Load(int3(min(p + int2(0, 1), last), 0)).rgb;
    }

    float finalDelta = max(max(delta.x, delta.y),
                           max(max(SMAAMetric(c, cRight), SMAAMetric(c, cBottom)),
                               max(SMAAMetric(c, cLeftLeft), SMAAMetric(c, cTopTop))));

    return edges * step(finalDelta, SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * delta);
}

/*=============================================================================
    Edge and area decoding
=============================================================================*/

float2 SMAADecodeDiagBilinearAccess(float2 e)
{
    e.r = e.r * abs(5.0 * e.r - 5.0 * 0.75);
    return round(e);
}

float4 SMAADecodeDiagBilinearAccess(float4 e)
{
    e.rb = e.rb * abs(5.0 * e.rb - 5.0 * 0.75);
    return round(e);
}

// Integer-stepped diagonal search. The returned values are the same as the
// original coord.zw: the step count starts at -1 and the last edge dot starts
// at 1.0.
float2 SMAASearchDiag1(Texture2D<float2> edgesTex, float2 pixcoord, int2 dir, out float2 e)
{
    int steps = -1;
    float last = 1.0;
    int2 p = int2(pixcoord);
    int2 size = int2(ScreenParams.xy);
    int maxSteps = int(SearchParams.z);
    e = float2(0.0, 0.0);

    while (steps < maxSteps - 1 && last > 0.9)
    {
        p += dir;
        steps += 1;
        e = edgesTex.Load(int3(clamp(p, int2(0, 0), size - 1), 0));
        last = dot(e, 0.5);
    }

    return float2(float(steps), last);
}

// The second diagonal search deliberately uses bilinear taps at quarter-pixel
// offsets to decode the crossing edges. Do not convert this one to Load.
float2 SMAASearchDiag2(Texture2D<float2> edgesTex, float2 texcoord, float2 dir, out float2 e)
{
    float4 coord = float4(texcoord, -1.0, 1.0);
    coord.x += 0.25 * ScreenParams.z;

    float3 t = float3(ScreenParams.zw, 1.0);
    float maxSteps = SearchParams.z;

    while (coord.z < maxSteps - 1.0 && coord.w > 0.9)
    {
        coord.xyz = mad(t, float3(dir, 1.0), coord.xyz);
        e = edgesTex.SampleLevel(EdgesSampler, coord.xy, 0).rg;
        e = SMAADecodeDiagBilinearAccess(e);
        coord.w = dot(e, 0.5);
    }

    return coord.zw;
}

float2 SMAAAreaDiag(Texture2D<float4> areaTex, float2 dist, float2 e, float offset)
{
    float2 texcoord = mad(float2(SMAA_AREATEX_MAX_DISTANCE_DIAG, SMAA_AREATEX_MAX_DISTANCE_DIAG), e, dist);
    texcoord = mad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.x += 0.5;
    texcoord.y += SMAA_AREATEX_SUBTEX_SIZE * offset;

    return areaTex.SampleLevel(AreaSampler, texcoord, 0).rg;
}

float2 SMAACalculateDiagWeights(Texture2D<float2> edgesTex,
                                Texture2D<float4> areaTex,
                                float2 texcoord,
                                float2 pixcoord,
                                float2 e,
                                float4 subsampleIndices)
{
    float2 weights = float2(0.0, 0.0);
    float2 pixelSize = ScreenParams.zw;

    float4 d;
    float2 end;

    if (e.r > 0.0)
    {
        d.xz = SMAASearchDiag1(edgesTex, pixcoord, int2(-1, 1), end);
        d.x += float(end.y > 0.9);
    }
    else
    {
        d.xz = 0.0;
    }

    d.yw = SMAASearchDiag1(edgesTex, pixcoord, int2(1, -1), end);

    [branch]
    if (d.x + d.y > 2.0)
    {
        float4 coords = mad(float4(-d.x + 0.25, d.x, d.y, -d.y - 0.25),
                            pixelSize.xyxy,
                            texcoord.xyxy);

        float4 c;
        c.xy = edgesTex.SampleLevel(EdgesSampler, coords.xy + int2(-1, 0) * pixelSize, 0).rg;
        c.zw = edgesTex.SampleLevel(EdgesSampler, coords.zw + int2(1, 0) * pixelSize, 0).rg;
        c.yxwz = SMAADecodeDiagBilinearAccess(c.xyzw);

        float2 cc = mad(float2(2.0, 2.0), c.xz, c.yw);
        SMAAMovc(bool2(step(0.9, d.zw)), cc, float2(0.0, 0.0));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.z);
    }

    d.xz = SMAASearchDiag2(edgesTex, texcoord, float2(-1.0, -1.0), end);

    int2 size = int2(ScreenParams.xy);
    int2 sidePixel = clamp(int2(pixcoord) + int2(1, 0), int2(0, 0), size - 1);
    if (edgesTex.Load(int3(sidePixel, 0)).r > 0.0)
    {
        d.yw = SMAASearchDiag2(edgesTex, texcoord, float2(1.0, 1.0), end);
        d.y += float(end.y > 0.9);
    }
    else
    {
        d.yw = 0.0;
    }

    [branch]
    if (d.x + d.y > 2.0)
    {
        float4 coords = mad(float4(-d.x, -d.x, d.y, d.y), pixelSize.xyxy, texcoord.xyxy);

        float4 c;
        c.x  = edgesTex.SampleLevel(EdgesSampler, coords.xy + int2(-1, 0) * pixelSize, 0).g;
        c.y  = edgesTex.SampleLevel(EdgesSampler, coords.xy + int2(0, -1) * pixelSize, 0).r;
        c.zw = edgesTex.SampleLevel(EdgesSampler, coords.zw + int2(1, 0) * pixelSize, 0).gr;

        float2 cc = mad(float2(2.0, 2.0), c.xz, c.yw);
        SMAAMovc(bool2(step(0.9, d.zw)), cc, float2(0.0, 0.0));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.w).gr;
    }

    return weights;
}

// One search tap. x is the crossing edge, y the edge along the line, for both
// orientations. The tap sits between four texels, so it covers two pixels of the
// line and the row (or column) next to it.
float2 SMAASearchTap(Texture2D<float2> edgesTex, float along, float across, bool vertical)
{
    if (vertical)
    {
        return edgesTex.SampleLevel(EdgesSampler, float2(across, along), 0).gr;
    }

    return edgesTex.SampleLevel(EdgesSampler, float2(along, across), 0).rg;
}

// Recovers the four texels behind a filtered search tap. Their weights are 21, 7,
// 3 and 1 out of 32, so every combination gives a different sum. Bits: 0 = near
// pixel, 1 = far pixel, 2 and 3 = the same two pixels in the neighboring line.
uint SMAADecodeTap(float value)
{
    int rest = int(value * 32.0 + 0.5);
    uint bits = 0u;

    if (rest >= 21) { bits |= 1u; rest -= 21; }
    if (rest >= 7)  { bits |= 2u; rest -= 7; }
    if (rest >= 3)  { bits |= 4u; rest -= 3; }
    if (rest >= 1)  { bits |= 8u; }

    return bits;
}

// Crossing code of the near (shift 0) or far (shift 1) pixel: 0, 1, 3 or 4, which
// is the row or column of the area texture.
float SMAACrossingCode(uint crossing, uint shift)
{
    return float(3u * ((crossing >> shift) & 1u) + ((crossing >> (shift + 2u)) & 1u));
}

// Follows a line in both directions at once and returns the distance to each end
// in pixels. Running the two searches in one loop costs as much as the longer one
// instead of the sum. The last tap already holds the crossing edges, so the ends
// need no search texture and no extra fetch.
//
// start, end: first and last tap positions along the line, x = left or up, y =
// right or down. across: tap positions on the other axis (x = search, y = crossing).
float2 SMAASearchLine(Texture2D<float2> edgesTex,
                      float2 start,
                      float2 end,
                      float2 across,
                      float pixcoord,
                      float size,
                      float pixelSize,
                      bool vertical,
                      out float2 crossings)
{
    float2 tapA = float2(0.0, 1.0);
    float2 tapB = float2(0.0, 1.0);
    float2 pos = start;
    bool goA = pos.x > end.x;
    bool goB = pos.y < end.y;

    while (goA || goB)
    {
        if (goA)
        {
            tapA = SMAASearchTap(edgesTex, pos.x, across.x, vertical);
            pos.x = mad(-2.0, pixelSize, pos.x);
        }
        if (goB)
        {
            tapB = SMAASearchTap(edgesTex, pos.y, across.x, vertical);
            pos.y = mad(2.0, pixelSize, pos.y);
        }

        // Both pixels must have the edge (0.875) and nothing may cross it.
        goA = goA && pos.x > end.x && tapA.y > 0.8281 && tapA.x == 0.0;
        goB = goB && pos.y < end.y && tapB.y > 0.8281 && tapB.x == 0.0;
    }

    uint crossA = SMAADecodeTap(tapA.x);
    uint lineA = SMAADecodeTap(tapA.y);
    uint crossB = SMAADecodeTap(tapB.x);
    uint lineB = SMAADecodeTap(tapB.y);

    // Pixels of the last tap that still belong to the line. A crossing edge lies
    // on the left or top side of its pixel, so the two directions differ.
    float2 count = float2(0.0, 0.0);
    crossings = float2(0.0, 0.0);

    if ((lineA & 1u) != 0u)
    {
        if ((crossA & 5u) != 0u)
        {
            count.x = 1.0;
            crossings.x = SMAACrossingCode(crossA, 0u);
        }
        else if ((lineA & 2u) != 0u)
        {
            count.x = 2.0;
            crossings.x = SMAACrossingCode(crossA, 1u);
        }
        else
        {
            count.x = 1.0;
        }
    }

    if ((lineB & 1u) == 0u || (crossB & 5u) != 0u)
    {
        crossings.y = SMAACrossingCode(crossB, 0u);
    }
    else if ((lineB & 2u) == 0u || (crossB & 10u) != 0u)
    {
        count.y = 1.0;
        crossings.y = SMAACrossingCode(crossB, 1u);
    }
    else
    {
        count.y = 2.0;
    }

    float2 ends = float2(mad(pixelSize, 3.25 - count.x, pos.x),
                         mad(-pixelSize, 3.25 - count.y, pos.y));

    // The search ran out of steps, so the crossing is one pixel past the last tap.
    [branch]
    if (count.y == 2.0)
    {
        crossings.y = round(4.0 * SMAASearchTap(edgesTex, ends.y + pixelSize, across.y, vertical).x);
    }

    return abs(round(mad(float2(size, size), ends, -float2(pixcoord, pixcoord))));
}

float2 SMAAArea(Texture2D<float4> areaTex, float2 dist, float2 crossings, float offset)
{
    float2 texcoord = mad(float2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE), crossings, sqrt(dist));

    texcoord = mad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.y = mad(SMAA_AREATEX_SUBTEX_SIZE, offset, texcoord.y);

    return areaTex.SampleLevel(AreaSampler, texcoord, 0).rg;
}

/*=============================================================================
    Corner patterns
=============================================================================*/

void SMAADetectHorizontalCornerPattern(Texture2D<float2> edgesTex,
                                       inout float2 weights,
                                       float4 texcoord,
                                       float2 d)
{
    float2 leftRight = step(d.xy, d.yx);
    float2 rounding = (1.0 - SMAACornerRoundingNorm()) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    float2 factor = float2(1.0, 1.0);
    float2 pixelSize = ScreenParams.zw;

    factor.x -= rounding.x * edgesTex.SampleLevel(EdgesSampler, texcoord.xy + int2(0, 1) * pixelSize, 0).r;
    factor.x -= rounding.y * edgesTex.SampleLevel(EdgesSampler, texcoord.zw + int2(1, 1) * pixelSize, 0).r;
    factor.y -= rounding.x * edgesTex.SampleLevel(EdgesSampler, texcoord.xy + int2(0, -2) * pixelSize, 0).r;
    factor.y -= rounding.y * edgesTex.SampleLevel(EdgesSampler, texcoord.zw + int2(1, -2) * pixelSize, 0).r;

    weights *= saturate(factor);
}

void SMAADetectVerticalCornerPattern(Texture2D<float2> edgesTex,
                                     inout float2 weights,
                                     float4 texcoord,
                                     float2 d)
{
    float2 leftRight = step(d.xy, d.yx);
    float2 rounding = (1.0 - SMAACornerRoundingNorm()) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    float2 factor = float2(1.0, 1.0);
    float2 pixelSize = ScreenParams.zw;

    factor.x -= rounding.x * edgesTex.SampleLevel(EdgesSampler, texcoord.xy + int2(1, 0) * pixelSize, 0).g;
    factor.x -= rounding.y * edgesTex.SampleLevel(EdgesSampler, texcoord.zw + int2(1, 1) * pixelSize, 0).g;
    factor.y -= rounding.x * edgesTex.SampleLevel(EdgesSampler, texcoord.xy + int2(-2, 0) * pixelSize, 0).g;
    factor.y -= rounding.y * edgesTex.SampleLevel(EdgesSampler, texcoord.zw + int2(-2, 1) * pixelSize, 0).g;

    weights *= saturate(factor);
}

/*=============================================================================
    Blend weight calculation
=============================================================================*/

float4 SMAABlendingWeightCalculationPS(float2 texcoord,
                                       float2 pixcoord,
                                       float4 offset[3],
                                       float2 e,
                                       Texture2D<float2> edgesTex,
                                       Texture2D<float4> areaTex,
                                       float4 subsampleIndices)
{
    float4 weights = float4(0.0, 0.0, 0.0, 0.0);
    float2 pixelSize = ScreenParams.zw;

    [branch]
    if (e.g > 0.0)
    {
        // Edge at north. Diagonals have both north and west edges, so searching
        // one boundary is enough.
        weights.rg = SMAACalculateDiagWeights(edgesTex, areaTex, texcoord, pixcoord, e, subsampleIndices);

        // Diagonals take priority; if a diagonal was found, skip the
        // horizontal/vertical processing.
        [branch]
        if (weights.r == -weights.g)
        {
            float2 crossings;
            float2 d = SMAASearchLine(edgesTex, offset[0].xz, offset[2].xy, float2(offset[0].y, offset[1].y),
                                      pixcoord.x, ScreenParams.x, pixelSize.x, false, crossings);

            weights.rg = SMAAArea(areaTex, d, crossings, subsampleIndices.y);

            float2 ends = (pixcoord.xx + float2(-d.x, d.y)) * pixelSize.x;
            float2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(edgesTex, horizontalWeights, float4(ends.x, texcoord.y, ends.y, texcoord.y), d);
            weights.rg = horizontalWeights;
        }
        else
        {
            e.r = 0.0;
        }
    }

    [branch]
    if (e.r > 0.0)
    {
        // Edge at west.
        float2 crossings;
        float2 d = SMAASearchLine(edgesTex, offset[1].yw, offset[2].zw, float2(offset[1].x, offset[0].x),
                                  pixcoord.y, ScreenParams.y, pixelSize.y, true, crossings);

        weights.ba = SMAAArea(areaTex, d, crossings, subsampleIndices.x);

        float2 ends = (pixcoord.yy + float2(-d.x, d.y)) * pixelSize.y;
        float2 verticalWeights = weights.ba;
        SMAADetectVerticalCornerPattern(edgesTex, verticalWeights, float4(texcoord.x, ends.x, texcoord.x, ends.y), d);
        weights.ba = verticalWeights;
    }

    return weights;
}

/*=============================================================================
    Resolve
=============================================================================*/

// Returns the center color instead of discarding when there is no blend, so
// this can write to an offscreen resolve target.
float4 SMAANeighborhoodBlendingPS(float2 texcoord,
                                  int2 pixel,
                                  Texture2D<float4> colorTex,
                                  Texture2D<float4> blendTex)
{
    int2 lastPixel = int2(ScreenParams.xy) - 1;
    float4 a;

    a.x = blendTex.Load(int3(min(pixel + int2(1, 0), lastPixel), 0)).a; // right
    a.y = blendTex.Load(int3(min(pixel + int2(0, 1), lastPixel), 0)).g; // +Y
    a.wz = blendTex.Load(int3(pixel, 0)).xz;                            // bottom / left

    if (dot(a, float4(1.0, 1.0, 1.0, 1.0)) < 1e-5)
    {
        return colorTex.Load(int3(pixel, 0));
    }

    bool h = max(a.x, a.z) > max(a.y, a.w);

    // The raw weights are also the pixel offsets, while the normalized
    // weights multiply the two resolved samples. This is the reference
    // two-sample blend, not a single bilinear lerp.
    float4 blendingOffset = float4(0.0, a.y, 0.0, a.w);
    float2 blendingWeight = a.yw;
    SMAAMovc(bool4(h, h, h, h), blendingOffset, float4(a.x, 0.0, a.z, 0.0));
    SMAAMovc(bool2(h, h), blendingWeight, a.xz);
    blendingWeight /= dot(blendingWeight, float2(1.0, 1.0));

    float4 blendingCoord = mad(blendingOffset,
                               float4(ScreenParams.z, ScreenParams.w, -ScreenParams.z, -ScreenParams.w),
                               texcoord.xyxy);

    float4 color = blendingWeight.x * colorTex.SampleLevel(ColorLinearSampler, blendingCoord.xy, 0);

    // Most blended pixels have a weight on one side only.
    [branch]
    if (blendingWeight.y > 0.0)
    {
        color += blendingWeight.y * colorTex.SampleLevel(ColorLinearSampler, blendingCoord.zw, 0);
    }

    return color;
}

/*=============================================================================
    Pixel-shader path
=============================================================================*/

#if SMAA_ENABLE_PIXEL

float4 SMAAFullscreenVS(uint vertexID : SV_VertexID) : SV_Position
{
    float2 uv = float2((vertexID << 1) & 2, vertexID & 2);
    return float4(uv * 2.0 - 1.0, 0.0, 1.0);
}

float2 SMAAEdgeDetectionPS(float4 position : SV_Position) : SV_Target
{
    bool hasEdges;
    float2 edges = SMAAColorEdgeDetectionCore(int2(position.xy), ColorTexGamma, hasEdges);

    if (!hasEdges)
    {
        discard;
    }

    return edges;
}

float4 SMAABlendWeightsPS(float4 position : SV_Position) : SV_Target
{
    float2 pixcoord = position.xy;
    float2 texcoord = pixcoord * ScreenParams.zw;
    int2 pixel = int2(pixcoord);

    float2 e = EdgesTex.Load(int3(pixel, 0));

    float4 offset[3];
    SMAABlendingWeightCalculationOffsets(texcoord, offset);

    return SMAABlendingWeightCalculationPS(texcoord,
                                           pixcoord,
                                           offset,
                                           e,
                                           EdgesTex,
                                           AreaLUT,
                                           float4(0.0, 0.0, 0.0, 0.0));
}

#if SMAA_OUTPUT_SRGB
float SMAALinearToSRGB(float c)
{
    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

float3 SMAALinearToSRGB(float3 c)
{
    return float3(SMAALinearToSRGB(c.r), SMAALinearToSRGB(c.g), SMAALinearToSRGB(c.b));
}
#endif

float4 SMAAResolvePS(float4 position : SV_Position) : SV_Target
{
    float2 texcoord = position.xy * ScreenParams.zw;
    int2 pixel = int2(position.xy);

    if (SMAA_DEBUG_OPTION == 1)
    {
        float2 edges = EdgesTex.SampleLevel(EdgesSampler, texcoord, 0);
        return float4(edges, 0.0, 1.0);
    }

    if (SMAA_DEBUG_OPTION == 2)
    {
        return BlendTex.Load(int3(pixel, 0));
    }

    float4 result = SMAANeighborhoodBlendingPS(texcoord, pixel, ColorTexLinear, BlendTex);
#if SMAA_OUTPUT_SRGB
    float3 linearColor = saturate(result.rgb);
    result.rgb = SMAALinearToSRGB(linearColor);
#endif
    return result;
}

#endif // SMAA_ENABLE_PIXEL

/*=============================================================================
    Compute path
=============================================================================*/

#if SMAA_ENABLE_COMPUTE

groupshared int g_EdgeMask[SMAA_EDGE_MASK_WORDS];
// Tile-linear pixel id in bits 0-15, 2-bit edge code in bits 16-17.
groupshared uint g_ActivePixels[SMAA_ACTIVE_SLOTS];
// Pixels with both edges in bits 0-15, north-only pixels in bits 16-31.
groupshared uint g_NorthCounts;
groupshared uint g_WestCount;

// Writes one pixel's edges and adds them to the tile mask. local is the pixel
// position inside the tile.
void SMAAStoreEdges(int2 p, int2 local, float2 edges)
{
    if (edges.x + edges.y > 0.0)
    {
        EdgesTexRW[p] = edges;

        uint id = uint(local.y) * SMAA_TILE_SIZE_X + uint(local.x);
        uint code = uint(edges.x > 0.5) | (uint(edges.y > 0.5) << 1u);
        InterlockedOr(g_EdgeMask[id / 16u], int(code << ((id % 16u) * 2u)));
    }
}

// Quad position of a thread inside the edge group, in Z-order. Threads that run
// together then cover a compact block instead of a wide strip, which keeps
// their color loads close together in the texture cache.
int2 SMAAQuadPosition(uint threadID)
{
    return int2((threadID & 1u) | ((threadID >> 1u) & 2u) | ((threadID >> 2u) & 4u) | ((threadID >> 3u) & 8u),
                ((threadID >> 1u) & 1u) | ((threadID >> 2u) & 2u) | ((threadID >> 3u) & 4u));
}

// Each group owns a 32x16 pixel tile: 16x8 threads with a 2x2 quad each. A quad
// needs 8 color loads for its left and top deltas, against 12 when every pixel
// loads its own.
// The tile edge mask is one 32-bit word per 16 pixels: 512 pixels / 16 = 32
// words. Word w, bit pair (2*b, 2*b+1) holds the X/Y edge bits for pixel
// (w*16 + b) in tile-linear order. In-bounds pixels with no edge leave their
// pair at zero, so nothing has to clear the mask between frames.
[numthreads(SMAA_TILE_SIZE_X / 2, SMAA_TILE_SIZE_Y / 2, 1)]
void SMAAEdgeDetectionCS(uint3 groupID : SV_GroupID,
                         uint threadID : SV_GroupIndex)
{
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        g_EdgeMask[threadID] = 0;
    }
    GroupMemoryBarrierWithGroupSync();

    int2 size = int2(ScreenParams.xy);
    int2 quad = SMAAQuadPosition(threadID) * 2;
    int2 origin = int2(groupID.xy) * int2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

    float3 block[9];
    [unroll]
    for (int i = 0; i < 9; ++i)
    {
        block[i] = float3(0.0, 0.0, 0.0);
        if (i > 0)
        {
            int2 tap = origin + int2(i % 3, i / 3) - 1;
            block[i] = ColorTexGamma.Load(int3(clamp(tap, 0, size - 1), 0)).rgb;
        }
    }

    [unroll]
    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        int center = (q.y + 1) * 3 + q.x + 1;
        float3 c = block[center];
        float2 delta = float2(SMAAMetric(c, block[center - 1]), SMAAMetric(c, block[center - 3]));
        float threshold = SMAAAdaptiveThreshold(c);

        [branch]
        if (max(delta.x, delta.y) >= threshold && p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionQuad(p, q, block, delta, threshold, ColorTexGamma));
        }
    }

    GroupMemoryBarrierWithGroupSync();

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID), int(groupID.y));
        EdgeMaskTexRW[maskCoord] = g_EdgeMask[threadID];
    }
}

// Optional low-contrast edge detector. Kept as a separate entry point so the
// canonical shader does not pay for it. Sharing the 3x3 neighborhoods of a quad
// takes 16 color loads instead of 36.
[numthreads(SMAA_TILE_SIZE_X / 2, SMAA_TILE_SIZE_Y / 2, 1)]
void SMAAEdgeDetectionLowContrastCS(uint3 groupID : SV_GroupID,
                                    uint threadID : SV_GroupIndex)
{
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        g_EdgeMask[threadID] = 0;
    }
    GroupMemoryBarrierWithGroupSync();

    int2 size = int2(ScreenParams.xy);
    int2 quad = SMAAQuadPosition(threadID) * 2;
    int2 origin = int2(groupID.xy) * int2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

    float3 block[16];
    [unroll]
    for (int i = 0; i < 16; ++i)
    {
        int2 tap = origin + int2(i % 4, i / 4) - 1;
        block[i] = ColorTexGamma.Load(int3(clamp(tap, 0, size - 1), 0)).rgb;
    }

    [unroll]
    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionLowContrastCore(p, q, block, ColorTexGamma));
        }
    }

    GroupMemoryBarrierWithGroupSync();

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID), int(groupID.y));
        EdgeMaskTexRW[maskCoord] = g_EdgeMask[threadID];
    }
}

// Appends the pixels whose bits are set in mask to the active list. word is the
// thread's index into the tile's mask words, edges the 2-bit edge code.
void SMAAAppendPixels(uint mask, uint word, uint edges, uint slot)
{
    while (mask != 0u)
    {
        uint bit = firstbitlow(mask);
        mask &= mask - 1u;
        g_ActivePixels[slot] = (word * 16u + (bit >> 1u)) | (edges << 16u);
        ++slot;
    }
}

// Compacts the edge pixels of one 32x32 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only. No wave operations are
// needed, so shader models 5 and 6 share this path.
[numthreads(SMAA_BLEND_THREADS, 1, 1)]
void SMAABlendWeightsCS(uint3 groupID : SV_GroupID, uint threadID : SV_GroupIndex)
{
    if (threadID == 0u)
    {
        g_NorthCounts = 0u;
        g_WestCount = 0u;
    }

    // One mask word (16 pixels) per thread for the first 64 threads. The lower
    // edge tile can lie outside the screen.
    uint mask = 0u;
    uint maskRow = groupID.y * 2u + threadID / SMAA_EDGE_MASK_WORDS;
    if (threadID < SMAA_BLEND_MASK_WORDS && maskRow * SMAA_TILE_SIZE_Y < uint(ScreenParams.y))
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID % SMAA_EDGE_MASK_WORDS), int(maskRow));
        mask = uint(EdgeMaskTex.Load(int3(maskCoord, 0)));
    }
    GroupMemoryBarrierWithGroupSync();

    // The three kinds of pixels do different work: both edges can start a
    // diagonal in either direction, north-only pixels skip part of that and the
    // vertical search, west-only pixels skip everything but the vertical search.
    // Sorting the list by kind keeps threads that run together on the same branch.
    uint north = (mask >> 1u) & 0x55555555u;
    uint west = mask & 0x55555555u;
    uint both = north & west;
    north &= ~both;
    west &= ~both;

    uint northBase = 0u;
    uint westBase = 0u;
    if (mask != 0u)
    {
        InterlockedAdd(g_NorthCounts, countbits(both) | (countbits(north) << 16u), northBase);
        InterlockedAdd(g_WestCount, countbits(west), westBase);
    }
    GroupMemoryBarrierWithGroupSync();

    uint bothCount = g_NorthCounts & 0xFFFFu;
    uint northEnd = bothCount + (g_NorthCounts >> 16u);
    uint activeCount = northEnd + g_WestCount;

    SMAAAppendPixels(both, threadID, 3u, northBase & 0xFFFFu);
    SMAAAppendPixels(north, threadID, 2u, bothCount + (northBase >> 16u));
    SMAAAppendPixels(west, threadID, 1u, northEnd + westBase);
    GroupMemoryBarrierWithGroupSync();

    // Every thread drains the list with a stride equal to the thread count.
    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint packed = g_ActivePixels[index];
        uint id = packed & 0xFFFFu;
        uint2 pos = groupID.xy * SMAA_BLEND_TILE_SIZE +
                    uint2(id % SMAA_BLEND_TILE_SIZE, id / SMAA_BLEND_TILE_SIZE);

        float2 e = float2(float((packed >> 16u) & 1u), float((packed >> 17u) & 1u));
        float2 pixcoord = float2(pos) + 0.5;
        float2 texcoord = pixcoord * ScreenParams.zw;
        float4 offset[3];
        SMAABlendingWeightCalculationOffsets(texcoord, offset);

        BlendTexRW[pos] = SMAABlendingWeightCalculationPS(texcoord,
                                                          pixcoord,
                                                          offset,
                                                          e,
                                                          EdgesTex,
                                                          AreaLUT,
                                                          float4(0.0, 0.0, 0.0, 0.0));
    }
}

#endif // SMAA_ENABLE_COMPUTE
