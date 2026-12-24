/*=============================================================================

    SMAA-ACE for Unity - SMAA 1x with Active Compaction of Edges

    The SMAA algorithm, area texture and search texture were created by
    Jorge Jimenez, Jose I. Echevarria, Tiago Sousa and Diego Gutierrez, and
    are distributed under the MIT license. See the LICENSE file at the root
    of the SMAA-ACE repository and include it when copying this file.

        Original SMAA project:  https://github.com/iryoku/smaa

    This is an include file. Its shader code is the same as SMAA/SMAA.hlsl;
    only the resource declarations differ. Needs compute shader support.

    SMAA-ACE.compute:

        #pragma kernel SMAAEdgeDetectionCS
        #pragma kernel SMAAEdgeDetectionLowContrastCS
        #pragma kernel SMAABlendWeightsCS
        #define SMAA_ENABLE_COMPUTE 1
        #include "SMAA-Unity.hlsl"

    SMAA-ACE.shader:

        Shader "Hidden/SMAA-ACE"
        {
            SubShader
            {
                Cull Off ZWrite Off ZTest Always
                Pass
                {
                    HLSLPROGRAM
                    #pragma target 4.5
                    #pragma vertex SMAAFullscreenVS
                    #pragma fragment SMAAResolvePS
                    #define SMAA_ENABLE_PIXEL 1
                    #include "SMAA-Unity.hlsl"
                    ENDHLSL
                }
            }
        }

    Textures (all without mipmaps):

        _SMAAColorTexGamma   Source color without sRGB decoding. In a linear
                             color space project, CopyTexture the sRGB source
                             into an R8G8B8A8_UNorm texture of the same size.
        _SMAAColorTexLinear  Source color, sampled as sRGB.
        _SMAAEdgesTex(RW)    R8G8_UNorm, screen size, enableRandomWrite
        _SMAABlendTex(RW)    R8G8B8A8_UNorm, screen size, enableRandomWrite
        _SMAAEdgeMaskTex(RW) R32_SInt, groupsX * 32 by groupsY,
                             enableRandomWrite
        _SMAAAreaLUT         AreaTex.rg8, 160x560, R8G8_UNorm
        _SMAASearchLUT       SearchTex.r8, 64x16, R8_UNorm

        Load both LUTs with Texture2D.LoadRawTextureData. The names ending in
        RW are the write views of the same render textures.

    Every frame:

        1. Clear the edges and blend textures to zero.
        2. Dispatch SMAAEdgeDetectionCS with
           groupsX = (width + 31) / 32, groupsY = (height + 15) / 16.
        3. Dispatch SMAABlendWeightsCS with the same group counts.
        4. Draw three vertices with the resolve pass, into a render texture
           the size of the source.

    Set all five parameters with SetVector on both the compute shader and the
    material. _SMAAOptions is a float4 because materials cannot set integer
    vectors. Good starting values:

        _SMAAScreenParams = (width, height, 1 / width, 1 / height)
        _SMAASearchParams = (0.07, 32, 16, 25)
        _SMAAOptions      = (0, 0, 0, 0)

    Single-pass stereo (texture array) rendering is not supported.

=============================================================================*/

#ifndef SMAA_ACE_UNITY_INCLUDED
#define SMAA_ACE_UNITY_INCLUDED

/*=============================================================================
    Configuration
=============================================================================*/

// Each stage only compiles the entry points it can use.
#ifndef SMAA_ENABLE_COMPUTE
#if defined(SHADER_STAGE_COMPUTE)
#define SMAA_ENABLE_COMPUTE 1
#else
#define SMAA_ENABLE_COMPUTE 0
#endif
#endif

#ifndef SMAA_ENABLE_PIXEL
#define SMAA_ENABLE_PIXEL (!SMAA_ENABLE_COMPUTE)
#endif

// When the output target is UNORM rather than sRGB, set this to 1 so the
// resolve pass performs the linear-to-sRGB transfer itself.
#ifndef SMAA_OUTPUT_SRGB
#define SMAA_OUTPUT_SRGB 0
#endif

