# Solar sky color accuracy investigation

Research date: October 18, 2026. Implementation follow-up: October 19, 2026 (America/Los_Angeles).

The report described a fully dark sky while Phonto's daylight preview still appeared bright. The October 18 source review made no application changes, downloaded no datasets and performed no rendering experiment, performance measurement or visual acceptance test. The October 19 work is documented separately below. This note contains no private location or configuration data.

## Final 0.15.2 scope: colored solar timeline

Version 0.15.2 (build 54) replaced the animated sky and landscape with a compact colored timeline showing the selected time, sunrise, solar noon and sunset. The shared atmospheric reference and bounded display mapping supply the track's horizon color. This change removed the landscape renderer, preview interpolation animation, per-preview image cache, decorative scenery and dedicated native landscape diagnostic harness.

The native display correction below was an unshipped experiment. The timeline-only candidate required separate testing, native visual acceptance, packaging and installation checks. Its results belonged to the build's local validation record. See [Architecture](../ARCHITECTURE.md) and [Solar timeline color acceptance](../DEVELOPMENT.md#solar-timeline-color-acceptance) for current requirements.

## October 19 implementation follow-up

The 0.15.1 implementation introduced a compact reference derived from Stellarium `v26.3`, commit `3f23cf3a1a59523a9c7b1ec4540c33bca77addfa`. The original mesh, exact upstream `COPYING`/`CREDITS.md`, generator and provenance are retained in [Vendor/StellariumSkyReference](../../macos/PhontoApp/Vendor/StellariumSkyReference). The original mesh SHA256 is `64eb2df7e6382a3c60b05098368789b52d07b82bb03193793bf36a6182c065e9`. Its decoded source domain reaches −18° solar altitude; the runtime's fade from −18° to zero at −24° is explicitly an approximation beyond that domain.

The generated angular lookup retains xy chromaticity and absolute luminance. [SolarSkyToneMapping.swift](../../macos/PhontoApp/Sources/PhontoManager/Services/SolarSkyToneMapping.swift) uses one exposure for the whole scene, anchored to the +45° reference mean with adaptation exponent 0.4 capped at 32×, followed by a luminance-only tone curve and gamut compression. The output is linear sRGB. These constants are a documented display policy, not a measurement of the current sky.

The 0.15.1 preview used a fixed N/E/S/W/N panorama, with the same reference and exposure also supplying timeline colors. Its decorative scenery was illustrative. The final compact editor retains the timeline color model and removes that panorama. Source and data licensing evidence remains recorded in [Third-Party Notices](../../THIRD_PARTY_NOTICES.md) and [the license inventory](../../licenses/inventory.json).

### Native display-chain correction experiment (superseded, unshipped)

A same-window native diagnostic subsequently found that the `.linear` Canvas path drawing a `.device` `MeshGradient` through `.style` did not produce the intended output encoding on macOS 27.0.1 (26A434), built with Xcode 27.1 / macOS SDK 27.0. A uniform linear value of 0.18 appeared near 0.180 instead of the expected sRGB 0.461, while adjacent native controls passed. The earlier `ImageRenderer` test passed for that same primitive, so it had not validated the displayed window. Changing Canvas to nonlinear corrected the uniform patches but produced a black-to-white midpoint near 0.502 instead of the intended linear-light midpoint near 0.735.

An explicitly tagged Float32 linear-sRGB `CGImage` composited by the linear Canvas passed the isolated uniform and ramp comparisons. The experimental correction used 275 mapped sky samples to produce a bounded 192 × 128 image, retaining only the latest solar input/image and the existing vector scenery. It preserved the atmospheric data, exposure policy and solar-event calculations. This focused display-path experiment was superseded by removing the landscape; it is not a new renderer in the final product.

