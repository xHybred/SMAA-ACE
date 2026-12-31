/*=============================================================================

    SMAA-ACE for WGSL (WebGPU) - SMAA 1x with Active Compaction of Edges

    The SMAA algorithm, area texture and search texture were created by
    Jorge Jimenez, Jose I. Echevarria, Tiago Sousa and Diego Gutierrez, and
    are distributed under the MIT license. See the LICENSE file at the root
    of the SMAA-ACE repository and include it when copying this file.

        Original SMAA project:  https://github.com/iryoku/smaa

    Core WebGPU only; no optional features are needed. Entry points:

        SMAAEdgeDetectionCS             compute
        SMAAEdgeDetectionLowContrastCS  compute, optional replacement
        SMAABlendWeightsCS              compute
        SMAAFullscreenVS                vertex
        SMAAResolvePS                   fragment

    Bindings (group 0). Each pipeline only needs the ones its entry point
    uses, which is what layout: 'auto' generates:

        0   params          uniform buffer, 80 bytes
        1   colorTexGamma   source color, rgba8unorm view
        2   colorTexLinear  the same color, rgba8unorm-srgb view
        3   edgesTex        rgba8unorm, screen size
        4   blendTex        rgba8unorm, screen size
        5   areaLUT         AreaTex.rg8, 160x560, rg8unorm
        7   edgeMaskTex     r32sint, groupsX * 32 by groupsY
        8   edgesTexRW      storage view of edgesTex
        9   blendTexRW      storage view of blendTex
        10  edgeMaskTexRW   storage view of edgeMaskTex
        11  linearSampler   linear filtering, clamp-to-edge

    Binding 6 is unused.

    The edges texture is rgba8unorm because core WebGPU has no rg8unorm
    storage textures. Create the color texture as rgba8unorm with
    viewFormats: ['rgba8unorm-srgb'] to get both views.

    Every frame:

        1. Clear the edges and blend textures to zero with an empty render
           pass (loadOp: 'clear').
        2. Dispatch SMAAEdgeDetectionCS with
           groupsX = ceil(width / 32), groupsY = ceil(height / 16).
        3. Dispatch SMAABlendWeightsCS with
           groupsX = ceil(width / 32), groupsY = ceil(height / 32).
        4. Draw three vertices with the resolve pass, no culling.

    Good starting values:

        screen  = (width, height, 1 / width, 1 / height)
        search  = (0.07, 32, 16, 25)
        options = (0, 0, 0, 0)

    Set the pipeline constant SMAA_OUTPUT_SRGB to true when the output format
    is not sRGB, so the resolve pass does the conversion itself.

=============================================================================*/

override SMAA_OUTPUT_SRGB: bool = false;

/*=============================================================================
    Parameters and resources
=============================================================================*/

struct SMAAParams {
    // xy = screen size in pixels, zw = 1 / screen size.
    screen: vec4<f32>,
    // x = edge threshold, y = max search steps, z = max diagonal steps,
    // w = corner rounding percentage (0..100).
    search: vec4<f32>,
    // x = edge detection mode (0 = max channel, 1 = luma weighted),
    // y = debug output (0 = none, 1 = edges, 2 = blend weights),
    // z = low-contrast edge feature flags (1 | 4 | 8),
    // w = 1 enables the luma-adaptive threshold.
    options: vec4<i32>,
    // x = threshold in dark areas, y = in bright areas, z = floor,
    // w = CMAA/SMAA LCA synergy. Low-contrast edge pass only.
    lowContrast: vec4<f32>,
    // x = dark threshold, y = bright threshold, z = dark-end luma,
    // w = bright-end luma.
    adaptive: vec4<f32>,
}

@group(0) @binding(0) var<uniform> params: SMAAParams;
@group(0) @binding(1) var colorTexGamma: texture_2d<f32>;
@group(0) @binding(2) var colorTexLinear: texture_2d<f32>;
@group(0) @binding(3) var edgesTex: texture_2d<f32>;
@group(0) @binding(4) var blendTex: texture_2d<f32>;
@group(0) @binding(5) var areaLUT: texture_2d<f32>;
@group(0) @binding(7) var edgeMaskTex: texture_2d<i32>;
@group(0) @binding(8) var edgesTexRW: texture_storage_2d<rgba8unorm, write>;
@group(0) @binding(9) var blendTexRW: texture_storage_2d<rgba8unorm, write>;
@group(0) @binding(10) var edgeMaskTexRW: texture_storage_2d<r32sint, write>;
@group(0) @binding(11) var linearSampler: sampler;

/*=============================================================================
    SMAA constants
=============================================================================*/

const SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD: i32 = 1;
const SMAA_LOW_CONTRAST_CMAA_LCA: i32 = 4;
const SMAA_LOW_CONTRAST_CMAA_SYNERGY: i32 = 8;

const SMAA_AREATEX_MAX_DISTANCE: f32 = 16.0;
const SMAA_AREATEX_MAX_DISTANCE_DIAG: f32 = 20.0;
const SMAA_AREATEX_PIXEL_SIZE = 1.0 / vec2<f32>(160.0, 560.0);
const SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR: f32 = 2.0;

