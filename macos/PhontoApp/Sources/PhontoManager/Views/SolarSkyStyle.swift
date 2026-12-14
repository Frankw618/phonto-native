import SwiftUI

/// Offline clear-sky colors for the native solar timeline. The physical
/// reference and bounded display exposure remain separate responsibilities.
enum SolarSkyStyle {
    static var referenceAvailable: Bool { SolarSkyReference.shared != nil }
    static let daylightMeanLuminance = SolarSkyReference.shared?
        .meanLuminance(solarAltitudeDegrees: 45) ?? 1

    static func horizonColor(atAltitude value: Double) -> SolarSkyRGB {
        guard let reference = SolarSkyReference.shared else { return .black }
        let altitude = value.isFinite ? min(90, max(-90, value)) : 0
        let mapping = SolarSkyToneMapping(meanLuminance: reference.meanLuminance(solarAltitudeDegrees: altitude),
            daylightMeanLuminance: daylightMeanLuminance)
        // Sample three degrees above the sunward horizon, preserving the
        // timeline's existing color meaning without constructing a sky scene.
        return mapping.map(reference.sample(solarAltitudeDegrees: altitude,
            viewElevationDegrees: 3, relativeAzimuthDegrees: 0))
    }
}

/// Components are linear-light sRGB; the native color bridge applies the
/// display encoding once when drawing the timeline.
struct SolarSkyRGB: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    static let black = SolarSkyRGB(0, 0, 0)

    init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red; self.green = green; self.blue = blue
    }

    var color: Color { Color(.sRGBLinear, red: red, green: green, blue: blue, opacity: 1) }
}
