/*=============================================================================

    SMAA-ACE for GLSL - SMAA 1x with Active Compaction of Edges

    The SMAA algorithm, area texture and search texture were created by
    Jorge Jimenez, Jose I. Echevarria, Tiago Sousa and Diego Gutierrez, and
    are distributed under the MIT license. See the LICENSE file at the root
    of the SMAA-ACE repository and include it when copying this file.

        Original SMAA project:  https://github.com/iryoku/smaa

    Works with OpenGL 4.3+ and Vulkan. The file holds every pass; define
    exactly one of these before compiling it:

        SMAA_EDGE_DETECTION_CS               compute
        SMAA_EDGE_DETECTION_LOW_CONTRAST_CS  compute, optional replacement
        SMAA_BLEND_WEIGHTS_CS                compute
        SMAA_FULLSCREEN_VS                   vertex
        SMAA_RESOLVE_PS                      fragment

    Vulkan:

        glslang -V -S comp -DSMAA_EDGE_DETECTION_CS SMAA-GLSL.glsl
        glslang -V -S comp -DSMAA_BLEND_WEIGHTS_CS  SMAA-GLSL.glsl
        glslang -V -S vert -DSMAA_FULLSCREEN_VS     SMAA-GLSL.glsl
        glslang -V -S frag -DSMAA_RESOLVE_PS        SMAA-GLSL.glsl

    OpenGL: insert the #define right after the #version line. #version must
    come before the define, so split the source there with glShaderSource.

    Bindings (textures are combined image samplers):

                          Vulkan set 0   OpenGL
        SMAAParams        0              uniform block 0
        ColorTexGamma     1              texture unit 1
        ColorTexLinear    2              texture unit 2
        EdgesTex          3              texture unit 3
        BlendTex          4              texture unit 4
        AreaLUT           5              texture unit 5
        SearchLUT         6              texture unit 6
        EdgeMaskTex       7              texture unit 7
        EdgesTexRW        8              image unit 0, rg8
        BlendTexRW        9              image unit 1, rgba8
        EdgeMaskTexRW     10             image unit 2, r32i

    The Vulkan numbers match SMAA.hlsl, which has separate samplers at 11-13
    that this file does not need.

    Textures:

        ColorTexGamma   Source color, viewed as RGBA8 without sRGB decoding
        ColorTexLinear  The same color, viewed as sRGB
        EdgesTex        RG8, screen size
        BlendTex        RGBA8, screen size
        EdgeMaskTex     R32I, groupsX * 32 by groupsY, nearest filter
        AreaLUT         AreaTex.rg8, 160x560, RG8
        SearchLUT       SearchTex.r8, 64x16, R8

        Use linear filtering, clamp to edge and no mipmaps for everything
        else. The LUT files are stored first row first; upload them as they
        are, with an unpack alignment of 1.

    Every frame:

        1. Clear EdgesTex and BlendTex to zero. On Vulkan, do it with a render
           pass load op: vkCmdClearColorImage can be slow on RG8.
        2. Dispatch the edge pass with
           groupsX = (width + 31) / 32, groupsY = (height + 15) / 16.
        3. Make its writes visible to texture reads (in OpenGL,
           glMemoryBarrier(GL_TEXTURE_FETCH_BARRIER_BIT)).
        4. Dispatch the blend pass with the same group counts, then repeat
           the barrier.
        5. Draw three vertices with the resolve pass, culling disabled.

    Good starting values:

        ScreenParams = (width, height, 1 / width, 1 / height)
        SearchParams = (0.07, 32, 16, 25)
        Options      = (0, 0, 0, 0)

=============================================================================*/

#version 430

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
#define SMAA_AREATEX_PIXEL_SIZE         (1.0 / vec2(160.0, 560.0))


/*=============================================================================
    Parameters and resources
=============================================================================*/

#ifdef VULKAN
#define SMAA_BINDING(vk, gl)               layout(set = 0, binding = vk)
#define SMAA_IMAGE_BINDING(vk, gl, format) layout(set = 0, binding = vk, format)
#else
#define SMAA_BINDING(vk, gl)               layout(binding = gl)
#define SMAA_IMAGE_BINDING(vk, gl, format) layout(binding = gl, format)
#endif

// 80 bytes, five 16-byte vectors.
layout(std140) SMAA_BINDING(0, 0) uniform SMAAParams
{
    // xy = screen size in pixels, zw = 1 / screen size.
    vec4 ScreenParams;
    // x = edge threshold, y = max search steps, z = max diagonal steps,
    // w = corner rounding percentage (0..100).
    vec4 SearchParams;
    // x = edge detection mode (0 = max channel, 1 = luma weighted),
    // y = debug output (0 = none, 1 = edges, 2 = blend weights),
    // z = low-contrast edge feature flags (1 | 4 | 8),
    // w = 1 enables the luma-adaptive threshold.
    ivec4 Options;
    // x = threshold in dark areas, y = in bright areas, z = floor,
    // w = CMAA/SMAA LCA synergy. Low-contrast edge pass only.
    vec4 LowContrastParams;
    // x = dark threshold, y = bright threshold, z = dark-end luma,
    // w = bright-end luma.
    vec4 AdaptiveParams;
};