// Optional compile-time specialization. Leave both at -1 to read _SMAAOptions.x
// and _SMAAOptions.y at runtime, or set them to the values the host will use so the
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
#define SMAA_EDGE_OPTION int(_SMAAOptions.x)
#endif

#if SMAA_DEBUG_MODE >= 0
#define SMAA_DEBUG_OPTION SMAA_DEBUG_MODE
#else
#define SMAA_DEBUG_OPTION int(_SMAAOptions.y)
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
    Parameters and resources
=============================================================================*/

cbuffer SMAAParams
{
    // xy = screen size in pixels, zw = 1 / screen size.
    float4 _SMAAScreenParams;
    // x = edge threshold, y = max search steps, z = max diagonal steps,
    // w = corner rounding percentage (0..100).
    float4 _SMAASearchParams;
    // x = edge detection mode (0 = max channel, 1 = luma weighted),
    // y = debug output (0 = none, 1 = edges, 2 = blend weights),
    // z = low-contrast edge feature flags (1 | 4 | 8),
    // w = 1 enables the luma-adaptive threshold.
    float4 _SMAAOptions;
    // x = threshold in dark areas, y = in bright areas, z = floor,
    // w = CMAA/SMAA LCA synergy. Low-contrast edge pass only.
    float4 _SMAALowContrastParams;
    // x = dark threshold, y = bright threshold, z = dark-end luma,
    // w = bright-end luma.
    float4 _SMAAAdaptiveParams;
};

Texture2D<float4> _SMAAColorTexGamma;
Texture2D<float4> _SMAAColorTexLinear;
Texture2D<float2> _SMAAEdgesTex;
Texture2D<float4> _SMAABlendTex;
Texture2D<float4> _SMAAAreaLUT;
Texture2D<float> _SMAASearchLUT;

#if SMAA_ENABLE_COMPUTE
Texture2D<int> _SMAAEdgeMaskTex;
RWTexture2D<unorm float2> _SMAAEdgesTexRW;
RWTexture2D<unorm float4> _SMAABlendTexRW;
RWTexture2D<int> _SMAAEdgeMaskTexRW;
#endif

// Unity creates this sampler from its name.
SamplerState sampler_LinearClamp;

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
    float2 pixelSize = _SMAAScreenParams.zw;

    // Offsets used by the searches (see @PSEUDO_GATHER4).
    offset[0] = mad(pixelSize.xyxy, float4(-0.25, -0.125, 1.25, -0.125), texcoord.xyxy);
    offset[1] = mad(pixelSize.xyxy, float4(-0.125, -0.25, -0.125, 1.25), texcoord.xyxy);

    // End points for the searches.
    offset[2] = mad(pixelSize.xxyy,
                    float4(-2.0, 2.0, -2.0, 2.0) * _SMAASearchParams.y,
                    float4(offset[0].xz, offset[1].yw));
}

