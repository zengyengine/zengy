# Kajiya Rendering Code Porting Notes

The PBR work in this repository was adapted from Embark Studios' Kajiya at
commit `9fdec0f074f9f822d395f9cfd041b58749e32303`.

The upstream project offers its code under either the MIT License or the Apache
License, Version 2.0. This port is distributed under the MIT License; the
upstream MIT and Apache license texts are retained alongside this notice.

| Upstream file | Zengy destination | Adaptation |
| --- | --- | --- |
| `assets/shaders/inc/brdf.hlsl` | `src/renderer/render_3d/brdf_math.zig` | GGX visible-normal sampling and height-correlated Smith GGX masking were translated to Zig; deterministic low-discrepancy integration was added for white-furnace checks. |
| `assets/shaders/inc/brdf.hlsl` | `src/renderer/render_3d/gpu/pbr/shader_source.zig` | The correlated Smith GGX masking expression was adapted to a shared WGSL prefix used by both live PBR fragment shaders. |
| `assets/shaders/inc/atmosphere_felix.hlsl` | `src/renderer/render_3d/ibl.zig` | Rayleigh, Mie, and ozone coefficients and density/phase model were adapted into a lower-sample CPU single-scattering integration that supplies the visible sky and IBL source. The HLSL shader itself was not copied. |

The CPU BRDF LUT generator uses the same VNDF and correlated Smith terms. The
existing multiscattering IBL compensation remains in place. Other Kajiya
techniques are not implied by this attribution and must be recorded here when
ported.
