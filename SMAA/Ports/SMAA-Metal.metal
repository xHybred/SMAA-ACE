/*=============================================================================

    SMAA-ACE for Metal - SMAA 1x with Active Compaction of Edges

    The SMAA algorithm, area texture and search texture were created by
    Jorge Jimenez, Jose I. Echevarria, Tiago Sousa and Diego Gutierrez, and
    are distributed under the MIT license. See the LICENSE file at the root
    of the SMAA-ACE repository and include it when copying this file.

        Original SMAA project:  https://github.com/iryoku/smaa

    Needs Metal 2.0 or later. Functions:

        SMAAEdgeDetectionCS             kernel, 16x8 threads per group
        SMAAEdgeDetectionLowContrastCS  kernel, 16x8, optional replacement
        SMAABlendWeightsCS              kernel, 64x1 threads per group
        SMAAFullscreenVS                vertex
        SMAAResolvePS                   fragment

    Metal takes the threadgroup size from the host. It must match the sizes
    above when calling dispatchThreadgroups(_:threadsPerThreadgroup:).

    Bindings:

        buffer(0)   SMAAParams, 80 bytes; every function but the vertex one
        texture(0)  ColorTexGamma   source color, viewed as rgba8Unorm
        texture(1)  ColorTexLinear  same color, viewed as rgba8Unorm_srgb
        texture(2)  EdgesTex        rg8Unorm, screen size
        texture(3)  BlendTex        rgba8Unorm, screen size
        texture(4)  AreaLUT         AreaTex.rg8, 160x560, rg8Unorm
        texture(5)  SearchLUT       SearchTex.r8, 64x16, r8Unorm
        texture(6)  EdgeMaskTex     r32Sint, groupsX * 32 by groupsY
        texture(7)  EdgesTexRW      EdgesTex, for writing
        texture(8)  BlendTexRW      BlendTex, for writing
        texture(9)  EdgeMaskTexRW   EdgeMaskTex, for writing

    The color texture needs .pixelFormatView usage so makeTextureView can
    create both views. The edges and blend textures need .shaderRead,
    .shaderWrite and .renderTarget (for clearing). No samplers are bound.

    Every frame:

        1. Clear EdgesTex and BlendTex to zero with an empty render pass.
        2. Dispatch SMAAEdgeDetectionCS with
           groupsX = (width + 31) / 32, groupsY = (height + 15) / 16.
        3. Dispatch SMAABlendWeightsCS with the same group counts.
        4. Draw three vertices with the resolve pass, culling disabled.

        Tracked textures in a serial encoder need no manual barriers.

    Good starting values:

        ScreenParams = (width, height, 1 / width, 1 / height)
        SearchParams = (0.07, 32, 16, 25)
        Options      = (0, 0, 0, 0)

=============================================================================*/

#include <metal_stdlib>
using namespace metal;

/*=============================================================================
    Configuration
=============================================================================*/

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
#define SMAA_EDGE_OPTION (params.Options.x)
#endif

#if SMAA_DEBUG_MODE >= 0
#define SMAA_DEBUG_OPTION SMAA_DEBUG_MODE
#else
#define SMAA_DEBUG_OPTION (params.Options.y)
#endif

// Low-contrast edge mode feature bits. These are intentionally opt-in so the
// canonical edge detector remains the default.
#define SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD 1
#define SMAA_LOW_CONTRAST_CMAA_LCA           4
#define SMAA_LOW_CONTRAST_CMAA_SYNERGY       8

#define SMAA_AREATEX_MAX_DISTANCE       16
#define SMAA_AREATEX_MAX_DISTANCE_DIAG  20
#define SMAA_AREATEX_PIXEL_SIZE         (1.0 / float2(160.0, 560.0))


/*=============================================================================
    Parameters
=============================================================================*/

struct SMAAParams
{
    // xy = screen size in pixels, zw = 1 / screen size.
    float4 ScreenParams;
    // x = edge threshold, y = max search steps, z = max diagonal steps,
    // w = corner rounding percentage (0..100).
    float4 SearchParams;
    // x = edge detection mode (0 = max channel, 1 = luma weighted),
    // y = debug output (0 = none, 1 = edges, 2 = blend weights),
    // z = low-contrast edge feature flags (1 | 4 | 8),
    // w = 1 enables the luma-adaptive threshold.
    int4 Options;
    // x = threshold in dark areas, y = in bright areas, z = floor,
    // w = CMAA/SMAA LCA synergy. Low-contrast edge pass only.
    float4 LowContrastParams;
    // x = dark threshold, y = bright threshold, z = dark-end luma,
    // w = bright-end luma.
    float4 AdaptiveParams;
};

constexpr sampler SMAASampler(coord::normalized, address::clamp_to_edge, filter::linear);

#define SMAAMad(a, b, c) ((a) * (b) + (c))

/*=============================================================================
    SMAA constants
=============================================================================*/

#define SMAA_AREATEX_SUBTEX_SIZE        (1.0 / 7.0)
#define SMAA_SEARCHTEX_SIZE             float2(66.0, 33.0)
#define SMAA_SEARCHTEX_PACKED_SIZE      float2(64.0, 16.0)
#define SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR 2.0