float SMAACornerRoundingNorm()
{
    return _SMAASearchParams.w / 100.0;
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
    if (int(_SMAAOptions.w) == 0)
    {
        return _SMAASearchParams.x;
    }

    float luma = dot(center, float3(0.2126, 0.7152, 0.0722));
    float range = max(_SMAAAdaptiveParams.w - _SMAAAdaptiveParams.z, 1e-4);
    float t = saturate((luma - _SMAAAdaptiveParams.z) / range);
    t = t * t * (3.0 - 2.0 * t);
    return lerp(_SMAAAdaptiveParams.x, _SMAAAdaptiveParams.y, t);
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
    if ((int(_SMAAOptions.z) & SMAA_LOW_CONTRAST_CMAA_LCA) != 0)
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

    float threshold = _SMAASearchParams.x;
    if ((int(_SMAAOptions.z) & SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD) != 0)
    {
        threshold = max(lerp(_SMAALowContrastParams.x, _SMAALowContrastParams.y, localLuma), _SMAALowContrastParams.z);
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
    if ((int(_SMAAOptions.z) & SMAA_LOW_CONTRAST_CMAA_SYNERGY) != 0)
    {
        lcaDeltas += cmaa * _SMAALowContrastParams.w;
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
    int2 size = int2(_SMAAScreenParams.xy);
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
// q is the pixel inside the quad, p its screen position.
float2 SMAAColorEdgeDetectionQuad(int2 p, int2 q, float3 block[9], Texture2D<float4> colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    float3 c = block[center];
    float threshold = SMAAAdaptiveThreshold(c);

    float2 delta = float2(SMAAMetric(c, block[center - 1]), SMAAMetric(c, block[center - 3]));
    float2 edges = step(float2(threshold, threshold), delta);

    [branch]
    if (edges.x + edges.y <= 0.0)
    {
        return float2(0.0, 0.0);
    }

    // One of each opposing pair is already in the block.
    int2 last = int2(_SMAAScreenParams.xy) - 1;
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
    int2 size = int2(_SMAAScreenParams.xy);
    int maxSteps = int(_SMAASearchParams.z);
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
    coord.x += 0.25 * _SMAAScreenParams.z;

    float3 t = float3(_SMAAScreenParams.zw, 1.0);
    float maxSteps = _SMAASearchParams.z;

    while (coord.z < maxSteps - 1.0 && coord.w > 0.9)
    {
        coord.xyz = mad(t, float3(dir, 1.0), coord.xyz);
        e = edgesTex.SampleLevel(sampler_LinearClamp, coord.xy, 0).rg;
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

    return areaTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
}

float2 SMAACalculateDiagWeights(Texture2D<float2> edgesTex,
                                Texture2D<float4> areaTex,
                                float2 texcoord,
                                float2 pixcoord,
                                float2 e,
                                float4 subsampleIndices)
{
    float2 weights = float2(0.0, 0.0);
    float2 pixelSize = _SMAAScreenParams.zw;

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
        c.xy = edgesTex.SampleLevel(sampler_LinearClamp, coords.xy + int2(-1, 0) * pixelSize, 0).rg;
        c.zw = edgesTex.SampleLevel(sampler_LinearClamp, coords.zw + int2(1, 0) * pixelSize, 0).rg;
        c.yxwz = SMAADecodeDiagBilinearAccess(c.xyzw);

        float2 cc = mad(float2(2.0, 2.0), c.xz, c.yw);
        SMAAMovc(bool2(step(0.9, d.zw)), cc, float2(0.0, 0.0));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.z);
    }

    d.xz = SMAASearchDiag2(edgesTex, texcoord, float2(-1.0, -1.0), end);

    int2 size = int2(_SMAAScreenParams.xy);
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
        c.x  = edgesTex.SampleLevel(sampler_LinearClamp, coords.xy + int2(-1, 0) * pixelSize, 0).g;
        c.y  = edgesTex.SampleLevel(sampler_LinearClamp, coords.xy + int2(0, -1) * pixelSize, 0).r;
        c.zw = edgesTex.SampleLevel(sampler_LinearClamp, coords.zw + int2(1, 0) * pixelSize, 0).gr;

        float2 cc = mad(float2(2.0, 2.0), c.xz, c.yw);
        SMAAMovc(bool2(step(0.9, d.zw)), cc, float2(0.0, 0.0));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.w).gr;
    }

    return weights;
}

float SMAASearchLength(Texture2D<float> searchTex, float2 e, float offset)
{
    float2 scale = SMAA_SEARCHTEX_SIZE * float2(0.5, -1.0);
    float2 bias = SMAA_SEARCHTEX_SIZE * float2(offset, 1.0);
    scale += float2(-1.0, 1.0);
    bias += float2(0.5, -0.5);
    scale /= SMAA_SEARCHTEX_PACKED_SIZE;
    bias /= SMAA_SEARCHTEX_PACKED_SIZE;
    return searchTex.SampleLevel(sampler_LinearClamp, mad(scale, e, bias), 0).r;
}

float SMAASearchXLeft(Texture2D<float2> edgesTex, Texture2D<float> searchTex, float2 texcoord, float end)
{
    float2 e = float2(0.0, 1.0);

    while (texcoord.x > end && e.g > 0.8281 && e.r == 0.0)
    {
        e = edgesTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
        texcoord = mad(-float2(2.0, 0.0), _SMAAScreenParams.zw, texcoord);
    }

    float offset = mad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.0), 3.25);
    return mad(_SMAAScreenParams.z, offset, texcoord.x);
}

