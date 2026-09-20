import Foundation
import Testing
@testable import PhontoCore

private func storageItemJSON(_ storage: String?, resourceState: String = "ready",
                             videoPath: String = #""/tmp/phonto-fixture/video.mov""#,
                             thumbnailPath: String = #""/tmp/phonto-fixture/thumbnail.png""#) -> String {
    let field = storage.map { #", "storage":\#($0)"# } ?? ""
    return #"{"id":"fixture-id","name":"示例壁纸","resource_state":"\#(resourceState)","selection":"not_selected","can_delete":true,"video_path":\#(videoPath),"thumbnail_path":\#(thumbnailPath)\#(field)}"#
}

private func decodeStorageItem(_ storage: String?) throws -> WallpaperItem {
    try JSONDecoder().decode(WallpaperItem.self, from: Data(storageItemJSON(storage).utf8))
}

private func decodeStorageList(_ item: String) throws -> BackendEvent {
    try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","items":[\#(item)]}"#.utf8))
}

@Test func managedStorageRetainsExactCountsAndFormatsFileSizes() throws {
    let item = try decodeStorageItem(#"{"video_bytes":1500000,"thumbnail_bytes":24000,"reclaimable_bytes":0}"#)
    let storage = try #require(item.storage)
    #expect(storage.videoBytes == 1_500_000)
    #expect(storage.thumbnailBytes == 24_000)
    #expect(storage.totalBytes == 1_524_000)
    #expect(storage.reclaimableBytes == 0)
    #expect(storage.formattedSize == "1.5 MB")
    #expect(storage.formattedVideoSize == "1.5 MB")
    #expect(storage.formattedThumbnailSize == "24 kB")
    #expect(storage.formattedReclaimableSize == expectedText("0 bytes", "0字节"))
    let roundTrip = try JSONDecoder().decode(WallpaperItem.self, from: JSONEncoder().encode(item))
    #expect(roundTrip.storage == storage)
}

@Test func managedStorageMissingAndNullRemainUnavailableForOlderHelpers() throws {
    for field in [nil, "null"] as [String?] {
        let item = try decodeStorageItem(field)
        #expect(item.storage == nil)
        try decodeStorageList(storageItemJSON(field)).validated(for: .list)
    }
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let event = try BackendEvent.decode(Data(contentsOf: root.appendingPathComponent("tests/fixtures/protocol/list-ready.json")))
    try event.validated(for: .list)
    #expect(try #require(event.items).allSatisfy { $0.storage == nil })
}

@Test func managedStorageSharedFixtureCoversLargeMissingUnsafeAndEmptyResources() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let event = try BackendEvent.decode(Data(contentsOf: root.appendingPathComponent("tests/fixtures/protocol/list-storage.json")))
    try event.validated(for: .list)
    let items = try #require(event.items)
    #expect(items.count == 5)
    let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    let large = try #require(byID["11111111-0000-5000-8000-000000000001"]?.storage)
    #expect(large.videoBytes == 5_368_709_243)
    #expect(large.thumbnailBytes == 1_048_576)
    #expect(large.totalBytes == 5_369_757_819)
    let partial = try #require(byID["11111111-0000-5000-8000-000000000002"])
    #expect(partial.resourceState == "missing")
    #expect(partial.storage?.videoBytes == 0 && partial.storage?.thumbnailBytes == 68_034)
    let missing = try #require(byID["11111111-0000-5000-8000-000000000003"])
    #expect(missing.resourceState == "missing" && missing.storage?.totalBytes == 0)
    let unsafe = try #require(byID["11111111-0000-5000-8000-000000000004"])
    #expect(unsafe.resourceState == "unsafe" && unsafe.storage == nil)
    #expect(unsafe.videoPath == nil && unsafe.thumbnailPath == nil)
    let empty = try #require(byID["11111111-0000-5000-8000-000000000005"])
    #expect(empty.resourceState == "ready" && empty.storage?.totalBytes == 0)
    #expect(items.compactMap(\.storage).allSatisfy { $0.reclaimableBytes == $0.totalBytes })
}

@Test func managedStorageMalformedObjectsAndByteCountsAreRejected() throws {
    for object in ["{}", "[]", "true", #""unknown""#,
                   #"{"video_bytes":1,"thumbnail_bytes":2}"#,
                   #"{"video_bytes":1,"reclaimable_bytes":0}"#,
                   #"{"thumbnail_bytes":2,"reclaimable_bytes":0}"#] {
        #expect(throws: DecodingError.self) { try decodeStorageItem(object) }
    }
    let fields = ["video_bytes", "thumbnail_bytes", "reclaimable_bytes"]
    for field in fields {
        for invalidValue in ["null", "-1", "1.5", "18446744073709551616", #""1""#, "true"] {
            let entries = fields.map { #""\#($0)":\#($0 == field ? invalidValue : "0")"# }.joined(separator: ",")
            #expect(throws: DecodingError.self) { try decodeStorageItem("{\(entries)}") }
        }
    }
}

@Test func managedStorageRejectsSumOverflowAndSafelyFormatsUnsignedMaximum() throws {
    #expect(throws: DecodingError.self) {
        try decodeStorageItem(#"{"video_bytes":18446744073709551615,"thumbnail_bytes":1,"reclaimable_bytes":0}"#)
    }
    let item = try decodeStorageItem(#"{"video_bytes":18446744073709551615,"thumbnail_bytes":0,"reclaimable_bytes":0}"#)
    let storage = try #require(item.storage)
    #expect(storage.totalBytes == UInt64.max)
    #expect(storage.formattedSize == expectedText("\(UInt64.max.formatted(.number.locale(AppLanguage.current.locale))) bytes", "\(UInt64.max.formatted(.number.locale(AppLanguage.current.locale))) 字节"))
    #expect(storage.formattedVideoSize == storage.formattedSize)
}

@Test func managedStorageListContractRejectsUnsafeLocationsAndExcessRecoveryEstimate() throws {
    let storage = #"{"video_bytes":1000,"thumbnail_bytes":20,"reclaimable_bytes":0}"#
    let badItems = [
        storageItemJSON(storage, resourceState: "unsafe"),
        storageItemJSON(storage, videoPath: "null"),
        storageItemJSON(storage, thumbnailPath: "null"),
        storageItemJSON(storage, videoPath: #""""#),
        storageItemJSON(storage, thumbnailPath: #""""#),
        storageItemJSON(#"{"video_bytes":1000,"thumbnail_bytes":20,"reclaimable_bytes":1021}"#)
    ]
    for item in badItems {
        let event = try decodeStorageList(item)
        #expect(throws: BackendFailure.self) { try event.validated(for: .list) }
    }
    // Missing managed files still have safe locations and known zero lengths.
    try decodeStorageList(storageItemJSON(#"{"video_bytes":0,"thumbnail_bytes":20,"reclaimable_bytes":0}"#,
                                         resourceState: "missing")).validated(for: .list)
    try decodeStorageList(storageItemJSON(nil, resourceState: "unsafe", videoPath: "null", thumbnailPath: "null"))
        .validated(for: .list)
    // Allow a future helper to reclaim some or all of the managed bytes.
    try decodeStorageList(storageItemJSON(#"{"video_bytes":1000,"thumbnail_bytes":20,"reclaimable_bytes":1020}"#))
        .validated(for: .list)
}