// Both compute passes work on 32x16 pixel tiles.
#define SMAA_TILE_SIZE_X        32
#define SMAA_TILE_SIZE_Y        16
#define SMAA_EDGE_MASK_WORDS    32
// Upper bound on compacted entries: one slot per pixel of the tile.
#define SMAA_ACTIVE_SLOTS       (SMAA_TILE_SIZE_X * SMAA_TILE_SIZE_Y)
// The blend pass covers the same 32x16 tile with fewer threads. Most tiles are
// empty, so launching threads is a large part of the cost of a sparse frame.
#define SMAA_BLEND_THREADS      64


/*=============================================================================
    Common helpers
=============================================================================*/

static void SMAABlendingWeightCalculationOffsets(constant SMAAParams& params, float2 texcoord, thread float4* offset)
{
    float2 pixelSize = params.ScreenParams.zw;

    // Offsets used by the searches (see @PSEUDO_GATHER4).
    offset[0] = SMAAMad(pixelSize.xyxy, float4(-0.25, -0.125, 1.25, -0.125), texcoord.xyxy);
    offset[1] = SMAAMad(pixelSize.xyxy, float4(-0.125, -0.25, -0.125, 1.25), texcoord.xyxy);

    // End points for the searches.
    offset[2] = SMAAMad(pixelSize.xxyy,
                        float4(-2.0, 2.0, -2.0, 2.0) * params.SearchParams.y,
                        float4(offset[0].xz, offset[1].yw));
}

static float SMAACornerRoundingNorm(constant SMAAParams& params)
{
    return params.SearchParams.w / 100.0;
}

/*=============================================================================
    Edge detection
=============================================================================*/

static float SMAAMetric(constant SMAAParams& params, float3 a, float3 b)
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
static float SMAAAdaptiveThreshold(constant SMAAParams& params, float3 center)
{
    if (params.Options.w == 0)
    {
        return params.SearchParams.x;
    }

    float luma = dot(center, float3(0.2126, 0.7152, 0.0722));
    float range = max(params.AdaptiveParams.w - params.AdaptiveParams.z, 1e-4);
    float t = saturate((luma - params.AdaptiveParams.z) / range);
    t = t * t * (3.0 - 2.0 * t);
    return mix(params.AdaptiveParams.x, params.AdaptiveParams.y, t);
}

// Low-contrast edge detection. Uses a full 3x3 neighborhood so it can apply a
// luma-adaptive threshold and CMAA-style local contrast suppression. The
// canonical path below is left untouched for the default mode.
//
// block holds the 4x4 pixels around a 2x2 quad, row by row, starting one pixel
// up and left of it. q is the pixel inside the quad, p its screen position.
static float2 SMAAColorEdgeDetectionLowContrastCore(constant SMAAParams& params, int2 p, int2 q, thread const float3* block, texture2d<float> colorTex)
{
    int center = (q.y + 1) * 4 + q.x + 1;
    float3 cC = block[center];
    float3 cW = block[center - 1];
    float3 cN = block[center - 4];
    float3 cE = block[center + 1];
    float3 cS = block[center + 4];

    float dLeft = SMAAMetric(params, cC, cW);
    float dTop = SMAAMetric(params, cC, cN);
    float dRight = SMAAMetric(params, cC, cE);
    float dBottom = SMAAMetric(params, cC, cS);
    float3 maxColor = max(max(max(cC, cW), max(cN, cE)), cS);

    // The diagonals are only used by CMAA.
    float2 cmaa = float2(0.0, 0.0);
    if ((params.Options.z & SMAA_LOW_CONTRAST_CMAA_LCA) != 0)
    {
        float3 cNW = block[center - 5];
        maxColor = max(maxColor, cNW);
        float3 cNE = block[center - 3];
        maxColor = max(maxColor, cNE);
        float3 cSW = block[center + 3];
        maxColor = max(maxColor, cSW);
        float3 cSE = block[center + 5];
        maxColor = max(maxColor, cSE);

        float dLeftN  = SMAAMetric(params, cN, cNW);
        float dLeftNE = SMAAMetric(params, cNE, cN);
        float dTopS   = SMAAMetric(params, cS, cC);
        float dTopW   = SMAAMetric(params, cW, cNW);
        float dTopSW  = SMAAMetric(params, cSW, cW);
        float dLeftE  = SMAAMetric(params, cE, cC);

        float localLuma = saturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));
        float cmaaFactor = mix(0.22, 0.15, localLuma);
        cmaa.x = max(max(dLeftN, dLeftNE), max(dLeft, dTopS)) * cmaaFactor;
        cmaa.y = max(max(dTopW, dTop), max(dTopSW, dLeftE)) * cmaaFactor;
    }

    float localLuma = saturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));

    float threshold = params.SearchParams.x;
    if ((params.Options.z & SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD) != 0)
    {
        threshold = max(mix(params.LowContrastParams.x, params.LowContrastParams.y, localLuma), params.LowContrastParams.z);
    }

    float2 centerDeltas = float2(dLeft, dTop) - cmaa;
    float2 edges = step(float2(threshold, threshold), centerDeltas);

    if (edges.x + edges.y <= 0.0)
    {
        return float2(0.0, 0.0);
    }

    // Neighboring deltas, not center-to-far deltas, are used for the local
    // contrast adaptation in this path.
    float3 cWW;
    float3 cNN;
    if (q.x == 0) cWW = colorTex.read(uint2(max(p + int2(-2, 0), int2(0, 0)))).rgb; else cWW = block[center - 2];
    if (q.y == 0) cNN = colorTex.read(uint2(max(p + int2(0, -2), int2(0, 0)))).rgb; else cNN = block[center - 8];
    float dLeftLeft = SMAAMetric(params, cW, cWW);
    float dTopTop = SMAAMetric(params, cN, cNN);

    float finalDelta = max(max(max(dLeft, dTop), max(dRight, dBottom)),
                           max(dLeftLeft, dTopTop));

    float2 lcaDeltas = float2(dLeft, dTop);
    if ((params.Options.z & SMAA_LOW_CONTRAST_CMAA_SYNERGY) != 0)
    {
        lcaDeltas += cmaa * params.LowContrastParams.w;
    }

    edges *= step(float2(finalDelta, finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * lcaDeltas);
    return edges;
}

