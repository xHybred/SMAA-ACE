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
        SMAABlendWeightsCS              kernel, 128x1 threads per group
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
        texture(6)  EdgeMaskTex     r32Sint, groupsX * 32 by groupsY
        texture(7)  EdgesTexRW      EdgesTex, for writing
        texture(8)  BlendTexRW      BlendTex, for writing
        texture(9)  EdgeMaskTexRW   EdgeMaskTex, for writing

        texture(5) is unused.

    The color texture needs .pixelFormatView usage so makeTextureView can
    create both views. The edges and blend textures need .shaderRead,
    .shaderWrite and .renderTarget (for clearing). No samplers are bound.

    Every frame:

        1. Clear EdgesTex and BlendTex to zero with an empty render pass.
        2. Dispatch SMAAEdgeDetectionCS with
           groupsX = (width + 31) / 32, groupsY = (height + 15) / 16.
        3. Dispatch SMAABlendWeightsCS with
           groupsX = (width + 31) / 32, groupsY = (height + 31) / 32.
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
// q is the pixel inside the quad, p its screen position. delta holds the pixel's
// left and top differences, at least one of which reached the threshold.
static float2 SMAAColorEdgeDetectionQuad(constant SMAAParams& params,
                                         int2 p,
                                         int2 q,
                                         thread const float3* block,
                                         float2 delta,
                                         float threshold,
                                         texture2d<float> colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    float3 c = block[center];
    float2 edges = step(float2(threshold, threshold), delta);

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

// One search tap. x is the crossing edge, y the edge along the line, for both
// orientations. The tap sits between four texels, so it covers two pixels of the
// line and the row (or column) next to it.
static float2 SMAASearchTap(texture2d<float> edgesTex, float along, float across, bool vertical)
{
    if (vertical)
    {
        return edgesTex.sample(SMAASampler, float2(across, along), level(0.0)).gr;
    }

    return edgesTex.sample(SMAASampler, float2(along, across), level(0.0)).rg;
}

// Recovers the four texels behind a filtered search tap. Their weights are 21, 7,
// 3 and 1 out of 32, so every combination gives a different sum. Bits: 0 = near
// pixel, 1 = far pixel, 2 and 3 = the same two pixels in the neighboring line.
static uint SMAADecodeTap(float value)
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
static float SMAACrossingCode(uint crossing, uint shift)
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
static float2 SMAASearchLine(texture2d<float> edgesTex,
                             float2 start,
                             float2 end,
                             float2 across,
                             float pixcoord,
                             float size,
                             float pixelSize,
                             bool vertical,
                             thread float2& crossings)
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
            pos.x = SMAAMad(-2.0, pixelSize, pos.x);
        }
        if (goB)
        {
            tapB = SMAASearchTap(edgesTex, pos.y, across.x, vertical);
            pos.y = SMAAMad(2.0, pixelSize, pos.y);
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

    float2 ends = float2(SMAAMad(pixelSize, 3.25 - count.x, pos.x),
                         SMAAMad(-pixelSize, 3.25 - count.y, pos.y));

    // The search ran out of steps, so the crossing is one pixel past the last tap.
    if (count.y == 2.0)
    {
        crossings.y = rint(4.0 * SMAASearchTap(edgesTex, ends.y + pixelSize, across.y, vertical).x);
    }

    return abs(rint(SMAAMad(float2(size, size), ends, -float2(pixcoord, pixcoord))));
}

