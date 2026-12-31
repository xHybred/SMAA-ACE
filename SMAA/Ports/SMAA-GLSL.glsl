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
        EdgeMaskTex       7              texture unit 7
        EdgesTexRW        8              image unit 0, rg8
        BlendTexRW        9              image unit 1, rgba8
        EdgeMaskTexRW     10             image unit 2, r32i

    The Vulkan numbers match SMAA.hlsl, which has separate samplers at 11-13
    that this file does not need. Binding 6 is unused.

    Textures:

        ColorTexGamma   Source color, viewed as RGBA8 without sRGB decoding
        ColorTexLinear  The same color, viewed as sRGB
        EdgesTex        RG8, screen size
        BlendTex        RGBA8, screen size
        EdgeMaskTex     R32I, groupsX * 32 by groupsY, nearest filter
        AreaLUT         AreaTex.rg8, 160x560, RG8

        Use linear filtering, clamp to edge and no mipmaps for everything
        else. The LUT file is stored first row first; upload it as it
        is, with an unpack alignment of 1.

    Every frame:

        1. Clear EdgesTex and BlendTex to zero. On Vulkan, do it with a render
           pass load op: vkCmdClearColorImage can be slow on RG8.
        2. Dispatch the edge pass with
           groupsX = (width + 31) / 32, groupsY = (height + 15) / 16.
        3. Make its writes visible to texture reads (in OpenGL,
           glMemoryBarrier(GL_TEXTURE_FETCH_BARRIER_BIT)).
        4. Dispatch the blend pass with
           groupsX = (width + 31) / 32, groupsY = (height + 31) / 32,
           then repeat the barrier.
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
// q is the pixel inside the quad, p its screen position. delta holds the pixel's
// left and top differences, at least one of which reached the threshold.
vec2 SMAAColorEdgeDetectionQuad(ivec2 p, ivec2 q, vec3 block[9], vec2 delta, float threshold, sampler2D colorTex)
{
    int center = (q.y + 1) * 3 + q.x + 1;
    vec3 c = block[center];
    vec2 edges = step(vec2(threshold, threshold), delta);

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

// One search tap. x is the crossing edge, y the edge along the line, for both
// orientations. The tap sits between four texels, so it covers two pixels of the
// line and the row (or column) next to it.
vec2 SMAASearchTap(sampler2D edgesTex, float along, float across, bool vertical)
{
    if (vertical)
    {
        return textureLod(edgesTex, vec2(across, along), 0.0).gr;
    }

    return textureLod(edgesTex, vec2(along, across), 0.0).rg;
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
vec2 SMAASearchLine(sampler2D edgesTex,
                    vec2 start,
                    vec2 end,
                    vec2 across,
                    float pixcoord,
                    float size,
                    float pixelSize,
                    bool vertical,
                    out vec2 crossings)
{
    vec2 tapA = vec2(0.0, 1.0);
    vec2 tapB = vec2(0.0, 1.0);
    vec2 pos = start;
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
    vec2 count = vec2(0.0, 0.0);
    crossings = vec2(0.0, 0.0);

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

    vec2 ends = vec2(SMAAMad(pixelSize, 3.25 - count.x, pos.x),
                     SMAAMad(-pixelSize, 3.25 - count.y, pos.y));

    // The search ran out of steps, so the crossing is one pixel past the last tap.
    if (count.y == 2.0)
    {
        crossings.y = roundEven(4.0 * SMAASearchTap(edgesTex, ends.y + pixelSize, across.y, vertical).x);
    }

    return abs(roundEven(SMAAMad(vec2(size, size), ends, -vec2(pixcoord, pixcoord))));
}

vec2 SMAAArea(sampler2D areaTex, vec2 dist, vec2 crossings, float offset)
{
    vec2 texcoord = SMAAMad(vec2(SMAA_AREATEX_MAX_DISTANCE, SMAA_AREATEX_MAX_DISTANCE), crossings, sqrt(dist));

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
            vec2 crossings;
            vec2 d = SMAASearchLine(edgesTex, offset[0].xz, offset[2].xy, vec2(offset[0].y, offset[1].y),
                                    pixcoord.x, ScreenParams.x, pixelSize.x, false, crossings);

            weights.rg = SMAAArea(areaTex, d, crossings, subsampleIndices.y);

            vec2 ends = (pixcoord.xx + vec2(-d.x, d.y)) * pixelSize.x;
            vec2 horizontalWeights = weights.rg;
            SMAADetectHorizontalCornerPattern(edgesTex, horizontalWeights, vec4(ends.x, texcoord.y, ends.y, texcoord.y), d);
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
        vec2 crossings;
        vec2 d = SMAASearchLine(edgesTex, offset[1].yw, offset[2].zw, vec2(offset[1].x, offset[0].x),
                                pixcoord.y, ScreenParams.y, pixelSize.y, true, crossings);

        weights.ba = SMAAArea(areaTex, d, crossings, subsampleIndices.x);

        vec2 ends = (pixcoord.yy + vec2(-d.x, d.y)) * pixelSize.y;
        vec2 verticalWeights = weights.ba;
        SMAADetectVerticalCornerPattern(edgesTex, verticalWeights, vec4(texcoord.x, ends.x, texcoord.x, ends.y), d);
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

#ifdef SMAA_EDGE_DETECTION_LOW_CONTRAST_CS
        if (p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionLowContrastCore(p, q, block, ColorTexGamma));
        }
#else
        int center = (q.y + 1) * 3 + q.x + 1;
        vec3 c = block[center];
        vec2 delta = vec2(SMAAMetric(c, block[center - 1]), SMAAMetric(c, block[center - 3]));
        float threshold = SMAAAdaptiveThreshold(c);

        if (max(delta.x, delta.y) >= threshold && p.x < size.x && p.y < size.y)
        {
            SMAAStoreEdges(p, quad + q, SMAAColorEdgeDetectionQuad(p, q, block, delta, threshold, ColorTexGamma));
        }
#endif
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
// Pixels with both edges in bits 0-15, north-only pixels in bits 16-31.
shared uint g_NorthCounts;
shared uint g_WestCount;

void SMAAGroupBarrier()
{
    memoryBarrierShared();
    barrier();
}

// Appends the pixels whose bits are set in mask to the active list. word is the
// thread's index into the tile's mask words, edges the 2-bit edge code.
void SMAAAppendPixels(uint mask, uint word, uint edges, uint slot)
{
    while (mask != 0u)
    {
        uint bit = uint(findLSB(mask));
        mask &= mask - 1u;
        g_ActivePixels[slot] = (word * 16u + (bit >> 1u)) | (edges << 16u);
        ++slot;
    }
}

// Compacts the edge pixels of one 32x32 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only.
void main()
{
    uint threadID = gl_LocalInvocationIndex;
    if (threadID == 0u)
    {
        g_NorthCounts = 0u;
        g_WestCount = 0u;
    }

    // One mask word (16 pixels) per thread for the first 64 threads. The lower
    // edge tile can lie outside the screen.
    uint mask = 0u;
    uint maskRow = gl_WorkGroupID.y * 2u + threadID / SMAA_EDGE_MASK_WORDS;
    if (threadID < SMAA_BLEND_MASK_WORDS && maskRow * SMAA_TILE_SIZE_Y < uint(ScreenParams.y))
    {
        ivec2 maskCoord = ivec2(gl_WorkGroupID.x * SMAA_EDGE_MASK_WORDS + threadID % SMAA_EDGE_MASK_WORDS, maskRow);
        mask = uint(texelFetch(EdgeMaskTex, maskCoord, 0).r);
    }
    SMAAGroupBarrier();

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
        northBase = atomicAdd(g_NorthCounts, uint(bitCount(both)) | (uint(bitCount(north)) << 16u));
        westBase = atomicAdd(g_WestCount, uint(bitCount(west)));
    }
    SMAAGroupBarrier();

    uint bothCount = g_NorthCounts & 0xFFFFu;
    uint northEnd = bothCount + (g_NorthCounts >> 16u);
    uint activeCount = northEnd + g_WestCount;

    SMAAAppendPixels(both, threadID, 3u, northBase & 0xFFFFu);
    SMAAAppendPixels(north, threadID, 2u, bothCount + (northBase >> 16u));
    SMAAAppendPixels(west, threadID, 1u, northEnd + westBase);
    SMAAGroupBarrier();

    // Every thread drains the list with a stride equal to the thread count.
    for (uint index = threadID; index < activeCount; index += SMAA_BLEND_THREADS)
    {
        uint entry = g_ActivePixels[index];
        uint id = entry & 0xFFFFu;
        uvec2 pos = gl_WorkGroupID.xy * SMAA_BLEND_TILE_SIZE +
                    uvec2(id % SMAA_BLEND_TILE_SIZE, id / SMAA_BLEND_TILE_SIZE);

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
                                                       vec4(0.0));
        imageStore(BlendTexRW, ivec2(pos), weights);
    }
}

#endif // SMAA_BLEND_WEIGHTS_CS