SMAA_BINDING(1, 1) uniform sampler2D ColorTexGamma;
SMAA_BINDING(2, 2) uniform sampler2D ColorTexLinear;
SMAA_BINDING(3, 3) uniform sampler2D EdgesTex;
SMAA_BINDING(4, 4) uniform sampler2D BlendTex;
SMAA_BINDING(5, 5) uniform sampler2D AreaLUT;
SMAA_BINDING(6, 6) uniform sampler2D SearchLUT;

#if defined(SMAA_EDGE_DETECTION_CS) || defined(SMAA_EDGE_DETECTION_LOW_CONTRAST_CS)
SMAA_IMAGE_BINDING(8, 0, rg8) uniform writeonly image2D EdgesTexRW;
SMAA_IMAGE_BINDING(10, 2, r32i) uniform writeonly iimage2D EdgeMaskTexRW;
#endif

#ifdef SMAA_BLEND_WEIGHTS_CS
SMAA_BINDING(7, 7) uniform isampler2D EdgeMaskTex;
SMAA_IMAGE_BINDING(9, 1, rgba8) uniform writeonly image2D BlendTexRW;
#endif

#define SMAAMad(a, b, c) ((a) * (b) + (c))
#define SMAASaturate(x) clamp(x, 0.0, 1.0)

/*=============================================================================
    SMAA constants
=============================================================================*/

#define SMAA_AREATEX_SUBTEX_SIZE        (1.0 / 7.0)
#define SMAA_SEARCHTEX_SIZE             vec2(66.0, 33.0)
#define SMAA_SEARCHTEX_PACKED_SIZE      vec2(64.0, 16.0)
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

void SMAABlendingWeightCalculationOffsets(vec2 texcoord, out vec4 offset[3])
{
    vec2 pixelSize = ScreenParams.zw;

    // Offsets used by the searches (see @PSEUDO_GATHER4).
    offset[0] = SMAAMad(pixelSize.xyxy, vec4(-0.25, -0.125, 1.25, -0.125), texcoord.xyxy);
    offset[1] = SMAAMad(pixelSize.xyxy, vec4(-0.125, -0.25, -0.125, 1.25), texcoord.xyxy);

    // End points for the searches.
    offset[2] = SMAAMad(pixelSize.xxyy,
                        vec4(-2.0, 2.0, -2.0, 2.0) * SearchParams.y,
                        vec4(offset[0].xz, offset[1].yw));
}

float SMAACornerRoundingNorm()
{
    return SearchParams.w / 100.0;
}

/*=============================================================================
    Edge detection
=============================================================================*/

float SMAAMetric(vec3 a, vec3 b)
{
    vec3 t = abs(a - b);

    if (SMAA_EDGE_OPTION == 1)
    {
        return dot(t, vec3(0.229, 0.587, 0.114) * 1.33);
    }

    return max(max(t.r, t.g), t.b);
}

// Local threshold for the canonical edge pass. The center sample is enough
// because the threshold changes slowly across a smooth luminance ramp; using
// it avoids the extra taps that the low-contrast path needs.
float SMAAAdaptiveThreshold(vec3 center)
{
    if (Options.w == 0)
    {
        return SearchParams.x;
    }

    float luma = dot(center, vec3(0.2126, 0.7152, 0.0722));
    float range = max(AdaptiveParams.w - AdaptiveParams.z, 1e-4);
    float t = SMAASaturate((luma - AdaptiveParams.z) / range);
    t = t * t * (3.0 - 2.0 * t);
    return mix(AdaptiveParams.x, AdaptiveParams.y, t);
}