// Exact-center edge detection. Works on 2x2 quads so that neighboring pixels
// share their fetches. block holds the 3x3 pixels that start
// one pixel up and left of the quad, row by row; its first entry is unused.
// q is the pixel inside the quad, p its screen position.
static float2 SMAAColorEdgeDetectionQuad(constant SMAAParams& params, int2 p, int2 q, thread const float3* block, texture2d<float> colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    float3 c = block[center];
    float threshold = SMAAAdaptiveThreshold(params, c);

    float2 delta = float2(SMAAMetric(params, c, block[center - 1]), SMAAMetric(params, c, block[center - 3]));
    float2 edges = step(float2(threshold, threshold), delta);

    if (edges.x + edges.y <= 0.0)
    {
        return float2(0.0, 0.0);
    }

    // One of each opposing pair is already in the block.
    int2 last = int2(params.ScreenParams.xy) - 1;
    float3 cLeftLeft, cRight, cTopTop, cBottom;
    if (q.x == 0)
    {
        cLeftLeft = colorTex.read(uint2(max(p + int2(-2, 0), int2(0, 0)))).rgb;
        cRight = block[center + 1];
    }
    else
    {
        cLeftLeft = block[center - 2];
        cRight = colorTex.read(uint2(min(p + int2(1, 0), last))).rgb;
    }
    if (q.y == 0)
    {
        cTopTop = colorTex.read(uint2(max(p + int2(0, -2), int2(0, 0)))).rgb;
        cBottom = block[center + 3];
    }
    else
    {
        cTopTop = block[center - 6];
        cBottom = colorTex.read(uint2(min(p + int2(0, 1), last))).rgb;
    }

    float finalDelta = max(max(delta.x, delta.y),
                           max(max(SMAAMetric(params, c, cRight), SMAAMetric(params, c, cBottom)),
                               max(SMAAMetric(params, c, cLeftLeft), SMAAMetric(params, c, cTopTop))));

    return edges * step(float2(finalDelta, finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * delta);
}

/*=============================================================================
    Edge and area decoding
=============================================================================*/

static float2 SMAADecodeDiagBilinearAccess(float2 e)
{
    e.r = e.r * abs(5.0 * e.r - 5.0 * 0.75);
    return rint(e);
}

static float4 SMAADecodeDiagBilinearAccess(float4 e)
{
    e.rb = e.rb * abs(5.0 * e.rb - 5.0 * 0.75);
    return rint(e);
}

// Integer-stepped diagonal search. The returned values are the same as the
// original coord.zw: the step count starts at -1 and the last edge dot starts
// at 1.0.
static float2 SMAASearchDiag1(constant SMAAParams& params, texture2d<float> edgesTex, float2 pixcoord, int2 dir, thread float2& e)
{
    int steps = -1;
    float last = 1.0;
    int2 p = int2(pixcoord);
    int2 size = int2(params.ScreenParams.xy);
    int maxSteps = int(params.SearchParams.z);
    e = float2(0.0, 0.0);

    while (steps < maxSteps - 1 && last > 0.9)
    {
        p += dir;
        steps += 1;
        e = edgesTex.read(uint2(clamp(p, int2(0, 0), size - 1))).rg;
        last = dot(e, float2(0.5, 0.5));
    }

    return float2(float(steps), last);
}

// The second diagonal search deliberately uses bilinear taps at quarter-pixel
// offsets to decode the crossing edges. Do not convert these to unfiltered reads.
static float2 SMAASearchDiag2(constant SMAAParams& params, texture2d<float> edgesTex, float2 texcoord, float2 dir, thread float2& e)
{
    float4 coord = float4(texcoord, -1.0, 1.0);
    coord.x += 0.25 * params.ScreenParams.z;

    float3 t = float3(params.ScreenParams.zw, 1.0);
    float maxSteps = params.SearchParams.z;

    while (coord.z < maxSteps - 1.0 && coord.w > 0.9)
    {
        coord.xyz = SMAAMad(t, float3(dir, 1.0), coord.xyz);
        e = edgesTex.sample(SMAASampler, coord.xy, level(0.0)).rg;
        e = SMAADecodeDiagBilinearAccess(e);
        coord.w = dot(e, float2(0.5, 0.5));
    }

    return coord.zw;
}

static float2 SMAAAreaDiag(texture2d<float> areaTex, float2 dist, float2 e, float offset)
{
    float2 texcoord = SMAAMad(float2(SMAA_AREATEX_MAX_DISTANCE_DIAG, SMAA_AREATEX_MAX_DISTANCE_DIAG), e, dist);
    texcoord = SMAAMad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.x += 0.5;
    texcoord.y += SMAA_AREATEX_SUBTEX_SIZE * offset;

    return areaTex.sample(SMAASampler, texcoord, level(0.0)).rg;
}

static float2 SMAACalculateDiagWeights(constant SMAAParams& params,
                                       texture2d<float> edgesTex,
                                       texture2d<float> areaTex,
                                       float2 texcoord,
                                       float2 pixcoord,
                                       float2 e,
                                       float4 subsampleIndices)
{
    float2 weights = float2(0.0, 0.0);
    float2 pixelSize = params.ScreenParams.zw;

    float4 d;
    float2 end;

    if (e.r > 0.0)
    {
        d.xz = SMAASearchDiag1(params, edgesTex, pixcoord, int2(-1, 1), end);
        d.x += float(end.y > 0.9);
    }
    else
    {
        d.xz = float2(0.0, 0.0);
    }

    d.yw = SMAASearchDiag1(params, edgesTex, pixcoord, int2(1, -1), end);

    if (d.x + d.y > 2.0)
    {
        float4 coords = SMAAMad(float4(-d.x + 0.25, d.x, d.y, -d.y - 0.25),
                                pixelSize.xyxy,
                                texcoord.xyxy);

        float4 c;
        c.xy = edgesTex.sample(SMAASampler, coords.xy + float2(-1.0, 0.0) * pixelSize, level(0.0)).rg;
        c.zw = edgesTex.sample(SMAASampler, coords.zw + float2(1.0, 0.0) * pixelSize, level(0.0)).rg;
        c.yxwz = SMAADecodeDiagBilinearAccess(c.xyzw);

        float2 cc = SMAAMad(float2(2.0, 2.0), c.xz, c.yw);
        cc = select(cc, float2(0.0, 0.0), d.zw >= float2(0.9, 0.9));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.z);
    }

    d.xz = SMAASearchDiag2(params, edgesTex, texcoord, float2(-1.0, -1.0), end);

    int2 size = int2(params.ScreenParams.xy);
    int2 sidePixel = clamp(int2(pixcoord) + int2(1, 0), int2(0, 0), size - 1);
    if (edgesTex.read(uint2(sidePixel)).r > 0.0)
    {
        d.yw = SMAASearchDiag2(params, edgesTex, texcoord, float2(1.0, 1.0), end);
        d.y += float(end.y > 0.9);
    }
    else
    {
        d.yw = float2(0.0, 0.0);
    }

    if (d.x + d.y > 2.0)
    {
        float4 coords = SMAAMad(float4(-d.x, -d.x, d.y, d.y), pixelSize.xyxy, texcoord.xyxy);

        float4 c;
        c.x  = edgesTex.sample(SMAASampler, coords.xy + float2(-1.0, 0.0) * pixelSize, level(0.0)).g;
        c.y  = edgesTex.sample(SMAASampler, coords.xy + float2(0.0, -1.0) * pixelSize, level(0.0)).r;
        c.zw = edgesTex.sample(SMAASampler, coords.zw + float2(1.0, 0.0) * pixelSize, level(0.0)).gr;

        float2 cc = SMAAMad(float2(2.0, 2.0), c.xz, c.yw);
        cc = select(cc, float2(0.0, 0.0), d.zw >= float2(0.9, 0.9));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.w).gr;
    }

    return weights;
}

