# Performance and quality

## Benchmark method

- **Scene:** the main workload is a procedural raymarched 3D corridor. A 2D high-frequency pattern provides a separate worst case.
- **Deterministic time:** scene animation is frame-based (`frame / 60`), not wall-clock based, so a given frame number always renders the same image. This makes screenshots and benchmark runs reproducible.
- **GPU timestamps:** D3D12 timestamp queries bracket the SMAA work. Timestamp 0 is recorded after the scene has been drawn, so scene rendering is excluded. Timestamps 1, 2, and 3 bracket edge detection, blend weights, and resolve. The reported total spans timestamp 0 to 3.
- **Sampling:** 120 frames per run, 3 repeats per configuration. Tables report the median of the three run medians and the range across repeats.
- **Resolution:** 1920x1080, 2560x1440, and 3840x2160 at native output resolution.
- **GPU:** NVIDIA RTX 4070 SUPER.
- **Post-processing:** external overlays and injectors were disabled.
- **Screenshots:** the in-app `--screenshot` capture is read back from the render target before `Present`.
- **Debug layer:** the D3D12 debug layer is enabled by default. `--no-debug-layer` disables it for benchmarking. It does not materially change GPU pass cost but does add host-side validation overhead.
- **Settings:** each mode runs with the same scene and SMAA parameters: threshold 0.10, 32 search steps, 16 diagonal steps, and 25% corner rounding. The demo's shipping default is 0.07; these captures keep 0.10 for comparability with earlier runs. Default edge mode is 0 (max-channel). The low-contrast edge mode is off unless a table says otherwise.
- **Compile-time specialization:** the demo compiles one edge shader per edge mode and one resolve shader per debug view, defining `SMAA_EDGE_MODE` and `SMAA_DEBUG_MODE`. When `--low-contrast-edge` is present it also compiles the separate low-contrast edge entry point; otherwise that shader is never compiled and the stock entry point does not contain its code. This folds the `Options.x` and `Options.y` branches for the standard demo path. There is no runtime toggle between specialized and generic shaders. Standalone users that leave the macros undefined retain the runtime `Options` behavior.

## 3D corridor scene results

Median of 120-frame runs, 3 repeats, with `--no-debug-layer`; brackets show the range across repeats.

| Resolution | Optimized | Original 2013 |
| --- | ---: | ---: |
| 1920x1080 | 0.038 [0.038-0.038] ms | 0.094 [0.094-0.105] ms |
| 2560x1440 | 0.056 [0.056-0.057] ms | 0.160 [0.160-0.160] ms |
| 3840x2160 | 0.112 [0.112-0.112] ms | 0.338 [0.338-0.339] ms |

The original path at 4K flips between two clock states. In earlier runs it measured either about 0.331 ms or about 0.373 ms. The runs in these tables stayed close to the faster state.

### 4K breakdown

Debug layer off, medians:

| Pass | Optimized | Original 2013 |
| --- | ---: | ---: |
| Edge detection | 0.033 ms | 0.060 ms |
| Blend weights | 0.016 ms | 0.209 ms |
| Resolve | 0.062 ms | 0.070 ms |
| Total | 0.112 ms | 0.338 ms |

At 4K the optimized path is about 67% lower in total, and its blend-weight pass is about 13x faster. Edge detection is also about 45% lower because pixels in a 2x2 quad share their fetches and pixels without an edge stop early. Most of the gain comes from the compacted blend pass, which skips search and weight calculation for pixels without edges.

### Per-pass notes

Debug layer off, medians:

| Resolution | Edge | Blend | Resolve | Total |
| --- | ---: | ---: | ---: | ---: |
| 1920x1080 optimized | 0.012 ms | 0.009 ms | 0.016 ms | 0.038 ms |
| 2560x1440 optimized | 0.018 ms | 0.011 ms | 0.027 ms | 0.056 ms |
| 3840x2160 optimized | 0.033 ms | 0.016 ms | 0.062 ms | 0.112 ms |

The 3D corridor is a sparse-edge scene relative to the stress pattern, so the blend pass has comparatively little edge work to do. Absolute totals are therefore low and should not be read as a ceiling for edge-dense content.

### Low-contrast edge mode (opt-in)

The low-contrast mode is a separate edge-detection entry point selected by `--low-contrast-edge`. It is disabled by default, uses a 3x3 neighborhood, and does not change the blend or resolve passes. Debug layer off, medians of 120-frame runs, 3 repeats.

| Scene | Optimized stock | Low-contrast mode | Difference |
| --- | ---: | ---: | ---: |
| 1920x1080 3D | 0.038 ms | 0.056 ms | +47% |
| 2560x1440 3D | 0.056 ms | 0.085 ms | +52% |
| 3840x2160 3D | 0.112 ms | 0.178 ms | +59% |
| 3840x2160 2D stress | 0.399 ms | 0.454 ms | +14% |

At 4K 3D the low-contrast edge pass is 0.093 ms versus 0.033 ms for stock. The extra cost is a full 3x3 neighborhood per pixel (16 loads per 2x2 quad) plus additional active blend pixels from the lower threshold. It is still faster than the original 2013 path at every measured resolution.