// Low-contrast edge detection. Uses a full 3x3 neighborhood so it can apply a
// luma-adaptive threshold and CMAA-style local contrast suppression. The
// canonical path below is left untouched for the default mode.
//
// block holds the 4x4 pixels around a 2x2 quad, row by row, starting one pixel
// up and left of it. q is the pixel inside the quad, p its screen position.
vec2 SMAAColorEdgeDetectionLowContrastCore(ivec2 p, ivec2 q, vec3 block[16], sampler2D colorTex)
{
    int center = (q.y + 1) * 4 + q.x + 1;
    vec3 cC = block[center];
    vec3 cW = block[center - 1];
    vec3 cN = block[center - 4];
    vec3 cE = block[center + 1];
    vec3 cS = block[center + 4];

    float dLeft = SMAAMetric(cC, cW);
    float dTop = SMAAMetric(cC, cN);
    float dRight = SMAAMetric(cC, cE);
    float dBottom = SMAAMetric(cC, cS);
    vec3 maxColor = max(max(max(cC, cW), max(cN, cE)), cS);

    // The diagonals are only used by CMAA.
    vec2 cmaa = vec2(0.0, 0.0);
    if ((Options.z & SMAA_LOW_CONTRAST_CMAA_LCA) != 0)
    {
        vec3 cNW = block[center - 5];
        maxColor = max(maxColor, cNW);
        vec3 cNE = block[center - 3];
        maxColor = max(maxColor, cNE);
        vec3 cSW = block[center + 3];
        maxColor = max(maxColor, cSW);
        vec3 cSE = block[center + 5];
        maxColor = max(maxColor, cSE);

        float dLeftN  = SMAAMetric(cN, cNW);
        float dLeftNE = SMAAMetric(cNE, cN);
        float dTopS   = SMAAMetric(cS, cC);
        float dTopW   = SMAAMetric(cW, cNW);
        float dTopSW  = SMAAMetric(cSW, cW);
        float dLeftE  = SMAAMetric(cE, cC);

        float localLuma = SMAASaturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));
        float cmaaFactor = mix(0.22, 0.15, localLuma);
        cmaa.x = max(max(dLeftN, dLeftNE), max(dLeft, dTopS)) * cmaaFactor;
        cmaa.y = max(max(dTopW, dTop), max(dTopSW, dLeftE)) * cmaaFactor;
    }

    float localLuma = SMAASaturate(max(maxColor.r * 0.297, max(maxColor.g, maxColor.b * 0.101)));

    float threshold = SearchParams.x;
    if ((Options.z & SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD) != 0)
    {
        threshold = max(mix(LowContrastParams.x, LowContrastParams.y, localLuma), LowContrastParams.z);
    }

    vec2 centerDeltas = vec2(dLeft, dTop) - cmaa;
    vec2 edges = step(vec2(threshold, threshold), centerDeltas);

    if (edges.x + edges.y <= 0.0)
    {
        return vec2(0.0, 0.0);
    }

    // Neighboring deltas, not center-to-far deltas, are used for the local
    // contrast adaptation in this path.
    vec3 cWW;
    vec3 cNN;
    if (q.x == 0) cWW = texelFetch(colorTex, max(p + ivec2(-2, 0), ivec2(0, 0)), 0).rgb; else cWW = block[center - 2];
    if (q.y == 0) cNN = texelFetch(colorTex, max(p + ivec2(0, -2), ivec2(0, 0)), 0).rgb; else cNN = block[center - 8];
    float dLeftLeft = SMAAMetric(cW, cWW);
    float dTopTop = SMAAMetric(cN, cNN);

    float finalDelta = max(max(max(dLeft, dTop), max(dRight, dBottom)),
                           max(dLeftLeft, dTopTop));

    vec2 lcaDeltas = vec2(dLeft, dTop);
    if ((Options.z & SMAA_LOW_CONTRAST_CMAA_SYNERGY) != 0)
    {
        lcaDeltas += cmaa * LowContrastParams.w;
    }

    edges *= step(vec2(finalDelta, finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * lcaDeltas);
    return edges;
}

