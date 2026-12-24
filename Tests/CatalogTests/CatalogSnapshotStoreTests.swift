import Foundation
import Testing
@testable import Catalog

import Darwin

private func makeSnapshotFixture(in root: URL, name: String = "Fixture.app") throws -> (ApplicationRecord, ApplicationSource) {
    let bundleURL = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
    let modificationDate = (try FileManager.default.attributesOfItem(atPath: bundleURL.path)[.modificationDate] as? Date) ?? Date()
    let bundleID = "com.example.\(name.replacingOccurrences(of: ".app", with: "").lowercased())"
    let record = ApplicationRecord(
        id: StableAppID(bundleURL: bundleURL, bundleIdentifier: bundleID, teamIdentifier: nil),
        bundleIdentifier: bundleID,
        bundleURL: bundleURL,
        executableURL: nil,
        displayName: name,
        originalDisplayName: name,
        bundleVersion: nil,
        teamIdentifier: nil,
        category: nil,
        sourceID: "fixture",
        isSystemProtected: false,
        isBackgroundOnly: false,
        isMenuBarApp: false,
        iconCacheKey: bundleID,
        canLaunch: false,
        canOpenNewInstance: true,
        lastSeenModificationDate: modificationDate
    )
    let source = ApplicationSource(id: "fixture", rootURL: root, recursive: true, priority: 0)
    return (record, source)
}

@Test func catalogSnapshotRoundTripsRecords() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let (record, _) = try makeSnapshotFixture(in: root)
    let data = try CatalogSnapshotStore.encode(records: [record])
    let decoded = try #require(CatalogSnapshotStore.decode(data))
    #expect(decoded == [record])
}

@Test func rustSnapshotJSONIsCompatibleWithSwiftCodable() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (original, _) = try makeSnapshotFixture(in: root, name: "日本 語.app")
    var rich = original
    rich.displayName = "家族 👨‍👩‍👧 \u{0} \""
    rich.executableURL = original.bundleURL.appendingPathComponent("Contents/MacOS/実行")
    rich.bundleVersion = "1.2.3"
    rich.teamIdentifier = "EXAMPLE"
    rich.category = "utility"
    rich.isSystemProtected = true
    rich.isMenuBarApp = true
    rich.lastSeenModificationDate = Date(timeIntervalSinceReferenceDate: -123.25)
    let records = [original, rich]
    let legacy = try JSONEncoder().encode(CatalogSnapshotStore.Snapshot(records: records))
    let decodedLegacy = try #require(CatalogSnapshotStore.decode(legacy))
    for _ in 0..<20 { _ = CatalogSnapshotStore.decode(legacy) }
    #expect(decodedLegacy == records)
    let rust = try CatalogSnapshotStore.encode(records: records)
    let decoded = try JSONDecoder().decode(CatalogSnapshotStore.Snapshot.self, from: rust)
    #expect(decoded.records == records)
    #expect(CatalogSnapshotStore.decode(Data("{\"version\":1,\"records\":[{}]}".utf8)) == nil)
    #expect(CatalogSnapshotStore.decode(Data("{\"version\":1.0,\"records\":[]}".utf8)) == [])
    #expect(CatalogSnapshotStore.decode(Data("{\"version\":2,\"records\":[]}".utf8)) == nil)
}

@Test func duplicateSourceIDsKeepTheFirstSourceWithoutTrapping() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let otherRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: otherRoot)
    }

    let (record, firstSource) = try makeSnapshotFixture(in: root)
    let duplicateSource = ApplicationSource(id: firstSource.id, rootURL: otherRoot, recursive: true, priority: 1)

    // The record lives under the first source's root, so it survives only if the first source wins.
    let valid = CatalogSnapshotStore.prune([record], sources: [firstSource, duplicateSource])
    #expect(valid == [record])
}

