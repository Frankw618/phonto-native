// Regenerates the duplicate-frame regression input with public AVFoundation:
// 96 frames at 24 fps where every third frame repeats the previous picture.
// No downloads, external tools, private images, audio, or wallpaper catalog access.
// Uses the public macOS 26 writer API, also supported (deprecated) by SDK 27.
import AVFoundation
import CoreVideo
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let width = 640
let height = 360
let frames = 96
// Every third frame repeats the previous picture, like a frame-rate-converted source.
func contentIndex(_ frame: Int) -> Int { (frame * 2) / 3 }
let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_000_000]
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
    sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                 kCVPixelBufferWidthKey as String: width,
                                 kCVPixelBufferHeightKey as String: height])
writer.add(input)
if !writer.startWriting() {
    fputs("startWriting failed: \(String(describing: writer.error))\n", stderr)
    exit(1)
}
writer.startSession(atSourceTime: .zero)
for frame in 0..<frames {
    let picture = contentIndex(frame)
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
    for y in 0..<height {
        for x in 0..<width {
            let index = y * stride + x * 4
            let wave = (x + picture * 5 + y * 2) % 256
            let square = ((x + picture * 7) / 32 + (y + picture * 3) / 32) % 2 == 0
            pixels[index] = UInt8(wave)
            pixels[index + 1] = UInt8((y + picture * 4) % 256)
            pixels[index + 2] = square ? 210 : 35
            pixels[index + 3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    precondition(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 24)), "append failed")
}
input.markAsFinished()
writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: 24))
let completed = DispatchSemaphore(value: 0)
writer.finishWriting { completed.signal() }
precondition(completed.wait(timeout: .now() + 30) == .success, "finishWriting timed out")
precondition(writer.status == .completed, "finishWriting failed: \(String(describing: writer.error))")