// The edge pass works on 32x16 pixel tiles.
const SMAA_TILE_SIZE_X: u32 = 32u;
const SMAA_TILE_SIZE_Y: u32 = 16u;
const SMAA_EDGE_MASK_WORDS: u32 = 32u;
// The blend pass takes two edge tiles at once, one above the other. Most tiles
// are empty, so launching threads is a large part of the cost of a sparse frame.
const SMAA_BLEND_TILE_SIZE: u32 = 32u;
const SMAA_BLEND_MASK_WORDS: u32 = SMAA_EDGE_MASK_WORDS * 2u;
const SMAA_BLEND_THREADS: u32 = 128u;
// Upper bound on compacted entries: one slot per pixel of the blend tile.
const SMAA_ACTIVE_SLOTS: u32 = SMAA_BLEND_TILE_SIZE * SMAA_BLEND_TILE_SIZE;

/*=============================================================================
    Edge detection
=============================================================================*/

// The pixels around the current 2x2 quad, row by row, starting one pixel up and
// left of it: 3x3 (first entry unused) in the canonical pass, 4x4 in the
// low-contrast pass.
var<private> block: array<vec3<f32>, 16>;

fn SMAALoadColor(p: vec2<i32>) -> vec3<f32> {
    let last = vec2<i32>(params.screen.xy) - 1;
    return textureLoad(colorTexGamma, clamp(p, vec2<i32>(0), last), 0).rgb;
}

fn SMAAMetric(a: vec3<f32>, b: vec3<f32>) -> f32 {
    let t = abs(a - b);
    if (params.options.x == 1) {
        return dot(t, vec3<f32>(0.229, 0.587, 0.114) * 1.33);
    }
    return max(max(t.r, t.g), t.b);
}

// Local threshold for the canonical edge pass. The center sample is enough
// because the threshold changes slowly across a smooth luminance ramp.
fn SMAAAdaptiveThreshold(center: vec3<f32>) -> f32 {
    if (params.options.w == 0) {
        return params.search.x;
    }

    let luma = dot(center, vec3<f32>(0.2126, 0.7152, 0.0722));
    let range = max(params.adaptive.w - params.adaptive.z, 1e-4);
    var t = saturate((luma - params.adaptive.z) / range);
    t = t * t * (3.0 - 2.0 * t);
    return mix(params.adaptive.x, params.adaptive.y, t);
}