@Test func benchmarkSnapshotJSON() throws {
    guard ProcessInfo.processInfo.environment["LAUNCHPAD_BENCHMARK"] == "1" else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (fixture, _) = try makeSnapshotFixture(in: root)
    let records: [ApplicationRecord] = (0..<1000).map { index in
        var value = fixture
        value.id = StableAppID(snapshotValue: "id-\(index)")
        value.displayName = "アプリ \(index)"
        return value
    }
    let snapshot = CatalogSnapshotStore.Snapshot(records: records)
    var swiftData = Data()
    let swiftStart = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<10 { swiftData = try JSONEncoder().encode(snapshot) }
    let swiftEncode = DispatchTime.now().uptimeNanoseconds - swiftStart
    var rustData = Data()
    let rustStart = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<10 { rustData = try CatalogSnapshotStore.encode(records: records) }
    let rustEncode = DispatchTime.now().uptimeNanoseconds - rustStart
    let swiftDecodeStart = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<10 { #expect(try JSONDecoder().decode(CatalogSnapshotStore.Snapshot.self, from: swiftData).records.count == records.count) }
    let swiftDecode = DispatchTime.now().uptimeNanoseconds - swiftDecodeStart
    let rustDecodeStart = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<10 { #expect(CatalogSnapshotStore.decode(rustData)?.count == records.count) }
    let rustDecode = DispatchTime.now().uptimeNanoseconds - rustDecodeStart
    print("SNAPSHOT_BENCH records=1000 rounds=10 swift_encode_ns=\(swiftEncode) rust_encode_ns=\(rustEncode) swift_decode_ns=\(swiftDecode) rust_decode_ns=\(rustDecode)")
}

@Test func benchmarkCatalogMemory() throws {
    guard ProcessInfo.processInfo.environment["LAUNCHPAD_BENCHMARK"] == "1",
          let mode = ProcessInfo.processInfo.environment["LAUNCHPAD_MEMORY_MODE"] else { return }
    let count = Int(ProcessInfo.processInfo.environment["LAUNCHPAD_MEMORY_ITEMS"] ?? "1000") ?? 1000
    guard (1...10_000).contains(count) else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (fixture, _) = try makeSnapshotFixture(in: root)
    let records: [ApplicationRecord] = (0..<count).map { index in
        var value = fixture
        value.id = StableAppID(snapshotValue: "id-\(index)")
        value.displayName = "アプリ \(index)"
        return value
    }
    let snapshot = CatalogSnapshotStore.Snapshot(records: records)
    let input = mode.hasPrefix("decode") ? try JSONEncoder().encode(snapshot) : Data()
    func peak() -> Int {
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }
    let baseline = peak()
    var checksum = 0
    for _ in 0..<5 {
        switch mode {
        case "encode-swift": checksum += try JSONEncoder().encode(snapshot).count
        case "encode-rust": checksum += try CatalogSnapshotStore.encode(records: records, maximumRecords: count).count
        case "decode-swift": checksum += try JSONDecoder().decode(CatalogSnapshotStore.Snapshot.self, from: input).records.count
        case "decode-rust": checksum += CatalogSnapshotStore.decode(input, maximumRecords: count)?.count ?? 0
        default: return
        }
    }
    #expect(checksum > 0)
    print("MEMORY_BENCH scenario=catalog mode=\(mode) items=\(count) baseline_bytes=\(baseline) peak_bytes=\(peak())")
}

@Test func rustFileIOHonorsLimitsAndKeepsExistingFileOnFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("data")
    let bytes = Data([0, 255, 1, 2])
    #expect(RustFileIO.write(bytes, to: url))
    #expect(RustFileIO.read(url, limit: 3) == nil)
    #expect(RustFileIO.read(url, limit: 4) == bytes)
    #expect(!RustFileIO.write(bytes, to: root.appendingPathComponent("missing/data")))
    var first = try #require(RustFileIO.read(url))
    let second = first
    first[0] = 7
    #expect(second == bytes)
    #expect(RustFileIO.read(url) == bytes)
    #expect(RustFileIO.write(Data(), to: url))
    #expect(RustFileIO.read(url) == Data())
    #expect(RustFileIO.read(url, limit: -1) == nil)
}

@Test func benchmarkFileIO() throws {
    guard ProcessInfo.processInfo.environment["LAUNCHPAD_BENCHMARK"] == "1" else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let swiftURL = root.appendingPathComponent("swift")
    let rustURL = root.appendingPathComponent("rust")
    let bytes = Data(repeating: 0x5a, count: 256 * 1024)
    try bytes.write(to: swiftURL, options: .atomic)
    #expect(RustFileIO.write(bytes, to: rustURL))
    let startSwiftRead = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<30 { #expect((try Data(contentsOf: swiftURL)).count == bytes.count) }
    let swiftRead = DispatchTime.now().uptimeNanoseconds - startSwiftRead
    let startRustRead = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<30 { #expect(RustFileIO.read(rustURL)?.count == bytes.count) }
    let rustRead = DispatchTime.now().uptimeNanoseconds - startRustRead
    let startSwiftWrite = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<8 { try bytes.write(to: swiftURL, options: .atomic) }
    let swiftWrite = DispatchTime.now().uptimeNanoseconds - startSwiftWrite
    let startRustWrite = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<8 { #expect(RustFileIO.write(bytes, to: rustURL)) }
    let rustWrite = DispatchTime.now().uptimeNanoseconds - startRustWrite
    #expect(RustFileIO.read(rustURL) == bytes)
    print("IO_BENCH bytes=262144 reads=30 writes=8 swift_read_ns=\(swiftRead) rust_read_ns=\(rustRead) swift_write_ns=\(swiftWrite) rust_write_ns=\(rustWrite)")
}

@Test func catalogSnapshotPrunesDeletedBundles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let (record, source) = try makeSnapshotFixture(in: root)
    #expect(CatalogSnapshotStore.prune([record], sources: [source]).count == 1)

    try FileManager.default.removeItem(at: record.bundleURL)
    #expect(CatalogSnapshotStore.prune([record], sources: [source]).isEmpty)
}

/// An unmounted volume's apps must survive a restart, or the next scan — which
/// reads that source as unreadable and keeps what it already knows — has nothing
/// to keep, and the layout loses their places.
@Test func catalogSnapshotKeepsRecordsOfASourceThatIsNotMounted() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (record, source) = try makeSnapshotFixture(in: root)

    // The volume goes away: the root and everything under it.
    try FileManager.default.removeItem(at: root)

    #expect(CatalogSnapshotStore.prune([record], sources: [source]) == [record])
}

@Test func catalogSnapshotStillDropsADeletedAppOfASourceThatIsMounted() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (gone, source) = try makeSnapshotFixture(in: root, name: "Gone.app")
    let (kept, _) = try makeSnapshotFixture(in: root, name: "Kept.app")
    try FileManager.default.removeItem(at: gone.bundleURL)

    #expect(CatalogSnapshotStore.prune([gone, kept], sources: [source]) == [kept])
}

/// A bundle that is still there but has changed is not shown at once, and is not
/// forgotten either: the scanner keeps it as a fallback. Only a bundle that is
/// gone counts as uninstalled.
@Test func catalogSnapshotKeepsAChangedBundleAsAFallbackAndDropsAGoneOne() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let (fresh, source) = try makeSnapshotFixture(in: root, name: "Fresh.app")
    var changed = try makeSnapshotFixture(in: root, name: "Changed.app").0
    changed.lastSeenModificationDate = Date(timeIntervalSince1970: 0)
    let (gone, _) = try makeSnapshotFixture(in: root, name: "Gone.app")
    try FileManager.default.removeItem(at: gone.bundleURL)

    let classified = CatalogSnapshotStore.classify([fresh, changed, gone], sources: [source])

    #expect(classified.fresh == [fresh])
    #expect(classified.stale == [changed])
    #expect(CatalogSnapshotStore.prune([fresh, changed, gone], sources: [source]) == [fresh])
}