// Exact-center edge detection. Works on 2x2 quads so that neighboring pixels
// share their fetches. block holds the 3x3 pixels that start
// one pixel up and left of the quad, row by row; its first entry is unused.
// q is the pixel inside the quad, p its screen position.
vec2 SMAAColorEdgeDetectionQuad(ivec2 p, ivec2 q, vec3 block[9], sampler2D colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    vec3 c = block[center];
    float threshold = SMAAAdaptiveThreshold(c);

    vec2 delta = vec2(SMAAMetric(c, block[center - 1]), SMAAMetric(c, block[center - 3]));
    vec2 edges = step(vec2(threshold, threshold), delta);

    if (edges.x + edges.y <= 0.0)
    {
        return vec2(0.0, 0.0);
    }

    // One of each opposing pair is already in the block.
    ivec2 last = ivec2(ScreenParams.xy) - 1;
    vec3 cLeftLeft, cRight, cTopTop, cBottom;
    if (q.x == 0)
    {
        cLeftLeft = texelFetch(colorTex, max(p + ivec2(-2, 0), ivec2(0, 0)), 0).rgb;
        cRight = block[center + 1];
    }
    else
    {
        cLeftLeft = block[center - 2];
        cRight = texelFetch(colorTex, min(p + ivec2(1, 0), last), 0).rgb;
    }
    if (q.y == 0)
    {
        cTopTop = texelFetch(colorTex, max(p + ivec2(0, -2), ivec2(0, 0)), 0).rgb;
        cBottom = block[center + 3];
    }
    else
    {
        cTopTop = block[center - 6];
        cBottom = texelFetch(colorTex, min(p + ivec2(0, 1), last), 0).rgb;
    }

    float finalDelta = max(max(delta.x, delta.y),
                           max(max(SMAAMetric(c, cRight), SMAAMetric(c, cBottom)),
                               max(SMAAMetric(c, cLeftLeft), SMAAMetric(c, cTopTop))));

    return edges * step(vec2(finalDelta, finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * delta);
}

/*=============================================================================
    Edge and area decoding
=============================================================================*/

vec2 SMAADecodeDiagBilinearAccess(vec2 e)
{
    e.r = e.r * abs(5.0 * e.r - 5.0 * 0.75);
    return roundEven(e);
}

vec4 SMAADecodeDiagBilinearAccess(vec4 e)
{
    e.rb = e.rb * abs(5.0 * e.rb - 5.0 * 0.75);
    return roundEven(e);
}

// Integer-stepped diagonal search. The returned values are the same as the
// original coord.zw: the step count starts at -1 and the last edge dot starts
// at 1.0.
vec2 SMAASearchDiag1(sampler2D edgesTex, vec2 pixcoord, ivec2 dir, out vec2 e)
{
    int steps = -1;
    float last = 1.0;
    ivec2 p = ivec2(pixcoord);
    ivec2 size = ivec2(ScreenParams.xy);
    int maxSteps = int(SearchParams.z);
    e = vec2(0.0, 0.0);

    while (steps < maxSteps - 1 && last > 0.9)
    {
        p += dir;
        steps += 1;
        e = texelFetch(edgesTex, clamp(p, ivec2(0, 0), size - 1), 0).rg;
        last = dot(e, vec2(0.5, 0.5));
    }

    return vec2(float(steps), last);
}

// The second diagonal search deliberately uses bilinear taps at quarter-pixel
// offsets to decode the crossing edges. Do not convert these to unfiltered reads.
vec2 SMAASearchDiag2(sampler2D edgesTex, vec2 texcoord, vec2 dir, out vec2 e)
{
    vec4 coord = vec4(texcoord, -1.0, 1.0);
    coord.x += 0.25 * ScreenParams.z;

    vec3 t = vec3(ScreenParams.zw, 1.0);
    float maxSteps = SearchParams.z;

    while (coord.z < maxSteps - 1.0 && coord.w > 0.9)
    {
        coord.xyz = SMAAMad(t, vec3(dir, 1.0), coord.xyz);
        e = textureLod(edgesTex, coord.xy, 0.0).rg;
        e = SMAADecodeDiagBilinearAccess(e);
        coord.w = dot(e, vec2(0.5, 0.5));
    }

    return coord.zw;
}

vec2 SMAAAreaDiag(sampler2D areaTex, vec2 dist, vec2 e, float offset)
{
    vec2 texcoord = SMAAMad(vec2(SMAA_AREATEX_MAX_DISTANCE_DIAG, SMAA_AREATEX_MAX_DISTANCE_DIAG), e, dist);
    texcoord = SMAAMad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.x += 0.5;
    texcoord.y += SMAA_AREATEX_SUBTEX_SIZE * offset;

    return textureLod(areaTex, texcoord, 0.0).rg;
}

vec2 SMAACalculateDiagWeights(sampler2D edgesTex,
                              sampler2D areaTex,
                              vec2 texcoord,
                              vec2 pixcoord,
                              vec2 e,
                              vec4 subsampleIndices)
{
    vec2 weights = vec2(0.0, 0.0);
    vec2 pixelSize = ScreenParams.zw;

    vec4 d;
    vec2 end;

    if (e.r > 0.0)
    {
        d.xz = SMAASearchDiag1(edgesTex, pixcoord, ivec2(-1, 1), end);
        d.x += float(end.y > 0.9);
    }
    else
    {
        d.xz = vec2(0.0, 0.0);
    }

    d.yw = SMAASearchDiag1(edgesTex, pixcoord, ivec2(1, -1), end);

    if (d.x + d.y > 2.0)
    {
        vec4 coords = SMAAMad(vec4(-d.x + 0.25, d.x, d.y, -d.y - 0.25),
                              pixelSize.xyxy,
                              texcoord.xyxy);

        vec4 c;
        c.xy = textureLod(edgesTex, coords.xy + vec2(-1.0, 0.0) * pixelSize, 0.0).rg;
        c.zw = textureLod(edgesTex, coords.zw + vec2(1.0, 0.0) * pixelSize, 0.0).rg;
        c.yxwz = SMAADecodeDiagBilinearAccess(c.xyzw);

        vec2 cc = SMAAMad(vec2(2.0, 2.0), c.xz, c.yw);
        cc = mix(cc, vec2(0.0, 0.0), greaterThanEqual(d.zw, vec2(0.9, 0.9)));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.z);
    }

    d.xz = SMAASearchDiag2(edgesTex, texcoord, vec2(-1.0, -1.0), end);

    ivec2 size = ivec2(ScreenParams.xy);
    ivec2 sidePixel = clamp(ivec2(pixcoord) + ivec2(1, 0), ivec2(0, 0), size - 1);
    if (texelFetch(edgesTex, sidePixel, 0).r > 0.0)
    {
        d.yw = SMAASearchDiag2(edgesTex, texcoord, vec2(1.0, 1.0), end);
        d.y += float(end.y > 0.9);
    }
    else
    {
        d.yw = vec2(0.0, 0.0);
    }

    if (d.x + d.y > 2.0)
    {
        vec4 coords = SMAAMad(vec4(-d.x, -d.x, d.y, d.y), pixelSize.xyxy, texcoord.xyxy);

        vec4 c;
        c.x  = textureLod(edgesTex, coords.xy + vec2(-1.0, 0.0) * pixelSize, 0.0).g;
        c.y  = textureLod(edgesTex, coords.xy + vec2(0.0, -1.0) * pixelSize, 0.0).r;
        c.zw = textureLod(edgesTex, coords.zw + vec2(1.0, 0.0) * pixelSize, 0.0).gr;

        vec2 cc = SMAAMad(vec2(2.0, 2.0), c.xz, c.yw);
        cc = mix(cc, vec2(0.0, 0.0), greaterThanEqual(d.zw, vec2(0.9, 0.9)));

        weights += SMAAAreaDiag(areaTex, d.xy, cc, subsampleIndices.w).gr;
    }

    return weights;
}

