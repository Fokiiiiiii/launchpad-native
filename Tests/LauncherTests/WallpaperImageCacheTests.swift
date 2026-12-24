import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Launcher

import Catalog
import Darwin

@Test
func resolverPrefersUsableStaticDesktopImage() {
    let desktopURL = URL(fileURLWithPath: "/tmp/current-wallpaper.jpg")
    let configuredURL = URL(fileURLWithPath: "/tmp/aerial.mov")

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .staticImage)
    #expect(source.url == desktopURL)
}

@Test
func resolverUsesConfiguredAerialWhenWorkspaceReportsDefaultDesktop() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Aerial.mov")

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .aerialVideo)
    #expect(source.url == configuredURL)
}

@Test
func resolverReturnsUnavailableInsteadOfDefaultDesktopWhenConfiguredSourceCannotBeRead() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Missing.mov")

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        isUsableFile: { url in url.lastPathComponent != "Missing.mov" }
    )

    #expect(source == .unavailable)
}

@Test
func resolverClassifiesDirectMovieWorkspaceSourceAsAerial() {
    let desktopURL = URL(fileURLWithPath: "/tmp/current-wallpaper.m4v")

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: nil,
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .aerialVideo)
    #expect(source.url == desktopURL)
}

@Test
func wallpaperWindowCandidateFilteringRejectsUnrelatedWindows() {
    let valid = WallpaperWindowCandidate(
        windowID: 1545,
        ownerName: "Dock",
        windowName: "Wallpaper-1",
        layer: -2_147_483_624,
        bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        isOnscreen: true,
        alpha: 1
    )
    let unrelatedName = WallpaperWindowCandidate(
        windowID: 2000,
        ownerName: "Dock",
        windowName: "Dock",
        layer: -2_147_483_624,
        bounds: valid.bounds,
        isOnscreen: true,
        alpha: 1
    )
    let unrelatedLayer = WallpaperWindowCandidate(
        windowID: 2001,
        ownerName: "Safari",
        windowName: "Wallpaper Preview",
        layer: 0,
        bounds: valid.bounds,
        isOnscreen: true,
        alpha: 1
    )

    #expect(WallpaperSourceResolver.isWallpaperWindowCandidate(valid))
    #expect(!WallpaperSourceResolver.isWallpaperWindowCandidate(unrelatedName))
    #expect(!WallpaperSourceResolver.isWallpaperWindowCandidate(unrelatedLayer))
}

@Test
func wallpaperWindowSelectionPrefersTargetDisplayAndOnscreenLayer() {
    let targetBounds = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
    let targetWindow = WallpaperWindowCandidate(
        windowID: 1545,
        ownerName: "Dock",
        windowName: "Wallpaper-1",
        layer: -2_147_483_624,
        bounds: targetBounds,
        isOnscreen: true,
        alpha: 1
    )
    let offscreenTarget = WallpaperWindowCandidate(
        windowID: 1951,
        ownerName: "壁紙",
        windowName: "Offscreen Wallpaper Window",
        layer: -2_147_483_625,
        bounds: targetBounds,
        isOnscreen: false,
        alpha: 1
    )
    let otherDisplay = WallpaperWindowCandidate(
        windowID: 3000,
        ownerName: "Dock",
        windowName: "Wallpaper-2",
        layer: -2_147_483_624,
        bounds: CGRect(x: 1_920, y: 0, width: 1_920, height: 1_080),
        isOnscreen: true,
        alpha: 1
    )

    let selected = WallpaperSourceResolver.selectWallpaperWindow(
        candidates: [offscreenTarget, otherDisplay, targetWindow],
        targetBounds: targetBounds
    )

    #expect(selected?.windowID == targetWindow.windowID)
}

@Test
func wallpaperWindowSelectionDoesNotBorrowAnotherDisplay() {
    let targetBounds = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
    let otherDisplay = WallpaperWindowCandidate(
        windowID: 3000,
        ownerName: "Dock",
        windowName: "Wallpaper-2",
        layer: -2_147_483_624,
        bounds: CGRect(x: 1_920, y: 0, width: 1_920, height: 1_080),
        isOnscreen: true,
        alpha: 1
    )

    #expect(WallpaperSourceResolver.selectWallpaperWindow(
        candidates: [otherDisplay],
        targetBounds: targetBounds
    ) == nil)
}

@Test
func resolverPrefersFileWallpaperBeforeWindowCapture() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Aerial.mov")
    let candidate = WallpaperWindowCandidate(
        windowID: 1545,
        ownerName: "Dock",
        windowName: "Wallpaper-1",
        layer: -2_147_483_624,
        bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        isOnscreen: true,
        alpha: 1
    )

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        windowCandidates: [candidate],
        targetBounds: candidate.bounds,
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .aerialVideo)
    #expect(source.url == configuredURL)
}