## 2D high-frequency stress test

The 2D high-frequency pattern is a separate worst case; its numbers are not comparable to the 3D results. Debug layer off, medians of 120-frame runs, 3 repeats.

| Resolution | Optimized compute | Original 2013 |
| --- | ---: | ---: |
| 1920x1080 | 0.102 [0.102-0.102] ms | 0.191 [0.191-0.191] ms |
| 2560x1440 | 0.175 [0.175-0.176] ms | 0.334 [0.334-0.349] ms |
| 3840x2160 | 0.399 [0.399-0.399] ms | 0.852 [0.851-0.852] ms |

### 4K stress breakdown (optimized)

| Pass | Time |
| --- | ---: |
| Edge detection | 0.075 ms |
| Blend weights | 0.208 ms |
| Resolve | 0.116 ms |
| Total | 0.399 ms |

On the stress pattern the optimized path is faster at every resolution; the 4K total is about 53% lower than the original pixel-shader path. The compacted blend pass skips non-edge pixels, and searching a line in both directions at once shortens the work for the rest.

## Quality

Quality was measured by comparing mode 0 (optimized compute) against mode 1 (original 2013 SMAA) on deterministic frame-30 captures of the same scene. Captures are written before `Present`.

### 3D corridor scene

| Metric | Result |
| --- | ---: |
| Maximum per-channel difference | 1/255 |
| Mean absolute error | 0.00000015 |
| Pixels differing by more than 1/255 | 0.0% |
| Pixels differing by more than 10/255 | 0.0% |
| Pixels changed at all | 0.0087% |
| Flat-region MAE | 0 |
| Flat-region maximum difference | 0 |
| Flat-region mask | 7,068,479 pixels |

On the primary 3D scene the two paths agree to within 1/255 per channel, and flat regions are bit-identical.

### 2D stress pattern

| Metric | Result |
| --- | ---: |
| Maximum per-channel difference | 2/255 |
| Mean absolute error | 0.00001701 |
| Pixels differing by more than 1/255 | 0.0017% |
| Pixels differing by more than 10/255 | 0% |
| Pixels changed at all | 0.7453% |
| Flat-region MAE | 0 |

The slightly larger maximum on the stress pattern is consistent with floating-point and sampling-order differences between the compute and pixel-shader paths on dense, high-frequency edges; flat regions still match exactly.

### Low-contrast edge mode versus SSAA

Measured on deterministic 4K 3D captures against a 4x SSAA reference:

| Metric | Optimized stock | Low-contrast mode |
| --- | ---: | ---: |
| Mean absolute error | 0.00033556 | 0.00032792 |
| Pixels above 1/255 | 3.0351% | 3.0544% |
| Pixels above 10/255 | 0.2220% | 0.1965% |
| Flat-region MAE | 0.00002020 | 0.00002020 |
| Flat-region maximum | 6/255 | 6/255 |

The mode lowers average error and the visible large-error tail while leaving flat regions unchanged. It has no blur, smoothing, or sharpening pass. The tradeoff is slightly more pixels changed just above 1/255 and about 3% less high-frequency energy relative to SSAA, which reads as a small softening of edges. Results at 1080p and 1440p show the same direction but a smaller margin.

### Baseline capture reproducibility

A clean re-test reproduced the deterministic 4K captures exactly: mode 0 and mode 1 matched the stored baseline captures with MAE 0, max 0, and zero changed pixels. Fresh 2x SSAA references at 720p and 4K were also bit-identical to the cached references. Captures from older scene revisions were not used as baselines.

## Caveats

- **GPU clock variance:** consumer GPUs vary core and memory clocks between runs. Treat small differences as run-to-run variance, not a distribution guarantee. The original 2013 blend pass at 4K is the most sensitive: its median switches between roughly 0.209 ms and 0.250 ms depending on clock state.
- **No stencil in the baseline:** the demo runs the original SMAA without the optional stencil mask. With stencil culling added, the original measured 0.071 ms at 1440p and 0.144-0.147 ms at 4K in the corridor, and 0.310 ms and 0.773 ms on the stress pattern. SMAA-ACE is still faster in each case, by 21% at 1440p and about 23% at 4K in the corridor.
- **Scene dependence:** edge density and screen coverage drive the blend pass. The sparse-edge 3D corridor finds much less edge work than the 2D stress pattern, so edge-dense content produces higher absolute numbers.
- **Debug layer:** validation is enabled by default and adds CPU overhead. `--no-debug-layer` disables it; the clean GPU timings above use that flag.
- **Scope:** these numbers cover SMAA only. Scene rendering, presentation, and any host-side work are excluded by the timestamp range.
- **Vulkan and SM5:** no Vulkan or D3D11 runtime benchmark was run. Both shader paths compile, but the measurements here are D3D12/SM6 only. The API notes in [INTEGRATION.md](INTEGRATION.md) are integration guidance, not validated performance data.
