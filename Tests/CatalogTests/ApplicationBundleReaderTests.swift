import Foundation
import Testing
@testable import Catalog

/// Builds a minimal fake `.app` bundle on disk (Info.plist + executable bit)
/// so scanning logic can be tested without touching real system apps.
private func makeFixtureApp(
    named name: String,
    bundleIdentifier: String,
    in directory: URL,
    uiElement: Bool = false,
    backgroundOnly: Bool = false,
    multipleInstancesProhibited: Bool = false
) throws -> URL {
    let bundleURL = directory.appendingPathComponent("\(name).app")
    let contentsURL = bundleURL.appendingPathComponent("Contents")
    let macOSURL = contentsURL.appendingPathComponent("MacOS")
    try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

    var info: [String: Any] = [
        "CFBundleIdentifier": bundleIdentifier,
        "CFBundleDisplayName": name,
        "CFBundleName": name,
        "CFBundleShortVersionString": "1.0",
        "CFBundleExecutable": name,
        "CFBundlePackageType": "APPL"
    ]
    if uiElement { info["LSUIElement"] = true }
    if backgroundOnly { info["LSBackgroundOnly"] = true }
    if multipleInstancesProhibited { info["LSMultipleInstancesProhibited"] = true }

    let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))

    let executableURL = macOSURL.appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

    return bundleURL
}

@Test func scanFindsFixtureAppWithExpectedFields() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    _ = try makeFixtureApp(named: "FixtureApp", bundleIdentifier: "com.example.fixture", in: tempDir)

    let source = ApplicationSource(id: "fixture", rootURL: tempDir, recursive: false, priority: 0)
    let records = await ApplicationBundleReader.scan(source: source)

    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.bundleIdentifier == "com.example.fixture")
    #expect(record.displayName == "FixtureApp")
    #expect(record.sourceID == "fixture")
    #expect(record.canLaunch == true)
    #expect(record.isBackgroundOnly == false)
    #expect(record.canOpenNewInstance == true)
}

/// `Bundle` keeps its first answer for a path, so an app looked at while it was
/// being copied stayed missing until the launcher was opened again.
@Test func anAppSeenHalfCopiedIsReadOnceTheCopyIsDone() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let app = tempDir.appendingPathComponent("Copying.app")
    let contents = app.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    #expect(ApplicationBundleReader.record(for: app, sourceID: "s") == nil)

    _ = try makeFixtureApp(named: "Copying", bundleIdentifier: "com.example.copying", in: tempDir)
    let copied = try #require(ApplicationBundleReader.record(for: app, sourceID: "s"))
    #expect(copied.bundleIdentifier == "com.example.copying")
    #expect(copied.canLaunch)

    for language in ["en", "ja"] {
        let folder = contents.appendingPathComponent("Resources/\(language).lproj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("\"CFBundleDisplayName\" = \"Localized\";".utf8).write(to: folder.appendingPathComponent("InfoPlist.strings"))
    }
    let complete = try #require(ApplicationBundleReader.record(for: app, sourceID: "s"))
    #expect(complete.displayName == "Localized")
    #expect(complete.iconCacheKey != copied.iconCacheKey, "an icon drawn before Resources arrived must not stay")
}

/// Game shortcuts often carry no identifier, and macOS opens them all the same.
@Test func anAppWithoutAnIdentifierIsListedWhenItCanRun() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let app = try makeFixtureApp(named: "Game", bundleIdentifier: "unused", in: tempDir)
    let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Game"], format: .xml, options: 0)
    try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))

    let record = try #require(ApplicationBundleReader.record(for: app, sourceID: "s"))
    #expect(record.displayName == "Game")
    #expect(!BundleIdentifier.isSafeFileName(record.bundleIdentifier), "it must not name a data folder to remove")

    try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/MacOS/Game"))
    #expect(ApplicationBundleReader.record(for: app, sourceID: "s") == nil)
}

@Test func recursiveScanSkipsHiddenAndNestedApps() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let nested = root.appendingPathComponent("nested", isDirectory: true)
    let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
    let outer = try makeFixtureApp(named: "Outer", bundleIdentifier: "example.outer", in: nested)
    _ = try makeFixtureApp(named: "Inside", bundleIdentifier: "example.inside", in: outer)
    _ = try makeFixtureApp(named: "Hidden", bundleIdentifier: "example.hidden", in: hidden)
    _ = try makeFixtureApp(named: "Top", bundleIdentifier: "example.top", in: root)
    var hiddenByFlag = try makeFixtureApp(named: "Flagged", bundleIdentifier: "example.flagged", in: root)
    var values = URLResourceValues()
    values.isHidden = true
    try hiddenByFlag.setResourceValues(values)
    let recursive = ApplicationSource(id: "fixture", rootURL: root, recursive: true, priority: 0)
    let shallow = ApplicationSource(id: "fixture", rootURL: root, recursive: false, priority: 0)
    #expect(Set(await ApplicationBundleReader.scan(source: recursive).map(\.bundleIdentifier)) == ["example.outer", "example.top"])
    #expect(Set(await ApplicationBundleReader.scan(source: shallow).map(\.bundleIdentifier)) == ["example.top"])
}