static float SMAASearchLength(texture2d<float> searchTex, float2 e, float offset)
{
    float2 scale = SMAA_SEARCHTEX_SIZE * float2(0.5, -1.0);
    float2 bias = SMAA_SEARCHTEX_SIZE * float2(offset, 1.0);
    scale += float2(-1.0, 1.0);
    bias += float2(0.5, -0.5);
    scale /= SMAA_SEARCHTEX_PACKED_SIZE;
    bias /= SMAA_SEARCHTEX_PACKED_SIZE;
    return searchTex.sample(SMAASampler, SMAAMad(scale, e, bias), level(0.0)).r;
}

static float SMAASearchXLeft(constant SMAAParams& params,
                             texture2d<float> edgesTex,
                             texture2d<float> searchTex,
                             float2 texcoord,
                             float end)
{
    float2 e = float2(0.0, 1.0);

    while (texcoord.x > end && e.g > 0.8281 && e.r == 0.0)
    {
        e = edgesTex.sample(SMAASampler, texcoord, level(0.0)).rg;
        texcoord = SMAAMad(-float2(2.0, 0.0), params.ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.0), 3.25);
    return SMAAMad(params.ScreenParams.z, offset, texcoord.x);
}

static float SMAASearchXRight(constant SMAAParams& params,
                              texture2d<float> edgesTex,
                              texture2d<float> searchTex,
                              float2 texcoord,
                              float end)
{
    float2 e = float2(0.0, 1.0);

    while (texcoord.x < end && e.g > 0.8281 && e.r == 0.0)
    {
        e = edgesTex.sample(SMAASampler, texcoord, level(0.0)).rg;
        texcoord = SMAAMad(float2(2.0, 0.0), params.ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.5), 3.25);
    return SMAAMad(-params.ScreenParams.z, offset, texcoord.x);
}

