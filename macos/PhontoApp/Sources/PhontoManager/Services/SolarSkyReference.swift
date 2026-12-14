import Foundation

/// A solar-only clear-sky sample. Y is scene luminance in cd/m², not display RGB.
/// The compact reference and its derivation are recorded in Vendor/StellariumSkyReference.
struct SolarSkyRadiance: Equatable, Sendable {
    let chromaticityX: Double
    let chromaticityY: Double
    let luminance: Double

    static let zero = SolarSkyRadiance(chromaticityX: 0.3127, chromaticityY: 0.329, luminance: 0)

    /// CIE xyY to D65 linear sRGB. Keep negative/out-of-gamut channels until the
    /// display mapper applies one luminance-preserving gamut and exposure policy.
    var linearRGB: (red: Double, green: Double, blue: Double) {
        guard chromaticityX.isFinite, chromaticityY.isFinite, chromaticityY > 0,
              luminance.isFinite, luminance > 0 else { return (0, 0, 0) }
        let x = chromaticityX * luminance / chromaticityY
        let z = (1 - chromaticityX - chromaticityY) * luminance / chromaticityY
        return (3.2404542 * x - 1.5371385 * luminance - 0.4985314 * z,
                -0.9692660 * x + 1.8760108 * luminance + 0.0415560 * z,
                0.0556434 * x - 0.2040259 * luminance + 1.0572252 * z)
    }
}

/// Immutable, allocation-free sampling after one bounded resource decode.
/// Source mesh domain: solar altitude −18...90°, sea-level clear atmosphere.
/// Coordinates: view elevation 0...90°, azimuth relative to the Sun (0=toward it).
struct SolarSkyReference: Sendable {
    enum DecodeError: Error, Equatable {
        case invalidHeader
        case invalidDimensions
        case invalidLength
        case invalidAxis
        case invalidSample
    }

    private static let resourceBundleName = "PhontoApp_PhontoManager.bundle"