@Test
func resolverUsesWindowCaptureOnlyWhenFileSourcesAreUnavailable() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Missing.mov")
    let candidate = WallpaperWindowCandidate(
        windowID: 1545,
        ownerName: "Dock",
        windowName: "Wallpaper-1",
        layer: -2_147_483_624,
        bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        isOnscreen: true,
        alpha: 1
    )

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        windowCandidates: [candidate],
        targetBounds: candidate.bounds,
        isUsableFile: { _ in false }
    )

    #expect(source.kind == .windowCapture)
    #expect(source.windowID == candidate.windowID)
}

@Test
func resolverFallsBackToConfiguredAerialWhenNoWallpaperWindowMatches() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Aerial.mov")

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        windowCandidates: [],
        targetBounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .aerialVideo)
    #expect(source.url == configuredURL)
}

// MARK: - macOS 27: default wallpaper drawn by an extension

private let defaultProvider = SystemWallpaperStore.defaultProviderIdentifier
private let imageProvider = "com.apple.wallpaper.extension.image"
private let thisDisplay = "37D8832A-2D66-02CA-B9F7-8F30A301B230"
private let otherDisplay = "DD82ED5C-C9E5-4E6D-B00A-FDE89E0C54CF"

/// One Desktop choice, shaped the way `Store/Index.plist` records it.
private func storeEntry(_ provider: String) -> [String: Any] {
    ["Desktop": ["Content": ["Choices": [["Provider": provider, "Files": [Any]()]]]]]
}

@Test
func storeNamesTheProviderEveryEntryForTheDisplayAgreesOn() {
    let store: [String: Any] = [
        "Displays": [thisDisplay: storeEntry(defaultProvider)],
        "Spaces": [
            "space-a": ["Default": storeEntry(defaultProvider), "Displays": [thisDisplay: storeEntry(defaultProvider)]],
            "space-b": ["Default": storeEntry(defaultProvider)],
        ],
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: store, displayUUID: thisDisplay) == defaultProvider)
}

/// The current Space is not knowable through public API, so a display whose
/// Spaces disagree must not be given any one of their wallpapers.
@Test
func storeLeavesTheProviderUnknownWhenSpacesDisagreeForTheDisplay() {
    let store: [String: Any] = [
        "Displays": [thisDisplay: storeEntry(defaultProvider)],
        "Spaces": [
            "space-a": ["Default": storeEntry(defaultProvider)],
            "space-b": ["Displays": [thisDisplay: storeEntry(imageProvider)]],
        ],
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: store, displayUUID: thisDisplay) == nil)
}

/// A Space's default only covers displays it has no entry for — another
/// display's wallpaper, recorded as that Space's default, is not ambiguity.
@Test
func aSpacesOwnEntryForTheDisplayReplacesTheSpacesDefault() {
    let store: [String: Any] = [
        "Spaces": [
            "space-a": [
                "Default": storeEntry(imageProvider),
                "Displays": [thisDisplay: storeEntry(defaultProvider), otherDisplay: storeEntry(imageProvider)],
            ],
        ],
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: store, displayUUID: thisDisplay) == defaultProvider)
    #expect(SystemWallpaperStore.desktopProvider(in: store, displayUUID: otherDisplay) == imageProvider)
}

@Test
func storeFallsBackToItsStoreWideEntriesOnlyWhenNothingIsRecordedForTheDisplay() {
    let allSpaces: [String: Any] = [
        "AllSpacesAndDisplays": storeEntry(defaultProvider),
        "SystemDefault": storeEntry(imageProvider),
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: allSpaces, displayUUID: thisDisplay) == defaultProvider)

    let systemDefaultOnly: [String: Any] = ["SystemDefault": storeEntry(defaultProvider)]
    #expect(SystemWallpaperStore.desktopProvider(in: systemDefaultOnly, displayUUID: nil) == defaultProvider)

    // Recorded for the display, so the store-wide entry is not consulted.
    let displayRecorded: [String: Any] = [
        "Displays": [thisDisplay: storeEntry(imageProvider)],
        "AllSpacesAndDisplays": storeEntry(defaultProvider),
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: displayRecorded, displayUUID: thisDisplay) == imageProvider)
}

@Test
func defaultProviderArtworkFollowsTheAppearance() {
    #expect(SystemWallpaperStore.defaultProviderArtwork(prefersDark: true).lastPathComponent == "TahoeDark.heic")
    #expect(SystemWallpaperStore.defaultProviderArtwork(prefersDark: false).lastPathComponent == "TahoeLight.heic")
}

@Test func wallpaperMetadataLoadsThroughRustFileReader() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let plistURL = root.appendingPathComponent("Index.plist")
    let manifestURL = root.appendingPathComponent("entries.json")
    let plist = try PropertyListSerialization.data(fromPropertyList: ["version": 7, "name": "日本"], format: .binary, options: 0)
    try plist.write(to: plistURL)
    try Data("{\"assets\":[{\"id\":\"sample\"}]}".utf8).write(to: manifestURL)
    #expect(SystemWallpaperStore.load(from: plistURL)?["name"] as? String == "日本")
    #expect(AerialArtwork.loadAssets(from: manifestURL)?.first?["id"] as? String == "sample")
    try Data("broken".utf8).write(to: manifestURL)
    #expect(AerialArtwork.loadAssets(from: manifestURL) == nil)
    #expect(SystemWallpaperStore.load(from: root.appendingPathComponent("missing")) == nil)
}