static float SMAASearchYUp(constant SMAAParams& params,
                           texture2d<float> edgesTex,
                           texture2d<float> searchTex,
                           float2 texcoord,
                           float end)
{
    float2 e = float2(1.0, 0.0);

    while (texcoord.y > end && e.r > 0.8281 && e.g == 0.0)
    {
        e = edgesTex.sample(SMAASampler, texcoord, level(0.0)).rg;
        texcoord = SMAAMad(-float2(0.0, 2.0), params.ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.0), 3.25);
    return SMAAMad(params.ScreenParams.w, offset, texcoord.y);
}

static float SMAASearchYDown(constant SMAAParams& params,
                             texture2d<float> edgesTex,
                             texture2d<float> searchTex,
                             float2 texcoord,
                             float end)
{
    float2 e = float2(1.0, 0.0);

    while (texcoord.y < end && e.r > 0.8281 && e.g == 0.0)
    {
        e = edgesTex.sample(SMAASampler, texcoord, level(0.0)).rg;
        texcoord = SMAAMad(float2(0.0, 2.0), params.ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.5), 3.25);
    return SMAAMad(-params.ScreenParams.w, offset, texcoord.y);
}

static float2 SMAAArea(texture2d<float> areaTex, float2 dist, float e1, float e2, float offset)
{
    // Rounding prevents precision errors of bilinear filtering.
    float2 texcoord = SMAAMad(float2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE),
                              rint(4.0 * float2(e1, e2)),
                              dist);

    texcoord = SMAAMad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.y = SMAAMad(SMAA_AREATEX_SUBTEX_SIZE, offset, texcoord.y);

    return areaTex.sample(SMAASampler, texcoord, level(0.0)).rg;
}

/*=============================================================================
    Corner patterns
=============================================================================*/

static void SMAADetectHorizontalCornerPattern(constant SMAAParams& params,
                                              texture2d<float> edgesTex,
                                              thread float2& weights,
                                              float4 texcoord,
                                              float2 d)
{
    float2 leftRight = step(d.xy, d.yx);
    float2 rounding = (1.0 - SMAACornerRoundingNorm(params)) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    float2 factor = float2(1.0, 1.0);
    float2 pixelSize = params.ScreenParams.zw;

    factor.x -= rounding.x * edgesTex.sample(SMAASampler, texcoord.xy + float2(0.0, 1.0) * pixelSize, level(0.0)).r;
    factor.x -= rounding.y * edgesTex.sample(SMAASampler, texcoord.zw + float2(1.0, 1.0) * pixelSize, level(0.0)).r;
    factor.y -= rounding.x * edgesTex.sample(SMAASampler, texcoord.xy + float2(0.0, -2.0) * pixelSize, level(0.0)).r;
    factor.y -= rounding.y * edgesTex.sample(SMAASampler, texcoord.zw + float2(1.0, -2.0) * pixelSize, level(0.0)).r;

    weights *= saturate(factor);
}

static void SMAADetectVerticalCornerPattern(constant SMAAParams& params,
                                            texture2d<float> edgesTex,
                                            thread float2& weights,
                                            float4 texcoord,
                                            float2 d)
{
    float2 leftRight = step(d.xy, d.yx);
    float2 rounding = (1.0 - SMAACornerRoundingNorm(params)) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    float2 factor = float2(1.0, 1.0);
    float2 pixelSize = params.ScreenParams.zw;

    factor.x -= rounding.x * edgesTex.sample(SMAASampler, texcoord.xy + float2(1.0, 0.0) * pixelSize, level(0.0)).g;
    factor.x -= rounding.y * edgesTex.sample(SMAASampler, texcoord.zw + float2(1.0, 1.0) * pixelSize, level(0.0)).g;
    factor.y -= rounding.x * edgesTex.sample(SMAASampler, texcoord.xy + float2(-2.0, 0.0) * pixelSize, level(0.0)).g;
    factor.y -= rounding.y * edgesTex.sample(SMAASampler, texcoord.zw + float2(-2.0, 1.0) * pixelSize, level(0.0)).g;

    weights *= saturate(factor);
}

/*=============================================================================
    Blend weight calculation
=============================================================================*/