    // SwiftPM's generated Bundle.module accessor can trap before an optional
    // fallback runs if the whole resource bundle is absent. Resolve only local
    // bundle roots ourselves, so a damaged package fails closed instead.
    static let bundledResourceURL: URL? = {
        var roots = [Bundle.main.resourceURL, Bundle(for: ResourceBundleAnchor.self).resourceURL,
                     Bundle.main.bundleURL].compactMap { $0 }
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["PACKAGE_RESOURCE_BUNDLE_PATH"] ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"], !path.isEmpty {
            roots.insert(URL(fileURLWithPath: path, isDirectory: true), at: 0)
        }
        #endif
        return resolveResource(in: roots)
    }()

    static func resolveResource(in candidateRoots: [URL]) -> URL? {
        for root in candidateRoots where root.isFileURL {
            let url = root.lastPathComponent == resourceBundleName ? root :
                root.appendingPathComponent(resourceBundleName, isDirectory: true)
            guard let bundle = Bundle(url: url),
                  let resource = bundle.url(forResource: "solar-sky-reference", withExtension: "bin") else { continue }
            return resource
        }
        return nil
    }

    static let shared: SolarSkyReference? = {
        guard let url = bundledResourceURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? SolarSkyReference(data: data)
    }()

    let solarAltitudes: [Double]
    let relativeAzimuths: [Double]
    /// The mesh's view coordinate is sqrt(viewElevation / 90), retaining detail near the horizon.
    let viewCoordinates: [Double]
    private let logMeanLuminances: [Double]
    private let cells: [Cell]

    var sourceSolarAltitudeRange: ClosedRange<Double> { solarAltitudes[0]...solarAltitudes[solarAltitudes.count - 1] }
    var sampleCount: Int { cells.count }

    init(data: Data) throws {
        let decoded = try data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            guard bytes.count >= 20,
                  bytes.prefix(8).elementsEqual([0x50, 0x53, 0x4B, 0x59, 0x58, 0x59, 0x31, 0]),
                  reader.readUInt32(at: 8) == 1 else { throw DecodeError.invalidHeader }
            reader.offset = 12
            let solarCount = Int(reader.readUInt16())
            let azimuthCount = Int(reader.readUInt16())
            let viewCount = Int(reader.readUInt16())
            guard reader.readUInt16() == 0,
                  (2...256).contains(solarCount), (2...64).contains(azimuthCount),
                  (2...64).contains(viewCount) else { throw DecodeError.invalidDimensions }
            let cellCount = solarCount * viewCount * azimuthCount
            let expectedLength = 20 + 4 * (solarCount * 2 + azimuthCount + viewCount) + 8 * cellCount
            guard bytes.count == expectedLength, bytes.count <= 1_048_576 else { throw DecodeError.invalidLength }
            let solar = reader.readFloats(count: solarCount)
            let azimuth = reader.readFloats(count: azimuthCount)
            let view = reader.readFloats(count: viewCount)
            guard Self.validAxis(solar, lower: -18, upper: 90),
                  Self.validAxis(azimuth, lower: 0, upper: 180),
                  Self.validAxis(view, lower: 0, upper: 1) else { throw DecodeError.invalidAxis }
            let means = reader.readFloats(count: solarCount)
            guard means.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw DecodeError.invalidSample }
            var samples: [Cell] = []
            samples.reserveCapacity(cellCount)
            for _ in 0..<cellCount {
                let x = Float(reader.readUInt16()) / 65_535
                let y = Float(reader.readUInt16()) / 65_535
                let logY = reader.readFloat()
                guard x > 0, y > 0, x + y < 1, logY.isFinite, (-64...64).contains(logY) else {
                    throw DecodeError.invalidSample
                }
                samples.append(Cell(x: x, y: y, logLuminance: logY))
            }
            return (solar, azimuth, view, means.map(log2), samples)
        }
        solarAltitudes = decoded.0
        relativeAzimuths = decoded.1
        viewCoordinates = decoded.2
        logMeanLuminances = decoded.3
        cells = decoded.4
    }

    func sample(solarAltitudeDegrees solar: Double, viewElevationDegrees elevation: Double,
                relativeAzimuthDegrees azimuth: Double) -> SolarSkyRadiance {
        guard solar.isFinite, elevation.isFinite, azimuth.isFinite, solar > -24 else { return .zero }
        let s = bracket(solarAltitudes, value: solar)
        let v = bracket(viewCoordinates, value: sqrt(min(90, max(0, elevation)) / 90))
        let wrapped = abs(azimuth.truncatingRemainder(dividingBy: 360))
        let a = bracket(relativeAzimuths, value: min(wrapped, 360 - wrapped))
        let lower = angularSample(solarIndex: s.lower, view: v, azimuth: a)
        let upper = angularSample(solarIndex: s.upper, view: v, azimuth: a)
        let value = lower.interpolated(to: upper, fraction: s.fraction)
        return SolarSkyRadiance(chromaticityX: value.x, chromaticityY: value.y,
                                luminance: exp2(value.logLuminance) * Self.solarTail(at: solar))
    }

    /// Solid-angle weighted hemispherical mean of the same solar-only reference.
    /// It must not be used to normalize each frame to an equal display brightness.
    func meanLuminance(solarAltitudeDegrees solar: Double) -> Double {
        guard solar.isFinite, solar > -24 else { return 0 }
        let s = bracket(solarAltitudes, value: solar)
        let value = logMeanLuminances[s.lower] +
            (logMeanLuminances[s.upper] - logMeanLuminances[s.lower]) * s.fraction
        return exp2(value) * Self.solarTail(at: solar)
    }

    /// Explicit display extension below the source mesh domain. Solar residual
    /// fades continuously from −18° to zero at −24°; this does not model airglow,
    /// moonlight, artificial light, or claim physical twilight accuracy below −18°.
    private static func solarTail(at altitude: Double) -> Double {
        guard altitude < -18 else { return 1 }
        let fraction = min(1, max(0, (altitude + 24) / 6))
        return fraction * fraction * (3 - 2 * fraction)
    }

    private func angularSample(solarIndex: Int, view: Bracket, azimuth: Bracket) -> InterpolatedCell {
        let lower = cell(solar: solarIndex, view: view.lower, azimuth: azimuth.lower)
            .interpolated(to: cell(solar: solarIndex, view: view.lower, azimuth: azimuth.upper), fraction: azimuth.fraction)
        let upper = cell(solar: solarIndex, view: view.upper, azimuth: azimuth.lower)
            .interpolated(to: cell(solar: solarIndex, view: view.upper, azimuth: azimuth.upper), fraction: azimuth.fraction)
        return lower.interpolated(to: upper, fraction: view.fraction)
    }

    private func cell(solar: Int, view: Int, azimuth: Int) -> InterpolatedCell {
        let value = cells[(solar * viewCoordinates.count + view) * relativeAzimuths.count + azimuth]
        return InterpolatedCell(x: Double(value.x), y: Double(value.y), logLuminance: Double(value.logLuminance))
    }

    private struct Cell: Sendable {
        let x: Float
        let y: Float
        let logLuminance: Float
    }

    private struct InterpolatedCell {
        let x: Double
        let y: Double
        let logLuminance: Double

        func interpolated(to other: Self, fraction: Double) -> Self {
            Self(x: x + (other.x - x) * fraction, y: y + (other.y - y) * fraction,
                 logLuminance: logLuminance + (other.logLuminance - logLuminance) * fraction)
        }
    }

    private struct Bracket {
        let lower: Int
        let upper: Int
        let fraction: Double
    }

    private func bracket(_ axis: [Double], value: Double) -> Bracket {
        let value = min(axis[axis.count - 1], max(axis[0], value))
        var lower = 0, upper = axis.count - 1
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if value < axis[middle] { upper = middle } else { lower = middle }
        }
        return Bracket(lower: lower, upper: upper, fraction: (value - axis[lower]) / (axis[upper] - axis[lower]))
    }

    private static func validAxis(_ values: [Double], lower: Double, upper: Double) -> Bool {
        guard values.first == lower, values.last == upper else { return false }
        for index in values.indices {
            guard values[index].isFinite else { return false }
            if index > 0, values[index] <= values[index - 1] { return false }
        }
        return true
    }

    /// Called only after validating the full fixed-width layout length.
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        func readUInt32(at position: Int) -> UInt32 {
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: position, as: UInt32.self))
        }

        mutating func readUInt16() -> UInt16 {
            defer { offset += 2 }
            return UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }

        mutating func readFloat() -> Float {
            defer { offset += 4 }
            return Float(bitPattern: readUInt32(at: offset))
        }

        mutating func readFloats(count: Int) -> [Double] {
            var result: [Double] = []
            result.reserveCapacity(count)
            for _ in 0..<count { result.append(Double(readFloat())) }
            return result
        }
    }

    private final class ResourceBundleAnchor {}
}