float SMAASearchXRight(Texture2D<float2> edgesTex, Texture2D<float> searchTex, float2 texcoord, float end)
{
    float2 e = float2(0.0, 1.0);

    while (texcoord.x < end && e.g > 0.8281 && e.r == 0.0)
    {
        e = edgesTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
        texcoord = mad(float2(2.0, 0.0), _SMAAScreenParams.zw, texcoord);
    }

    float offset = mad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.5), 3.25);
    return mad(-_SMAAScreenParams.z, offset, texcoord.x);
}

float SMAASearchYUp(Texture2D<float2> edgesTex, Texture2D<float> searchTex, float2 texcoord, float end)
{
    float2 e = float2(1.0, 0.0);

    while (texcoord.y > end && e.r > 0.8281 && e.g == 0.0)
    {
        e = edgesTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
        texcoord = mad(-float2(0.0, 2.0), _SMAAScreenParams.zw, texcoord);
    }

    float offset = mad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.0), 3.25);
    return mad(_SMAAScreenParams.w, offset, texcoord.y);
}

float SMAASearchYDown(Texture2D<float2> edgesTex, Texture2D<float> searchTex, float2 texcoord, float end)
{
    float2 e = float2(1.0, 0.0);

    while (texcoord.y < end && e.r > 0.8281 && e.g == 0.0)
    {
        e = edgesTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
        texcoord = mad(float2(0.0, 2.0), _SMAAScreenParams.zw, texcoord);
    }

    float offset = mad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.5), 3.25);
    return mad(-_SMAAScreenParams.w, offset, texcoord.y);
}

float2 SMAAArea(Texture2D<float4> areaTex, float2 dist, float e1, float e2, float offset)
{
    // Rounding prevents precision errors of bilinear filtering.
    float2 texcoord = mad(float2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE),
                          round(4.0 * float2(e1, e2)),
                          dist);

    texcoord = mad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.y = mad(SMAA_AREATEX_SUBTEX_SIZE, offset, texcoord.y);

    return areaTex.SampleLevel(sampler_LinearClamp, texcoord, 0).rg;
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
    float2 pixelSize = _SMAAScreenParams.zw;

    factor.x -= rounding.x * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.xy + int2(0, 1) * pixelSize, 0).r;
    factor.x -= rounding.y * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.zw + int2(1, 1) * pixelSize, 0).r;
    factor.y -= rounding.x * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.xy + int2(0, -2) * pixelSize, 0).r;
    factor.y -= rounding.y * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.zw + int2(1, -2) * pixelSize, 0).r;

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
    float2 pixelSize = _SMAAScreenParams.zw;

    factor.x -= rounding.x * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.xy + int2(1, 0) * pixelSize, 0).g;
    factor.x -= rounding.y * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.zw + int2(1, 1) * pixelSize, 0).g;
    factor.y -= rounding.x * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.xy + int2(-2, 0) * pixelSize, 0).g;
    factor.y -= rounding.y * edgesTex.SampleLevel(sampler_LinearClamp, texcoord.zw + int2(-2, 1) * pixelSize, 0).g;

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
                                       Texture2D<float> searchTex,
                                       float4 subsampleIndices)
{
    float4 weights = float4(0.0, 0.0, 0.0, 0.0);
    float2 pixelSize = _SMAAScreenParams.zw;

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
            float2 d;

            float3 coords;
            coords.x = SMAASearchXLeft(edgesTex, searchTex, offset[0].xy, offset[2].x);
            coords.y = offset[1].y;
            d.x = coords.x;

            float e1 = edgesTex.SampleLevel(sampler_LinearClamp, coords.xy, 0).r;

            coords.z = SMAASearchXRight(edgesTex, searchTex, offset[0].zw, offset[2].y);
            d.y = coords.z;

            d = abs(round(mad(_SMAAScreenParams.xx, d, -pixcoord.xx)));

            float2 sqrtD = sqrt(d);

            float e2 = edgesTex.SampleLevel(sampler_LinearClamp, coords.zy + int2(1, 0) * pixelSize, 0).r;

            weights.rg = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.y);

            coords.y = texcoord.y;
            float2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(edgesTex, horizontalWeights, coords.xyzy, d);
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
        float2 d;

        float3 coords;
        coords.y = SMAASearchYUp(edgesTex, searchTex, offset[1].xy, offset[2].z);
        coords.x = offset[0].x;
        d.x = coords.y;

        float e1 = edgesTex.SampleLevel(sampler_LinearClamp, coords.xy, 0).g;

        coords.z = SMAASearchYDown(edgesTex, searchTex, offset[1].zw, offset[2].w);
        d.y = coords.z;

        d = abs(round(mad(_SMAAScreenParams.yy, d, -pixcoord.yy)));

        float2 sqrtD = sqrt(d);

        float e2 = edgesTex.SampleLevel(sampler_LinearClamp, coords.xz + int2(0, 1) * pixelSize, 0).g;

        weights.ba = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.x);

        coords.x = texcoord.x;
        float2 verticalWeights = weights.ba;
        SMAADetectVerticalCornerPattern(edgesTex, verticalWeights, coords.xyxz, d);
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
    int2 lastPixel = int2(_SMAAScreenParams.xy) - 1;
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
                               float4(_SMAAScreenParams.z, _SMAAScreenParams.w, -_SMAAScreenParams.z, -_SMAAScreenParams.w),
                               texcoord.xyxy);

    float4 color = blendingWeight.x * colorTex.SampleLevel(sampler_LinearClamp, blendingCoord.xy, 0);

    // Most blended pixels have a weight on one side only.
    [branch]
    if (blendingWeight.y > 0.0)
    {
        color += blendingWeight.y * colorTex.SampleLevel(sampler_LinearClamp, blendingCoord.zw, 0);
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
    float2 edges = SMAAColorEdgeDetectionCore(int2(position.xy), _SMAAColorTexGamma, hasEdges);

    if (!hasEdges)
    {
        discard;
    }

    return edges;
}

