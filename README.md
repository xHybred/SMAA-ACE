<p align="center">
  <img src="docs/hero.svg" alt="SMAA-ACE: SMAA 1x with Active Compaction of Edges for D3D12, Vulkan, and SM5/DXBC" width="100%">
</p>

# SMAA-ACE

**SMAA-ACE is SMAA 1x for D3D12, Vulkan, and SM5/DXBC.** ACE stands for Active Compaction of Edges: the shader keeps the original MIT SMAA math and lookup textures and replaces the fullscreen edge and blend-weight passes with a compacted compute pipeline.

`D3D12` · `Vulkan` · `D3D11/SM5` · `HLSL` · `SMAA 1x` · `MIT`

Everything I make is free. If this shader helped you, you can say thanks with a donation on [Ko-fi](https://ko-fi.com/hybred) or [Patreon](https://www.patreon.com/c/Hybred). It goes toward the hardware, tools & games I test with.

<p>
  <a href="https://ko-fi.com/hybred"><img src="docs/images/donate-kofi.png" alt="Donate $5 on Ko-fi" height="44"></a>
  &nbsp;
  <a href="https://www.patreon.com/c/Hybred"><img src="docs/images/donate-patreon.png" alt="Support on Patreon" height="44"></a>
</p>

## Shader targets

| Target | Status |
| --- | --- |
| D3D12 + SM6 | Default. Demo and benchmarks use this path. |
| Vulkan | Compiles to SPIR-V. Needs no subgroup support. No Vulkan host is included. |
| D3D11-class SM5/DXBC | Compiles with FXC. No DX11 host is included. |

There are also ports in [`SMAA/Ports/`](SMAA/Ports). Setup notes are at the top of each file.

| Port | Status |
| --- | --- |
| [WebGPU (WGSL)](SMAA/Ports/SMAA-WGSL.wgsl) | Tested in a browser. Same output as the HLSL version. |
| [OpenGL 4.3+ / Vulkan (GLSL)](SMAA/Ports/SMAA-GLSL.glsl) | Compiles with glslang. No GL or Vulkan app has run it yet. |
| [Unity](SMAA/Ports/SMAA-Unity.hlsl) | Same output in the D3D12 demo, untested in Unity itself |
| [Unreal Engine 5](SMAA/Ports/SMAA-Unreal.ush) | Same output in the D3D12 demo, untested in the engine |
| [Metal](SMAA/Ports/SMAA-Metal.metal) | Untested on Apple hardware, and not yet built with Apple's compiler |

The GLSL and Metal versions were converted to HLSL and run in the demo, where they land within 1/255 of the original shader.

DXC handles SM6 and SPIR-V; use FXC for SM5/DXBC. On devices without `R8G8_UNORM` typed UAV support, use an RGBA8 edge texture. See [docs/INTEGRATION.md](docs/INTEGRATION.md).

## Overview

The reference SMAA 1x pipeline runs edge detection and blend-weight calculation as fullscreen pixel passes, even though most pixels contain no edge. This implementation runs both stages in compute. Edge detection packs a 2-bit mask per 32x16 tile; edge pixels are compacted into a shared-memory queue so only those pixels execute the search, LUT sampling, and weight write.

On the demo corridor:

- **0.112 ms vs 0.338 ms** at 3840x2160, a **67% reduction**.
- **0.016 ms vs 0.209 ms** for blend weights at 4K, a **13x** speedup.
- **Maximum 1/255 difference** from the original path on the 3D scene, with flat regions unchanged.

Most of that comes from the blend weights. Edge detection is cheaper too, since neighboring pixels share fetches.

<p align="center">
  <img src="docs/screenshot.png" alt="SMAA compute demo: procedural raymarched corridor at 720p" width="900">
</p>

## Optimizations

<p align="center">
  <img src="docs/pipeline.svg" alt="Optimized SMAA pipeline: edge detection compute, 2-bit tile mask, active-pixel compaction, blend weights compute, and resolve" width="100%">
</p>

| Optimization | What it does |
| --- | --- |
| **Compute edge and blend stages** | Replaces the reference fullscreen edge and blend-weight pixel passes with two compute dispatches, enabling thread-group cooperation and shared-memory queues. |
| **2x2 quads per edge thread** | Neighboring pixels share their color fetches: 8 loads per quad instead of 12 for the left and top deltas. Each 16x8 group covers a 32x16 pixel tile, and its threads walk the tile in Z-order so nearby reads stay close in the texture cache. |
| **2-bit tile mask** | Packs two edge bits per pixel into 32 `R32I` words per tile, about 0.25 bytes per pixel instead of a full-resolution RG8 edge mask. The mask is built in groupshared memory and written once per tile. |
| **On-chip mask clear** | The first 32 threads clear the groupshared mask words. No full-resolution mask texture is allocated or cleared. |
| **Active-pixel compaction** | Edge pixels are compacted into a 1024-slot groupshared queue. Only queued pixels run the blend-weight search, LUT sampling, and weight write. |
| **Bit-scan compaction** | Each thread scans one mask word with `firstbitlow` and reserves its queue slots with two groupshared atomics. It needs no wave intrinsics, so SM5, SM6, and Vulkan run the same code. |
| **32x32 blend groups** | Most tiles contain no edges, so launching threads dominates the blend cost of a sparse frame. One group of 128 threads takes two edge tiles, which halves the number of groups. |
| **Two-way line search** | The left and right searches (or up and down) run in one loop, so a line costs as much as its longer half instead of the sum of both. |
| **Line ends from the last tap** | The last filtered tap of a search already contains the crossing edges. The shader decodes them from it, which saves the search texture lookup and up to four extra fetches per line. |
| **Branch-sorted queue** | Pixels are queued by kind: both edges, top edge only, left edge only. Each kind runs different searches, so threads that run together take the same branches. |
| **Edge-only writes** | The edge compute shader writes `EdgesTex` only when an edge is present; it does not store zeros for inactive pixels. The host must still clear `EdgesTex` and `BlendTex` each frame because blend searches read neighboring texels. |
| **Mask supplies the blend edge pair** | The blend pass reads the 2-bit edge code from the tile mask instead of fetching `EdgesTex` per pixel. |
| **Direct integer loads** | Edge detection and the first diagonal search use exact integer `Load` operations instead of filtered samples. The second diagonal search intentionally remains bilinear because its quarter-pixel offset encodes crossing-edge information. |
| **Early exit after left/top** | A pixel whose left and top deltas are both below the threshold skips everything else, matching the reference discard: no remaining color loads, no contrast test and no mask update. |
| **Resolve integer loads** | Resolve fetches the three relevant blend weights with `Load` instead of filtered samples and uses the same neighborhood blend as the reference. The second color sample is skipped when its weight is zero. |
| **Compile-time PSO specialization** | `SMAA_EDGE_MODE` and `SMAA_DEBUG_MODE` fold the runtime `Options.x`/`Options.y` branches. The demo compiles two edge and three resolve variants and selects the matching PSO. Most of the measured gain is in resolve. |
| **Separate low-contrast entry** | The optional low-contrast detector is a separate compute entry point. The demo only compiles it when enabled. |

### Where the time goes

4K, 3D corridor:

| Pass | Optimized | Original 2013 | Difference |
| --- | ---: | ---: | ---: |
| Edge detection | 0.033 ms | 0.060 ms | 1.8x faster |
| Blend weights | 0.016 ms | 0.209 ms | 13x faster |
| Resolve | 0.062 ms | 0.070 ms | 1.13x faster |
| **Total** | **0.112 ms** | **0.338 ms** | **67% lower** |

The gain is content-dependent. The 2D high-frequency stress pattern has far more edges, so fewer pixels are skipped: at 4K the optimized path is 0.399 ms versus 0.852 ms, a 53.2% reduction. Edge detection is also faster there (0.075 ms versus 0.090 ms).

## Benchmarks

Measured on an NVIDIA RTX 4070 SUPER with GPU timestamp queries. Values are medians of 120-frame runs, three repeats, at the native output resolution, with the D3D12 debug layer disabled. The scene is drawn before timestamp 0, so the numbers cover the SMAA passes only. See [docs/PERFORMANCE.md](docs/PERFORMANCE.md) for the method and caveats.

### 3D corridor

| Resolution | Optimized | Original 2013 | Reduction |
| --- | ---: | ---: | ---: |
| 1920x1080 | 0.038 ms | 0.094 ms | 59.6% |
| 2560x1440 | 0.056 ms | 0.160 ms | 65.0% |
| 3840x2160 | 0.112 ms | 0.338 ms | 66.9% |

### 2D high-frequency stress test

Synthetic high-frequency pattern, included as a worst case. Its numbers are not comparable to the corridor.

| Resolution | Optimized | Original 2013 | Reduction |
| --- | ---: | ---: | ---: |
| 1920x1080 | 0.102 ms | 0.191 ms | 46.6% |
| 2560x1440 | 0.175 ms | 0.334 ms | 47.6% |
| 3840x2160 | 0.399 ms | 0.852 ms | 53.2% |

### Recommended threshold tiers

These are perceptual starting points from the demo corridor, not code or hard limits. The shipping default is 0.07; the active value appears in the window title and can be adjusted with `[` and `]`.

| Target | Low | Medium | High |
| --- | ---: | ---: | ---: |
| 720p | 0.080 | 0.090 | 0.100 |
| 1080p | 0.070 | 0.075 | 0.080 |
| 1440p | 0.055 | 0.065 | 0.075 |
| 2160p | 0.050 | 0.060 | 0.070 |

**Universal:** 0.07 - 0.08

## Quality

Both paths use the SMAA ULTRA settings: 32 search steps, 16 diagonal steps, and 25% corner rounding. The shipping threshold is 0.07; the optimized-versus-reference comparison below was captured at 0.10. The optimized path is quality-equivalent to the reference path, but it is not bit-identical because the compute path changes evaluation order.

Deterministic 4K comparison, optimized mode 0 versus original 2013 mode 1:

| Scene | Max diff | MAE | > 1/255 | > 10/255 | Changed |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3D corridor | 1/255 | 0.00000015 | 0.0000% | 0.0000% | 0.0087% |
| 2D stress | 2/255 | 0.00001701 | 0.0017% | 0.0000% | 0.7453% |

Flat regions are exact on the 3D scene.

### Luma-adaptive threshold (opt-in)

`--adaptive-edge` varies the stock detector's threshold with the center pixel's luma: 0.045 in dark regions, 0.070 in bright regions, with a smoothstep between luma 0.150 and 0.380. The bright end is anchored to the shipping threshold, so the curve never raises the threshold above the stock value. Dark scenes gain most; daytime, bright, and low-contrast content stays close to the fixed-threshold results below.

Mean absolute error against 2x2 supersampling on the demo scenes:

| Scene | 1080p 0.07 | 1080p adaptive | 4K 0.07 | 4K adaptive |
| --- | ---: | ---: | ---: | ---: |
| Day | 0.00067902 | 0.00068847 | 0.00032173 | 0.00032282 |
| Night | 0.00036994 | 0.00036348 | 0.00018839 | 0.00018340 |
| Bright | 0.00081905 | 0.00081952 | 0.00037684 | 0.00037712 |
| Low contrast | 0.00030930 | 0.00030930 | 0.00015802 | 0.00015802 |
| Night, low contrast | 0.00022989 | 0.00022925 | 0.00012102 | 0.00012071 |

The overall result is close to flat 0.07: at 1080p adaptive is 0.12% worse on average, and at 4K it is 0.34% better. Nearly all of the gain is in the night scene, which improves by 1.8% at 1080p and 2.6% at 4K. Day and bright stay within 1.4% and 0.1% respectively, and low-contrast content is unchanged because its luma maps to the 0.070 bright end. The low-contrast presets still gain more from the separate low-contrast detector. The adaptive path adds one dot product and a smoothstep per edge candidate and reads no extra texels. It is **off by default**.

### Low-contrast edge mode (opt-in)

`--low-contrast-edge` enables a separate edge detector for low-contrast jaggies. It combines a luma-adaptive threshold with CMAA-style local contrast suppression and an adjacent-extreme LCA term.

| Scene | Stock | Low-contrast | Original 2013 |
| --- | ---: | ---: | ---: |
| 1080p 3D | 0.038 ms | 0.056 ms | 0.094 ms |
| 1440p 3D | 0.056 ms | 0.085 ms | 0.160 ms |
| 4K 3D | 0.112 ms | 0.178 ms | 0.338 ms |
| 4K 2D stress | 0.399 ms | 0.454 ms | 0.852 ms |

The LCE mode is 40-47% faster than the original SMAA but 47-59% slower than the default SMAA-ACE optimized path in 3D.

Against 4x SSAA at 4K 3D, it lowers MAE from 0.00033556 to 0.00032792 and pixels above 10/255 from 0.2220% to 0.1965%, with flat regions unchanged. The tradeoff is a small reduction in high-frequency energy (slightly softer edges) and a small increase in pixels changed by just over 1/255. The thresholds were tuned on the procedural demo scenes; real-content results may vary. It is **off by default**.

## Install and build

No prebuilt binaries or NuGet package are distributed. Copy the `SMAA/` folder into your renderer, or build the demo to run the reference comparison and timing tests.

### Demo requirements

- Windows 10 or 11
- The .NET 8 SDK
- The DXC shader compiler is used at runtime through Vortice.Dxc; no separate shader build step is required for the demo

NuGet restores Vortice.Direct3D12, Vortice.DXGI, and Vortice.Dxc automatically.

From the repository root:

```powershell
dotnet build Demo/Demo.csproj -c Release
dotnet run --project Demo/Demo.csproj -c Release -- --width 1280 --height 720 --mode 0
```

The project copies the `SMAA/` folder, the reference shaders, and the demo shaders into the output directory, so the demo can be launched from any working directory.

### Quick launch scripts

| Script | Resolution |
| --- | --- |
| `Demo\run-720p.bat` | 1280x720 |
| `Demo\run-1080p.bat` | 1920x1080 |
| `Demo\run-1440p.bat` | 2560x1440 |
| `Demo\run-2160p.bat` | 3840x2160 |

Example: run 1440p for 300 frames with the debug layer disabled.

```powershell
.\Demo\run-1440p.bat --frames 300 --no-debug-layer
```

### Use in your renderer

The renderer owns resource creation, descriptors, barriers, clears, and presentation. The full resource contract is in [docs/INTEGRATION.md](docs/INTEGRATION.md).

The default build emits D3D12 register bindings. Define `SMAA_VULKAN=1` for Vulkan descriptor-set bindings, or compile with FXC for the D3D11-class SM5 path.

Minimal integration checklist:

1. Copy the `SMAA/` folder into your shader pipeline.
2. Create a color input view, `EdgesTex` (RG8), `BlendTex` (RGBA8), and `EdgeMask` (`R32_SINT`). The area LUT is RG8 160x560, not sRGB.
3. Compile `SMAAFullscreenVS`, `SMAAEdgeDetectionCS`, `SMAABlendWeightsCS`, and `SMAAResolvePS`. Compile `SMAAEdgeDetectionLowContrastCS` only if you enable the optional mode.
4. Dispatch edges with `ceil(width / 32)` by `ceil(height / 16)` groups and blend with `ceil(width / 32)` by `ceil(height / 32)` groups, then draw the resolve fullscreen triangle.
5. Clear `EdgesTex` and `BlendTex` every frame. `EdgeMask` does not require a clear.
6. Insert UAV and resource barriers between edge, blend, and resolve, following the sample.

Example shader compilation with DXC (run from inside `SMAA/`):

```powershell
dxc -T vs_6_0 -E SMAAFullscreenVS SMAA.hlsl -Fo SMAAFullscreenVS.cso
dxc -T cs_6_0 -E SMAAEdgeDetectionCS SMAA.hlsl -Fo SMAAEdgeDetectionCS.cso
dxc -T cs_6_0 -E SMAABlendWeightsCS SMAA.hlsl -Fo SMAABlendWeightsCS.cso
dxc -T ps_6_0 -E SMAAResolvePS SMAA.hlsl -Fo SMAAResolvePS.cso
```

DXC does not compile Shader Model 5 profiles. For SM5/DXBC, use FXC:

```bat
fxc /nologo /T vs_5_0 /E SMAAFullscreenVS /Fo SMAAFullscreenVS.cso SMAA.hlsl
fxc /nologo /T cs_5_0 /E SMAAEdgeDetectionCS /Fo SMAAEdgeDetectionCS.cso SMAA.hlsl
fxc /nologo /T cs_5_0 /E SMAABlendWeightsCS /Fo SMAABlendWeightsCS.cso SMAA.hlsl
fxc /nologo /T ps_5_0 /E SMAAResolvePS /Fo SMAAResolvePS.cso SMAA.hlsl
```

Add `SMAAEdgeDetectionLowContrastCS` with `cs_5_0` only if you enable the optional low-contrast mode. The SM5 path compiles, but this repository ships no D3D11 host or runtime validation.

For Vulkan SPIR-V, add `-spirv -DSMAA_VULKAN=1`. The Vulkan binding model and formats are documented in [docs/INTEGRATION.md](docs/INTEGRATION.md); no Vulkan host or runtime validation is included.

## Controls

| Key | Action |
| --- | --- |
| F1 or 1 | Optimized compute SMAA (mode 0, default) |
| F2 or 2 | Original 2013 SMAA (mode 1) |
| F3 or 3 | SMAA off (mode 2) |
| F4 | Toggle the 2D test pattern and the 3D corridor scene |
| F5 | Toggle edge visualization |
| F6 | Toggle blend-weight visualization |
| F12 | Save a screenshot |
| `[` / `]` | Decrease or increase the canonical threshold by 0.005 (shown in the window title) |
| Space | Pause or resume the 3D scene animation (SMAA keeps running) |

## Command line

| Option | Description | Default |
| --- | --- | --- |
| `--width <px>` | Client width | 1920 |
| `--height <px>` | Client height | 1080 |
| `--mode <0-2>` | 0 = optimized, 1 = original 2013, 2 = off | 0 |
| `--aa <name>` | `optimized`, `original`, or `off` (same as `--mode`) | `optimized` |
| `--edge-mode <0-1>` | 0 = max-channel, 1 = luma weighted | 0 |
| `--threshold <0.005-0.5>` | Canonical edge threshold; see recommended tiers above | 0.07 |
| `--low-contrast-edge` | Enable the optional low-contrast edge mode | off |
| `--adaptive-edge` | Enable the canonical luma-adaptive threshold | off |
| `--adaptive-dark <0-0.5>` | Threshold at and below the dark luma endpoint | 0.045 |
| `--adaptive-bright <0-0.5>` | Threshold at and above the bright luma endpoint | 0.070 |
| `--adaptive-luma-low <0-1>` | Dark luma endpoint | 0.150 |
| `--adaptive-luma-high <0-1>` | Bright luma endpoint | 0.380 |
| `--scene <3d\|2d>` | 3d = raymarched corridor, 2d = test pattern | 3d |
| `--frames <n>` | Render `n` frames, then exit | unlimited |
| `--screenshot <path>` | Save a BMP screenshot (absolute or relative) | none |
| `--capture-frame <n>` | Frame number to capture | 30 |
| `--no-debug-layer` | Disable the D3D12 debug layer (benchmarking only) | flag off; debug layer enabled |

Example deterministic capture:

```powershell
dotnet run --project Demo/Demo.csproj -c Release -- --width 1280 --height 720 --mode 0 --frames 30 --screenshot .\capture.bmp --capture-frame 15
```

The window title reports the active scene, SMAA mode, edge mode, debug view, and `PAUSED` when the scene is paused. The 2D pattern is selected with `--scene 2d` or F4. Animation time is based on rendered scene frames, so captures and benchmark runs are deterministic.

Clean 4K benchmark:

```powershell
dotnet run --project Demo/Demo.csproj -c Release -- --width 3840 --height 2160 --mode 0 --frames 300 --no-debug-layer
```

## Repository layout

```text
.
├── SMAA/                     Drop-in shader folder
│   ├── SMAA.hlsl             Optimized SMAA shader library
│   ├── Ports/                WGSL, GLSL, Metal, Unity and Unreal versions
│   ├── AreaTex.rg8           SMAA area LUT, 160x560 RG8
│   └── SearchTex.r8          Search LUT, only used by the original SMAA in the demo
├── LICENSE                   MIT license, including the original SMAA notice
├── README.md
├── .gitignore
├── Demo/
│   ├── Demo.csproj           D3D12 Vortice demo project
│   ├── Program.cs            Renderer, CLI, modes, timing, screenshots
│   ├── DemoScene.hlsl        Procedural raymarched 3D corridor
│   ├── DemoShaders.hlsl      Passthrough shaders for comparison modes
│   ├── run-720p.bat          Launch at 1280x720
│   ├── run-1080p.bat         Launch at 1920x1080
│   ├── run-1440p.bat         Launch at 2560x1440
│   ├── run-2160p.bat         Launch at 3840x2160
│   └── Reference/            Original 2013 SMAA, demo comparison only
│       ├── SMAA2013.hlsl     Original 2013 SMAA (MIT)
│       └── SMAAReference.hlsl D3D12 entry-point wrapper for the original
└── docs/
    ├── INTEGRATION.md        Resource contract and API integration notes
    ├── PERFORMANCE.md        Benchmark method, numbers, and caveats
    ├── hero.svg              Custom README banner
    ├── pipeline.svg          Optimized pipeline diagram
    └── screenshot.png        Demo capture
```

## Scope and limitations

- **SMAA 1x only.** There is no temporal SMAA, reprojection, depth/stencil predication, or MSAA resolve path.
- **Color-only edge detection.** The shader does not use depth, normals, or motion vectors.
- **Two LUTs are required.** The area and search textures are part of the original MIT SMAA distribution and are included in `SMAA/`.
- **Not bit-identical to the 2013 reference.** Compute evaluation order changes the last bit on a small number of pixels. The measured maximum is 1/255 on 3D and 2/255 on 2D; flat regions are exact.
- **Performance is content-dependent.** Sparse-edge scenes benefit most. Dense, high-frequency content sees a smaller gain.
- **R8G8 UAV support is not universal.** Some older devices do not support RG8 storage images; use an RGBA8 edge texture and adjust the image format as noted in [docs/INTEGRATION.md](docs/INTEGRATION.md).
- **The SM5/DXBC path has no bundled host.** All stock and low-contrast entry points compile with FXC to shader model 5, but this repository includes no D3D11 renderer, resource setup, or runtime validation for that path.
- **Vulkan compiles, but is not runtime-validated here.** The shader emits Vulkan bindings with `SMAA_VULKAN=1` and compiles to SPIR-V. The bundled demo is D3D12-only, so Vulkan descriptors, barriers, and presentation are left to the host.
- **Low-contrast mode is tuned on procedural scenes.** Validate it on your own content before shipping it.
- **The luma-adaptive defaults are tuned on procedural SDR scenes.** They assume display-referred gamma-space input. Validate them after any tonemap, exposure, or color-space change.

## References & Credits

- Jorge Jimenez, Jose I. Echevarria, Tiago Sousa, and Diego Gutierrez. "SMAA: Enhanced Subpixel Morphological Antialiasing." *Computer Graphics Forum*, 2012.
- Original SMAA project: <https://github.com/iryoku/smaa>
- PoisonLoca for creating the graphics for this repository 

## License

This project is released under the MIT License; see [LICENSE](LICENSE).

The SMAA algorithm, original shader code, area texture, and search texture are MIT-licensed by Jorge Jimenez, Jose I. Echevarria, Tiago Sousa, and Diego Gutierrez. Their notice is included in [LICENSE](LICENSE); keep that file with the shader when you copy the `SMAA/` folder.

This project is an independent implementation and is not affiliated with or endorsed by the original SMAA authors.
