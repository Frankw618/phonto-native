# Pinned Stellarium sky reference

This directory retains the unmodified lightweight atmosphere mesh and the source
needed to review its format and provenance from Stellarium v26.3, commit
`3f23cf3a1a59523a9c7b1ec4540c33bca77addfa` (retrieved October 19, 2026,
America/Los_Angeles). [upstream-source.json](upstream-source.json) records exact
paths, hashes, license evidence, the origin statement and the derived output.

## License and origin

The exact upstream [CREDITS.md](CREDITS.md) licenses the program under GPL version
2 or later and, in its Graphics section, licenses graphics under GPL version 2
or later except enumerated exceptions. The atmosphere mesh is not an enumerated
exception. The unmodified [AtmosphereLightweight.cpp](AtmosphereLightweight.cpp)
also retains the copyright of Ruslan Kabatsayev and GPL version 2 or later notice.
The full upstream license is retained in [COPYING](COPYING).

The [author's introduction](https://github.com/Stellarium/stellarium/pull/4961#issuecomment-4643360505)
states that the mesh was generated from a ShowMySky render. The
[pinned guide](https://github.com/Stellarium/stellarium/blob/3f23cf3a1a59523a9c7b1ec4540c33bca77addfa/guide/ch_skylight.tex)
describes a fixed sea-level sky and a simplified solar aureole. Phonto uses this
data under its GPL-3.0-or-later distribution, retains notices, and includes the
original mesh plus the derivation script with source. No Qt, OpenGL, ShowMySky,
or Stellarium runtime code is linked into Phonto.

## Source and derived formats

The 933,016-byte `lightweight.amsh` has 91 solar-elevation layers, spanning −18°
through +90°. Its vertices encode normalized Sun-relative azimuth, normalized
square-root view elevation, CIE x/y chromaticity, and normalized Y luminance.
Each layer's normalization restores scene Y, using the upstream cd/m²
luminance convention. This is modeled radiance, not a local light measurement.
Both the complete byte length and all triangle indices are checked by the
generator. It ignores 732 zero-area triangles caused by quantized source
vertices; these cover no area or solid angle.

`generate-reference.py` is an offline, standard-library-only resampler. From
the repository root, with an existing Python 3 runtime:

```sh
python3 macos/PhontoApp/Vendor/StellariumSkyReference/generate-reference.py
```

The command verifies the source SHA-256 before writing the derived resource and
validation report. It never fetches dependencies or contacts a network.

To verify the existing resource and validation report without rewriting them:

```sh
python3 macos/PhontoApp/Vendor/StellariumSkyReference/generate-reference.py --check
```

The application resource is `Sources/PhontoManager/Resources/solar-sky-reference.bin`
(505,468 bytes, approximately 493.6 KiB). It contains 91 solar layers, 21 view
coordinates and 33 nonuniform relative-azimuth coordinates. The azimuth grid is
denser around the Sun; uniform square-root elevation sampling concentrates rows
near the horizon. One hemisphere mean Y per solar layer is evaluated from the
original triangles using seven-point quadrature with solid-angle weighting.

All multibyte numbers are little-endian. The file layout is:

| Field | Encoding |
| --- | --- |
| Magic | Eight bytes: `PSKYXY1` followed by NUL |
| Format version | UInt32, currently 1 |
| Solar, azimuth, view counts; reserved | Four UInt16 values; reserved is zero |
| Increasing solar-altitude axis | `solarCount` Float32 values, degrees |
| Increasing relative-azimuth axis | `azimuthCount` Float32 values, degrees |
| Increasing view axis | `viewCount` Float32 values, `sqrt(elevation / 90)` |
| Hemispherical mean Y | `solarCount` Float32 values |
| Sample cells, solar/view/azimuth order | UInt16 x, UInt16 y, Float32 log2(Y) |

Chromaticity components use the full UInt16 range for 0...1. Runtime sampling
interpolates x/y linearly and Y in log space, preserving positive luminance and
the strong twilight brightness decline. This differs from Stellarium's blending
of square-root normalized Y with a separately interpolated normalization; that
difference is measured separately rather than treated as a bit-identical port.

The app decodes this file once into immutable storage. A sample reads eight
cells and performs scalar interpolation without creating arrays, images,
textures or background tasks. Missing or malformed data produces a nil shared
reference, allowing the caller to fail closed. The package must still validate
that its bundled reference is present.

## What was validated

[reference-validation.json](reference-validation.json) records a deterministic
comparison at 4,096 held-out points against the original triangle sampler,
with half the points emphasizing twilight. The two sampling paths share the
source mesh but use distinct geometry: barycentric triangle evaluation versus
quantized regular-grid interpolation. Source SHA and output SHA make the
experiment reproducible.

For this fixed dataset and sampling protocol:

- Median relative Y error is about 0.21%, 95th percentile 1.33%, maximum 5.81%.
  The relative denominator is floored at `1e-4 cd/m²`; log ratios and absolute
  errors are recorded separately so tiny values are not hidden.
- CIE xy distance is about 0.00202 at the 95th percentile and 0.01190 maximum.
- Log-solar interpolation versus the upstream normalization scheme has a
  maximum absolute log2 Y ratio of 0.04197, approximately a 2.95% ratio change.
- Twenty-five named xyY fixtures cover zenith and directional horizons at +45°,
  0°, −6°, −12° and −18°. These validate the runtime decoder and sampler against
  the offline derivation. Float32 chromaticity storage needs a small rounding
  tolerance when compared with the report's Double-precision normalized values.

These are approximation errors against a published graphics dataset, not
accuracy measurements against a real atmosphere. The original full simulation
configuration and generator were not reproduced. No claim is made about current
weather, clouds, altitude, terrain, light pollution, moonlight or airglow.

The source ends at −18°. The runtime's solar residual fades with a smoothstep
from its −18° value to zero at −24°. This explicit display extension preserves
continuity without inventing measured nighttime physics; mean Y and directional
samples receive the same scale. Display tone mapping and decorative star/terrain
policies are owned separately by the app.
