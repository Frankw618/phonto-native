// Deterministic six-second, 24 fps video with a two-second visual period.
// Generates only the requested synthetic fixture. No personal media or catalogs.
// Usage: xcrun swift generate-loop.swift OUTPUT.mp4
import AVFoundation
import CoreVideo
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let width = 640, height = 360, frames = 144
let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000]
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
    sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                 kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
writer.add(input)
precondition(writer.startWriting(), "startWriting failed: \(String(describing: writer.error))")
writer.startSession(atSourceTime: .zero)
for frame in 0..<frames {
    let deadline = Date().addingTimeInterval(30)
    while !input.isReadyForMoreMediaData {
        precondition(writer.status == .writing && Date() < deadline, "writer stopped or timed out")
        Thread.sleep(forTimeInterval: 0.001)
    }
    var allocated: CVPixelBuffer?
    precondition(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &allocated) == kCVReturnSuccess)
    let buffer = allocated!
    CVPixelBufferLockBaseAddress(buffer, [])
    let pixels = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let angle = Double(frame % 48) * 2 * .pi / 48
    let cosine = cos(angle), sine = sin(angle)
    let cx = Double(width) / 2 + 120 * cosine, cy = Double(height) / 2 + 70 * sine
    for y in 0..<height {
        for x in 0..<width {
            let p = y * stride + x * 4
            let wave = 100 + 35 * cosine + 30 * sine * (Double(x) / Double(width) - 0.5)
            let texture = ((x / 24 + y / 24) % 2) * 8
            let dx = Double(x) - cx, dy = Double(y) - cy
            let disk = dx * dx + dy * dy < 30 * 30 ? 45 : 0
            let luma = UInt8(max(0, min(255, Int(wave.rounded()) + texture + disk)))
            pixels[p] = luma; pixels[p + 1] = luma; pixels[p + 2] = luma; pixels[p + 3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    precondition(adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(frame) / 24, preferredTimescale: 24_000)), "append failed")
}
input.markAsFinished()
writer.endSession(atSourceTime: CMTime(seconds: 6, preferredTimescale: 24_000))
let completed = DispatchSemaphore(value: 0)
writer.finishWriting { completed.signal() }
precondition(completed.wait(timeout: .now() + 30) == .success, "finishWriting timed out")
precondition(writer.status == .completed, "finishWriting failed: \(String(describing: writer.error))")