static float4 SMAABlendingWeightCalculationPS(constant SMAAParams& params,
                                              float2 texcoord,
                                              float2 pixcoord,
                                              thread const float4* offset,
                                              float2 e,
                                              texture2d<float> edgesTex,
                                              texture2d<float> areaTex,
                                              texture2d<float> searchTex,
                                              float4 subsampleIndices)
{
    float4 weights = float4(0.0, 0.0, 0.0, 0.0);
    float2 pixelSize = params.ScreenParams.zw;

    if (e.g > 0.0)
    {
        // Edge at north. Diagonals have both north and west edges, so searching
        // one boundary is enough.
        weights.rg = SMAACalculateDiagWeights(params, edgesTex, areaTex, texcoord, pixcoord, e, subsampleIndices);

        // Diagonals take priority; if a diagonal was found, skip the
        // horizontal/vertical processing.
        if (weights.r == -weights.g)
        {
            float2 d;

            float3 coords;
            coords.x = SMAASearchXLeft(params, edgesTex, searchTex, offset[0].xy, offset[2].x);
            coords.y = offset[1].y;
            d.x = coords.x;

            float e1 = edgesTex.sample(SMAASampler, coords.xy, level(0.0)).r;

            coords.z = SMAASearchXRight(params, edgesTex, searchTex, offset[0].zw, offset[2].y);
            d.y = coords.z;

            d = abs(rint(SMAAMad(params.ScreenParams.xx, d, -pixcoord.xx)));

            float2 sqrtD = sqrt(d);

            float e2 = edgesTex.sample(SMAASampler, coords.zy + float2(1.0, 0.0) * pixelSize, level(0.0)).r;

            weights.rg = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.y);

            coords.y = texcoord.y;
            float2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(params, edgesTex, horizontalWeights, coords.xyzy, d);
            weights.rg = horizontalWeights;
        }
        else
        {
            e.r = 0.0;
        }
    }

    if (e.r > 0.0)
    {
        // Edge at west.
        float2 d;

        float3 coords;
        coords.y = SMAASearchYUp(params, edgesTex, searchTex, offset[1].xy, offset[2].z);
        coords.x = offset[0].x;
        d.x = coords.y;

        float e1 = edgesTex.sample(SMAASampler, coords.xy, level(0.0)).g;

        coords.z = SMAASearchYDown(params, edgesTex, searchTex, offset[1].zw, offset[2].w);
        d.y = coords.z;

        d = abs(rint(SMAAMad(params.ScreenParams.yy, d, -pixcoord.yy)));

        float2 sqrtD = sqrt(d);

        float e2 = edgesTex.sample(SMAASampler, coords.xz + float2(0.0, 1.0) * pixelSize, level(0.0)).g;

        weights.ba = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.x);

        coords.x = texcoord.x;
        float2 verticalWeights = weights.ba;
        SMAADetectVerticalCornerPattern(params, edgesTex, verticalWeights, coords.xyxz, d);
        weights.ba = verticalWeights;
    }

    return weights;
}

/*=============================================================================
    Resolve
=============================================================================*/

// Returns the center color instead of discarding when there is no blend, so
// this can write to an offscreen resolve target.
static float4 SMAANeighborhoodBlendingPS(constant SMAAParams& params,
                                         float2 texcoord,
                                         int2 pixel,
                                         texture2d<float> colorTex,
                                         texture2d<float> blendTex)
{
    int2 lastPixel = int2(params.ScreenParams.xy) - 1;
    float4 a;

    a.x = blendTex.read(uint2(min(pixel + int2(1, 0), lastPixel))).a; // right
    a.y = blendTex.read(uint2(min(pixel + int2(0, 1), lastPixel))).g; // +Y
    a.wz = blendTex.read(uint2(pixel)).xz;                            // bottom / left

    if (dot(a, float4(1.0, 1.0, 1.0, 1.0)) < 1e-5)
    {
        return colorTex.read(uint2(pixel));
    }

    bool h = max(a.x, a.z) > max(a.y, a.w);

    // The raw weights are also the pixel offsets, while the normalized
    // weights multiply the two resolved samples. This is the reference
    // two-sample blend, not a single bilinear lerp.
    float4 blendingOffset = h ? float4(a.x, 0.0, a.z, 0.0) : float4(0.0, a.y, 0.0, a.w);
    float2 blendingWeight = h ? a.xz : a.yw;
    blendingWeight /= dot(blendingWeight, float2(1.0, 1.0));

    float4 blendingCoord = SMAAMad(blendingOffset,
                                   float4(params.ScreenParams.z, params.ScreenParams.w, -params.ScreenParams.z, -params.ScreenParams.w),
                                   texcoord.xyxy);

    float4 color = blendingWeight.x * colorTex.sample(SMAASampler, blendingCoord.xy, level(0.0));

    // Most blended pixels have a weight on one side only.
    if (blendingWeight.y > 0.0)
    {
        color += blendingWeight.y * colorTex.sample(SMAASampler, blendingCoord.zw, level(0.0));
    }

    return color;
}

/*=============================================================================
    Vertex and fragment passes
=============================================================================*/

vertex float4 SMAAFullscreenVS(uint vertexID [[vertex_id]])
{
    float2 uv = float2(float((vertexID << 1) & 2), float(vertexID & 2));
    return float4(uv * 2.0 - 1.0, 0.0, 1.0);
}