// Exact-center edge detection. q is the pixel inside the quad, p its screen
// position. delta holds the pixel's left and top differences, at least one of
// which reached the threshold.
fn SMAAColorEdgeDetectionQuad(p: vec2<i32>, q: vec2<i32>, delta: vec2<f32>, threshold: f32) -> vec2<f32> {
    let center = (q.y + 1) * 3 + q.x + 1;
    let c = block[center];
    let edges = step(vec2<f32>(threshold), delta);

    // One of each opposing pair is already in the block.
    var cLeftLeft: vec3<f32>;
    var cRight: vec3<f32>;
    var cTopTop: vec3<f32>;
    var cBottom: vec3<f32>;
    if (q.x == 0) {
        cLeftLeft = SMAALoadColor(p + vec2<i32>(-2, 0));
        cRight = block[center + 1];
    } else {
        cLeftLeft = block[center - 2];
        cRight = SMAALoadColor(p + vec2<i32>(1, 0));
    }
    if (q.y == 0) {
        cTopTop = SMAALoadColor(p + vec2<i32>(0, -2));
        cBottom = block[center + 3];
    } else {
        cTopTop = block[center - 6];
        cBottom = SMAALoadColor(p + vec2<i32>(0, 1));
    }

    let finalDelta = max(max(delta.x, delta.y),
                         max(max(SMAAMetric(c, cRight), SMAAMetric(c, cBottom)),
                             max(SMAAMetric(c, cLeftLeft), SMAAMetric(c, cTopTop))));

    return edges * step(vec2<f32>(finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * delta);
}

fn SMAALocalLuma(color: vec3<f32>) -> f32 {
    return saturate(max(color.r * 0.297, max(color.g, color.b * 0.101)));
}

// Low-contrast edge detection. Uses a full 3x3 neighborhood so it can apply a
// luma-adaptive threshold and CMAA-style local contrast suppression.
fn SMAAColorEdgeDetectionLowContrast(p: vec2<i32>, q: vec2<i32>) -> vec2<f32> {
    let center = (q.y + 1) * 4 + q.x + 1;
    let cC = block[center];
    let cW = block[center - 1];
    let cN = block[center - 4];
    let cE = block[center + 1];
    let cS = block[center + 4];

    let dLeft = SMAAMetric(cC, cW);
    let dTop = SMAAMetric(cC, cN);
    let dRight = SMAAMetric(cC, cE);
    let dBottom = SMAAMetric(cC, cS);
    var maxColor = max(max(max(cC, cW), max(cN, cE)), cS);

    // The diagonals are only used by CMAA.
    var cmaa = vec2<f32>(0.0);
    if ((params.options.z & SMAA_LOW_CONTRAST_CMAA_LCA) != 0) {
        let cNW = block[center - 5];
        let cNE = block[center - 3];
        let cSW = block[center + 3];
        let cSE = block[center + 5];
        maxColor = max(max(maxColor, max(cNW, cNE)), max(cSW, cSE));

        let dLeftN = SMAAMetric(cN, cNW);
        let dLeftNE = SMAAMetric(cNE, cN);
        let dTopW = SMAAMetric(cW, cNW);
        let dTopSW = SMAAMetric(cSW, cW);

        let cmaaFactor = mix(0.22, 0.15, SMAALocalLuma(maxColor));
        cmaa.x = max(max(dLeftN, dLeftNE), max(dLeft, dBottom)) * cmaaFactor;
        cmaa.y = max(max(dTopW, dTop), max(dTopSW, dRight)) * cmaaFactor;
    }

    var threshold = params.search.x;
    if ((params.options.z & SMAA_LOW_CONTRAST_ADAPTIVE_THRESHOLD) != 0) {
        threshold = max(mix(params.lowContrast.x, params.lowContrast.y, SMAALocalLuma(maxColor)),
                        params.lowContrast.z);
    }

    let delta = vec2<f32>(dLeft, dTop);
    let edges = step(vec2<f32>(threshold), delta - cmaa);
    if (edges.x + edges.y <= 0.0) {
        return vec2<f32>(0.0);
    }

    // Neighboring deltas, not center-to-far deltas, are used for the local
    // contrast adaptation in this path.
    var cWW: vec3<f32>;
    var cNN: vec3<f32>;
    if (q.x == 0) {
        cWW = SMAALoadColor(p + vec2<i32>(-2, 0));
    } else {
        cWW = block[center - 2];
    }
    if (q.y == 0) {
        cNN = SMAALoadColor(p + vec2<i32>(0, -2));
    } else {
        cNN = block[center - 8];
    }

    let finalDelta = max(max(max(dLeft, dTop), max(dRight, dBottom)),
                         max(SMAAMetric(cW, cWW), SMAAMetric(cN, cNN)));

    var lcaDeltas = delta;
    if ((params.options.z & SMAA_LOW_CONTRAST_CMAA_SYNERGY) != 0) {
        lcaDeltas += cmaa * params.lowContrast.w;
    }

    return edges * step(vec2<f32>(finalDelta), SMAA_LOCAL_CONTRAST_ADAPTATION_FACTOR * lcaDeltas);
}

/*=============================================================================
    Edge and area decoding
=============================================================================*/

fn SMAASampleEdges(texcoord: vec2<f32>) -> vec2<f32> {
    return textureSampleLevel(edgesTex, linearSampler, texcoord, 0.0).rg;
}

fn SMAADecodeDiagBilinearAccess(e: vec2<f32>) -> vec2<f32> {
    return round(vec2<f32>(e.r * abs(5.0 * e.r - 5.0 * 0.75), e.g));
}

struct SMAADiagSearch {
    // x = step count, y = last edge dot.
    dist: vec2<f32>,
    // Edges at the end of the search.
    end: vec2<f32>,
}

fn SMAASearchDiag1(pixcoord: vec2<f32>, dir: vec2<i32>) -> SMAADiagSearch {
    let lastPixel = vec2<i32>(params.screen.xy) - 1;
    let maxSteps = i32(params.search.z);
    var steps = -1;
    var last = 1.0;
    var p = vec2<i32>(pixcoord);
    var e = vec2<f32>(0.0);

    while (steps < maxSteps - 1 && last > 0.9) {
        p += dir;
        steps += 1;
        e = textureLoad(edgesTex, clamp(p, vec2<i32>(0), lastPixel), 0).rg;
        last = dot(e, vec2<f32>(0.5));
    }

    return SMAADiagSearch(vec2<f32>(f32(steps), last), e);
}

// The second diagonal search deliberately uses bilinear taps at quarter-pixel
// offsets to decode the crossing edges. Do not convert these to textureLoad.
fn SMAASearchDiag2(texcoord: vec2<f32>, dir: vec2<f32>) -> SMAADiagSearch {
    var coord = texcoord + vec2<f32>(0.25 * params.screen.z, 0.0);
    var steps = -1.0;
    var last = 1.0;
    var e = vec2<f32>(0.0);

    while (steps < params.search.z - 1.0 && last > 0.9) {
        coord += params.screen.zw * dir;
        steps += 1.0;
        e = SMAADecodeDiagBilinearAccess(SMAASampleEdges(coord));
        last = dot(e, vec2<f32>(0.5));
    }

    return SMAADiagSearch(vec2<f32>(steps, last), e);
}

fn SMAAAreaDiag(dist: vec2<f32>, e: vec2<f32>) -> vec2<f32> {
    var texcoord = SMAA_AREATEX_MAX_DISTANCE_DIAG * e + dist;
    texcoord = SMAA_AREATEX_PIXEL_SIZE * texcoord + 0.5 * SMAA_AREATEX_PIXEL_SIZE;
    texcoord.x += 0.5;
    return textureSampleLevel(areaLUT, linearSampler, texcoord, 0.0).rg;
}

fn SMAACalculateDiagWeights(texcoord: vec2<f32>, pixcoord: vec2<f32>, e: vec2<f32>) -> vec2<f32> {
    var weights = vec2<f32>(0.0);
    let pixelSize = params.screen.zw;

    // xy = distances, zw = last edge dots.
    var d = vec4<f32>(0.0);

    if (e.r > 0.0) {
        let s = SMAASearchDiag1(pixcoord, vec2<i32>(-1, 1));
        d.x = s.dist.x + select(0.0, 1.0, s.end.y > 0.9);
        d.z = s.dist.y;
    }
    let s1 = SMAASearchDiag1(pixcoord, vec2<i32>(1, -1));
    d.y = s1.dist.x;
    d.w = s1.dist.y;

    if (d.x + d.y > 2.0) {
        let coords = vec4<f32>(-d.x + 0.25, d.x, d.y, -d.y - 0.25) * pixelSize.xyxy + texcoord.xyxy;

        // Crossing edges at both ends.
        let c0 = SMAADecodeDiagBilinearAccess(SMAASampleEdges(coords.xy + vec2<f32>(-1.0, 0.0) * pixelSize));
        let c1 = SMAADecodeDiagBilinearAccess(SMAASampleEdges(coords.zw + vec2<f32>(1.0, 0.0) * pixelSize));

        var cc = 2.0 * vec2<f32>(c0.y, c1.y) + vec2<f32>(c0.x, c1.x);
        cc = select(cc, vec2<f32>(0.0), d.zw >= vec2<f32>(0.9));

        weights += SMAAAreaDiag(d.xy, cc);
    }

    let s2 = SMAASearchDiag2(texcoord, vec2<f32>(-1.0, -1.0));
    d = vec4<f32>(s2.dist.x, 0.0, s2.dist.y, 0.0);

    let lastPixel = vec2<i32>(params.screen.xy) - 1;
    let sidePixel = clamp(vec2<i32>(pixcoord) + vec2<i32>(1, 0), vec2<i32>(0), lastPixel);
    if (textureLoad(edgesTex, sidePixel, 0).r > 0.0) {
        let s = SMAASearchDiag2(texcoord, vec2<f32>(1.0, 1.0));
        d.y = s.dist.x + select(0.0, 1.0, s.end.y > 0.9);
        d.w = s.dist.y;
    }

    if (d.x + d.y > 2.0) {
        let coords = vec4<f32>(-d.x, -d.x, d.y, d.y) * pixelSize.xyxy + texcoord.xyxy;

        // Crossing edges at both ends.
        let c0 = vec2<f32>(SMAASampleEdges(coords.xy + vec2<f32>(-1.0, 0.0) * pixelSize).g,
                           SMAASampleEdges(coords.xy + vec2<f32>(0.0, -1.0) * pixelSize).r);
        let c1 = SMAASampleEdges(coords.zw + vec2<f32>(1.0, 0.0) * pixelSize).gr;

        var cc = 2.0 * vec2<f32>(c0.x, c1.x) + vec2<f32>(c0.y, c1.y);
        cc = select(cc, vec2<f32>(0.0), d.zw >= vec2<f32>(0.9));

        weights += SMAAAreaDiag(d.xy, cc).gr;
    }

    return weights;
}

// One search tap. x is the crossing edge, y the edge along the line, for both
// orientations. The tap sits between four texels, so it covers two pixels of the
// line and the row (or column) next to it.
fn SMAASearchTap(along: f32, across: f32, vertical: bool) -> vec2<f32> {
    if (vertical) {
        return SMAASampleEdges(vec2<f32>(across, along)).gr;
    }
    return SMAASampleEdges(vec2<f32>(along, across));
}

// Recovers the four texels behind a filtered search tap. Their weights are 21, 7,
// 3 and 1 out of 32, so every combination gives a different sum. Bits: 0 = near
// pixel, 1 = far pixel, 2 and 3 = the same two pixels in the neighboring line.
fn SMAADecodeTap(value: f32) -> u32 {
    var rest = i32(value * 32.0 + 0.5);
    var bits = 0u;

    if (rest >= 21) { bits |= 1u; rest -= 21; }
    if (rest >= 7) { bits |= 2u; rest -= 7; }
    if (rest >= 3) { bits |= 4u; rest -= 3; }
    if (rest >= 1) { bits |= 8u; }

    return bits;
}

// Crossing code of the near (shift 0) or far (shift 1) pixel: 0, 1, 3 or 4, which
// is the row or column of the area texture.
fn SMAACrossingCode(crossing: u32, shift: u32) -> f32 {
    return f32(3u * ((crossing >> shift) & 1u) + ((crossing >> (shift + 2u)) & 1u));
}

struct SMAALine {
    // Distance to each end in pixels.
    dist: vec2<f32>,
    // Crossing code at each end.
    crossings: vec2<f32>,
}

// Follows a line in both directions at once. Running the two searches in one loop
// costs as much as the longer one instead of the sum. The last tap already holds
// the crossing edges, so the ends need no search texture and no extra fetch.
//
// start, end: first and last tap positions along the line, x = left or up, y =
// right or down. across: tap positions on the other axis (x = search, y = crossing).
fn SMAASearchLine(start: vec2<f32>,
                  end: vec2<f32>,
                  across: vec2<f32>,
                  pixcoord: f32,
                  size: f32,
                  pixelSize: f32,
                  vertical: bool) -> SMAALine {
    var tapA = vec2<f32>(0.0, 1.0);
    var tapB = vec2<f32>(0.0, 1.0);
    var pos = start;
    var goA = pos.x > end.x;
    var goB = pos.y < end.y;

    while (goA || goB) {
        if (goA) {
            tapA = SMAASearchTap(pos.x, across.x, vertical);
            pos.x -= 2.0 * pixelSize;
        }
        if (goB) {
            tapB = SMAASearchTap(pos.y, across.x, vertical);
            pos.y += 2.0 * pixelSize;
        }

        // Both pixels must have the edge (0.875) and nothing may cross it.
        goA = goA && pos.x > end.x && tapA.y > 0.8281 && tapA.x == 0.0;
        goB = goB && pos.y < end.y && tapB.y > 0.8281 && tapB.x == 0.0;
    }

    let crossA = SMAADecodeTap(tapA.x);
    let lineA = SMAADecodeTap(tapA.y);
    let crossB = SMAADecodeTap(tapB.x);
    let lineB = SMAADecodeTap(tapB.y);

    // Pixels of the last tap that still belong to the line. A crossing edge lies
    // on the left or top side of its pixel, so the two directions differ.
    var count = vec2<f32>(0.0);
    var crossings = vec2<f32>(0.0);

    if ((lineA & 1u) != 0u) {
        if ((crossA & 5u) != 0u) {
            count.x = 1.0;
            crossings.x = SMAACrossingCode(crossA, 0u);
        } else if ((lineA & 2u) != 0u) {
            count.x = 2.0;
            crossings.x = SMAACrossingCode(crossA, 1u);
        } else {
            count.x = 1.0;
        }
    }

    if ((lineB & 1u) == 0u || (crossB & 5u) != 0u) {
        crossings.y = SMAACrossingCode(crossB, 0u);
    } else if ((lineB & 2u) == 0u || (crossB & 10u) != 0u) {
        count.y = 1.0;
        crossings.y = SMAACrossingCode(crossB, 1u);
    } else {
        count.y = 2.0;
    }

    let ends = vec2<f32>(pixelSize * (3.25 - count.x) + pos.x,
                         -pixelSize * (3.25 - count.y) + pos.y);

    // The search ran out of steps, so the crossing is one pixel past the last tap.
    if (count.y == 2.0) {
        crossings.y = round(4.0 * SMAASearchTap(ends.y + pixelSize, across.y, vertical).x);
    }

    return SMAALine(abs(round(size * ends - pixcoord)), crossings);
}

fn SMAAArea(dist: vec2<f32>, crossings: vec2<f32>) -> vec2<f32> {
    let texcoord = SMAA_AREATEX_MAX_DISTANCE * crossings + sqrt(dist);
    return textureSampleLevel(areaLUT,
                              linearSampler,
                              SMAA_AREATEX_PIXEL_SIZE * texcoord + 0.5 * SMAA_AREATEX_PIXEL_SIZE,
                              0.0).rg;
}

/*=============================================================================
    Corner patterns
=============================================================================*/

fn SMAACornerRounding(d: vec2<f32>) -> vec2<f32> {
    let leftRight = step(d.xy, d.yx);
    return (1.0 - params.search.w / 100.0) * leftRight / (leftRight.x + leftRight.y);
}

// Both functions return the factor to multiply the weights by.
fn SMAAHorizontalCornerFactor(texcoord: vec4<f32>, d: vec2<f32>) -> vec2<f32> {
    let rounding = SMAACornerRounding(d);
    if (rounding.x <= 0.0 && rounding.y <= 0.0) {
        return vec2<f32>(1.0);
    }

    let pixelSize = params.screen.zw;
    var factor = vec2<f32>(1.0);
    factor.x -= rounding.x * SMAASampleEdges(texcoord.xy + vec2<f32>(0.0, 1.0) * pixelSize).r;
    factor.x -= rounding.y * SMAASampleEdges(texcoord.zw + vec2<f32>(1.0, 1.0) * pixelSize).r;
    factor.y -= rounding.x * SMAASampleEdges(texcoord.xy + vec2<f32>(0.0, -2.0) * pixelSize).r;
    factor.y -= rounding.y * SMAASampleEdges(texcoord.zw + vec2<f32>(1.0, -2.0) * pixelSize).r;
    return saturate(factor);
}

fn SMAAVerticalCornerFactor(texcoord: vec4<f32>, d: vec2<f32>) -> vec2<f32> {
    let rounding = SMAACornerRounding(d);
    if (rounding.x <= 0.0 && rounding.y <= 0.0) {
        return vec2<f32>(1.0);
    }

    let pixelSize = params.screen.zw;
    var factor = vec2<f32>(1.0);
    factor.x -= rounding.x * SMAASampleEdges(texcoord.xy + vec2<f32>(1.0, 0.0) * pixelSize).g;
    factor.x -= rounding.y * SMAASampleEdges(texcoord.zw + vec2<f32>(1.0, 1.0) * pixelSize).g;
    factor.y -= rounding.x * SMAASampleEdges(texcoord.xy + vec2<f32>(-2.0, 0.0) * pixelSize).g;
    factor.y -= rounding.y * SMAASampleEdges(texcoord.zw + vec2<f32>(-2.0, 1.0) * pixelSize).g;
    return saturate(factor);
}

/*=============================================================================
    Blend weight calculation
=============================================================================*/

fn SMAABlendingWeightCalculation(texcoord: vec2<f32>, pixcoord: vec2<f32>, edges: vec2<f32>) -> vec4<f32> {
    let pixelSize = params.screen.zw;
    var weights = vec4<f32>(0.0);
    var e = edges;

    // Starting points of the searches, then their end points.
    let offset0 = pixelSize.xyxy * vec4<f32>(-0.25, -0.125, 1.25, -0.125) + texcoord.xyxy;
    let offset1 = pixelSize.xyxy * vec4<f32>(-0.125, -0.25, -0.125, 1.25) + texcoord.xyxy;
    let offset2 = pixelSize.xxyy * vec4<f32>(-2.0, 2.0, -2.0, 2.0) * params.search.y +
                  vec4<f32>(offset0.xz, offset1.yw);

    if (e.g > 0.0) {
        // Edge at north. Diagonals have both north and west edges, so searching
        // one boundary is enough.
        let diag = SMAACalculateDiagWeights(texcoord, pixcoord, e);

        // Diagonals take priority; if a diagonal was found, skip the
        // horizontal/vertical processing.
        if (diag.r == -diag.g) {
            let line = SMAASearchLine(offset0.xz, offset2.xy, vec2<f32>(offset0.y, offset1.y),
                                      pixcoord.x, params.screen.x, pixelSize.x, false);
            let ends = (pixcoord.xx + vec2<f32>(-line.dist.x, line.dist.y)) * pixelSize.x;

            let area = SMAAArea(line.dist, line.crossings) *
                       SMAAHorizontalCornerFactor(vec4<f32>(ends.x, texcoord.y, ends.y, texcoord.y), line.dist);
            weights = vec4<f32>(area, 0.0, 0.0);
        } else {
            weights = vec4<f32>(diag, 0.0, 0.0);
            e.r = 0.0;
        }
    }

    if (e.r > 0.0) {
        // Edge at west.
        let line = SMAASearchLine(offset1.yw, offset2.zw, vec2<f32>(offset1.x, offset0.x),
                                  pixcoord.y, params.screen.y, pixelSize.y, true);
        let ends = (pixcoord.yy + vec2<f32>(-line.dist.x, line.dist.y)) * pixelSize.y;

        let area = SMAAArea(line.dist, line.crossings) *
                   SMAAVerticalCornerFactor(vec4<f32>(texcoord.x, ends.x, texcoord.x, ends.y), line.dist);
        weights = vec4<f32>(weights.rg, area);
    }

    return weights;
}

/*=============================================================================
    Compute passes
=============================================================================*/

// WebGPU zeroes workgroup memory before every workgroup, so these need no
// initialization.
var<workgroup> edgeMask: array<atomic<u32>, SMAA_EDGE_MASK_WORDS>;
// Tile-linear pixel id in bits 0-15, 2-bit edge code in bits 16-17.
var<workgroup> activePixels: array<u32, SMAA_ACTIVE_SLOTS>;
// Pixels with both edges in bits 0-15, north-only pixels in bits 16-31.
var<workgroup> northCounts: atomic<u32>;
var<workgroup> westCount: atomic<u32>;

// Writes one pixel's edges and adds them to the tile mask. tilePos is the
// pixel position inside the tile.
fn SMAAStoreEdges(p: vec2<i32>, tilePos: vec2<i32>, edges: vec2<f32>) {
    if (edges.x + edges.y > 0.0) {
        textureStore(edgesTexRW, p, vec4<f32>(edges, 0.0, 0.0));

        let id = u32(tilePos.y) * SMAA_TILE_SIZE_X + u32(tilePos.x);
        let code = select(0u, 1u, edges.x > 0.5) | select(0u, 2u, edges.y > 0.5);
        atomicOr(&edgeMask[id / 16u], code << ((id % 16u) * 2u));
    }
}

// The tile edge mask is one 32-bit word per 16 pixels. Word w, bit pair
// (2*b, 2*b+1) holds the X/Y edge bits for pixel (w*16 + b) in tile-linear
// order. The mask is fully rewritten every frame and needs no clear.
fn SMAAStoreEdgeMask(groupID: vec2<u32>, threadID: u32) {
    if (threadID < SMAA_EDGE_MASK_WORDS) {
        let maskCoord = vec2<u32>(groupID.x * SMAA_EDGE_MASK_WORDS + threadID, groupID.y);
        textureStore(edgeMaskTexRW, maskCoord, vec4<i32>(bitcast<i32>(atomicLoad(&edgeMask[threadID])), 0, 0, 0));
    }
}

// Quad position of a thread inside the edge group, in Z-order. Threads that run
// together then cover a compact block instead of a wide strip, which keeps
// their color loads close together in the texture cache.
fn quadPosition(threadID: u32) -> vec2<i32> {
    return vec2<i32>(vec2<u32>(
        (threadID & 1u) | ((threadID >> 1u) & 2u) | ((threadID >> 2u) & 4u) | ((threadID >> 3u) & 8u),
        ((threadID >> 1u) & 1u) | ((threadID >> 2u) & 2u) | ((threadID >> 3u) & 4u)));
}

// Each group owns a 32x16 pixel tile: 16x8 threads with a 2x2 quad each.
@compute @workgroup_size(16, 8, 1)
fn SMAAEdgeDetectionCS(@builtin(workgroup_id) groupID: vec3<u32>,
                       @builtin(local_invocation_index) threadID: u32) {
    let size = vec2<i32>(params.screen.xy);
    let quadPos = quadPosition(threadID) * 2;
    let origin = vec2<i32>(groupID.xy * vec2<u32>(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y)) + quadPos;

    // Sharing the left and top taps of a quad takes 8 loads instead of 12.
    for (var i = 1; i < 9; i++) {
        block[i] = SMAALoadColor(origin + vec2<i32>(i % 3, i / 3) - 1);
    }

    for (var k = 0; k < 4; k++) {
        let q = vec2<i32>(k & 1, k >> 1u);
        let p = origin + q;
        let center = (q.y + 1) * 3 + q.x + 1;
        let c = block[center];
        let delta = vec2<f32>(SMAAMetric(c, block[center - 1]), SMAAMetric(c, block[center - 3]));
        let threshold = SMAAAdaptiveThreshold(c);

        if (max(delta.x, delta.y) >= threshold && p.x < size.x && p.y < size.y) {
            SMAAStoreEdges(p, quadPos + q, SMAAColorEdgeDetectionQuad(p, q, delta, threshold));
        }
    }

    workgroupBarrier();
    SMAAStoreEdgeMask(groupID.xy, threadID);
}

// Optional low-contrast edge detector. Sharing the 3x3 neighborhoods of a quad
// takes 16 color loads instead of 36.
@compute @workgroup_size(16, 8, 1)
fn SMAAEdgeDetectionLowContrastCS(@builtin(workgroup_id) groupID: vec3<u32>,
                                  @builtin(local_invocation_index) threadID: u32) {
    let size = vec2<i32>(params.screen.xy);
    let quadPos = quadPosition(threadID) * 2;
    let origin = vec2<i32>(groupID.xy * vec2<u32>(SMAA_TILE_SIZE_X, SMAA_TILE_SIZE_Y)) + quadPos;

    for (var i = 0; i < 16; i++) {
        block[i] = SMAALoadColor(origin + vec2<i32>(i % 4, i / 4) - 1);
    }

    for (var k = 0; k < 4; k++) {
        let q = vec2<i32>(k & 1, k >> 1u);
        let p = origin + q;
        if (p.x < size.x && p.y < size.y) {
            SMAAStoreEdges(p, quadPos + q, SMAAColorEdgeDetectionLowContrast(p, q));
        }
    }

    workgroupBarrier();
    SMAAStoreEdgeMask(groupID.xy, threadID);
}

// Appends the pixels whose bits are set in mask to the active list. word is the
// thread's index into the tile's mask words, edges the 2-bit edge code.
fn SMAAAppendPixels(pixels: u32, word: u32, edges: u32, first: u32) {
    var mask = pixels;
    var slot = first;
    while (mask != 0u) {
        let bit = countTrailingZeros(mask);
        mask &= mask - 1u;
        activePixels[slot] = (word * 16u + (bit >> 1u)) | (edges << 16u);
        slot += 1u;
    }
}

// Compacts the edge pixels of one 32x32 tile by scanning the bits of its mask,
// then runs the weight calculation on those pixels only.
@compute @workgroup_size(SMAA_BLEND_THREADS)
fn SMAABlendWeightsCS(@builtin(workgroup_id) groupID: vec3<u32>,
                      @builtin(local_invocation_index) threadID: u32) {
    // One mask word (16 pixels) per thread for the first 64 threads. The lower
    // edge tile can lie outside the screen.
    var mask = 0u;
    let maskRow = groupID.y * 2u + threadID / SMAA_EDGE_MASK_WORDS;
    if (threadID < SMAA_BLEND_MASK_WORDS && maskRow * SMAA_TILE_SIZE_Y < u32(params.screen.y)) {
        let maskCoord = vec2<u32>(groupID.x * SMAA_EDGE_MASK_WORDS + threadID % SMAA_EDGE_MASK_WORDS, maskRow);
        mask = bitcast<u32>(textureLoad(edgeMaskTex, maskCoord, 0).r);
    }

    // The three kinds of pixels do different work: both edges can start a
    // diagonal in either direction, north-only pixels skip part of that and the
    // vertical search, west-only pixels skip everything but the vertical search.
    // Sorting the list by kind keeps threads that run together on the same branch.
    let allNorth = (mask >> 1u) & 0x55555555u;
    let allWest = mask & 0x55555555u;
    let both = allNorth & allWest;
    let north = allNorth & ~both;
    let west = allWest & ~both;

    var northBase = 0u;
    var westBase = 0u;
    if (mask != 0u) {
        northBase = atomicAdd(&northCounts, countOneBits(both) | (countOneBits(north) << 16u));
        westBase = atomicAdd(&westCount, countOneBits(west));
    }
    workgroupBarrier();

    let counts = atomicLoad(&northCounts);
    let bothCount = counts & 0xFFFFu;
    let northEnd = bothCount + (counts >> 16u);
    let activeCount = northEnd + atomicLoad(&westCount);

    SMAAAppendPixels(both, threadID, 3u, northBase & 0xFFFFu);
    SMAAAppendPixels(north, threadID, 2u, bothCount + (northBase >> 16u));
    SMAAAppendPixels(west, threadID, 1u, northEnd + westBase);
    workgroupBarrier();

    // Every thread drains the list with a stride equal to the thread count.
    for (var index = threadID; index < activeCount; index += SMAA_BLEND_THREADS) {
        let item = activePixels[index];
        let id = item & 0xFFFFu;
        let pos = groupID.xy * SMAA_BLEND_TILE_SIZE +
                  vec2<u32>(id % SMAA_BLEND_TILE_SIZE, id / SMAA_BLEND_TILE_SIZE);

        let e = vec2<f32>(f32((item >> 16u) & 1u), f32((item >> 17u) & 1u));
        let pixcoord = vec2<f32>(pos) + 0.5;
        let texcoord = pixcoord * params.screen.zw;
        textureStore(blendTexRW, pos, SMAABlendingWeightCalculation(texcoord, pixcoord, e));
    }
}

/*=============================================================================
    Resolve
=============================================================================*/

// Returns the center color when there is no blend.
fn SMAANeighborhoodBlending(texcoord: vec2<f32>, pixel: vec2<i32>) -> vec4<f32> {
    let lastPixel = vec2<i32>(params.screen.xy) - 1;

    // x = right, y = bottom, z = left, w = top.
    let own = textureLoad(blendTex, pixel, 0);
    let a = vec4<f32>(textureLoad(blendTex, min(pixel + vec2<i32>(1, 0), lastPixel), 0).a,
                      textureLoad(blendTex, min(pixel + vec2<i32>(0, 1), lastPixel), 0).g,
                      own.z,
                      own.x);

    if (dot(a, vec4<f32>(1.0)) < 1e-5) {
        return textureLoad(colorTexLinear, pixel, 0);
    }

    // The raw weights are also the pixel offsets, while the normalized weights
    // multiply the two resolved samples.
    var blendingOffset = vec4<f32>(0.0, a.y, 0.0, a.w);
    var blendingWeight = a.yw;
    if (max(a.x, a.z) > max(a.y, a.w)) {
        blendingOffset = vec4<f32>(a.x, 0.0, a.z, 0.0);
        blendingWeight = a.xz;
    }
    blendingWeight /= blendingWeight.x + blendingWeight.y;

    let blendingCoord = blendingOffset * vec4<f32>(params.screen.zw, -params.screen.zw) + texcoord.xyxy;

    var color = blendingWeight.x * textureSampleLevel(colorTexLinear, linearSampler, blendingCoord.xy, 0.0);

    // Most blended pixels have a weight on one side only.
    if (blendingWeight.y > 0.0) {
        color += blendingWeight.y * textureSampleLevel(colorTexLinear, linearSampler, blendingCoord.zw, 0.0);
    }

    return color;
}

fn SMAALinearToSRGB(c: vec3<f32>) -> vec3<f32> {
    return select(1.055 * pow(c, vec3<f32>(1.0 / 2.4)) - 0.055, c * 12.92, c <= vec3<f32>(0.0031308));
}

@vertex
fn SMAAFullscreenVS(@builtin(vertex_index) vertexID: u32) -> @builtin(position) vec4<f32> {
    let uv = vec2<f32>(f32((vertexID << 1u) & 2u), f32(vertexID & 2u));
    return vec4<f32>(uv * 2.0 - 1.0, 0.0, 1.0);
}

@fragment
fn SMAAResolvePS(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texcoord = position.xy * params.screen.zw;
    let pixel = vec2<i32>(position.xy);

    if (params.options.y == 1) {
        return vec4<f32>(SMAASampleEdges(texcoord), 0.0, 1.0);
    }

    if (params.options.y == 2) {
        return textureLoad(blendTex, pixel, 0);
    }

    let result = SMAANeighborhoodBlending(texcoord, pixel);
    if (SMAA_OUTPUT_SRGB) {
        return vec4<f32>(SMAALinearToSRGB(saturate(result.rgb)), result.a);
    }
    return result;
}