@Test func aerialProjectionPreservesArtworkSelection() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("entries.json")
    let json = """
    {"ignored":{"large":[1,2,3]},"assets":[
      {"id":"first","subcategories":["group"],"variant":{"appearance":"dark","orientation":"portrait","other":"ignored"},"unused":[1,2,3]},
      {"id":"second","subcategories":["group"],"variant":{"appearance":"light","orientation":"landscape"}},
      {"id":"group","subcategories":[1],"variant":false}
    ]}
    """
    let data = Data(json.utf8)
    try data.write(to: url)
    let legacy = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["assets"] as? [[String: Any]])
    let projected = try #require(AerialArtwork.loadAssets(from: url))
    #expect(projected.first?["unused"] == nil)
    for dark in [false, true] {
        for landscape in [false, true] {
            for available in [["videos/first.mov"], ["thumbnails/second.png"], ["videos/group.mov"], []] {
                let find: (URL) -> Bool = { candidate in available.contains { candidate.path.hasSuffix($0) } }
                let original = AerialArtwork.artworkURL(assetID: "group", assets: legacy, prefersDark: dark, isLandscape: landscape, in: root, fileExists: find)
                let actual = AerialArtwork.artworkURL(assetID: "group", assets: projected, prefersDark: dark, isLandscape: landscape, in: root, fileExists: find)
                #expect(actual == original)
            }
        }
    }
    let utf16 = try #require(json.data(using: .utf16))
    try utf16.write(to: url)
    #expect(AerialArtwork.loadAssets(from: url)?.count == legacy.count)
    try Data("{\"assets\":[] ,\"assets\":[{\"id\":\"duplicate\"}]}".utf8).write(to: url)
    let duplicateLegacy = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["assets"] as? [[String: Any]]
    #expect(AerialArtwork.loadAssets(from: url)?.count == duplicateLegacy?.count)
    try Data("{\"assets\":[1]}".utf8).write(to: url)
    #expect(AerialArtwork.loadAssets(from: url) == nil)
    try Data(#"{"assets":[{"id":"a","unused":"\uD800"}]}"#.utf8).write(to: url)
    #expect(AerialArtwork.loadAssets(from: url) == nil)
}





@Test func benchmarkAerialManifestMemory() throws {
    guard ProcessInfo.processInfo.environment["LAUNCHPAD_BENCHMARK"] == "1" else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("manifest.json")
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    let file = try FileHandle(forWritingTo: url)
    try file.write(contentsOf: Data("{\"assets\":[".utf8))
    let payload = String(repeating: "x", count: 2048)
    for index in 0..<4096 {
        let json = "\(index == 0 ? "" : ","){\"id\":\"item\(index)\",\"variant\":{\"appearance\":\"dark\"},\"unused\":\"\(payload)\"}"
        try file.write(contentsOf: Data(json.utf8))
    }
    try file.write(contentsOf: Data("]}".utf8))
    try file.close()
    let useRust = ProcessInfo.processInfo.environment["LAUNCHPAD_MEMORY_MODE"] == "aerial-rust"
    func peak() -> Int {
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }
    let baseline = peak()
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<3 {
        let count: Int = try autoreleasepool {
            if useRust { return try #require(AerialArtwork.loadAssets(from: url)).count }
            let data = try #require(RustFileIO.read(url))
            let manifest = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(manifest["assets"] as? [[String: Any]]).count
        }
        #expect(count == 4096)
    }
    print("MEMORY_BENCH scenario=aerial-\(useRust ? "rust" : "swift") items=4096 baseline_bytes=\(baseline) peak_bytes=\(peak()) elapsed_ns=\(DispatchTime.now().uptimeNanoseconds - start)")
}

/// The configured Aerial is the last file resort because it can outlive the
/// wallpaper it named: on macOS 27 it still pointed at an Aerial the update had
/// deleted, while the store said the desktop was the new default.
@Test
func resolverUsesTheStoresArtworkAheadOfTheConfiguredAerial() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Aerial.mov")
    let artworkURL = SystemWallpaperStore.defaultProviderArtwork(prefersDark: true)

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        providerArtworkURL: artworkURL,
        isUsableFile: { _ in true }
    )

    #expect(source.kind == .staticImage)
    #expect(source.url == artworkURL)
}

@Test
func resolverStillPrefersARealWorkspaceImageOverTheStoresArtwork() {
    let desktopURL = URL(fileURLWithPath: "/tmp/current-wallpaper.jpg")
    let artworkURL = SystemWallpaperStore.defaultProviderArtwork(prefersDark: true)

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: nil,
        providerArtworkURL: artworkURL,
        isUsableFile: { _ in true }
    )

    #expect(source.url == desktopURL)
}