float4 SMAABlendWeightsPS(float4 position : SV_Position) : SV_Target
{
    float2 pixcoord = position.xy;
    float2 texcoord = pixcoord * _SMAAScreenParams.zw;
    int2 pixel = int2(pixcoord);

    float2 e = _SMAAEdgesTex.Load(int3(pixel, 0));

    float4 offset[3];
    SMAABlendingWeightCalculationOffsets(texcoord, offset);

    return SMAABlendingWeightCalculationPS(texcoord,
                                           pixcoord,
                                           offset,
                                           e,
                                           _SMAAEdgesTex,
                                           _SMAAAreaLUT,
                                           _SMAASearchLUT,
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
    float2 texcoord = position.xy * _SMAAScreenParams.zw;
    int2 pixel = int2(position.xy);

    if (SMAA_DEBUG_OPTION == 1)
    {
        float2 edges = _SMAAEdgesTex.SampleLevel(sampler_LinearClamp, texcoord, 0);
        return float4(edges, 0.0, 1.0);
    }

    if (SMAA_DEBUG_OPTION == 2)
    {
        return _SMAABlendTex.Load(int3(pixel, 0));
    }

    float4 result = SMAANeighborhoodBlendingPS(texcoord, pixel, _SMAAColorTexLinear, _SMAABlendTex);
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
// Pixels with a north edge in bits 0-15, west-only pixels in bits 16-31.
groupshared uint g_ActiveCounts;

// Writes one pixel's edges and adds them to the tile mask. local is the pixel
// position inside the tile.
void SMAAStoreEdges(int2 p, int2 local, float2 edges)
{
    if (edges.x + edges.y > 0.0)
    {
        _SMAAEdgesTexRW[p] = edges;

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

    int2 size = int2(_SMAAScreenParams.xy);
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
            block[i] = _SMAAColorTexGamma.Load(int3(clamp(tap, 0, size - 1), 0)).rgb;
        }
    }

    [unroll]
    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionQuad(p, q, block, _SMAAColorTexGamma));
        }
    }

    GroupMemoryBarrierWithGroupSync();

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID), int(groupID.y));
        _SMAAEdgeMaskTexRW[maskCoord] = g_EdgeMask[threadID];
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

    int2 size = int2(_SMAAScreenParams.xy);
    int2 quad = SMAAQuadPosition(threadID) * 2;
    int2 origin = int2(groupID.xy) * int2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

    float3 block[16];
    [unroll]
    for (int i = 0; i < 16; ++i)
    {
        int2 tap = origin + int2(i % 4, i / 4) - 1;
        block[i] = _SMAAColorTexGamma.Load(int3(clamp(tap, 0, size - 1), 0)).rgb;
    }

    [unroll]
    for (int k = 0; k < 4; ++k)
    {
        int2 q = int2(k & 1, k >> 1);
        int2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionLowContrastCore(p, q, block, _SMAAColorTexGamma));
        }
    }

    GroupMemoryBarrierWithGroupSync();

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID), int(groupID.y));
        _SMAAEdgeMaskTexRW[maskCoord] = g_EdgeMask[threadID];
    }
}

