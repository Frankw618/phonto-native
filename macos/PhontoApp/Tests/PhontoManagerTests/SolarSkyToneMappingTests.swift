import AppKit
import Testing
@testable import PhontoManager

struct SolarSkyToneMappingTests {
    private func luminance(_ rgb: SolarSkyRGB) -> Double {
        0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue
    }

    @Test func fixedExposureMapsPhysicalLuminanceWithoutChangingInGamutColorRatios() {
        // This reference sets exposure to one, independently of the test inputs.
        let mapping = SolarSkyToneMapping(meanLuminance: 1 / 3,
                                         daylightMeanLuminance: 1 / 3)
        #expect(abs(mapping.exposure - 1) < 1e-12)
        let neutral = mapping.map(linearRed: 1, green: 1, blue: 1, luminance: 1)
        #expect(abs(neutral.red - 0.5) < 1e-12)
        #expect(neutral.red == neutral.green && neutral.green == neutral.blue)

        let input = SolarSkyRGB(0.4, 0.2, 0.1)
        let result = mapping.map(linearRed: input.red, green: input.green,
                                 blue: input.blue, luminance: luminance(input))
        #expect(abs(result.red / result.green - 2) < 1e-12)
        #expect(abs(result.green / result.blue - 2) < 1e-12)
    }

    @Test func exposureRemainsBoundedAndDoesNotNormalizeDarkerSkiesBackToDaylight() {
        let daylight = SolarSkyToneMapping(meanLuminance: 1_000, daylightMeanLuminance: 1_000)
        let darker = SolarSkyToneMapping(meanLuminance: 10, daylightMeanLuminance: 1_000)
        let night = SolarSkyToneMapping(meanLuminance: 0, daylightMeanLuminance: 1_000)
        let dayColor = daylight.map(linearRed: 1_000, green: 1_000, blue: 1_000, luminance: 1_000)
        let darkColor = darker.map(linearRed: 10, green: 10, blue: 10, luminance: 10)
        #expect(darker.exposure > daylight.exposure)
        #expect(night.exposure <= daylight.exposure * 32 * (1 + 1e-12))
        #expect(luminance(darkColor) < luminance(dayColor) / 10,
                "A hundredfold physical decline must remain visibly darker after bounded adaptation")
        #expect(night.map(linearRed: 0, green: 0, blue: 0, luminance: 0) == SolarSkyRGB(0, 0, 0))
    }

    @Test func gamutCompressionPreservesMappedLuminanceInsteadOfClippingChannels() {
        let mapping = SolarSkyToneMapping(meanLuminance: 1 / 3,
                                         daylightMeanLuminance: 1 / 3)
        let input = SolarSkyRGB(1.4, -0.1, 0.4)
        let sourceLuminance = luminance(input)
        let result = mapping.map(linearRed: input.red, green: input.green,
                                 blue: input.blue, luminance: sourceLuminance)
        for component in [result.red, result.green, result.blue] {
            #expect((0...1).contains(component))
        }
        #expect(abs(luminance(result) - sourceLuminance / (1 + sourceLuminance)) < 1e-12)
        #expect(result.red > result.blue && result.blue > result.green)
    }

    @Test func radianceEntryPointRetainsAbsoluteBrightnessAndD65Neutrality() {
        let mapping = SolarSkyToneMapping(meanLuminance: 1 / 3,
                                         daylightMeanLuminance: 1 / 3)
        let bright = mapping.map(SolarSkyRadiance(chromaticityX: 0.3127,
                                                 chromaticityY: 0.3290, luminance: 1))
        let faint = mapping.map(SolarSkyRadiance(chromaticityX: 0.3127,
                                                chromaticityY: 0.3290, luminance: 0.001))
        #expect(abs(bright.red - bright.green) < 0.0003)
        #expect(abs(bright.green - bright.blue) < 0.0003)
        #expect(luminance(faint) < luminance(bright) / 100)
    }

    @Test func linearOutputReachesSwiftUIColorWithoutMissingOrDoubleEncoding() throws {
        let color = try #require(NSColor(SolarSkyRGB(0.5, 0.5, 0.5).color).usingColorSpace(.sRGB))
        // IEC sRGB's transfer function: linear 0.5 encodes to this value.
        #expect(abs(color.redComponent - 0.7353569830524495) < 0.0001)
        #expect(abs(color.greenComponent - color.redComponent) < 0.00001)
        #expect(abs(color.blueComponent - color.redComponent) < 0.00001)
    }

    @Test func invalidInputsAndVeryLargeRadianceNeverReachUndefinedDisplayComponents() {
        for mean in [-Double.infinity, .nan, -1, 0, 1e-300, 1e300, .infinity] {
            for reference in [-Double.infinity, .nan, -1, 0, 1e-300, 1_000, .infinity] {
                let mapping = SolarSkyToneMapping(meanLuminance: mean, daylightMeanLuminance: reference)
                #expect(mapping.exposure.isFinite && mapping.exposure > 0)
                for value in [-Double.infinity, .nan, -1, 0, 1e-300, 1, 1e300, .infinity] {
                    let rgb = mapping.map(linearRed: value, green: value, blue: value, luminance: value)
                    for component in [rgb.red, rgb.green, rgb.blue] {
                        #expect(component.isFinite && (0...1).contains(component))
                    }
                }
            }
        }
    }
}