@Test func catalogSnapshotEncodingIsBounded() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let (record, _) = try makeSnapshotFixture(in: root)
    let data = try CatalogSnapshotStore.encode(records: Array(repeating: record, count: 4), maximumRecords: 2)
    let decoded = try #require(CatalogSnapshotStore.decode(data, maximumRecords: 2))
    #expect(decoded.count == 2)
}

/// An app in the folder that is itself a link (kept on another volume, or put there by a
/// package manager) resolves outside the folder. It was dropped from the snapshot, so the
/// grid opened without it at every launch until the scan had finished.
@Test func anAppThatIsALinkIsKeptInTheSnapshot() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let apps = base.appendingPathComponent("Applications", isDirectory: true)
    let elsewhere = base.appendingPathComponent("Store", isDirectory: true)
    try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let (target, _) = try makeSnapshotFixture(in: elsewhere, name: "Linked.app")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: target.bundleURL.path)
    let link = apps.appendingPathComponent("Linked.app")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target.bundleURL)
    let source = ApplicationSource(id: "fixture", rootURL: apps, recursive: true, priority: 0)
    var record = target
    record.bundleURL = link
    // What the scanner records: the link's own time.
    record.lastSeenModificationDate = try #require(try link.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)

    #expect(CatalogSnapshotStore.classify([record], sources: [source]).fresh == [record])
    var escaped = target
    escaped.sourceID = "fixture"
    #expect(CatalogSnapshotStore.classify([escaped], sources: [source]).fresh.isEmpty)
}

@Test func twoRecordsWithOneIdentifierDoNotReachTheGrid() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (record, source) = try makeSnapshotFixture(in: root)
    #expect(CatalogSnapshotStore.classify([record, record], sources: [source]).fresh == [record])
}

@Test func savingAnUnchangedSnapshotDoesNotWriteItAgain() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (record, source) = try makeSnapshotFixture(in: root)
    let url = root.appendingPathComponent("snapshot.json")
    func fileNumber() throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
    }
    CatalogSnapshotStore.save(records: [record], sources: [source], url: url)
    let first = try fileNumber()
    CatalogSnapshotStore.save(records: [record], sources: [source], url: url)
    #expect(try fileNumber() == first)
    var renamed = record
    renamed.displayName = "Renamed"
    CatalogSnapshotStore.save(records: [renamed], sources: [source], url: url)
    #expect(CatalogSnapshotStore.load(sources: [source], url: url) == [renamed])
}