float SMAASearchLength(sampler2D searchTex, vec2 e, float offset)
{
    vec2 scale = SMAA_SEARCHTEX_SIZE * vec2(0.5, -1.0);
    vec2 bias = SMAA_SEARCHTEX_SIZE * vec2(offset, 1.0);
    scale += vec2(-1.0, 1.0);
    bias += vec2(0.5, -0.5);
    scale /= SMAA_SEARCHTEX_PACKED_SIZE;
    bias /= SMAA_SEARCHTEX_PACKED_SIZE;
    return textureLod(searchTex, SMAAMad(scale, e, bias), 0.0).r;
}

float SMAASearchXLeft(sampler2D edgesTex, sampler2D searchTex, vec2 texcoord, float end)
{
    vec2 e = vec2(0.0, 1.0);

    while (texcoord.x > end && e.g > 0.8281 && e.r == 0.0)
    {
        e = textureLod(edgesTex, texcoord, 0.0).rg;
        texcoord = SMAAMad(-vec2(2.0, 0.0), ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.0), 3.25);
    return SMAAMad(ScreenParams.z, offset, texcoord.x);
}

float SMAASearchXRight(sampler2D edgesTex, sampler2D searchTex, vec2 texcoord, float end)
{
    vec2 e = vec2(0.0, 1.0);

    while (texcoord.x < end && e.g > 0.8281 && e.r == 0.0)
    {
        e = textureLod(edgesTex, texcoord, 0.0).rg;
        texcoord = SMAAMad(vec2(2.0, 0.0), ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e, 0.5), 3.25);
    return SMAAMad(-ScreenParams.z, offset, texcoord.x);
}

float SMAASearchYUp(sampler2D edgesTex, sampler2D searchTex, vec2 texcoord, float end)
{
    vec2 e = vec2(1.0, 0.0);

    while (texcoord.y > end && e.r > 0.8281 && e.g == 0.0)
    {
        e = textureLod(edgesTex, texcoord, 0.0).rg;
        texcoord = SMAAMad(-vec2(0.0, 2.0), ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.0), 3.25);
    return SMAAMad(ScreenParams.w, offset, texcoord.y);
}

float SMAASearchYDown(sampler2D edgesTex, sampler2D searchTex, vec2 texcoord, float end)
{
    vec2 e = vec2(1.0, 0.0);

    while (texcoord.y < end && e.r > 0.8281 && e.g == 0.0)
    {
        e = textureLod(edgesTex, texcoord, 0.0).rg;
        texcoord = SMAAMad(vec2(0.0, 2.0), ScreenParams.zw, texcoord);
    }

    float offset = SMAAMad(-(255.0 / 127.0), SMAASearchLength(searchTex, e.gr, 0.5), 3.25);
    return SMAAMad(-ScreenParams.w, offset, texcoord.y);
}

vec2 SMAAArea(sampler2D areaTex, vec2 dist, float e1, float e2, float offset)
{
    // Rounding prevents precision errors of bilinear filtering.
    vec2 texcoord = SMAAMad(vec2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE),
                            roundEven(4.0 * vec2(e1, e2)),
                            dist);

    texcoord = SMAAMad(SMAA_AREATEX_PIXEL_SIZE, texcoord, 0.5 * SMAA_AREATEX_PIXEL_SIZE);
    texcoord.y = SMAAMad(SMAA_AREATEX_SUBTEX_SIZE, offset, texcoord.y);

    return textureLod(areaTex, texcoord, 0.0).rg;
}

/*=============================================================================
    Corner patterns
=============================================================================*/

void SMAADetectHorizontalCornerPattern(sampler2D edgesTex,
                                       inout vec2 weights,
                                       vec4 texcoord,
                                       vec2 d)
{
    vec2 leftRight = step(d.xy, d.yx);
    vec2 rounding = (1.0 - SMAACornerRoundingNorm()) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    vec2 factor = vec2(1.0, 1.0);
    vec2 pixelSize = ScreenParams.zw;

    factor.x -= rounding.x * textureLod(edgesTex, texcoord.xy + vec2(0.0, 1.0) * pixelSize, 0.0).r;
    factor.x -= rounding.y * textureLod(edgesTex, texcoord.zw + vec2(1.0, 1.0) * pixelSize, 0.0).r;
    factor.y -= rounding.x * textureLod(edgesTex, texcoord.xy + vec2(0.0, -2.0) * pixelSize, 0.0).r;
    factor.y -= rounding.y * textureLod(edgesTex, texcoord.zw + vec2(1.0, -2.0) * pixelSize, 0.0).r;

    weights *= SMAASaturate(factor);
}

