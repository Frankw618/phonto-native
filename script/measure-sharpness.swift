// Frame sharpness probe for encoded wallpapers: prints the Laplacian variance
// of the luma at the requested times (higher is sharper). Usage:
//   xcrun swift script/measure-sharpness.swift VIDEO 0 0.5 2.0
// Compare an import against its source at the same times; the reference
// numbers are in docs/CHANGELOG.md (0.5.1, 0.5.2 and 0.7.1 entries).

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func sharpness(_ image: CGImage) -> Double {
    let w = image.width, h = image.height
    var gray = [UInt8](repeating: 0, count: w * h)
    let drawn = gray.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return -1 }
    var sum = 0.0, sumSq = 0.0, n = 0.0
    for y in 1..<(h - 1) {
        for x in 1..<(w - 1) {
            let c = Double(gray[y * w + x])
            let lap = 4 * c - Double(gray[y * w + x - 1]) - Double(gray[y * w + x + 1]) - Double(gray[(y - 1) * w + x]) - Double(gray[(y + 1) * w + x])
            sum += lap; sumSq += lap * lap; n += 1
        }
    }
    let mean = sum / n
    return sumSq / n - mean * mean
}

var args = Array(CommandLine.arguments.dropFirst())
var framesDirectory: URL?
if let index = args.firstIndex(of: "--frames-dir") {
    guard index + 1 < args.count else { fatalError("--frames-dir requires a directory") }
    framesDirectory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
    args.removeSubrange(index...index + 1)
}
guard args.count >= 2 else {
    fputs("Usage: measure-sharpness VIDEO SECONDS... [--frames-dir DIR]\n", stderr)
    exit(2)
}
let path = args[0]
if let framesDirectory { try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true) }
let asset = AVURLAsset(url: URL(fileURLWithPath: path))
let generator = AVAssetImageGenerator(asset: asset)
generator.requestedTimeToleranceBefore = .zero
generator.requestedTimeToleranceAfter = .zero
generator.appliesPreferredTrackTransform = true
for text in args.dropFirst() {
    guard let seconds = Double(text), seconds.isFinite, seconds >= 0 else {
        fputs("Frame times must be finite, nonnegative seconds\n", stderr)
        exit(2)
    }
    let (image, actual) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 240_000))
    let name = URL(fileURLWithPath: path).lastPathComponent
    print(String(format: "%@ requested=%.5f actual=%.5f %dx%d laplacian_var=%.1f", name, seconds, actual.seconds, image.width, image.height, sharpness(image)))
    if let framesDirectory {
        let url = framesDirectory.appendingPathComponent(String(format: "frame-%.5f.png", seconds))
        guard let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fatalError("Cannot create frame output") }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { fatalError("Cannot write frame output") }
    }
}
