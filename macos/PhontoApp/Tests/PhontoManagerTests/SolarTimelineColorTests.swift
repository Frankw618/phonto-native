import Testing
@testable import PhontoManager

struct SolarTimelineColorTests {
    private func luminance(_ color: SolarSkyRGB) -> Double {
        0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
    }

    @Test func timelineColorsStayFiniteAndNormalizeInvalidAltitudeInputs() throws {
        try #require(SolarSkyStyle.referenceAvailable)
        for altitude in stride(from: -90.0, through: 90, by: 0.5) {
            let color = SolarSkyStyle.horizonColor(atAltitude: altitude)
            for component in [color.red, color.green, color.blue] {
                #expect(component.isFinite && (0...1).contains(component))
            }
        }
        let zero = SolarSkyStyle.horizonColor(atAltitude: 0)
        for altitude in [-Double.infinity, .nan, .infinity] {
            #expect(SolarSkyStyle.horizonColor(atAltitude: altitude) == zero)
        }
        #expect(SolarSkyStyle.horizonColor(atAltitude: -200) == SolarSkyStyle.horizonColor(atAltitude: -90))
        #expect(SolarSkyStyle.horizonColor(atAltitude: 200) == SolarSkyStyle.horizonColor(atAltitude: 90))
    }

    @Test func retainedTimelineHorizonColorsKeepTheirThreeDegreeSunwardMeaning() throws {
        try #require(SolarSkyStyle.referenceAvailable)
        // Independent numeric fixtures from the pinned v1 lookup at view
        // elevation 3 degrees and relative azimuth 0, using the unchanged
        // display policy. These retain the timeline's output when the scene
        // renderer is removed; they do not claim physical-sky ground truth.
        let fixtures: [(altitude: Double, expected: SolarSkyRGB)] = [
            (-6, .init(0.085977735072, 0.065612723862, 0.033523402883)),
            (0, .init(0.665601654502, 0.286533923784, 0.094134588944)),
            (45, .init(0.411641977963, 0.534182459167, 0.584578145558))
        ]
        for fixture in fixtures {
            let actual = SolarSkyStyle.horizonColor(atAltitude: fixture.altitude)
            #expect(abs(actual.red - fixture.expected.red) < 1e-6)
            #expect(abs(actual.green - fixture.expected.green) < 1e-6)
            #expect(abs(actual.blue - fixture.expected.blue) < 1e-6)
        }
    }

    @Test func eveningTimelineFadesWithoutCuttingOffCivilOrNauticalTwilight() throws {
        try #require(SolarSkyStyle.referenceAvailable)
        let altitudes = [45.0, 0, -3, -6, -9, -12, -18, -21, -24]
        let values = altitudes.map { luminance(SolarSkyStyle.horizonColor(atAltitude: $0)) }
        for (earlier, later) in zip(values, values.dropFirst()) {
            #expect(earlier > later, "The fixed clear-sky reference must retain its evening decline")
        }
        #expect(luminance(SolarSkyStyle.horizonColor(atAltitude: -6)) > 0)
        #expect(luminance(SolarSkyStyle.horizonColor(atAltitude: -12)) > 0)
        #expect(luminance(SolarSkyStyle.horizonColor(atAltitude: -18)) > 0)
        #expect(SolarSkyStyle.horizonColor(atAltitude: -24) == .black)
        #expect(SolarSkyStyle.horizonColor(atAltitude: -90) == .black)
    }

    @Test func timelineColorsAreContinuousAcrossReferenceKnotsAndTheNightTail() throws {
        let reference = try #require(SolarSkyReference.shared)
        for boundary in reference.solarAltitudes + [-24, -21] {
            let before = SolarSkyStyle.horizonColor(atAltitude: boundary - 1e-6)
            let after = SolarSkyStyle.horizonColor(atAltitude: boundary + 1e-6)
            #expect(abs(before.red - after.red) < 1e-4)
            #expect(abs(before.green - after.green) < 1e-4)
            #expect(abs(before.blue - after.blue) < 1e-4)
        }
    }
}
