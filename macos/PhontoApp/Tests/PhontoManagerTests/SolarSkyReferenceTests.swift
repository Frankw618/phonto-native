import CryptoKit
import Foundation
import Testing
@testable import PhontoManager

private let skyReferenceDigest = "cd9a4df35ef504ef8fd88af2f4159cb8f52bf066e63ae276f20dde78156a8cd1"
private let skySourceDigest = "64eb2df7e6382a3c60b05098368789b52d07b82bb03193793bf36a6182c065e9"

private func bundledSkyData() throws -> Data {
    try Data(contentsOf: #require(SolarSkyReference.bundledResourceURL))
}

private func skyDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func setSkyWord(_ value: UInt32, at offset: Int, in data: inout Data) {
    var littleEndian = value.littleEndian
    withUnsafeBytes(of: &littleEndian) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
}

struct SolarSkyReferenceTests {
    @Test func packageContainsThePinnedReferenceAndFullTwilightDomain() throws {
        let data = try bundledSkyData()
        #expect(data.count == 505_468 && data.count < 500 * 1024)
        #expect(skyDigest(data) == skyReferenceDigest)
        let reference = try #require(SolarSkyReference.shared)
        #expect(reference.sourceSolarAltitudeRange == -18...90)
        #expect(reference.solarAltitudes.count == 91)
        #expect(reference.relativeAzimuths.count == 33)
        #expect(reference.viewCoordinates.count == 21)
        #expect(reference.sampleCount == 63_063)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try Data(contentsOf: package.appendingPathComponent("Vendor/StellariumSkyReference/lightweight.amsh"))
        #expect(source.count == 933_016 && skyDigest(source) == skySourceDigest)
    }

    @Test func missingBundleOrMissingResourceReturnsNilWithoutTrapping() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-sky-bundle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(SolarSkyReference.resolveResource(in: []) == nil)
        #expect(SolarSkyReference.resolveResource(in: [root]) == nil)
        let bundle = root.appendingPathComponent("PhontoApp_PhontoManager.bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.phonto.sky-reference",
            "CFBundleName": "PhontoApp_PhontoManager", "CFBundlePackageType": "BNDL"], format: .xml, options: 0)
        try info.write(to: bundle.appendingPathComponent("Info.plist"))
        #expect(SolarSkyReference.resolveResource(in: [root]) == nil)
        // Foundation caches a Bundle's resource inventory. Construct a distinct
        // complete bundle before its first lookup; adding files to the already
        // queried empty bundle would test Foundation's cache, not our resolver.
        let completeRoot = root.appendingPathComponent("complete")
        let completeBundle = completeRoot.appendingPathComponent("PhontoApp_PhontoManager.bundle")
        let contents = completeBundle.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        let resource = resources.appendingPathComponent("solar-sky-reference.bin")
        try bundledSkyData().write(to: resource)
        #expect(SolarSkyReference.resolveResource(in: [root.appendingPathComponent("missing"), completeRoot]) == resource)
        #expect(SolarSkyReference.resolveResource(in: [completeBundle]) == resource)
    }

    @Test func decoderRejectsTruncationUnknownFormatAndUnboundedDimensions() throws {
        let data = try bundledSkyData()
        for length in [0, 1, 7, 19, 20, 24, data.count - 1] {
            #expect(throws: SolarSkyReference.DecodeError.self) { try SolarSkyReference(data: Data(data.prefix(length))) }
        }
        var badMagic = data; badMagic[0] = 0
        #expect(throws: SolarSkyReference.DecodeError.invalidHeader) { try SolarSkyReference(data: badMagic) }
        var future = data; setSkyWord(2, at: 8, in: &future)
        #expect(throws: SolarSkyReference.DecodeError.invalidHeader) { try SolarSkyReference(data: future) }
        var badCounts = data; badCounts[12] = 0; badCounts[13] = 0
        #expect(throws: SolarSkyReference.DecodeError.invalidDimensions) { try SolarSkyReference(data: badCounts) }
        var hugeCounts = data; hugeCounts[12] = 255; hugeCounts[13] = 255
        #expect(throws: SolarSkyReference.DecodeError.invalidDimensions) { try SolarSkyReference(data: hugeCounts) }
        var trailing = data; trailing.append(0)
        #expect(throws: SolarSkyReference.DecodeError.invalidLength) { try SolarSkyReference(data: trailing) }
    }

    @Test func decoderRejectsNonmonotonicAxesAndInvalidRadiometry() throws {
        let data = try bundledSkyData()
        var axis = data; setSkyWord(Float(-18).bitPattern, at: 24, in: &axis)
        #expect(throws: SolarSkyReference.DecodeError.invalidAxis) { try SolarSkyReference(data: axis) }
        var mean = data; setSkyWord(Float.nan.bitPattern, at: 600, in: &mean)
        #expect(throws: SolarSkyReference.DecodeError.invalidSample) { try SolarSkyReference(data: mean) }
        var chromaticity = data; chromaticity[964] = 0; chromaticity[965] = 0
        #expect(throws: SolarSkyReference.DecodeError.invalidSample) { try SolarSkyReference(data: chromaticity) }
        var luminance = data; setSkyWord(Float.infinity.bitPattern, at: 968, in: &luminance)
        #expect(throws: SolarSkyReference.DecodeError.invalidSample) { try SolarSkyReference(data: luminance) }
    }

    @Test func heldOutAnglesMatchIndependentlySampledOriginalTriangles() throws {
        // Source: pinned mesh SHA above, sampled by the offline barycentric
        // triangle evaluator in generate-reference.py. These points are absent
        // from the compact lattice; this is not a round-trip-only assertion.
        let fixtures: [(solar: Double, view: Double, azimuth: Double,
                        source: (Double, Double, Double), lookup: (Double, Double, Double))] = [
            (-7.238, 8.65, 67.875, (0.257288372178, 0.281363394247, 1.632014853055),
             (0.258101334957, 0.281754743224, 1.621988877985)),
            (-11.375, 2.83, 12.3, (0.370401502082, 0.396276771825, 0.730108681902),
             (0.372557869772, 0.395237437937, 0.701067785049)),
            (-3.875, 15.7, 153.2, (0.254534313999, 0.260916640343, 15.769002474977),
             (0.254083663501, 0.260538538891, 15.621801448251)),
            (33.3, 47.3, 42.7, (0.242493370273, 0.250565725731, 2020.104450312885),
             (0.242276082233, 0.250655913941, 2025.401389626829)),
            (-16.7, 0.075, 5.3, (0.527693867988, 0.412106563072, 0.004598292177),
             (0.522497583281, 0.413429502586, 0.004684494088))
        ]
        let reference = try #require(SolarSkyReference.shared)
        for fixture in fixtures {
            let value = reference.sample(solarAltitudeDegrees: fixture.solar, viewElevationDegrees: fixture.view,
                                         relativeAzimuthDegrees: fixture.azimuth)
            #expect(abs(value.chromaticityX - fixture.lookup.0) < 1e-7)
            #expect(abs(value.chromaticityY - fixture.lookup.1) < 1e-7)
            #expect(abs(value.luminance / fixture.lookup.2 - 1) < 1e-6)
            #expect(hypot(value.chromaticityX - fixture.source.0, value.chromaticityY - fixture.source.1) < 0.006)
            #expect(abs(value.luminance / fixture.source.2 - 1) < 0.05)
        }
    }

    @Test func hemisphereMeanPreservesTheAbsoluteTwilightDecline() throws {
        let reference = try #require(SolarSkyReference.shared)
        let fixtures = [(45.0, 3420.671179108), (0, 454.148677388), (-6, 3.757759674632),
                        (-12, 0.014337397554), (-18, 0.000041613206)]
        for (altitude, expected) in fixtures {
            let actual = reference.meanLuminance(solarAltitudeDegrees: altitude)
            #expect(abs(actual / expected - 1) < 1e-6)
        }
        let toward = reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 0, relativeAzimuthDegrees: 0)
        let away = reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 0, relativeAzimuthDegrees: 180)
        #expect(toward.luminance > away.luminance * 10)
        #expect(toward.chromaticityX > away.chromaticityX)
    }

    @Test func domainExtensionIsContinuousAndDoesNotInventNighttimeLight() throws {
        let reference = try #require(SolarSkyReference.shared)
        let edge = reference.sample(solarAltitudeDegrees: -18, viewElevationDegrees: 5, relativeAzimuthDegrees: 30)
        let middle = reference.sample(solarAltitudeDegrees: -21, viewElevationDegrees: 5, relativeAzimuthDegrees: 30)
        #expect(abs(middle.luminance / edge.luminance - 0.5) < 1e-12)
        #expect(abs(reference.meanLuminance(solarAltitudeDegrees: -21) /
                    reference.meanLuminance(solarAltitudeDegrees: -18) - 0.5) < 1e-12)
        for altitude in [-24.0, -30, -90] {
            #expect(reference.sample(solarAltitudeDegrees: altitude, viewElevationDegrees: 5, relativeAzimuthDegrees: 30) == .zero)
            #expect(reference.meanLuminance(solarAltitudeDegrees: altitude) == 0)
        }
        for altitude in reference.solarAltitudes + [-24] {
            let left = reference.sample(solarAltitudeDegrees: altitude - 1e-6, viewElevationDegrees: 5, relativeAzimuthDegrees: 30)
            let right = reference.sample(solarAltitudeDegrees: altitude + 1e-6, viewElevationDegrees: 5, relativeAzimuthDegrees: 30)
            #expect(abs(left.luminance - right.luminance) / max(1e-4, right.luminance) < 1e-4)
        }
    }

    @Test func angularWrappingClampingAndInvalidInputsAreFinite() throws {
        let reference = try #require(SolarSkyReference.shared)
        let base = reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 5, relativeAzimuthDegrees: 45)
        for azimuth in [-405.0, -45, 315, 405] {
            #expect(reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 5, relativeAzimuthDegrees: azimuth) == base)
        }
        for invalid in [Double.nan, .infinity, -.infinity] {
            #expect(reference.sample(solarAltitudeDegrees: invalid, viewElevationDegrees: 5, relativeAzimuthDegrees: 30) == .zero)
            #expect(reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: invalid, relativeAzimuthDegrees: 30) == .zero)
            #expect(reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 5, relativeAzimuthDegrees: invalid) == .zero)
            #expect(reference.meanLuminance(solarAltitudeDegrees: invalid) == 0)
        }
        let horizon = reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: 0, relativeAzimuthDegrees: 30)
        #expect(reference.sample(solarAltitudeDegrees: -6, viewElevationDegrees: -30, relativeAzimuthDegrees: 30) == horizon)
        let zenith = reference.sample(solarAltitudeDegrees: 90, viewElevationDegrees: 90, relativeAzimuthDegrees: 30)
        #expect(reference.sample(solarAltitudeDegrees: 180, viewElevationDegrees: 180, relativeAzimuthDegrees: 30) == zenith)
        let rgb = SolarSkyRadiance.zero.linearRGB
        #expect(rgb.red == 0 && rgb.green == 0 && rgb.blue == 0)
    }
}