@Test
func resolverSkipsArtworkThatIsNotOnDisk() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let configuredURL = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer/Aerial.mov")
    let artworkURL = SystemWallpaperStore.defaultProviderArtwork(prefersDark: true)

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: configuredURL,
        providerArtworkURL: artworkURL,
        isUsableFile: { $0 != artworkURL }
    )

    #expect(source.kind == .aerialVideo)
    #expect(source.url == configuredURL)
}

/// Window capture is the last resort: without Screen Recording access macOS 27
/// only ever returns a flat stand-in for the wallpaper window.
@Test
func resolverUsesTheStoresArtworkBeforeCapturingAWallpaperWindow() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let artworkURL = SystemWallpaperStore.defaultProviderArtwork(prefersDark: true)
    let candidate = WallpaperWindowCandidate(
        windowID: 13,
        ownerName: "WindowManager",
        windowName: "Wallpaper",
        layer: -2_147_483_624,
        bounds: CGRect(x: 0, y: 0, width: 1_680, height: 1_050),
        isOnscreen: true,
        alpha: 1
    )

    let source = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL,
        configuredURL: nil,
        providerArtworkURL: artworkURL,
        windowCandidates: [candidate],
        targetBounds: candidate.bounds,
        hasScreenCaptureAccess: true,
        isUsableFile: { $0 == artworkURL }
    )

    #expect(source.kind == .staticImage)
    #expect(source.url == artworkURL)
}

private let windowManagerWallpaper = WallpaperWindowCandidate(
    windowID: 6361,
    ownerName: "WindowManager",
    windowName: "Wallpaper",
    layer: -2_147_483_624,
    bounds: CGRect(x: 0, y: 0, width: 1_680, height: 1_050),
    isOnscreen: true,
    alpha: 1
)

/// macOS 27 draws the desktop in `WindowManager` windows, and without Screen
/// Recording access they come back as a grey stand-in rather than nil.
/// Capturing one painted the launcher grey, so without access they are never
/// chosen — the opaque base is the honest answer when no file source exists.
@Test
func windowManagerWallpaperIsNotCapturedWithoutScreenCaptureAccess() {
    let source = WallpaperSourceResolver.resolve(
        desktopURL: URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic"),
        configuredURL: nil,
        windowCandidates: [windowManagerWallpaper],
        targetBounds: windowManagerWallpaper.bounds,
        hasScreenCaptureAccess: false,
        isUsableFile: { _ in false }
    )

    #expect(source.kind == .unavailable)
}

@Test
func windowManagerWallpaperIsCapturedWithScreenCaptureAccess() {
    let source = WallpaperSourceResolver.resolve(
        desktopURL: URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic"),
        configuredURL: nil,
        windowCandidates: [windowManagerWallpaper],
        targetBounds: windowManagerWallpaper.bounds,
        hasScreenCaptureAccess: true,
        isUsableFile: { _ in false }
    )

    #expect(source.kind == .windowCapture)
    #expect(source.windowID == windowManagerWallpaper.windowID)
}

/// Up to macOS 26 the desktop lived in Dock-owned windows that WindowServer
/// showed as-is without the permission. That has to keep working.
@Test
func dockWallpaperIsStillCapturedWithoutScreenCaptureAccess() {
    let dockWallpaper = WallpaperWindowCandidate(
        windowID: 1545,
        ownerName: "Dock",
        windowName: "Wallpaper-1",
        layer: -2_147_483_624,
        bounds: CGRect(x: 0, y: 0, width: 1_680, height: 1_050),
        isOnscreen: true,
        alpha: 1
    )

    let source = WallpaperSourceResolver.resolve(
        desktopURL: URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic"),
        configuredURL: nil,
        windowCandidates: [windowManagerWallpaper, dockWallpaper],
        targetBounds: dockWallpaper.bounds,
        hasScreenCaptureAccess: false,
        isUsableFile: { _ in false }
    )

    #expect(source.kind == .windowCapture)
    #expect(source.windowID == dockWallpaper.windowID)
}

// MARK: - Aerial wallpapers

private let aerialsProvider = SystemWallpaperStore.aerialsProviderIdentifier
private let goldenGate = "17647EAB-8357-48B0-BCD6-B892194267C5"

/// One Aerial choice; `Configuration` is a property list of its own, stored as data.
private func aerialEntry(assetID: String) throws -> [String: Any] {
    let configuration = try PropertyListSerialization.data(
        fromPropertyList: ["assetID": assetID], format: .binary, options: 0
    )
    return ["Desktop": ["Content": ["Choices": [["Provider": aerialsProvider, "Configuration": configuration]]]]]
}

