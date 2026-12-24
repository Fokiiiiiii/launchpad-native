import Foundation
import Testing
@testable import Persistence


@Test func saveThenLoadRoundTrips() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var doc = LayoutDocument.empty
    doc.gridSettings.columns = 3
    doc.aliases[StableAppIdentifier(value: "abc")] = "My Alias"

    try await store.save(doc)
    let loaded = await store.load()

    #expect(loaded.gridSettings.columns == 3)
    #expect(loaded.aliases[StableAppIdentifier(value: "abc")] == "My Alias")
}

/// Every kind of field a layout holds, through `LayoutJSON` and back: non-ASCII text, a NUL inside
/// a string, dates either side of the reference date, optional nulls, and keys that are structs.
@Test func layoutJSONRoundTripsEveryKindOfField() throws {
    var document = LayoutDocument.empty
    let app = StableAppIdentifier(value: "app-日本")
    let folderID = FolderID(value: "folder-1")
    document.pages = [[.app(app), .folder(folderID)]]
    document.folders[folderID] = Folder(id: folderID, name: "仕事 👨‍👩‍👧", pages: [[.app(StableAppIdentifier(value: "inside"))]])
    document.aliases[app] = "別名\u{0}終"
    document.hiddenApplicationIDs = [StableAppIdentifier(value: "hidden")]
    document.dateAddedByID[app] = Date(timeIntervalSinceReferenceDate: -123.25)
    document.lastUsedByID[app] = Date(timeIntervalSinceReferenceDate: 123456.75)
    document.knownApplications[app] = KnownApplication(bundleIdentifier: "com.example", teamIdentifier: nil)
    document.triggerSettings.hotkeyModifierFlags = UInt.max
    document.triggerSettings.hotkeyKeyCode = UInt16.max
    document.triggerSettings.gestureConflictBackup = GestureConflictBackup(fingerCount: 4, values: ["absent": nil, "present": 2], valuesByFingerCount: [4: ["a": nil, "b": 1]], launchpadGestureValue: nil, launchpadGestureWasPresent: false, launchpadGestureCaptured: true)
    document.customSources = [CustomSourceConfig(id: "source", rootPath: "/tmp/日本 語", recursive: true, includeGlobs: ["*.app"], excludeGlobs: [], priority: -1, enabled: true)]

    let decoded = try LayoutJSON.decode(LayoutJSON.encode(document))

    #expect(decoded.pages == document.pages)
    #expect(decoded.folders == document.folders)
    #expect(decoded.aliases == document.aliases)
    #expect(decoded.hiddenApplicationIDs == document.hiddenApplicationIDs)
    #expect(decoded.dateAddedByID == document.dateAddedByID)
    #expect(decoded.lastUsedByID == document.lastUsedByID)
    #expect(decoded.knownApplications == document.knownApplications)
    #expect(decoded.triggerSettings == document.triggerSettings)
    #expect(decoded.customSources == document.customSources)
    #expect(decoded.gridSettings == document.gridSettings)
    #expect(throws: (any Error).self) { try LayoutJSON.decode(Data("{\"schemaVersion\":1}".utf8)) }
}

/// `GridModel` compares encodings to see whether anything changed and to check a backup, so the same
/// document has to give the same bytes every time, however many keys it has.
@Test func theSameDocumentEncodesToTheSameBytes() throws {
    var document = LayoutDocument.empty
    for index in 0..<50 {
        let id = StableAppIdentifier(value: "app-\(index)")
        document.aliases[id] = "別名 \(index)"
        document.dateAddedByID[id] = Date(timeIntervalSinceReferenceDate: Double(index))
        document.pages.append([.app(id)])
    }
    let first = try LayoutJSON.encode(document)
    for _ in 0..<10 { #expect(try LayoutJSON.encode(document) == first) }
}

/// After `load()` fell back to the backup, the damaged primary was copied over
/// that backup on the next save — so a failure while writing the new file left
/// nothing readable at all.
@Test func aDamagedPrimaryIsSetAsideInsteadOfReplacingTheGoodBackup() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var first = LayoutDocument.empty
    first.gridSettings.columns = 5
    try await store.save(first)
    var second = LayoutDocument.empty
    second.gridSettings.columns = 6
    try await store.save(second)

    try Data("not json".utf8).write(to: dir.appendingPathComponent("layout.json"))
    #expect(await store.load().gridSettings.columns == 5)

    var third = LayoutDocument.empty
    third.gridSettings.columns = 7
    try await store.save(third)

    let backup = try JSONDecoder().decode(
        LayoutDocument.self,
        from: Data(contentsOf: dir.appendingPathComponent("layout.lastknowngood.json"))
    )
    #expect(backup.gridSettings.columns == 5, "the good backup was replaced by the damaged file")
    #expect(await store.load().gridSettings.columns == 7)

    let setAside = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        .filter { $0.hasPrefix("layout.unreadable-") }
    #expect(setAside.count == 1)
}

