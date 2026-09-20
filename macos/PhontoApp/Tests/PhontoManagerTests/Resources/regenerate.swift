// Manual fixture maintenance only. Tests never invoke an encoder or ffmpeg.
import Foundation
import CryptoKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let source = root.appendingPathComponent("solid-4s.mp4")
let target = root.appendingPathComponent("fragmented-duration.mp4")
let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-fixture-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let raw = temporary.appendingPathComponent("fragmented.mp4")
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", source.path,
                     "-map", "0:v:0", "-c:v", "copy", "-an", "-movflags",
                     "frag_keyframe+empty_moov+default_base_moof", raw.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else { fatalError("An existing ffmpeg is required for manual fixture regeneration") }
var bytes = [UInt8](try Data(contentsOf: raw))
func integer(_ offset: Int, count: Int = 4) -> UInt64 {
    precondition(offset >= 0 && offset + count <= bytes.count)
    return bytes[offset..<(offset + count)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
}
func put(_ offset: Int, _ value: UInt64) {
    precondition(value <= UInt32.max)
    for index in 0..<4 { bytes[offset + index] = UInt8((value >> (8 * (3 - index))) & 255) }
}
var movieTimescale: UInt64 = 1000
func visit(_ start: Int, _ end: Int) {
    var offset = start
    while offset < end {
        var size = Int(integer(offset)), header = 8
        let kind = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
        if size == 1 { size = Int(integer(offset + 8, count: 8)); header = 16 }
        if size == 0 { size = end - offset }
        precondition(size >= header && offset + size <= end)
        let payload = offset + header
        if ["moov", "trak", "mdia"].contains(kind) { visit(payload, offset + size) }
        if ["mvhd", "mdhd", "tkhd"].contains(kind) {
            precondition(bytes[payload] == 0, "Fixture recipe expects version-zero time boxes")
            if kind == "tkhd" { put(payload + 20, 4 * movieTimescale) }
            else {
                let timescale = integer(payload + 12)
                if kind == "mvhd" { movieTimescale = timescale }
                put(payload + 16, 4 * timescale)
            }
        }
        offset += size
    }
}
// Empty-table initial headers declare the same four seconds as the fragments.
// Some AVFoundation versions sum them to eight seconds; media remains four.
visit(0, bytes.count)
try Data(bytes).write(to: target, options: .atomic)
for file in [source, target] {
    let data = try Data(contentsOf: file)
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    print("\(file.lastPathComponent) \(data.count) bytes SHA-256 \(hash)")
}
