import Foundation

/// Maps physical reference luminance to bounded, display-linear sRGB.
///
/// The atmosphere and this display policy have separate responsibilities:
/// https://stellarium.org/doc/head/classStelToneReproducer.html
/// One exposure serves every direction in a scene. Partial adaptation preserves
/// darkening instead of normalizing every solar layer to the same brightness.
/// The constants below are presentation choices, not atmospheric measurements.
struct SolarSkyToneMapping: Sendable {
    static let daylightDisplayLuminance = 0.25
    static let adaptationExponent = 0.4
    static let maximumExposureGain = 32.0
    private static let minimumDaylightMean = 0.000_001
    private static let fallbackDaylightMean = 1_000.0

    /// Applied to physical luminance before the luminance-only tone curve.
    let exposure: Double

    init(meanLuminance: Double, daylightMeanLuminance: Double) {
        let reference = daylightMeanLuminance.isFinite && daylightMeanLuminance > 0
            ? max(Self.minimumDaylightMean, daylightMeanLuminance)
            : Self.fallbackDaylightMean
        let mean = meanLuminance.isFinite ? max(0, meanLuminance) : reference
        let minimumRatio = pow(Self.maximumExposureGain, -1 / Self.adaptationExponent)
        let relativeMean = min(1, max(minimumRatio, mean / reference))
        let gain = pow(relativeMean, -Self.adaptationExponent)
        let daylightExposure = Self.daylightDisplayLuminance
            / (1 - Self.daylightDisplayLuminance) / reference
        exposure = daylightExposure * gain
    }

    func map(_ sample: SolarSkyRadiance) -> SolarSkyRGB {
        let rgb = sample.linearRGB
        return map(linearRed: rgb.red, green: rgb.green, blue: rgb.blue,
                   luminance: sample.luminance)
    }

    /// The supplied luminance must match the input linear RGB's CIE Y value.
    /// Terrain and water can use this path with their reflected radiance, keeping
    /// the same exposure as the sky. The returned components are not sRGB encoded;
    /// SolarSkyRGB.color supplies them to SwiftUI as `.sRGBLinear` exactly once.
    func map(linearRed: Double, green: Double, blue: Double, luminance: Double) -> SolarSkyRGB {
        guard luminance.isFinite, luminance > 0,
              linearRed.isFinite, green.isFinite, blue.isFinite else {
            return SolarSkyRGB(0, 0, 0)
        }
        let exposed = exposure * luminance
        let mappedLuminance = exposed.isFinite ? exposed / (1 + exposed) : 1
        let scale = mappedLuminance / luminance
        let red = linearRed * scale, green = green * scale, blue = blue * scale
        guard red.isFinite, green.isFinite, blue.isFinite else {
            return SolarSkyRGB(0, 0, 0)
        }

        // Compress chroma toward a neutral of equal luminance only when needed.
        // Independent channel clipping would change both brightness and hue.
        func chromaLimit(_ component: Double) -> Double {
            if component < 0 {
                return mappedLuminance / (mappedLuminance - component)
            } else if component > 1 {
                return (1 - mappedLuminance) / (component - mappedLuminance)
            }
            return 1
        }
        let chroma = min(chromaLimit(red), min(chromaLimit(green), chromaLimit(blue)))
        func bounded(_ component: Double) -> Double {
            min(1, max(0, mappedLuminance + chroma * (component - mappedLuminance)))
        }
        return SolarSkyRGB(bounded(red), bounded(green), bounded(blue))
    }
}