Native diagnostics and offscreen tests exercise different paths. The experiment's captures and measurements remain historical diagnostics. The general lesson is to validate the actual native display path when making color claims, as reflected in [Development](../DEVELOPMENT.md#solar-timeline-color-acceptance); the removed panorama's dedicated probe is no longer an ongoing acceptance procedure.

A further native visual review distinguished pale horizon sky from an overly bright decorative water strip. At solar altitude 44°, the reference's sunward display luminance rose smoothly from approximately 0.448 at 7° viewing elevation to 0.553 at 0°; no singular spike was found. The old scenery spread one sunward sky sample across the entire water surface. A revised illustration used dark surface colors under shared mean-sky illumination and removed the separate invented solar glow/glints. Both scenery versions were superseded by the final removal; neither was a water-reflection simulation.

Build, numerical-comparison, rendering, performance and installation outcomes belong in the exact candidate's local validation records. This source follow-up does not declare those acceptance checks complete. The sections below preserve the October 18 research findings and uncertainties as they stood before implementation; current behavior is owned by [Architecture](../ARCHITECTURE.md) and current acceptance requirements by [Development](../DEVELOPMENT.md#solar-timeline-color-acceptance).

## Original recommendation (superseded)

Keep the existing astronomical position calculation and replace the hand-authored sky color response with a small, offline representation derived from a documented atmospheric reference. The strongest practical precedent is Stellarium's **Lightweight Skylight Model**: it samples a physical renderer into compact meshes and interpolates them at runtime. Phonto should adopt that separation of expensive reference generation from inexpensive presentation, while retaining its SwiftUI editor and on-demand rendering.

This is a proposed direction, not an implemented or validated fix. It should improve the consistency of twilight color, direction and darkening under an explicit reference atmosphere. It cannot reconstruct the current sky outside a particular window from location and time alone. Exposure and display mapping must be designed alongside the sky model; changing only the solar algorithm will not correct a bright illustrative palette.

## October 18 source baseline

[SolarPositionCalculator.swift](../../macos/PhontoApp/Sources/PhontoCore/SolarPositionCalculator.swift) computes geometric solar-center altitude with NOAA/Meeus equations. Its documented omissions include atmospheric refraction, terrain and observer elevation. Absolute UTC time and east-positive longitude determine the physical position; the location timezone selects calendar-day boundaries. Static inspection found no obvious longitude-sign or DST error. Existing NOAA/NREL reference tests are present in [SolarPositionTests.swift](../../macos/PhontoApp/Tests/PhontoCoreTests/SolarPositionTests.swift), but they were not run here. Their existence does not prove the reported screen state or numerical accuracy on this occasion.

The visual response is independently authored in [SolarSkyStyle.swift](../../macos/PhontoApp/Sources/PhontoManager/Views/SolarSkyStyle.swift). These are literal RGB palette values, not measured sky radiance:

| Solar altitude | Sky top RGB | Horizon RGB |
| --- | --- | --- |
| −6° | (0.17, 0.26, 0.42) | (0.80, 0.52, 0.43) |
| −12° | (0.08, 0.13, 0.28) | (0.36, 0.35, 0.45) |
| −18° | (0.04, 0.065, 0.16) | (0.15, 0.20, 0.32) |
| −24° and below | (0.025, 0.045, 0.095) | (0.085, 0.12, 0.20) |

The horizon glow followed `0.48 * exp(-((altitude + 1.5) / 10)^2)`. The former `SolarSkyPreview.swift`, retained in the historical source archives, drew that glow at the horizon separately from the clipped solar disc, including a warm secondary glow. Therefore hiding the disc did not remove horizon brightness. Clouds, terrain, water and stars had their own authored opacity curves. The October 18 `SolarTimelineDay.swift` labeled “night” only below −18° and used a single faint-light category from −18° to −6°.

The illustrative palette could explain the discrepancy. The exact cause remains uncertain without the selected preview position, displayed time and effective location. The October 18 renderer used neither automatic exposure nor live weather input. See [solar presentation architecture](../ARCHITECTURE.md) for the current model.