@Test func dateAddedAndLastUsedRoundTrip() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var doc = LayoutDocument.empty
    let added = Date(timeIntervalSince1970: 1_700_000_000)
    let used = Date(timeIntervalSince1970: 1_750_000_000)
    doc.dateAddedByID[StableAppIdentifier(value: "abc")] = added
    doc.lastUsedByID[StableAppIdentifier(value: "abc")] = used

    try await store.save(doc)
    let loaded = await store.load()

    #expect(loaded.dateAddedByID[StableAppIdentifier(value: "abc")] == added)
    #expect(loaded.lastUsedByID[StableAppIdentifier(value: "abc")] == used)
}

@Test func round20SettingsFieldsRoundTrip() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var doc = LayoutDocument.empty
    doc.showsMenuBarIcon = false
    doc.showsHiddenAppsInSearch = true
    doc.backgroundMode = .wallpaper
    doc.glassMaterialIntensity = 0.62
    doc.blursWallpaper = false

    try await store.save(doc)
    let loaded = await store.load()

    #expect(loaded.showsMenuBarIcon == false)
    #expect(loaded.showsHiddenAppsInSearch == true)
    #expect(loaded.backgroundMode == .wallpaper)
    #expect(loaded.glassMaterialIntensity == 0.62)
    #expect(loaded.blursWallpaper == false)
}

/// Same regression class as `decodingADocumentSavedBeforeNewerFieldsExistedUsesSensibleDefaults`
/// below, for the 5 fields Round 20 added.
@Test func decodingADocumentSavedBeforeRound20FieldsExistedUsesSensibleDefaults() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    var doc = LayoutDocument.empty
    doc.gridSettings.columns = 9
    let encoded = try JSONEncoder().encode(doc)

    var json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    json.removeValue(forKey: "showsMenuBarIcon")
    json.removeValue(forKey: "showsHiddenAppsInSearch")
    json.removeValue(forKey: "backgroundMode")
    json.removeValue(forKey: "glassMaterialIntensity")
    json.removeValue(forKey: "blursWallpaper")
    json.removeValue(forKey: "wallpaperBlurRadius")
    json.removeValue(forKey: "returnToFirstPage")
    json.removeValue(forKey: "closeOnBackgroundClick")
    json.removeValue(forKey: "screenTarget")
    let oldSchemaData = try JSONSerialization.data(withJSONObject: json)

    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try oldSchemaData.write(to: dir.appendingPathComponent("layout.json"))

    let store = LayoutStore(directory: dir)
    let loaded = await store.load()

    #expect(loaded.gridSettings.columns == 9) // proves the file actually decoded, not a fallback to .empty
    #expect(loaded.showsMenuBarIcon == true)
    #expect(loaded.showsHiddenAppsInSearch == false)
    #expect(loaded.backgroundMode == .glass)
    #expect(loaded.glassMaterialIntensity == 0.35)
    #expect(loaded.blursWallpaper == true)
    #expect(loaded.wallpaperBlurRadius == 8)
    #expect(loaded.returnToFirstPage == false)
    #expect(loaded.closeOnBackgroundClick == true)
    #expect(loaded.screenTarget == .cursor)
}