@Test
func storeNamesTheAerialEveryEntryForTheDisplayAgreesOn() throws {
    let store: [String: Any] = [
        "Displays": [thisDisplay: try aerialEntry(assetID: goldenGate)],
        "Spaces": ["space-a": ["Default": try aerialEntry(assetID: goldenGate)]],
    ]
    #expect(SystemWallpaperStore.desktopProvider(in: store, displayUUID: thisDisplay) == aerialsProvider)
    #expect(SystemWallpaperStore.desktopAerialAssetID(in: store, displayUUID: thisDisplay) == goldenGate)
}

/// The current Space is not knowable, so two Aerials across Spaces are not
/// resolved to either of them.
@Test
func storeLeavesTheAerialUnknownWhenSpacesNameDifferentOnes() throws {
    let store: [String: Any] = [
        "Displays": [thisDisplay: try aerialEntry(assetID: goldenGate)],
        "Spaces": ["space-a": ["Default": try aerialEntry(assetID: "6D6834A4-2F0F-479A-B053-7D4DC5CB8EB7")]],
    ]
    #expect(SystemWallpaperStore.desktopAerialAssetID(in: store, displayUUID: thisDisplay) == nil)
}

@Test
func storeHasNoAerialForAProviderThatIsNotAerials() {
    let store: [String: Any] = ["Displays": [thisDisplay: storeEntry(imageProvider)]]
    #expect(SystemWallpaperStore.desktopAerialAssetID(in: store, displayUUID: thisDisplay) == nil)
}

private let aerialDirectory = URL(fileURLWithPath: "/aerials", isDirectory: true)
private var goldenGateVariants: [[String: Any]] {
    [
        ("LIGHT-H", "light", "landscape"), ("LIGHT-V", "light", "portrait"),
        ("DARK-H", "dark", "landscape"), ("DARK-V", "dark", "portrait"),
    ].map { id, appearance, orientation in
        ["id": id, "subcategories": [goldenGate], "variant": ["appearance": appearance, "orientation": orientation]]
    }
}

private func aerialArtwork(
    prefersDark: Bool, isLandscape: Bool = true, onDisk: Set<String>
) -> URL? {
    AerialArtwork.artworkURL(
        assetID: goldenGate,
        assets: goldenGateVariants,
        prefersDark: prefersDark,
        isLandscape: isLandscape,
        in: aerialDirectory,
        fileExists: { onDisk.contains($0.path) }
    )
}

@Test
func aerialArtworkPicksTheVariantForTheAppearanceAndOrientation() {
    let all: Set<String> = ["videos/LIGHT-H.mov", "videos/LIGHT-V.mov", "videos/DARK-H.mov", "videos/DARK-V.mov"]
        .reduce(into: []) { $0.insert("/aerials/" + $1) }
    #expect(aerialArtwork(prefersDark: true, onDisk: all)?.lastPathComponent == "DARK-H.mov")
    #expect(aerialArtwork(prefersDark: false, onDisk: all)?.lastPathComponent == "LIGHT-H.mov")
    #expect(aerialArtwork(prefersDark: true, isLandscape: false, onDisk: all)?.lastPathComponent == "DARK-V.mov")
}

/// The system fetches only the videos it has needed, so the thumbnail of the
/// right variant has to beat another variant's video — the wrong appearance
/// would be a visibly different wallpaper.
@Test
func aerialArtworkUsesTheThumbnailOfTheRightVariantBeforeAnotherVariantsVideo() {
    let onDisk: Set<String> = ["/aerials/thumbnails/DARK-H.png", "/aerials/videos/LIGHT-H.mov"]
    #expect(aerialArtwork(prefersDark: true, onDisk: onDisk)?.lastPathComponent == "DARK-H.png")
}

@Test
func aerialArtworkPrefersTheVideoOverTheThumbnailOfTheSameVariant() {
    let onDisk: Set<String> = ["/aerials/thumbnails/DARK-H.png", "/aerials/videos/DARK-H.mov"]
    #expect(aerialArtwork(prefersDark: true, onDisk: onDisk)?.lastPathComponent == "DARK-H.mov")
}

@Test
func aerialArtworkIsNilWhenNothingIsOnDisk() {
    #expect(aerialArtwork(prefersDark: true, onDisk: []) == nil)
}

@Test
func aVideoArtworkIsSampledAsAnAerialAndAThumbnailAsAStillImage() {
    let desktopURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    let video = URL(fileURLWithPath: "/aerials/videos/DARK-H.mov")
    let thumbnail = URL(fileURLWithPath: "/aerials/thumbnails/DARK-H.png")

    let fromVideo = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL, configuredURL: nil, providerArtworkURL: video, isUsableFile: { _ in true }
    )
    let fromThumbnail = WallpaperSourceResolver.resolve(
        desktopURL: desktopURL, configuredURL: nil, providerArtworkURL: thumbnail, isUsableFile: { _ in true }
    )

    #expect(fromVideo.kind == .aerialVideo)
    #expect(fromThumbnail.kind == .staticImage)
}

// MARK: - Any other provider: the files its choice names