#if SMAA_OUTPUT_SRGB
static float SMAALinearToSRGB(float c)
{
    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}
#endif

fragment float4 SMAAResolvePS(float4 position [[position]],
                              constant SMAAParams& params [[buffer(0)]],
                              texture2d<float> ColorTexLinear [[texture(1)]],
                              texture2d<float> EdgesTex [[texture(2)]],
                              texture2d<float> BlendTex [[texture(3)]])
{
    float2 texcoord = position.xy * params.ScreenParams.zw;
    int2 pixel = int2(position.xy);

    if (SMAA_DEBUG_OPTION == 1)
    {
        return float4(EdgesTex.sample(SMAASampler, texcoord, level(0.0)).rg, 0.0, 1.0);
    }

    if (SMAA_DEBUG_OPTION == 2)
    {
        return BlendTex.read(uint2(pixel));
    }

    float4 result = SMAANeighborhoodBlendingPS(params, texcoord, pixel, ColorTexLinear, BlendTex);
#if SMAA_OUTPUT_SRGB
    float3 linearColor = saturate(result.rgb);
    result.rgb = float3(SMAALinearToSRGB(linearColor.r),
                        SMAALinearToSRGB(linearColor.g),
                        SMAALinearToSRGB(linearColor.b));
#endif
    return result;
}

/*=============================================================================
    Compute passes
=============================================================================*/

// Writes one pixel's edges and adds them to the tile mask. tilePos is the
// pixel position inside the tile.
static void SMAAStoreEdges(int2 p,
                           int2 tilePos,
                           float2 edges,
                           threadgroup atomic_uint* edgeMask,
                           texture2d<float, access::write> edgesTex)
{
    if (edges.x + edges.y > 0.0)
    {
        edgesTex.write(float4(edges, 0.0, 0.0), uint2(p));

        uint id = uint(tilePos.y) * SMAA_TILE_SIZE_X + uint(tilePos.x);
        uint code = uint(edges.x > 0.5) | (uint(edges.y > 0.5) << 1u);
        atomic_fetch_or_explicit(&edgeMask[id / 16u], code << ((id % 16u) * 2u), memory_order_relaxed);
    }
}

// Quad position of a thread inside the edge group, in Z-order. Threads that run
// together then cover a compact block instead of a wide strip, which keeps
// their color loads close together in the texture cache.
inline int2 SMAAQuadPosition(uint threadID)
{
    return int2((threadID & 1u) | ((threadID >> 1u) & 2u) | ((threadID >> 2u) & 4u) | ((threadID >> 3u) & 8u),
                ((threadID >> 1u) & 1u) | ((threadID >> 2u) & 2u) | ((threadID >> 3u) & 4u));
}

// Each group owns a 32x16 pixel tile: 16x8 threads with a 2x2 quad each.
//
// The tile edge mask is one 32-bit word per 16 pixels. Word w, bit pair
// (2*b, 2*b+1) holds the X/Y edge bits for pixel (w*16 + b) in tile-linear
// order. The mask is fully rewritten every frame and needs no clear.
kernel void SMAAEdgeDetectionCS(uint2 groupID [[threadgroup_position_in_grid]],
                                uint threadID [[thread_index_in_threadgroup]],
                                constant SMAAParams& params [[buffer(0)]],
                                texture2d<float> ColorTexGamma [[texture(0)]],
                                texture2d<float, access::write> EdgesTexRW [[texture(7)]],
                                texture2d<int, access::write> EdgeMaskTexRW [[texture(9)]])
{
    threadgroup atomic_uint edgeMask[SMAA_EDGE_MASK_WORDS];
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        atomic_store_explicit(&edgeMask[threadID], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int2 size = int2(params.ScreenParams.xy);
    int2 quad = SMAAQuadPosition(threadID) * 2;
    int2 origin = int2(groupID) * int2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

    // Sharing the left and top taps of a quad takes 8 loads instead of 12. The
    // first entry of the block is unused.
    float3 block[9];
    block[0] = float3(0.0, 0.0, 0.0);
    for (int i = 1; i < 9; ++i)
    {
        int2 tap = origin + int2(i % 3, i / 3) - 1;
        block[i] = ColorTexGamma.read(uint2(clamp(tap, int2(0, 0), size - 1))).rgb;
    }

    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
            float2 edges = SMAAColorEdgeDetectionQuad(params, p, q, block, ColorTexGamma);
            SMAAStoreEdges(p, quad + q, edges, edgeMask, EdgesTexRW);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        uint2 maskCoord = uint2(groupID.x * SMAA_EDGE_MASK_WORDS + threadID, groupID.y);
        int word = int(atomic_load_explicit(&edgeMask[threadID], memory_order_relaxed));
        EdgeMaskTexRW.write(int4(word, 0, 0, 0), maskCoord);
    }
}