@Test func loadFallsBackToLastKnownGoodWhenPrimaryIsCorrupted() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var doc = LayoutDocument.empty
    doc.gridSettings.columns = 7
    // Save twice so the backup slot (only populated on the *second+* save,
    // once a previous primary exists to promote) actually holds this state.
    try await store.save(doc)
    try await store.save(doc)

    // Corrupt the primary file directly, simulating a torn/partial write.
    try Data("not valid json".utf8).write(to: dir.appendingPathComponent("layout.json"))

    let loaded = await store.load()
    #expect(loaded.gridSettings.columns == 7)

    try Data().write(to: dir.appendingPathComponent("layout.json"))
    #expect(await store.load().gridSettings.columns == 7)
}

@Test func loadReturnsEmptyWhenNothingExistsYet() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    let loaded = await store.load()
    #expect(loaded.schemaVersion == LayoutDocument.currentSchemaVersion)
    #expect(loaded.pages == [[]])
}

/// Regression test for a real, confirmed risk: `sortMode`, `hideDockWhileLauncherOpen`,
/// and `multitouchFingerCount` were all added to their structs after real
/// `layout.json` files already existed on disk. A synthesized `Decodable`
/// requires every key present, so decoding an old file missing any of
/// these would fail the whole `LayoutDocument`, which `LayoutStore.load()`
/// then falls back past the last-known-good backup (usually the same old
/// schema) straight to `.empty` — silently wiping the user's real grid.
/// All three now decode leniently (`decodeIfPresent(...) ?? default`) for
/// exactly this reason; this test simulates a pre-these-fields file by
/// encoding a real document and stripping the new keys back out.
@Test func decodingADocumentSavedBeforeNewerFieldsExistedUsesSensibleDefaults() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    var doc = LayoutDocument.empty
    doc.gridSettings.columns = 5
    let encoded = try JSONEncoder().encode(doc)

    var json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    json.removeValue(forKey: "hideDockWhileLauncherOpen")
    json.removeValue(forKey: "dateAddedByID")
    json.removeValue(forKey: "lastUsedByID")
    json.removeValue(forKey: "showMenuBarApplications")
    json.removeValue(forKey: "menuIconVisibility")
    var gridSettings = json["gridSettings"] as! [String: Any]
    gridSettings.removeValue(forKey: "sortMode")
    gridSettings.removeValue(forKey: "iconScale")
    json["gridSettings"] = gridSettings
    var triggerSettings = json["triggerSettings"] as! [String: Any]
    triggerSettings.removeValue(forKey: "multitouchFingerCount")
    triggerSettings.removeValue(forKey: "gestureConflictPreventionEnabled")
    triggerSettings.removeValue(forKey: "gestureConflictBackup")
    json["triggerSettings"] = triggerSettings
    let oldSchemaData = try JSONSerialization.data(withJSONObject: json)

    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try oldSchemaData.write(to: dir.appendingPathComponent("layout.json"))

    let store = LayoutStore(directory: dir)
    let loaded = await store.load()

    #expect(loaded.gridSettings.columns == 5) // proves the file actually decoded, not a fallback to .empty
    #expect(loaded.hideDockWhileLauncherOpen == false)
    #expect(loaded.showMenuBarApplications == true)
    #expect(loaded.gridSettings.sortMode == .custom)
    #expect(loaded.gridSettings.iconScale == 1.05)
    #expect(loaded.triggerSettings.multitouchFingerCount == 4)
    #expect(loaded.triggerSettings.gestureConflictPreventionEnabled == false)
    #expect(loaded.triggerSettings.gestureConflictBackup == nil)
    #expect(loaded.dateAddedByID.isEmpty)
    #expect(loaded.lastUsedByID.isEmpty)
    #expect(loaded.menuIconVisibility == .automatic)
}

@Test func secondSaveDoesNotLoseDataIfInterrupted() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var first = LayoutDocument.empty
    first.gridSettings.columns = 1
    try await store.save(first)

    var second = LayoutDocument.empty
    second.gridSettings.columns = 2
    try await store.save(second)

    // The backup should hold the previous good state after two saves.
    let backupData = try Data(contentsOf: dir.appendingPathComponent("layout.lastknowngood.json"))
    let backupDoc = try JSONDecoder().decode(LayoutDocument.self, from: backupData)
    #expect(backupDoc.gridSettings.columns == 1)
}

@Test func saveReportsDirectoryCreationFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let blocker = root.appendingPathComponent("not-a-directory")
    try Data("blocker".utf8).write(to: blocker)

    let store = LayoutStore(directory: blocker)
    var didFailWithDirectoryError = false
    do {
        try await store.save(.empty)
    } catch LayoutStoreError.directoryCreationFailed(_) {
        didFailWithDirectoryError = true
    } catch {
        #expect(Bool(false), "unexpected error: \(error)")
    }

    #expect(didFailWithDirectoryError)

    // Clearing the blocker must let the same instance recover without being recreated.
    try FileManager.default.removeItem(at: blocker)
    try await store.save(.empty)
    #expect(FileManager.default.fileExists(atPath: blocker.appendingPathComponent("layout.json").path))
}

@Test func backupPreparationFailureDoesNotReplacePrimary() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)

    var first = LayoutDocument.empty
    first.gridSettings.columns = 1
    try await store.save(first)

    // Removing write permission from the parent makes creation of the
    // temporary backup fail before the old primary can be replaced.
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)], ofItemAtPath: dir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dir.path) }

    var second = LayoutDocument.empty
    second.gridSettings.columns = 2
    var didFailWithBackupError = false
    do {
        try await store.save(second)
    } catch LayoutStoreError.backupFailed(_) {
        didFailWithBackupError = true
    } catch {
        #expect(Bool(false), "unexpected error: \(error)")
    }

    #expect(didFailWithBackupError)
    #expect((await store.load()).gridSettings.columns == 1)
}

@Test func exportingBackupCannotOverwriteLiveLayout() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LayoutStore(directory: dir)
    var document = LayoutDocument.empty
    document.gridSettings.columns = 9
    try await store.save(document)
    let primary = dir.appendingPathComponent("layout.json")
    do {
        try await store.writeBackup(Data("not a layout".utf8), to: primary)
        Issue.record("the live layout was overwritten")
    } catch {
        #expect((await store.load()).gridSettings.columns == 9)
    }
}

/// Saving what the file already holds used to write both files again, and to replace the
/// backup with a copy of the current layout, leaving nothing older to fall back on.
@Test func savingAnUnchangedLayoutTouchesNeitherFile() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    func fileNumbers() throws -> [Int?] {
        try ["layout.json", "layout.lastknowngood.json"].map {
            try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($0).path)[.systemFileNumber] as? Int
        }
    }
    let store = LayoutStore(directory: dir)
    var document = LayoutDocument.empty
    document.gridSettings.columns = 5
    try await store.save(document)
    document.gridSettings.columns = 6
    document.aliases[StableAppIdentifier(value: "a")] = "A"
    document.aliases[StableAppIdentifier(value: "b")] = "B"
    try await store.save(document)
    let written = try fileNumbers()
    try await store.save(document)
    #expect(try fileNumbers() == written)

    // The same in a later session, which knows the file only from reading it.
    let later = LayoutStore(directory: dir)
    let loaded = await later.load()
    #expect(loaded == document)
    try await later.save(loaded)
    #expect(try fileNumbers() == written)
    document.gridSettings.columns = 7
    try await later.save(document)
    #expect(await LayoutStore(directory: dir).load() == document)
}

/// Skipping the check of the old file must not outlive that file.
@Test func aFileChangedBehindTheStoreIsWrittenAgain() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let primary = dir.appendingPathComponent("layout.json")
    let store = LayoutStore(directory: dir)
    var document = LayoutDocument.empty
    document.gridSettings.columns = 5
    try await store.save(document)
    try Data("not json".utf8).write(to: primary)
    try await store.save(document)
    #expect(await store.load() == document)
    try FileManager.default.removeItem(at: primary)
    try await store.save(document)
    #expect(await store.load() == document)
}