@Test func backgroundOnlyAndMultipleInstanceFlagsAreRead() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    _ = try makeFixtureApp(
        named: "AgentApp",
        bundleIdentifier: "com.example.agent",
        in: tempDir,
        uiElement: true,
        multipleInstancesProhibited: true
    )

    let source = ApplicationSource(id: "fixture", rootURL: tempDir, recursive: false, priority: 0)
    let record = try #require(await ApplicationBundleReader.scan(source: source).first)

    #expect(record.isBackgroundOnly == false)
    #expect(record.isMenuBarApp == true)
    #expect(record.canOpenNewInstance == false)
}

@Test func backgroundOnlyAndMenuBarFlagsRemainIndependent() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    _ = try makeFixtureApp(
        named: "BackgroundAgent",
        bundleIdentifier: "com.example.background-agent",
        in: tempDir,
        backgroundOnly: true
    )

    let record = try #require(
        await ApplicationBundleReader.scan(
            source: ApplicationSource(id: "fixture", rootURL: tempDir, recursive: false, priority: 0)
        ).first
    )
    #expect(record.isBackgroundOnly == true)
    #expect(record.isMenuBarApp == false)
}

@Test func stableIDDiffersForSameBundleIdentifierAtDifferentPaths() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let subdirA = tempDir.appendingPathComponent("A")
    let subdirB = tempDir.appendingPathComponent("B")
    try FileManager.default.createDirectory(at: subdirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: subdirB, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    _ = try makeFixtureApp(named: "DupApp", bundleIdentifier: "com.example.dup", in: subdirA)
    _ = try makeFixtureApp(named: "DupApp", bundleIdentifier: "com.example.dup", in: subdirB)

    let recordA = try #require(ApplicationBundleReader.record(for: subdirA.appendingPathComponent("DupApp.app"), sourceID: "a"))
    let recordB = try #require(ApplicationBundleReader.record(for: subdirB.appendingPathComponent("DupApp.app"), sourceID: "b"))

    #expect(recordA.bundleIdentifier == recordB.bundleIdentifier)
    #expect(recordA.id != recordB.id)
}

@Test func stableIDIsDeterministicAcrossRepeatedReads() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let bundleURL = try makeFixtureApp(named: "StableApp", bundleIdentifier: "com.example.stable", in: tempDir)

    let first = try #require(ApplicationBundleReader.record(for: bundleURL, sourceID: "s"))
    let second = try #require(ApplicationBundleReader.record(for: bundleURL, sourceID: "s"))

    #expect(first.id == second.id)
}

/// Reading a bundle's code signature builds a `SecStaticCode` for it, which a
/// launch sample showed to be 626ms of a 636ms full scan — nearly the whole
/// thing, for apps that had not changed since the previous launch. A scan
/// carries forward what the last one learned, keyed on the bundle's
/// modification date.
@Test func aBundleThatHasNotChangedReusesTheKnownTeamIdentifier() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let bundleURL = try makeFixtureApp(named: "FixtureApp", bundleIdentifier: "com.example.fixture", in: tempDir)
    let modificationDate = try #require(
        (try? bundleURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    )

    // The fixture is unsigned, so anything non-nil coming back can only have
    // come from the carried-forward value.
    let known = [
        ApplicationBundleReader.signatureCacheKey(for: bundleURL): ApplicationBundleReader.KnownSignature(
            modificationDate: modificationDate,
            teamIdentifier: "CARRIEDFORWARD"
        )
    ]
    let reused = try #require(
        ApplicationBundleReader.record(for: bundleURL, sourceID: "s", knownSignatures: known)
    )
    #expect(reused.teamIdentifier == "CARRIEDFORWARD")
}

/// The date is what keeps that safe: a bundle replaced since the last scan
/// must be read again rather than inheriting the old identity, because the
/// team identifier feeds `StableAppID` and a wrong one silently turns an app
/// into a different app.
@Test func aBundleWithADifferentModificationDateIsReadAgain() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let bundleURL = try makeFixtureApp(named: "FixtureApp", bundleIdentifier: "com.example.fixture", in: tempDir)
    let known = [
        ApplicationBundleReader.signatureCacheKey(for: bundleURL): ApplicationBundleReader.KnownSignature(
            modificationDate: Date(timeIntervalSince1970: 0),
            teamIdentifier: "STALE"
        )
    ]
    let rescanned = try #require(
        ApplicationBundleReader.record(for: bundleURL, sourceID: "s", knownSignatures: known)
    )
    #expect(rescanned.teamIdentifier == nil, "a stale entry was reused for a bundle whose date did not match")

    // And a record with no entry at all behaves the same way.
    let fresh = try #require(ApplicationBundleReader.record(for: bundleURL, sourceID: "s"))
    #expect(fresh.id == rescanned.id)
}


/// Rewriting a file inside a bundle does not move the bundle folder's own
/// modification time, so a key made from that alone gave the same icon back after
/// the app's icon had changed.
@Test func theIconKeyChangesWhenOnlyTheInfoPlistIsRewritten() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let bundleURL = try makeFixtureApp(named: "FixtureApp", bundleIdentifier: "com.example.fixture", in: tempDir)
    let before = try #require(ApplicationBundleReader.record(for: bundleURL, sourceID: "s"))

    let infoPlist = bundleURL.appendingPathComponent("Contents/Info.plist")
    let bundleDate = try #require(
        (try? bundleURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
        ofItemAtPath: infoPlist.path
    )
    let after = try #require(ApplicationBundleReader.record(for: bundleURL, sourceID: "s"))

    #expect(after.lastSeenModificationDate == bundleDate, "the bundle folder's own date should not have moved")
    #expect(after.iconCacheKey != before.iconCacheKey)
}