// Optional low-contrast edge detector. Sharing the 3x3 neighborhoods of a quad
// takes 16 color loads instead of 36.
kernel void SMAAEdgeDetectionLowContrastCS(uint2 groupID [[threadgroup_position_in_grid]],
                                           uint threadID [[thread_index_in_threadgroup]],
                                           constant SMAAParams& params [[buffer(0)]],
                                           texture2d<float> ColorTexGamma [[texture(0)]],
                                           texture2d<float, access::write> EdgesTexRW [[texture(7)]],
                                           texture2d<int, access::write> EdgeMaskTexRW [[texture(9)]])
{
    threadgroup atomic_uint edgeMask[SMAA_EDGE_MASK_WORDS];
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        atomic_store_explicit(&edgeMask[threadID], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int2 size = int2(params.ScreenParams.xy);
    int2 quad = SMAAQuadPosition(threadID) * 2;
    int2 origin = int2(groupID) * int2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

    float3 block[16];
    for (int i = 0; i < 16; ++i)
    {
        int2 tap = origin + int2(i % 4, i / 4) - 1;
        block[i] = ColorTexGamma.read(uint2(clamp(tap, int2(0, 0), size - 1))).rgb;
    }

    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
            float2 edges = SMAAColorEdgeDetectionLowContrastCore(params, p, q, block, ColorTexGamma);
            SMAAStoreEdges(p, quad + q, edges, edgeMask, EdgesTexRW);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        uint2 maskCoord = uint2(groupID.x * SMAA_EDGE_MASK_WORDS + threadID, groupID.y);
        int word = int(atomic_load_explicit(&edgeMask[threadID], memory_order_relaxed));
        EdgeMaskTexRW.write(int4(word, 0, 0, 0), maskCoord);
    }
}

// Compacts the edge pixels of one 32x16 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only.
kernel void SMAABlendWeightsCS(uint2 groupID [[threadgroup_position_in_grid]],
                               uint threadID [[thread_index_in_threadgroup]],
                               constant SMAAParams& params [[buffer(0)]],
                               texture2d<float> EdgesTex [[texture(2)]],
                               texture2d<float> AreaLUT [[texture(4)]],
                               texture2d<float> SearchLUT [[texture(5)]],
                               texture2d<int> EdgeMaskTex [[texture(6)]],
                               texture2d<float, access::write> BlendTexRW [[texture(8)]])
{
    // Tile-linear pixel id in bits 0-15, 2-bit edge code in bits 16-17.
    threadgroup uint activePixels[SMAA_ACTIVE_SLOTS];
    // Pixels with a north edge in bits 0-15, west-only pixels in bits 16-31.
    threadgroup atomic_uint activeCounts;

    if (threadID == 0u)
    {
        atomic_store_explicit(&activeCounts, 0u, memory_order_relaxed);
    }

    // One mask word (16 pixels) per thread for the first 32 threads.
    uint mask = 0u;
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        uint2 maskCoord = uint2(groupID.x * SMAA_EDGE_MASK_WORDS + threadID, groupID.y);
        mask = uint(EdgeMaskTex.read(maskCoord).r);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (mask != 0u)
    {
        // North-edge pixels fill the list from the front and west-only pixels
        // from the back, which keeps threads that run together on the same
        // branch. The two never overlap because a pixel is in only one of them.
        uint north = (mask >> 1u) & 0x55555555u;
        uint west = mask & 0x55555555u & ~north;

        uint base = atomic_fetch_add_explicit(&activeCounts,
                                              popcount(north) | (popcount(west) << 16u),
                                              memory_order_relaxed);

        uint slot = base & 0xFFFFu;
        while (north != 0u)
        {
            uint bit = ctz(north);
            north &= north - 1u;
            activePixels[slot] = (threadID * 16u + (bit >> 1u)) | (((mask >> bit) & 3u) << 16u);
            ++slot;
        }

        slot = SMAA_ACTIVE_SLOTS - 1u - (base >> 16u);
        while (west != 0u)
        {
            uint bit = ctz(west);
            west &= west - 1u;
            activePixels[slot] = (threadID * 16u + (bit >> 1u)) | (1u << 16u);
            --slot;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Every thread drains the list with a stride equal to the thread count.
    uint counts = atomic_load_explicit(&activeCounts, memory_order_relaxed);
    uint northCount = counts & 0xFFFFu;
    uint activeCount = northCount + (counts >> 16u);

    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint slot = index < northCount ? index : SMAA_ACTIVE_SLOTS - 1u - (index - northCount);
        uint entry = activePixels[slot];
        uint id = entry & 0xFFFFu;
        uint2 pos = groupID * uint2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) +
                    uint2(id % SMAA_TILE_SIZE_X, id / SMAA_TILE_SIZE_X);

        float2 e = float2(float((entry >> 16u) & 1u), float((entry >> 17u) & 1u));
        float2 pixcoord = float2(pos) + 0.5;
        float2 texcoord = pixcoord * params.ScreenParams.zw;
        float4 offset[3];
        SMAABlendingWeightCalculationOffsets(params, texcoord, offset);

        float4 weights = SMAABlendingWeightCalculationPS(params,
                                                         texcoord,
                                                         pixcoord,
                                                         offset,
                                                         e,
                                                         EdgesTex,
                                                         AreaLUT,
                                                         SearchLUT,
                                                         float4(0.0, 0.0, 0.0, 0.0));
        BlendTexRW.write(weights, pos);
    }
}