void SMAADetectVerticalCornerPattern(sampler2D edgesTex,
                                     inout vec2 weights,
                                     vec4 texcoord,
                                     vec2 d)
{
    vec2 leftRight = step(d.xy, d.yx);
    vec2 rounding = (1.0 - SMAACornerRoundingNorm()) * leftRight;
    rounding /= leftRight.x + leftRight.y;

    if (rounding.x <= 0.0 && rounding.y <= 0.0)
    {
        return;
    }

    vec2 factor = vec2(1.0, 1.0);
    vec2 pixelSize = ScreenParams.zw;

    factor.x -= rounding.x * textureLod(edgesTex, texcoord.xy + vec2(1.0, 0.0) * pixelSize, 0.0).g;
    factor.x -= rounding.y * textureLod(edgesTex, texcoord.zw + vec2(1.0, 1.0) * pixelSize, 0.0).g;
    factor.y -= rounding.x * textureLod(edgesTex, texcoord.xy + vec2(-2.0, 0.0) * pixelSize, 0.0).g;
    factor.y -= rounding.y * textureLod(edgesTex, texcoord.zw + vec2(-2.0, 1.0) * pixelSize, 0.0).g;

    weights *= SMAASaturate(factor);
}

/*=============================================================================
    Blend weight calculation
=============================================================================*/

