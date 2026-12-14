import AppKit
import Foundation
import Testing
@testable import PhontoManager

@Test @MainActor func nativeReorderPasteboardRoundTripPreservesItemAndSession() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let payload = ReorderDragPayload(id: "native-item", token: UUID())
    let writer = try #require(payload.pasteboardWriter())
    #expect(writer.types == [ReorderDragPayload.pasteboardType])
    #expect(pasteboard.writeObjects([writer]))
    #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == payload)
    #expect(payload.encodedData().map { $0.count <= ReorderDragPayload.maximumEncodedBytes } == true)
}

@Test @MainActor func nativeReorderPasteboardRejectsEmptyExternalAndMultipleItems() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == nil)
    let external = NSPasteboardItem()
    #expect(external.setString("External text", forType: .string))
    #expect(pasteboard.writeObjects([external]))
    #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == nil)

    pasteboard.clearContents()
    let payload = ReorderDragPayload(id: "native-item", token: UUID())
    let first = try #require(payload.pasteboardWriter())
    let second = try #require(payload.pasteboardWriter())
    #expect(pasteboard.writeObjects([first, second]))
    #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == nil)
    pasteboard.clearContents()
    let freshPayload = try #require(payload.pasteboardWriter())
    let freshExternal = NSPasteboardItem()
    #expect(freshExternal.setString("External text", forType: .string))
    #expect(pasteboard.writeObjects([freshPayload, freshExternal]))
    #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == nil)
}

@Test @MainActor func nativeReorderPasteboardRejectsMalformedAndOversizedData() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let oversized = Data(repeating: 32, count: ReorderDragPayload.maximumEncodedBytes + 1)
    for data in [Data(), Data("not JSON".utf8), Data("[]".utf8),
                 Data(#"{"id":"native-item","token":"not-a-uuid"}"#.utf8), oversized] {
        #expect(ReorderDragPayload.decode(data) == nil)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        #expect(item.setData(data, forType: ReorderDragPayload.pasteboardType))
        #expect(pasteboard.writeObjects([item]))
        #expect(ReorderDragPayload.readFrom(pasteboard: pasteboard) == nil)
    }
    let valid = ReorderDragPayload(id: "native-item", token: UUID())
    var padded = try #require(valid.encodedData())
    padded.append(Data(repeating: 32, count: ReorderDragPayload.maximumEncodedBytes + 1 - padded.count))
    #expect(ReorderDragPayload.decode(padded) == nil)
}

@Test @MainActor func nativeReorderPayloadBoundsUseUTF8BytesAndDoNotNormalizeIDs() throws {
    for id in ["", String(repeating: "a", count: ReorderDragPayload.maximumIDBytes + 1),
               String(repeating: "壁", count: ReorderDragPayload.maximumIDBytes / 3 + 1)] {
        let invalid = ReorderDragPayload(id: id, token: UUID())
        #expect(invalid.encodedData() == nil)
        #expect(invalid.pasteboardWriter() == nil)
        let unchecked = try JSONEncoder().encode(invalid)
        #expect(ReorderDragPayload.decode(unchecked) == nil)
    }
    let exact = ReorderDragPayload(id: String(repeating: "a", count: ReorderDragPayload.maximumIDBytes), token: UUID())
    let data = try #require(exact.encodedData())
    #expect(ReorderDragPayload.decode(data) == exact)
    let mixedCase = ReorderDragPayload(id: "Synthetic-Mixed-Case", token: UUID())
    let mixedData = try #require(mixedCase.encodedData())
    #expect(ReorderDragPayload.decode(mixedData) == mixedCase)
}

@Test func nativeReorderPasteboardTypeMatchesTheApplicationDeclaration() throws {
    var directory = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { directory.deleteLastPathComponent() }
    let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: directory.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
    let declarations = try #require(plist["UTExportedTypeDeclarations"] as? [[String: Any]])
    let declaration = try #require(declarations.first {
        $0["UTTypeIdentifier"] as? String == ReorderDragPayload.pasteboardType.rawValue
    })
    #expect(declaration["UTTypeConformsTo"] as? [String] == ["public.data"])
}