// Compacts the edge pixels of one 32x16 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only. No wave operations are
// needed, so shader models 5 and 6 share this path.
[numthreads(SMAA_BLEND_THREADS, 1, 1)]
void SMAABlendWeightsCS(uint3 groupID : SV_GroupID, uint threadID : SV_GroupIndex)
{
    if (threadID == 0u)
    {
        g_ActiveCounts = 0u;
    }

    // One mask word (16 pixels) per thread for the first 32 threads.
    uint mask = 0u;
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        int2 maskCoord = int2(int(groupID.x * SMAA_EDGE_MASK_WORDS + threadID), int(groupID.y));
        mask = uint(_SMAAEdgeMaskTex.Load(int3(maskCoord, 0)));
    }
    GroupMemoryBarrierWithGroupSync();

    if (mask != 0u)
    {
        // Pixels with a north edge run the diagonal and horizontal searches;
        // west-only pixels skip both. Filling the list with the first kind from
        // the front and the second from the back keeps threads that run
        // together on the same branch. Both kinds share the list without
        // overlapping because a pixel is in only one of them.
        uint north = (mask >> 1u) & 0x55555555u;
        uint west = mask & 0x55555555u & ~north;

        uint base;
        InterlockedAdd(g_ActiveCounts, countbits(north) | (countbits(west) << 16u), base);

        uint slot = base & 0xFFFFu;
        while (north != 0u)
        {
            uint bit = firstbitlow(north);
            north &= north - 1u;
            g_ActivePixels[slot] = (threadID * 16u + (bit >> 1u)) | (((mask >> bit) & 3u) << 16u);
            ++slot;
        }

        slot = SMAA_ACTIVE_SLOTS - 1u - (base >> 16u);
        while (west != 0u)
        {
            uint bit = firstbitlow(west);
            west &= west - 1u;
            g_ActivePixels[slot] = (threadID * 16u + (bit >> 1u)) | (1u << 16u);
            --slot;
        }
    }
    GroupMemoryBarrierWithGroupSync();

    // Every thread drains the list with a stride equal to the thread count.
    uint northCount = g_ActiveCounts & 0xFFFFu;
    uint activeCount = northCount + (g_ActiveCounts >> 16u);

    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint slot = index < northCount ? index : SMAA_ACTIVE_SLOTS - 1u - (index - northCount);
        uint packed = g_ActivePixels[slot];
        uint id = packed & 0xFFFFu;
        uint2 pos = groupID.xy * uint2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) +
                     uint2(id % SMAA_TILE_SIZE_X, id / SMAA_TILE_SIZE_X);

        float2 e = float2(float((packed >> 16u) & 1u), float((packed >> 17u) & 1u));
        float2 pixcoord = float2(pos) + 0.5;
        float2 texcoord = pixcoord * _SMAAScreenParams.zw;
        float4 offset[3];
        SMAABlendingWeightCalculationOffsets(texcoord, offset);

        _SMAABlendTexRW[pos] = SMAABlendingWeightCalculationPS(texcoord,
                                                               pixcoord,
                                                               offset,
                                                               e,
                                                               _SMAAEdgesTex,
                                                               _SMAAAreaLUT,
                                                               _SMAASearchLUT,
                                                               float4(0.0, 0.0, 0.0, 0.0));
    }
}

#endif // SMAA_ENABLE_COMPUTE

#endif // SMAA_ACE_UNITY_INCLUDED