vec4 SMAABlendingWeightCalculationPS(vec2 texcoord,
                                     vec2 pixcoord,
                                     vec4 offset[3],
                                     vec2 e,
                                     sampler2D edgesTex,
                                     sampler2D areaTex,
                                     sampler2D searchTex,
                                     vec4 subsampleIndices)
{
    vec4 weights = vec4(0.0, 0.0, 0.0, 0.0);
    vec2 pixelSize = ScreenParams.zw;

    if (e.g > 0.0)
    {
        // Edge at north. Diagonals have both north and west edges, so searching
        // one boundary is enough.
        weights.rg = SMAACalculateDiagWeights(edgesTex, areaTex, texcoord, pixcoord, e, subsampleIndices);

        // Diagonals take priority; if a diagonal was found, skip the
        // horizontal/vertical processing.
        if (weights.r == -weights.g)
        {
            vec2 d;

            vec3 coords;
            coords.x = SMAASearchXLeft(edgesTex, searchTex, offset[0].xy, offset[2].x);
            coords.y = offset[1].y;
            d.x = coords.x;

            float e1 = textureLod(edgesTex, coords.xy, 0.0).r;

            coords.z = SMAASearchXRight(edgesTex, searchTex, offset[0].zw, offset[2].y);
            d.y = coords.z;

            d = abs(roundEven(SMAAMad(ScreenParams.xx, d, -pixcoord.xx)));

            vec2 sqrtD = sqrt(d);

            float e2 = textureLod(edgesTex, coords.zy + vec2(1.0, 0.0) * pixelSize, 0.0).r;

            weights.rg = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.y);

            coords.y = texcoord.y;
            vec2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(edgesTex, horizontalWeights, coords.xyzy, d);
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
        vec2 d;

        vec3 coords;
        coords.y = SMAASearchYUp(edgesTex, searchTex, offset[1].xy, offset[2].z);
        coords.x = offset[0].x;
        d.x = coords.y;

        float e1 = textureLod(edgesTex, coords.xy, 0.0).g;

        coords.z = SMAASearchYDown(edgesTex, searchTex, offset[1].zw, offset[2].w);
        d.y = coords.z;

        d = abs(roundEven(SMAAMad(ScreenParams.yy, d, -pixcoord.yy)));

        vec2 sqrtD = sqrt(d);

        float e2 = textureLod(edgesTex, coords.xz + vec2(0.0, 1.0) * pixelSize, 0.0).g;

        weights.ba = SMAAArea(areaTex, sqrtD, e1, e2, subsampleIndices.x);

        coords.x = texcoord.x;
        vec2 verticalWeights = weights.ba;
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
vec4 SMAANeighborhoodBlendingPS(vec2 texcoord,
                                ivec2 pixel,
                                sampler2D colorTex,
                                sampler2D blendTex)
{
    ivec2 lastPixel = ivec2(ScreenParams.xy) - 1;
    vec4 a;

    a.x = texelFetch(blendTex, min(pixel + ivec2(1, 0), lastPixel), 0).a; // right
    a.y = texelFetch(blendTex, min(pixel + ivec2(0, 1), lastPixel), 0).g; // +Y
    a.wz = texelFetch(blendTex, pixel, 0).xz;                            // bottom / left

    if (dot(a, vec4(1.0, 1.0, 1.0, 1.0)) < 1e-5)
    {
        return texelFetch(colorTex, pixel, 0);
    }

    bool h = max(a.x, a.z) > max(a.y, a.w);

    // The raw weights are also the pixel offsets, while the normalized
    // weights multiply the two resolved samples. This is the reference
    // two-sample blend, not a single bilinear lerp.
    vec4 blendingOffset = h ? vec4(a.x, 0.0, a.z, 0.0) : vec4(0.0, a.y, 0.0, a.w);
    vec2 blendingWeight = h ? a.xz : a.yw;
    blendingWeight /= dot(blendingWeight, vec2(1.0, 1.0));

    vec4 blendingCoord = SMAAMad(blendingOffset,
                                 vec4(ScreenParams.z, ScreenParams.w, -ScreenParams.z, -ScreenParams.w),
                                 texcoord.xyxy);

    vec4 color = blendingWeight.x * textureLod(colorTex, blendingCoord.xy, 0.0);

    // Most blended pixels have a weight on one side only.
    if (blendingWeight.y > 0.0)
    {
        color += blendingWeight.y * textureLod(colorTex, blendingCoord.zw, 0.0);
    }

    return color;
}

/*=============================================================================
    Vertex and fragment passes
=============================================================================*/

#ifdef SMAA_FULLSCREEN_VS

#ifdef VULKAN
#define SMAA_VERTEX_ID gl_VertexIndex
#else
#define SMAA_VERTEX_ID gl_VertexID
#endif

void main()
{
    vec2 uv = vec2((SMAA_VERTEX_ID << 1) & 2, SMAA_VERTEX_ID & 2);
    gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}

#endif // SMAA_FULLSCREEN_VS

#ifdef SMAA_RESOLVE_PS

layout(location = 0) out vec4 SMAAOutColor;

#if SMAA_OUTPUT_SRGB
float SMAALinearToSRGB(float c)
{
    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}
#endif

void main()
{
    vec2 texcoord = gl_FragCoord.xy * ScreenParams.zw;
    ivec2 pixel = ivec2(gl_FragCoord.xy);

    if (SMAA_DEBUG_OPTION == 1)
    {
        SMAAOutColor = vec4(textureLod(EdgesTex, texcoord, 0.0).rg, 0.0, 1.0);
        return;
    }

    if (SMAA_DEBUG_OPTION == 2)
    {
        SMAAOutColor = texelFetch(BlendTex, pixel, 0);
        return;
    }

    vec4 result = SMAANeighborhoodBlendingPS(texcoord, pixel, ColorTexLinear, BlendTex);
#if SMAA_OUTPUT_SRGB
    vec3 linearColor = SMAASaturate(result.rgb);
    result.rgb = vec3(SMAALinearToSRGB(linearColor.r),
                      SMAALinearToSRGB(linearColor.g),
                      SMAALinearToSRGB(linearColor.b));
#endif
    SMAAOutColor = result;
}

#endif // SMAA_RESOLVE_PS

/*=============================================================================
    Compute passes
=============================================================================*/

#if defined(SMAA_EDGE_DETECTION_CS) || defined(SMAA_EDGE_DETECTION_LOW_CONTRAST_CS)

// Each group owns a 32x16 pixel tile: 16x8 threads with a 2x2 quad each.
layout(local_size_x = 16, local_size_y = 8) in;

shared uint g_EdgeMask[SMAA_EDGE_MASK_WORDS];

void SMAAGroupBarrier()
{
    memoryBarrierShared();
    barrier();
}

// Writes one pixel's edges and adds them to the tile mask. tilePos is the
// pixel position inside the tile.
void SMAAStoreEdges(ivec2 p, ivec2 tilePos, vec2 edges)
{
    if (edges.x + edges.y > 0.0)
    {
        imageStore(EdgesTexRW, p, vec4(edges, 0.0, 0.0));

        uint id = uint(tilePos.y) * SMAA_TILE_SIZE_X + uint(tilePos.x);
        uint code = uint(edges.x > 0.5) | (uint(edges.y > 0.5) << 1u);
        atomicOr(g_EdgeMask[id / 16u], code << ((id % 16u) * 2u));
    }
}

// Quad position of a thread inside the edge group, in Z-order. Threads that run
// together then cover a compact block instead of a wide strip, which keeps
// their color loads close together in the texture cache.
ivec2 SMAAQuadPosition(uint threadID)
{
    return ivec2((threadID & 1u) | ((threadID >> 1u) & 2u) | ((threadID >> 2u) & 4u) | ((threadID >> 3u) & 8u),
                 ((threadID >> 1u) & 1u) | ((threadID >> 2u) & 2u) | ((threadID >> 3u) & 4u));
}

// The tile edge mask is one 32-bit word per 16 pixels. Word w, bit pair
// (2*b, 2*b+1) holds the X/Y edge bits for pixel (w*16 + b) in tile-linear
// order. The mask is fully rewritten every frame and needs no clear.
void main()
{
    uint threadID = gl_LocalInvocationIndex;
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        g_EdgeMask[threadID] = 0u;
    }
    SMAAGroupBarrier();

    ivec2 size = ivec2(ScreenParams.xy);
    ivec2 quad = SMAAQuadPosition(threadID) * 2;
    ivec2 origin = ivec2(gl_WorkGroupID.xy) * ivec2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) + quad;

#ifdef SMAA_EDGE_DETECTION_LOW_CONTRAST_CS
    // Sharing the 3x3 neighborhoods of a quad takes 16 loads instead of 36.
    vec3 block[16];
    for (int i = 0; i < 16; ++i)
    {
        ivec2 tap = origin + ivec2(i % 4, i / 4) - 1;
        block[i] = texelFetch(ColorTexGamma, clamp(tap, ivec2(0), size - 1), 0).rgb;
    }
#else
    // Sharing the left and top taps of a quad takes 8 loads instead of 12. The
    // first entry of the block is unused.
    vec3 block[9];
    block[0] = vec3(0.0);
    for (int i = 1; i < 9; ++i)
    {
        ivec2 tap = origin + ivec2(i % 3, i / 3) - 1;
        block[i] = texelFetch(ColorTexGamma, clamp(tap, ivec2(0), size - 1), 0).rgb;
    }
#endif

    for (int k = 0; k < 4; ++k)
    {
        ivec2 q = ivec2(k & 1, k >> 1);
        ivec2 p = origin + q;

        if (p.x < size.x && p.y < size.y)
        {
#ifdef SMAA_EDGE_DETECTION_LOW_CONTRAST_CS
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionLowContrastCore(p, q, block, ColorTexGamma));
#else
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionQuad(p, q, block, ColorTexGamma));
#endif
        }
    }

    SMAAGroupBarrier();

    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        ivec2 maskCoord = ivec2(gl_WorkGroupID.x * SMAA_EDGE_MASK_WORDS + threadID, gl_WorkGroupID.y);
        imageStore(EdgeMaskTexRW, maskCoord, ivec4(int(g_EdgeMask[threadID])));
    }
}