/// One choice as `Store/Index.plist` keeps it: `Files`, and a `Configuration`
/// that is a property list of its own, stored as data.
private func fileEntry(files: [Any] = [], configuration: Any? = nil) throws -> [String: Any] {
    var choice: [String: Any] = ["Provider": imageProvider, "Files": files]
    if let configuration {
        choice["Configuration"] = try PropertyListSerialization.data(
            fromPropertyList: configuration, format: .binary, options: 0
        )
    }
    return ["Desktop": ["Content": ["Choices": [choice]]]]
}

private func storeFiles(_ entry: [String: Any]) -> [String] {
    let store: [String: Any] = ["Displays": [thisDisplay: entry]]
    return SystemWallpaperStore.desktopFileURLs(in: store, displayUUID: thisDisplay).map(\.path)
}

@Test
func storeFilesAreReadFromTheFilesEntry() throws {
    let entry = try fileEntry(files: [["relative": "file:///Users/me/Pictures/my%20photo.jpg"]])
    #expect(storeFiles(entry) == ["/Users/me/Pictures/my photo.jpg"])
}

@Test
func storeFilesAreFoundAnywhereInsideTheConfiguration() throws {
    let configuration: [String: Any] = [
        "image": ["url": "file:///tmp/a.png"],
        "other": "/tmp/b.heic",
        "ignored": "not a path",
        "count": 3,
    ]
    #expect(storeFiles(try fileEntry(configuration: configuration)) == ["/tmp/a.png", "/tmp/b.heic"])
}

@Test
func storeFilesAreFoundInsideANestedPropertyList() throws {
    let inner = try PropertyListSerialization.data(
        fromPropertyList: ["url": "file:///tmp/nested.jpg"], format: .binary, options: 0
    )
    #expect(storeFiles(try fileEntry(configuration: ["blob": inner])) == ["/tmp/nested.jpg"])
}

@Test
func storeFilesAreResolvedFromABookmark() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("wall.png")
    try Data([0]).write(to: file)

    let paths = storeFiles(try fileEntry(configuration: ["bookmark": try file.bookmarkData()]))

    #expect(paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        == [file.resolvingSymlinksInPath().path])
}

/// The current Space is not knowable, so Spaces that name different files give none.
@Test
func storeFilesAreEmptyWhenSpacesNameDifferentFiles() throws {
    let store: [String: Any] = [
        "Displays": [thisDisplay: try fileEntry(files: [["relative": "file:///tmp/a.jpg"]])],
        "Spaces": ["space-a": ["Default": try fileEntry(files: [["relative": "file:///tmp/b.jpg"]])]],
    ]
    #expect(SystemWallpaperStore.desktopFileURLs(in: store, displayUUID: thisDisplay).isEmpty)
}

@Test
func onlyPicturesAndMoviesCountAsWallpaperMedia() {
    for name in ["a.jpg", "a.JPEG", "a.png", "a.heic", "a.tiff", "a.mov", "a.mp4"] {
        #expect(SystemWallpaperStore.isWallpaperMedia(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
    }
    for name in ["a.txt", "a.plist", "a", "a.appex"] {
        #expect(!SystemWallpaperStore.isWallpaperMedia(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
    }
}

// MARK: - The user's own photos

/// A directory of links the way the wallpaper settings keep added photos, each
/// pointing at a real file whose last-read time is set explicitly.
private func addedPhotos(_ files: [(name: String, read: Int)], dangling: [String] = []) throws -> (links: URL, root: URL) {
    let root = try temporaryDirectory()
    let links = root.appendingPathComponent("links", isDirectory: true)
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    for (name, read) in files {
        let file = root.appendingPathComponent(name)
        try Data([0]).write(to: file)
        var times = [timeval(tv_sec: read, tv_usec: 0), timeval(tv_sec: read, tv_usec: 0)]
        #expect(utimes(file.path, &times) == 0)
        try FileManager.default.createSymbolicLink(
            at: links.appendingPathComponent(UUID().uuidString + "." + file.pathExtension),
            withDestinationURL: file
        )
    }
    for name in dangling {
        try FileManager.default.createSymbolicLink(
            atPath: links.appendingPathComponent(UUID().uuidString + "." + (name as NSString).pathExtension).path,
            withDestinationPath: root.appendingPathComponent(name).path
        )
    }
    return (links, root)
}

@Test
func theUserAddedPhotoIsTheLinkWhoseFileWasReadMostRecently() throws {
    let (links, root) = try addedPhotos(
        [("older.png", 1_000_000), ("newer.jpg", 2_000_000)],
        dangling: ["gone.gif"]
    )
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(UserAddedPhotos.currentPhotoURL(in: links)?.lastPathComponent == "newer.jpg")
}

@Test
func addedPhotosWhoseFileIsGoneOrIsNotAPictureAreIgnored() throws {
    let (links, root) = try addedPhotos([("notes.txt", 3_000_000), ("only.png", 1_000_000)], dangling: ["gone.jpg"])
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(UserAddedPhotos.currentPhotoURL(in: links)?.lastPathComponent == "only.png")
}