## Most relevant precedent: Stellarium lightweight atmosphere

The [current Stellarium guide source](https://github.com/Stellarium/stellarium/blob/master/guide/ch_skylight.tex) identifies this model as introduced in 26.2 and the default in 26.3. It uses meshes generated from ShowMySky, assumes sea level and a fixed atmosphere, simplifies the solar aureole, and lacks the full model's eclipse behavior and atmospheric controls. These constraints resemble a small reference preview more closely than a configurable game engine.

[Introduction PR #4961](https://github.com/Stellarium/stellarium/pull/4961) records the author's motivation: improve the older sky appearance while avoiding full ShowMySky's cost on weaker computers. The author [confirms the mesh comes from a ShowMySky render](https://github.com/Stellarium/stellarium/pull/4961#issuecomment-4643360505). This is direct implementation evidence; a maintainer's reported frame rate is not a benchmark for Phonto or Apple hardware.

GitHub's [atmosphere-directory metadata](https://api.github.com/repos/Stellarium/stellarium/contents/atmosphere) reports `lightweight.amsh` as **933,016 bytes**, approximately 0.89 MiB, with blob SHA `1c6ccf29882375472017b34762849a3ecafe5f8f`. This is the stored mesh size, not the renderer's complete memory footprint. [AtmosphereLightweight.cpp](https://github.com/Stellarium/stellarium/blob/master/src/core/modules/AtmosphereLightweight.cpp) loads solar-elevation layers, separates xy chromaticity from Y luminance, interpolates adjacent layers, and applies display tone reproduction. Its OpenGL resources should not be copied into a small SwiftUI preview without evaluating their need. The binary mesh was not downloaded or decoded; its exact minimum solar elevation and radiometric error remain unverified here.

[CalcMySky](https://github.com/10110111/CalcMySky), the underlying reference, extends Bruneton's scattering approach for daytime and twilight. It assumes spherical symmetry, so localized clouds are outside that model. Its precomputation tool and display library are separate components. This demonstrates the useful architecture; it does not make the reference atmosphere a weather forecast.

## Model alternatives and their actual domains

| Model | Evidence and limits | Suitability for Phonto |
| --- | --- | --- |
| **Bruneton 2017** | Supports a solar spectrum, ozone absorption, custom density profiles and spectral-to-display conversion. The reference implementation includes tests and spectral reference comparisons. [Author documentation](https://ebruneton.github.io/precomputed_atmospheric_scattering/) | Strong candidate for offline reference generation; direct C++/OpenGL integration adds unnecessary machinery unless a prototype proves otherwise. |
| **Hillaire 2020** | Uses low-resolution lookup textures and an approximation of multiple scattering. The author's presentation includes Rayleigh, Mie and ozone components and explains the importance of multiple scattering around sunset. [Author slides](https://blog.selfshadow.com/publications/s2020-shading-course/hillaire/s2020_pbs_hillaire_slides.pdf) | Useful efficient-rendering reference, especially if dynamic atmospheric parameters become a requirement. The [official repository](https://github.com/sebh/UnrealEngineSkyAtmosphere) is a Windows/DX11 research example, not a Swift package. |
| **Hošek–Wilkie 2012/2013** | The original paper explicitly excludes solar elevations below 0° in §5.2, despite improving sunsets while the Sun is above the horizon. [Original paper](https://cgg.mff.cuni.cz/projects/SkylightModelling/HosekWilkie_SkylightModel_SIGGRAPH2012_Preprint_lowres.pdf) | A daytime model cannot independently solve Phonto's deeper twilight and night transition. Avoid extrapolating its coefficients below their fitted domain. |
| **Prague 2021/2022** | Adds post-sunset spectral radiance, attenuation and richer atmospheric profiles. The official implementation supports solar elevations **−4.2° to 90°**; its published ground-level dataset is **103 MB**, full dataset **2.2 GB**. [Official repository](https://github.com/PetrVevoda/pragueskymodel) | Valuable reference for early twilight, but neither its supported range nor dataset size fits this complete problem well. It does not cover −6°, −12° or −18° by itself. |

Bruneton's [model API](https://ebruneton.github.io/precomputed_atmospheric_scattering/atmosphere/model.h.html) makes the lower twilight limit configurable through maximum solar zenith angle, and relates the useful range to exposure. Its [demo configuration](https://ebruneton.github.io/precomputed_atmospheric_scattering/atmosphere/demo/demo.cc.html) chooses **102° with half precision and 120° otherwise**, corresponding to solar elevations of **−12° and −30°**. A default half-precision bake therefore must not be assumed to cover astronomical twilight. A Phonto reference must explicitly cover at least −18°, with adequate numerical precision and separately checked accuracy. Supported domain alone proves neither twilight fidelity nor a universal human-visibility boundary. Higher spectral sampling increases precomputation time without proportionately expanding the final lookup representation.

The [Prague paper](https://cgg.mff.cuni.cz/wp-content/uploads/2021/05/atmo_model-1.pdf) also demonstrates why ozone, aerosol profiles and view direction matter to twilight appearance. More complex modeling still requires choosing atmospheric inputs. A named physical model alone does not establish a faithful prediction of today's local sky.

## Exposure, color handling and observational limits

Keep physical light output, display mapping and actual observation as separate concerns. [Stellarium's tone reproducer API](https://stellarium.org/doc/head/classStelToneReproducer.html) separates scene luminance, adaptation and display properties. [Epic's auto-exposure documentation](https://dev.epicgames.com/documentation/en-us/unreal-engine/auto-exposure-in-unreal-engine) describes mapping an estimated scene brightness toward middle gray. That can keep a diminishing sky visible. Current Phonto instead controls its displayed colors directly through illustration parameters; automatic camera compensation is absent and cannot explain its reported mismatch.

In an [Unreal forum explanation](https://forums.unrealengine.com/t/ue-4-24-new-sun-and-sky-system-exposure/135145), Hillaire discusses exposure as part of interpreting physically based lighting. A historical [Chaos developer discussion](https://forums.chaos.com/t/corona-suns-colour-at-extreme-angles/127661) illustrates how clipping HDR channels can turn a strongly red signal yellow. These support preserving light ratios until a deliberate display transform, not copying a renderer's default exposure curve uncritically.

Current `SolarSkyRGB.blended` interpolates numeric RGB components directly. Switching the Canvas to [linear color rendering](https://developer.apple.com/documentation/swiftui/colorrenderingmode/linear) would not retroactively make those palette values physical or remove the authored glow. Correct conversion and interpolation need an end-to-end color contract; linear-light interpolation can also produce brighter intermediate results. [PBRT's image utilities](https://www.pbr-book.org/4ed/Utilities/Images) provide a reference for distinguishing stored encoding from linear values.

[USNO's twilight definitions](https://aa.usno.navy.mil/faq/RST_defs) distinguish astronomical thresholds from actual illumination, which varies with weather and horizon conditions. There is no defensible universal rule that every preview must be black at −6° or −12°. View direction matters too: [NASA describes](https://science.nasa.gov/resource/whats-up-april-2021-video/) the antisolar Earth shadow and Belt of Venus. A small scene should represent a stated viewing relationship rather than color its entire horizon equally.

Photos need controlled exposure and white balance to serve as references. Automatic processing is a confounder: [Apple documents](https://support.apple.com/en-ca/guide/iphone/iph1a3c5b4c3/27/ios/27) that iPhone Night mode produces brighter low-light photos. A vivid long-exposure image cannot establish what an observer saw from a lit room. Display brightness, ambient light, color adaptation, cloud cover and local obstructions remain outside a time-and-coordinate-only model.

## What community reports add

A [Reddit wallpaper-rendering discussion](https://www.reddit.com/r/GraphicsProgramming/comments/1wzmyen/how_do_you_accurately_performantly_model_the/) raises a closely related accuracy-versus-power problem and discusses photographed gradients and Bruneton/Hillaire approaches. Individual implementation success does not establish either photometric accuracy or a transferable runtime budget.

A [Godot twilight discussion](https://forum.godotengine.org/t/simulating-twilight-with-physicalskymaterial/110561) reports difficulties reproducing twilight with a physical sky material. It is a firsthand symptom report, not a verified diagnosis for Phonto. Likewise, [Stellarium issue #4291](https://github.com/Stellarium/stellarium/issues/4291) reports stars appearing too early around deeper twilight; it is evidence of an unresolved appearance concern, not proof that a particular model solves perception perfectly. Freezing or remapping the real Sun's altitude to make colors attractive would compromise the meaning of Phonto's rule editor.

## Proposed implementation boundary and validation

The following design is proposed, not measured:

1. Retain `SolarPositionCalculator` as the source of altitude/direction and preserve stored trigger semantics. Add a pure presentation lookup indexed by physical solar altitude and viewing relationship. Neither drawing nor dragging may request location, activate wallpaper or write automation state.
2. Generate a compact reference dataset offline from an explicitly recorded atmosphere, observer altitude, ground albedo, solar spectrum and scattering configuration. Define view elevation and azimuth relative to the Sun explicitly. Sample twilight more densely where reference colors change quickly. Keep chromaticity and brightness information, with enough directional samples to distinguish the solar and antisolar horizon.
3. Choose and document a bounded display mapping that preserves evening darkening. Do not normalize every sky sample to the same brightness. Fit the lightweight presentation to reference output using the same transform; do not mix photographed sRGB gradients with unconverted radiance.
4. Reuse the result for both the preview and timeline palette. Preserve continuous scrubbing, Reduce Motion, and the absence of an idle rendering timer. Cache immutable reference data; recompute only when relevant inputs change. Decide between Canvas gradients/mesh or a narrow shader after measuring a prototype.
5. Keep terrain and decorative details visibly subordinate to the sky. Clouds, stars and water need a declared illustrative policy unless their illumination is also derived from the same reference. Remove or replace the old arbitrary orange glow when adopting the reference to avoid counting the same atmospheric light twice.

Before adoption, verify source and data provenance separately. Bruneton's [license](https://github.com/ebruneton/precomputed_atmospheric_scattering/blob/master/LICENSE) is BSD-3-Clause; Hillaire's [example license](https://github.com/sebh/UnrealEngineSkyAtmosphere/blob/master/LICENSE) is MIT; Prague's repository identifies Apache-2.0. Stellarium's lightweight source header says GPL-2.0-or-later. The inspected [CalcMySky renderer header](https://github.com/10110111/CalcMySky/blob/master/ShowMySky/AtmosphereRenderer.cpp) permits GPL version 2 or, optionally, version 3. These are observations, not a blanket compatibility or redistribution conclusion.

For Stellarium's mesh, this research has not established a separate data license, exact generation configuration or published generator sufficient to reproduce the file. The author [discussed a future public generator](https://github.com/Stellarium/stellarium/pull/4961#issuecomment-4644747553) when introducing it. Confirm these points before copying code or data; record exact revisions and required notices. Dependencies or heavy generation work remain subject to the repository's authorization rules.

Validation should compare fixed-altitude samples across daylight, sunset and the full twilight range, including held-out angles absent from the bake and opposite viewing directions. Compare against an independent reference under identical assumptions and display mapping; retain HDR or linear values as well as final screenshots. Review transitions for banding, clipping, excessive glow and discontinuities. Measure drag latency, memory, package growth and idle activity on the supported Mac. Then obtain a controlled visual acceptance pass, acknowledging that matching one window on one evening cannot validate all weather conditions. None of these checks has been executed in this research task.