#endif // edge detection

#ifdef SMAA_BLEND_WEIGHTS_CS

layout(local_size_x = SMAA_BLEND_THREADS) in;

// Tile-linear pixel id in bits 0-15, 2-bit edge code in bits 16-17.
shared uint g_ActivePixels[SMAA_ACTIVE_SLOTS];
// Pixels with a north edge in bits 0-15, west-only pixels in bits 16-31.
shared uint g_ActiveCounts;

void SMAAGroupBarrier()
{
    memoryBarrierShared();
    barrier();
}

// Compacts the edge pixels of one 32x16 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only.
void main()
{
    uint threadID = gl_LocalInvocationIndex;
    if (threadID == 0u)
    {
        g_ActiveCounts = 0u;
    }

    // One mask word (16 pixels) per thread for the first 32 threads.
    uint mask = 0u;
    if (threadID < SMAA_EDGE_MASK_WORDS)
    {
        ivec2 maskCoord = ivec2(gl_WorkGroupID.x * SMAA_EDGE_MASK_WORDS + threadID, gl_WorkGroupID.y);
        mask = uint(texelFetch(EdgeMaskTex, maskCoord, 0).r);
    }
    SMAAGroupBarrier();

    if (mask != 0u)
    {
        // North-edge pixels fill the list from the front and west-only pixels
        // from the back, which keeps threads that run together on the same
        // branch. The two never overlap because a pixel is in only one of them.
        uint north = (mask >> 1u) & 0x55555555u;
        uint west = mask & 0x55555555u & ~north;

        uint base = atomicAdd(g_ActiveCounts, uint(bitCount(north)) | (uint(bitCount(west)) << 16u));

        uint slot = base & 0xFFFFu;
        while (north != 0u)
        {
            uint bit = uint(findLSB(north));
            north &= north - 1u;
            g_ActivePixels[slot] = (threadID * 16u + (bit >> 1u)) | (((mask >> bit) & 3u) << 16u);
            ++slot;
        }

        slot = SMAA_ACTIVE_SLOTS - 1u - (base >> 16u);
        while (west != 0u)
        {
            uint bit = uint(findLSB(west));
            west &= west - 1u;
            g_ActivePixels[slot] = (threadID * 16u + (bit >> 1u)) | (1u << 16u);
            --slot;
        }
    }
    SMAAGroupBarrier();

    // Every thread drains the list with a stride equal to the thread count.
    uint northCount = g_ActiveCounts & 0xFFFFu;
    uint activeCount = northCount + (g_ActiveCounts >> 16u);

    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint slot = index < northCount ? index : SMAA_ACTIVE_SLOTS - 1u - (index - northCount);
        uint entry = g_ActivePixels[slot];
        uint id = entry & 0xFFFFu;
        uvec2 pos = gl_WorkGroupID.xy * uvec2(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y) +
                    uvec2(id % SMAA_TILE_SIZE_X, id / SMAA_TILE_SIZE_X);

        vec2 e = vec2(float((entry >> 16u) & 1u), float((entry >> 17u) & 1u));
        vec2 pixcoord = vec2(pos) + 0.5;
        vec2 texcoord = pixcoord * ScreenParams.zw;
        vec4 offset[3];
        SMAABlendingWeightCalculationOffsets(texcoord, offset);

        vec4 weights = SMAABlendingWeightCalculationPS(texcoord,
                                                       pixcoord,
                                                       offset,
                                                       e,
                                                       EdgesTex,
                                                       AreaLUT,
                                                       SearchLUT,
                                                       vec4(0.0));
        imageStore(BlendTexRW, ivec2(pos), weights);
    }
}

#endif // SMAA_BLEND_WEIGHTS_CS