@Test func addedPhotosRustMatchesFoundationForTiesAndRelativeLinks() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let links = root.appendingPathComponent("links", isDirectory: true)
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    for name in ["a.png", "b.jpg", "notes.txt"] {
        let file = root.appendingPathComponent(name)
        try Data([0]).write(to: file)
        var times = [timeval(tv_sec: 1_000_000, tv_usec: 123_456), timeval(tv_sec: 1_000_000, tv_usec: 123_456)]
        #expect(utimes(file.path, &times) == 0)
        try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent(name).path, withDestinationPath: "../\(name)")
    }
    try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("broken.jpg").path, withDestinationPath: "../missing.jpg")
    try Data().write(to: links.appendingPathComponent("plain.png"))
    let fm = FileManager.default
    let reference = try fm.contentsOfDirectory(atPath: links.path).sorted().compactMap { name -> (URL, Date)? in
        guard let destination = try? fm.destinationOfSymbolicLink(atPath: links.appendingPathComponent(name).path) else { return nil }
        let target = URL(fileURLWithPath: destination, relativeTo: links).standardizedFileURL
        guard SystemWallpaperStore.isWallpaperMedia(target),
              let date = try? target.resourceValues(forKeys: [.contentAccessDateKey]).contentAccessDate else { return nil }
        return (target, date)
    }.max { $0.1 < $1.1 }?.0
    #expect(UserAddedPhotos.currentPhotoURL(in: links) == reference)
}

@Test func addedPhotosKeepsUnicodeNamesAndPreEpochAccessDates() throws {
    let (links, root) = try addedPhotos([("古い.png", -2_000_000), ("新しい.png", -1_000_000)])
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(UserAddedPhotos.currentPhotoURL(in: links)?.lastPathComponent == "新しい.png")
}

@Test func benchmarkAddedPhotosMemory() throws {
    guard ProcessInfo.processInfo.environment["LAUNCHPAD_BENCHMARK"] == "1",
          let mode = ProcessInfo.processInfo.environment["LAUNCHPAD_MEMORY_MODE"] else { return }
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let links = root.appendingPathComponent("links", isDirectory: true)
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    let photo = root.appendingPathComponent("photo.png")
    try Data([0]).write(to: photo)
    for index in 0..<1024 {
        try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("link\(index)").path, withDestinationPath: "../photo.png")
    }
    func peak() -> Int { var usage = rusage(); _ = getrusage(RUSAGE_SELF, &usage); return usage.ru_maxrss }
    let baseline = peak()
    let start = DispatchTime.now().uptimeNanoseconds
    var chosen: URL?
    for _ in 0..<3 {
        if mode == "photos-rust" {
            chosen = UserAddedPhotos.currentPhotoURL(in: links)
        } else if mode == "photos-swift" {
            let fm = FileManager.default
            chosen = try fm.contentsOfDirectory(atPath: links.path).sorted().compactMap { name -> (URL, Date)? in
                guard let destination = try? fm.destinationOfSymbolicLink(atPath: links.appendingPathComponent(name).path) else { return nil }
                let target = URL(fileURLWithPath: destination, relativeTo: links).standardizedFileURL
                guard SystemWallpaperStore.isWallpaperMedia(target),
                      let date = try? target.resourceValues(forKeys: [.contentAccessDateKey]).contentAccessDate else { return nil }
                return (target, date)
            }.max { $0.1 < $1.1 }?.0
        } else { return }
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    let measuredPeak = peak()
    #expect(chosen?.lastPathComponent == "photo.png")
    print("MEMORY_BENCH scenario=photos mode=\(mode) items=1024 baseline_bytes=\(baseline) peak_bytes=\(measuredPeak) elapsed_ns=\(elapsed)")
}

@Test
func noAddedPhotosGiveNoUrl() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(UserAddedPhotos.currentPhotoURL(in: root) == nil)
    #expect(UserAddedPhotos.currentPhotoURL(in: root.appendingPathComponent("missing")) == nil)
}

// MARK: - A source that exists but cannot be drawn

/// Existing is not the same as usable. A damaged picture or a file this process
/// may not read used to leave the launcher with no background although another
/// source would have worked.
@Test func aSourceThatExistsButCannotBeDecodedFallsThroughToTheNextOne() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let broken = directory.appendingPathComponent("broken.png")
    try Data("this is not an image".utf8).write(to: broken)
    let good = try writeWallpaper(width: 400, height: 300, type: .png, in: directory)

    let image = await WallpaperImageCache.loadAndBlur(
        source: WallpaperSource(kind: .staticImage, url: broken),
        fallbackSources: [
            WallpaperSource(kind: .staticImage, url: directory.appendingPathComponent("missing.png")),
            WallpaperSource(kind: .staticImage, url: good),
        ],
        radius: 0
    )

    #expect(image != nil)
}