static float2 SMAAArea(texture2d<float> areaTex, float2 dist, float2 crossings, float offset)
{
    float2 texcoord = SMAAMad(float2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE), crossings, sqrt(dist));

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
            float2 crossings;
            float2 d = SMAASearchLine(edgesTex, offset[0].xz, offset[2].xy, float2(offset[0].y, offset[1].y),
                                      pixcoord.x, params.ScreenParams.x, pixelSize.x, false, crossings);

            weights.rg = SMAAArea(areaTex, d, crossings, subsampleIndices.y);

            float2 ends = (pixcoord.xx + float2(-d.x, d.y)) * pixelSize.x;
            float2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(params, edgesTex, horizontalWeights, float4(ends.x, texcoord.y, ends.y, texcoord.y), d);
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
        float2 crossings;
        float2 d = SMAASearchLine(edgesTex, offset[1].yw, offset[2].zw, float2(offset[1].x, offset[0].x),
                                  pixcoord.y, params.ScreenParams.y, pixelSize.y, true, crossings);

        weights.ba = SMAAArea(areaTex, d, crossings, subsampleIndices.x);

        float2 ends = (pixcoord.yy + float2(-d.x, d.y)) * pixelSize.y;
        float2 verticalWeights = weights.ba;
        SMAADetectVerticalCornerPattern(params, edgesTex, verticalWeights, float4(texcoord.x, ends.x, texcoord.x, ends.y), d);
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

        int center = (q.y + 1) * 3 + q.x + 1;
        float3 c = block[center];
        float2 delta = float2(SMAAMetric(params, c, block[center - 1]), SMAAMetric(params, c, block[center - 3]));
        float threshold = SMAAAdaptiveThreshold(params, c);

        if (max(delta.x, delta.y) >= threshold && p.x < size.x && p.y < size.y)
        {
            float2 edges = SMAAColorEdgeDetectionQuad(params, p, q, block, delta, threshold, ColorTexGamma);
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

// Appends the pixels whose bits are set in mask to the active list. word is the
// thread's index into the tile's mask words, edges the 2-bit edge code.
static void SMAAAppendPixels(threadgroup uint* activePixels, uint mask, uint word, uint edges, uint slot)
{
    while (mask != 0u)
    {
        uint bit = ctz(mask);
        mask &= mask - 1u;
        activePixels[slot] = (word * 16u + (bit >> 1u)) | (edges << 16u);
        ++slot;
    }
}

// Compacts the edge pixels of one 32x32 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only.
kernel void SMAABlendWeightsCS(uint2 groupID [[threadgroup_position_in_grid]],
                               uint threadID [[thread_index_in_threadgroup]],
                               constant SMAAParams& params [[buffer(0)]],
                               texture2d<float> EdgesTex [[texture(2)]],
                               texture2d<float> AreaLUT [[texture(4)]],
                               texture2d<int> EdgeMaskTex [[texture(6)]],
                               texture2d<float, access::write> BlendTexRW [[texture(8)]])
{
    // Tile-linear pixel id in bits 0-15, 2-bit edge code in bits 16-17.
    threadgroup uint activePixels[SMAA_ACTIVE_SLOTS];
    // Pixels with both edges in bits 0-15, north-only pixels in bits 16-31.
    threadgroup atomic_uint northCounts;
    threadgroup atomic_uint westCount;

    if (threadID == 0u)
    {
        atomic_store_explicit(&northCounts, 0u, memory_order_relaxed);
        atomic_store_explicit(&westCount, 0u, memory_order_relaxed);
    }

    // One mask word (16 pixels) per thread for the first 64 threads. The lower
    // edge tile can lie outside the screen.
    uint mask = 0u;
    uint maskRow = groupID.y * 2u + threadID / SMAA_EDGE_MASK_WORDS;
    if (threadID < SMAA_BLEND_MASK_WORDS && maskRow * SMAA_TILE_SIZE_Y < uint(params.ScreenParams.y))
    {
        uint2 maskCoord = uint2(groupID.x * SMAA_EDGE_MASK_WORDS + threadID % SMAA_EDGE_MASK_WORDS, maskRow);
        mask = uint(EdgeMaskTex.read(maskCoord).r);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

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
        northBase = atomic_fetch_add_explicit(&northCounts,
                                              popcount(both) | (popcount(north) << 16u),
                                              memory_order_relaxed);
        westBase = atomic_fetch_add_explicit(&westCount, popcount(west), memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint counts = atomic_load_explicit(&northCounts, memory_order_relaxed);
    uint bothCount = counts & 0xFFFFu;
    uint northEnd = bothCount + (counts >> 16u);
    uint activeCount = northEnd + atomic_load_explicit(&westCount, memory_order_relaxed);

    SMAAAppendPixels(activePixels, both, threadID, 3u, northBase & 0xFFFFu);
    SMAAAppendPixels(activePixels, north, threadID, 2u, bothCount + (northBase >> 16u));
    SMAAAppendPixels(activePixels, west, threadID, 1u, northEnd + westBase);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Every thread drains the list with a stride equal to the thread count.
    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint entry = activePixels[index];
        uint id = entry & 0xFFFFu;
        uint2 pos = groupID * SMAA_BLEND_TILE_SIZE +
                    uint2(id % SMAA_BLEND_TILE_SIZE, id / SMAA_BLEND_TILE_SIZE);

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
                                                         float4(0.0, 0.0, 0.0, 0.0));
        BlendTexRW.write(weights, pos);
    }
}