@Test func noSourceThatCanBeDrawnGivesNoImage() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let broken = directory.appendingPathComponent("broken.png")
    try Data("this is not an image".utf8).write(to: broken)

    let image = await WallpaperImageCache.loadAndBlur(
        source: WallpaperSource(kind: .staticImage, url: broken),
        fallbackSources: [.unavailable],
        radius: 0
    )

    #expect(image == nil)
}

/// Writes a flat-coloured image of the given pixel size, optionally tagged with
/// an EXIF orientation the way a camera stores a photo taken sideways.
private func writeWallpaper(width: Int, height: Int, type: UTType, orientation: Int? = nil, in directory: URL) throws -> URL {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // sRGB, not `CGColor(red:green:blue:alpha:)`, which is generic RGB and lands
    // elsewhere once converted — the colour a test reads back has to be the one put in.
    context.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [0.2, 0.4, 0.8, 1])!)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let url = directory.appendingPathComponent("wallpaper.\(type.preferredFilenameExtension ?? "image")")
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    var properties: [CFString: Any] = [:]
    if let orientation {
        properties[kCGImagePropertyOrientation] = orientation
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return url
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// The blur works on a 960-pixel image whatever the source, so a large
/// wallpaper has to be decoded at that size rather than whole — the default
/// macOS 27 one is 6016x6016, and decoding it in full cost about 170MB at peak.
@Test
func aStaticWallpaperIsDecodedAtTheSizeTheBlurUses() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = try writeWallpaper(width: 3_000, height: 2_000, type: .png, in: directory)

    let image = try #require(await WallpaperImageCache.loadSourceImage(WallpaperSource(kind: .staticImage, url: url)))

    #expect(image.extent.width == WallpaperImageCache.blurInputMaxDimension)
    #expect(image.extent.height == 640)
}

/// "No blur" asked for the picture, but it was shrunk to the blur's 960 pixels and
/// its colours were pushed to the blurred look's saturation.
@Test
func anUnblurredWallpaperKeepsTheDetailAndColourOfTheOriginal() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = try writeWallpaper(width: 3_000, height: 2_000, type: .png, in: directory)
    let source = WallpaperSource(kind: .staticImage, url: url)

    let sharp = try #require(await WallpaperImageCache.loadAndBlur(source: source, fallbackSources: [], radius: 0))
    let blurred = try #require(await WallpaperImageCache.loadAndBlur(source: source, fallbackSources: [], radius: 8))

    #expect(sharp.width == 3_000, "the unblurred picture was shrunk")
    #expect(CGFloat(blurred.width) == WallpaperImageCache.blurInputMaxDimension)

    // The flat source colour (0.2, 0.4, 0.8) comes back unchanged. Drawn into a
    // known sRGB pixel so the bytes do not depend on how the image stores them.
    let pixel = try #require(CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    pixel.draw(sharp, in: CGRect(x: -sharp.width / 2, y: -sharp.height / 2, width: sharp.width, height: sharp.height))
    let bytes = try #require(pixel.data).assumingMemoryBound(to: UInt8.self)
    #expect(abs(Int(bytes[0]) - 51) <= 3 && abs(Int(bytes[1]) - 102) <= 3 && abs(Int(bytes[2]) - 204) <= 3,
            "the colours were changed: \(bytes[0]) \(bytes[1]) \(bytes[2])")
}

/// A photo taken sideways is stored landscape with an orientation tag. The
/// desktop shows it upright, so the launcher's copy has to be upright too.
@Test
func aStaticWallpaperIsShownTheWayItsOrientationSays() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    // 6: the stored pixels are rotated 90 degrees from how the photo is seen.
    let url = try writeWallpaper(width: 3_000, height: 2_000, type: .jpeg, orientation: 6, in: directory)

    let image = try #require(await WallpaperImageCache.loadSourceImage(WallpaperSource(kind: .staticImage, url: url)))

    #expect(image.extent.width == 640)
    #expect(image.extent.height == WallpaperImageCache.blurInputMaxDimension)
}

@Test @MainActor func sharpWallpapersAreKeptByTheirSizeNotTheirNumber() {
    let megabyte = 1024 * 1024
    #expect(WallpaperImageCache.overflow(sizes: []) == 0)
    #expect(WallpaperImageCache.overflow(sizes: Array(repeating: 2 * megabyte, count: 8)) == 0)
    #expect(WallpaperImageCache.overflow(sizes: Array(repeating: 2 * megabyte, count: 9)) == 1)
    // Two displays with a sharp picture each still fit.
    #expect(WallpaperImageCache.overflow(sizes: [33 * megabyte, 33 * megabyte]) == 0)
    #expect(WallpaperImageCache.overflow(sizes: Array(repeating: 33 * megabyte, count: 5)) == 3)
    #expect(WallpaperImageCache.overflow(sizes: [2 * megabyte, 200 * megabyte]) == 1)
}
