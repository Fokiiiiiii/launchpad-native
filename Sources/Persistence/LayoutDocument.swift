import Foundation

/// A stable identity for one installed application. Mirrors `Catalog.StableAppID`
/// structurally (same hash, same equality) without Persistence depending on
/// Catalog — the two modules are decoupled per the architecture's module
/// boundaries; conversion happens at the composition layer that depends on both.
public struct StableAppIdentifier: Hashable, Codable, Sendable {
    public let value: String
    public init(value: String) { self.value = value }
}

public struct FolderID: Hashable, Codable, Sendable {
    public let value: String
    public init(value: String = UUID().uuidString) { self.value = value }
}

public enum LayoutItem: Codable, Hashable, Sendable {
    case app(StableAppIdentifier)
    case folder(FolderID)
}

public struct Folder: Codable, Sendable, Hashable {
    public var id: FolderID
    public var name: String
    public var pages: [[LayoutItem]]

    public init(id: FolderID = FolderID(), name: String, pages: [[LayoutItem]] = [[]]) {
        self.id = id
        self.name = name
        self.pages = pages
    }
}

public enum LayoutMode: String, Codable, Sendable {
    case paged
    case verticalScroll
}

/// "カスタム" (manual drag order, unchanged), "名前順" (alphabetical by
/// display name, including aliases), "追加日順" (newest-added first — see
/// `LayoutDocument.dateAddedByID`), or "最終使用日順" (most-recently-launched
/// first — see `LayoutDocument.lastUsedByID`). Adding new raw-`String`
/// cases here is backward compatible on its own (an old `layout.json` never
/// contains a raw value that didn't exist yet when it was written) — unlike
/// adding a new *stored property* to a `Codable` struct, no `decodeIfPresent`
/// dance is needed for the enum itself.
public enum SortMode: String, Codable, Sendable {
    case custom
    case name
    case dateAdded
    case lastUsed
    case usage
}

/// Selectable app-icon designs — all original artwork, never a reproduction
/// of Apple's or any
/// competitor's actual icon. Adding new raw-`String` cases here is
/// backward compatible on its own, same reasoning as `SortMode` above.
public enum AppIconStyle: String, Codable, Sendable, CaseIterable {
    case classic
    case monochrome
    case solid
    case diagonal
}

/// Whether the app's context menus show an SF Symbol beside each item.
///
/// macOS 27 hides symbol images in menus by default. `automatic` leaves that
/// to the system — shown on macOS 26, typically hidden on 27 — while
/// `visible` and `hidden` settle it either way. Raw-`String`, so a case added
/// later decodes the same way `SortMode` does.
public enum MenuIconVisibility: String, Codable, Sendable, CaseIterable {
    case automatic
    case visible
    case hidden
}

/// Whether the launcher's full-screen backdrop (`LauncherBackgroundView`)
/// shows the real desktop wallpaper directly, or a dimmed/tinted "glass"
/// treatment over it. Adding new raw-`String` cases here is backward
/// compatible on its own, same reasoning as `SortMode` above.
public enum LauncherBackgroundMode: String, Codable, Sendable {
    case wallpaper
    case glass
}

public enum LauncherScreenTarget: String, Codable, Sendable, CaseIterable {
    case cursor
    case main
    case active
    case dock
}

/// Populated in Phase 6 (Customization); present now so the schema doesn't
/// need a migration just to add it later.
///
/// Uses a hand-written `Codable` implementation (`decodeIfPresent(...) ??
/// default`) rather than the synthesized one: a synthesized decoder
/// requires every key present in the JSON, so adding a field like
/// `sortMode` here would fail to decode any `layout.json` saved before
/// that field existed — the whole document would then fall back past the
/// last-known-good backup (usually written in the same pre-change schema)
/// straight to `LayoutDocument.empty`, silently wiping the user's real
/// grid. This same risk applies to `TriggerSettings` and `LayoutDocument`
/// below — all three now decode new fields leniently for exactly this
/// reason.
public struct GridSettings: Codable, Sendable, Hashable {
    public var columns: Int
    public var rows: Int
    public var horizontalSpacing: Double
    public var verticalSpacing: Double
    public var labelVisible: Bool
    public var windowed: Bool
    public var pageMargins: Double
    public var folderGridSize: Int
    public var sortMode: SortMode
    public var sortReversed: Bool
    public var sortFolders: Bool
    /// Multiplier applied to the icon's computed cell ceiling. Kept in the
    /// persisted grid settings so icon-size choices survive relaunches without
    /// changing the page-capacity reflow model.
    public var iconScale: Double

    public init(
        columns: Int,
        rows: Int,
        horizontalSpacing: Double,
        verticalSpacing: Double,
        labelVisible: Bool,
        pageMargins: Double,
        folderGridSize: Int,
        sortMode: SortMode = .custom,
        sortReversed: Bool = false,
        sortFolders: Bool = true,
        iconScale: Double = 1.0,
        windowed: Bool = false
    ) {
        self.columns = columns
        self.rows = rows
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.labelVisible = labelVisible
        self.windowed = windowed
        self.pageMargins = pageMargins
        self.folderGridSize = folderGridSize
        self.sortMode = sortMode
        self.sortReversed = sortReversed
        self.sortFolders = sortFolders
        self.iconScale = iconScale
    }

    private enum CodingKeys: String, CodingKey {
        case columns, rows, horizontalSpacing, verticalSpacing, labelVisible, pageMargins, folderGridSize, sortMode, sortReversed, sortFolders, iconScale, windowed
    }

    /// What a decoded value is held to. These are wider than the Settings
    /// controls offer: the point is not to re-check what the UI already limits,
    /// but to keep a damaged or hand-edited file from reaching arithmetic that
    /// traps (`columns * rows` overflows on an extreme integer, and the app then
    /// crashes at every launch) or a layout that cannot be drawn.
    static let columnRange = 1...24
    static let rowRange = 1...16
    static let spacingRange = 0.0...200.0
    static let marginRange = 0.0...400.0
    static let folderGridSizeRange = 1...100
    static let iconScaleRange = 0.5...2.0

    private static func clamped<Value: Comparable>(_ value: Value, to range: ClosedRange<Value>) -> Value {
        min(max(value, range.lowerBound), range.upperBound)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        columns = Self.clamped(try container.decode(Int.self, forKey: .columns), to: Self.columnRange)
        rows = Self.clamped(try container.decode(Int.self, forKey: .rows), to: Self.rowRange)
        horizontalSpacing = Self.clamped(try container.decode(Double.self, forKey: .horizontalSpacing), to: Self.spacingRange)
        verticalSpacing = Self.clamped(try container.decode(Double.self, forKey: .verticalSpacing), to: Self.spacingRange)
        labelVisible = try container.decode(Bool.self, forKey: .labelVisible)
        windowed = try container.decodeIfPresent(Bool.self, forKey: .windowed) ?? false
        pageMargins = Self.clamped(try container.decode(Double.self, forKey: .pageMargins), to: Self.marginRange)
        folderGridSize = Self.clamped(try container.decode(Int.self, forKey: .folderGridSize), to: Self.folderGridSizeRange)
        // A value this version does not know — written by a newer one — falls
        // back to the default for that one setting; failing here took the whole
        // document down with it, and the layout with it.
        sortMode = (try? container.decodeIfPresent(SortMode.self, forKey: .sortMode)) ?? .custom
        sortReversed = (try? container.decodeIfPresent(Bool.self, forKey: .sortReversed)) ?? false
        sortFolders = (try? container.decodeIfPresent(Bool.self, forKey: .sortFolders)) ?? true
        iconScale = Self.clamped(try container.decodeIfPresent(Double.self, forKey: .iconScale) ?? 1.05, to: Self.iconScaleRange)
    }

    public static let `default` = GridSettings(
        columns: 7,
        rows: 5,
        horizontalSpacing: 24,
        verticalSpacing: 24,
        labelVisible: true,
        pageMargins: 40,
        folderGridSize: 9,
        sortMode: .custom,
        iconScale: 1.05
    )
}

/// Populated in Phase 6; reserved now.
public struct CustomSourceConfig: Codable, Sendable, Hashable {
    public var id: String
    public var rootPath: String
    public var recursive: Bool
    public var includeGlobs: [String]
    public var excludeGlobs: [String]
    public var priority: Int
    public var enabled: Bool

    public init(
        id: String,
        rootPath: String,
        recursive: Bool,
        includeGlobs: [String],
        excludeGlobs: [String],
        priority: Int,
        enabled: Bool
    ) {
        self.id = id
        self.rootPath = rootPath
        self.recursive = recursive
        self.includeGlobs = includeGlobs
        self.excludeGlobs = excludeGlobs
        self.priority = priority
        self.enabled = enabled
    }
}

/// Populated in Phase 5; reserved now.
///
/// Hand-written `Codable` (see `GridSettings`'s doc comment for why):
/// `multitouchFingerCount` was added after this struct already had real
/// saved data on disk, and a synthesized decoder would fail closed on any
/// `layout.json` missing that key.
/// A snapshot of what this app overwrote in another app's own trackpad
/// preference domains (`com.apple.AppleMultitouchTrackpad`/
/// `com.apple.driver.AppleBluetoothMultitouch.trackpad`) and the related Dock
    /// preferences to disable conflicting system gestures — see
/// `Triggers.ConflictingGestureManager`.
/// `values`' entries being `nil` (i.e. the dictionary's optional Int value,
/// not a missing key) means "this domain didn't have the key set at all
/// before" — distinct from `0` ("existed, was already off") — so restoring
/// can put back the exact prior state rather than assuming a default.
public struct GestureConflictBackup: Codable, Sendable, Equatable {
    /// The finger count that was selected when the restore point was made.
    /// Kept for compatibility with documents written before both pinch keys
    /// were managed together.
    public var fingerCount: Int
    /// Legacy per-domain values for `fingerCount`.  New restore points also
    /// populate `valuesByFingerCount`; retaining this field keeps older
    /// callers and on-disk documents source-compatible.
    public var values: [String: Int?]
    /// Exact pre-change values for both supported system pinch keys.  The
    /// outer key is the finger count (4 or 5), and the inner key is one of
    /// `ConflictingGestureManager.domains`.
    public var valuesByFingerCount: [Int: [String: Int?]]?
    /// The Dock preference that controls macOS Launchpad's own pinch action.
    /// This is kept separate from the per-finger trackpad map because it is a
    /// different domain and may be absent (nil) before the user ever changed
    /// the setting.
    public var launchpadGestureValue: Int?
    public var launchpadGestureWasPresent: Bool
    /// False for legacy backups written before the Dock key was part of the
    /// transaction. This distinguishes "captured and originally absent" from
    /// "not captured at all" so restoring an old backup never deletes a key it
    /// did not own.
    public var launchpadGestureCaptured: Bool
    /// Exact values for the four/five-finger navigation keys that can compete
    /// with the app's trackpad gesture. The outer key is the preference key;
    /// the inner key is one of `ConflictingGestureManager.domains`.
    public var trackpadGestureValues: [String: [String: Int?]]?
    /// Dock gesture values managed in the same reversible transaction.
    /// `dockGesturesCaptured` distinguishes a new snapshot (where nil means
    /// "absent") from older backups that never owned these keys.
    public var dockGestureValues: [String: Int?]?
    public var dockGesturesCaptured: Bool
    /// The preferences this app actually wrote, as `domain|key` — a restore
    /// puts back those and nothing else. The snapshot holds every gesture key
    /// that could compete, written or not, and restoring all of it reverted
    /// whatever the user had changed in System Settings meanwhile. `nil` for a
    /// restore point made before this was recorded: what it wrote is unknown,
    /// so it keeps restoring everything it captured.
    public var appliedKeys: [String]?

    public init(
        fingerCount: Int,
        values: [String: Int?],
        valuesByFingerCount: [Int: [String: Int?]]? = nil,
        launchpadGestureValue: Int? = nil,
        launchpadGestureWasPresent: Bool = false,
        launchpadGestureCaptured: Bool = false,
        trackpadGestureValues: [String: [String: Int?]]? = nil,
        dockGestureValues: [String: Int?]? = nil,
        dockGesturesCaptured: Bool = false,
        appliedKeys: [String]? = nil
    ) {
        self.fingerCount = fingerCount
        self.values = values
        self.valuesByFingerCount = valuesByFingerCount
        self.launchpadGestureValue = launchpadGestureValue
        self.launchpadGestureWasPresent = launchpadGestureWasPresent
        self.launchpadGestureCaptured = launchpadGestureCaptured
        self.trackpadGestureValues = trackpadGestureValues
        self.dockGestureValues = dockGestureValues
        self.dockGesturesCaptured = dockGesturesCaptured
        self.appliedKeys = appliedKeys
    }

    private enum CodingKeys: String, CodingKey {
        case fingerCount, values, valuesByFingerCount, launchpadGestureValue, launchpadGestureWasPresent, launchpadGestureCaptured, trackpadGestureValues, dockGestureValues, dockGesturesCaptured, appliedKeys
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fingerCount = try container.decode(Int.self, forKey: .fingerCount)
        values = try container.decode([String: Int?].self, forKey: .values)
        valuesByFingerCount = try container.decodeIfPresent(
            [Int: [String: Int?]].self,
            forKey: .valuesByFingerCount
        )
        launchpadGestureValue = try container.decodeIfPresent(Int.self, forKey: .launchpadGestureValue)
        launchpadGestureWasPresent = try container.decodeIfPresent(Bool.self, forKey: .launchpadGestureWasPresent)
            ?? container.contains(.launchpadGestureValue)
        launchpadGestureCaptured = try container.decodeIfPresent(Bool.self, forKey: .launchpadGestureCaptured)
            ?? container.contains(.launchpadGestureValue)
        trackpadGestureValues = try container.decodeIfPresent(
            [String: [String: Int?]].self,
            forKey: .trackpadGestureValues
        )
        dockGestureValues = try container.decodeIfPresent([String: Int?].self, forKey: .dockGestureValues)
        dockGesturesCaptured = try container.decodeIfPresent(Bool.self, forKey: .dockGesturesCaptured) ?? false
        appliedKeys = try container.decodeIfPresent([String].self, forKey: .appliedKeys)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fingerCount, forKey: .fingerCount)
        try container.encode(values, forKey: .values)
        try container.encodeIfPresent(valuesByFingerCount, forKey: .valuesByFingerCount)
        if launchpadGestureCaptured {
            try container.encode(true, forKey: .launchpadGestureCaptured)
            try container.encode(launchpadGestureWasPresent, forKey: .launchpadGestureWasPresent)
            if let launchpadGestureValue {
                try container.encode(launchpadGestureValue, forKey: .launchpadGestureValue)
            } else {
                try container.encodeNil(forKey: .launchpadGestureValue)
            }
        }
        try container.encodeIfPresent(trackpadGestureValues, forKey: .trackpadGestureValues)
        if dockGesturesCaptured {
            try container.encode(true, forKey: .dockGesturesCaptured)
            try container.encodeIfPresent(dockGestureValues, forKey: .dockGestureValues)
        }
        try container.encodeIfPresent(appliedKeys, forKey: .appliedKeys)
    }
}

public struct TriggerSettings: Codable, Sendable, Equatable {
    public var hotkeyEnabled: Bool
    public var hotkeyKeyCode: UInt16?
    public var hotkeyModifierFlags: UInt
    public var hotCornersEnabled: [String: Bool] // "topLeft"/"topRight"/"bottomLeft"/"bottomRight" -> enabled
    public var f4Enabled: Bool
    public var multitouchGestureEnabled: Bool
    public var multitouchSensitivity: Double
    /// Selected Launchpad finger count. The sibling count remains available to
    /// macOS, matching the system arbitration model; this scalar stays
    /// Codable-compatible with older documents.
    public var multitouchFingerCount: Int
    /// Legacy persisted compatibility bit. Runtime conflict suppression is
    /// derived from `multitouchGestureEnabled`; `gestureConflictBackup` is the
    /// corresponding reversible restore point while that trigger is active.
    public var gestureConflictPreventionEnabled: Bool
    public var gestureConflictBackup: GestureConflictBackup?

    public init(
        hotkeyEnabled: Bool,
        hotkeyKeyCode: UInt16?,
        hotkeyModifierFlags: UInt,
        hotCornersEnabled: [String: Bool],
        f4Enabled: Bool,
        multitouchGestureEnabled: Bool,
        multitouchSensitivity: Double,
        multitouchFingerCount: Int,
        gestureConflictPreventionEnabled: Bool,
        gestureConflictBackup: GestureConflictBackup?
    ) {
        self.hotkeyEnabled = hotkeyEnabled
        self.hotkeyKeyCode = hotkeyKeyCode
        self.hotkeyModifierFlags = hotkeyModifierFlags
        self.hotCornersEnabled = hotCornersEnabled
        self.f4Enabled = f4Enabled
        self.multitouchGestureEnabled = multitouchGestureEnabled
        self.multitouchSensitivity = multitouchSensitivity
        self.multitouchFingerCount = multitouchFingerCount
        self.gestureConflictPreventionEnabled = gestureConflictPreventionEnabled
        self.gestureConflictBackup = gestureConflictBackup
    }

    private enum CodingKeys: String, CodingKey {
        case hotkeyEnabled, hotkeyKeyCode, hotkeyModifierFlags, hotCornersEnabled, f4Enabled, multitouchGestureEnabled, multitouchSensitivity, multitouchFingerCount, gestureConflictPreventionEnabled, gestureConflictBackup
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hotkeyEnabled = try container.decode(Bool.self, forKey: .hotkeyEnabled)
        hotkeyKeyCode = try container.decodeIfPresent(UInt16.self, forKey: .hotkeyKeyCode)
        hotkeyModifierFlags = try container.decode(UInt.self, forKey: .hotkeyModifierFlags)
        hotCornersEnabled = try container.decode([String: Bool].self, forKey: .hotCornersEnabled)
        f4Enabled = try container.decode(Bool.self, forKey: .f4Enabled)
        multitouchGestureEnabled = try container.decode(Bool.self, forKey: .multitouchGestureEnabled)
        multitouchSensitivity = try container.decode(Double.self, forKey: .multitouchSensitivity)
        multitouchFingerCount = try container.decodeIfPresent(Int.self, forKey: .multitouchFingerCount) ?? 4
        gestureConflictPreventionEnabled = try container.decodeIfPresent(Bool.self, forKey: .gestureConflictPreventionEnabled) ?? false
        gestureConflictBackup = try container.decodeIfPresent(GestureConflictBackup.self, forKey: .gestureConflictBackup)
    }

    // hotCornersEnabled defaults with bottomRight on: real hands-on testing
    // found that relying on the 4-finger gesture alone left no
    // *discoverable* trigger for a first-time user — nobody finds a pinch
    // gesture by accident the way they'd notice a screen corner.
    // bottomRight matches classic Launchpad's own hot-corner convention.
    // F4 needs Input Monitoring permission this app bundle doesn't request
    // yet; the hotkey needs a key code, which the Settings UI now lets you
    // record (see HotkeyRecorderView) but still defaults to off until you
    // set one.
    //
    // multitouchGestureEnabled defaults to false (flipped back from an
    // earlier true default): real hands-on testing found the 4-finger
    // pinch/spread collides with macOS's own default trackpad gesture
    // assignment for Launchpad/Mission Control — both this app's raw
    // MultitouchSupport listener and the system's own handler react to the
    // same physical gesture at once, which read as "barely usable," not a
    // bug in the gesture-matching logic itself. The hot corner (above) and
    // a user-recordable hotkey are enough of a discoverable default trigger
    // set without needing a gesture that fights the OS for the same input.
    public static let `default` = TriggerSettings(
        hotkeyEnabled: false,
        hotkeyKeyCode: nil,
        hotkeyModifierFlags: 0,
        hotCornersEnabled: ["bottomRight": true],
        f4Enabled: true,
        multitouchGestureEnabled: false,
        multitouchSensitivity: 0.5,
        multitouchFingerCount: 4,
        gestureConflictPreventionEnabled: false,
        gestureConflictBackup: nil
    )
}

/// What the layout remembers about an app besides where it was put: enough to
/// recognise it again after it moves. An app's identifier is derived from its
/// path, so moving or renaming it gives it a new one — and everything saved
/// under the old one (its place, its alias, whether it was hidden) would be
/// left pointing at nothing. The bundle identifier and the signing team do not
/// change with the path.
public struct KnownApplication: Codable, Sendable, Hashable {
    public var bundleIdentifier: String
    public var teamIdentifier: String?

    public init(bundleIdentifier: String, teamIdentifier: String?) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
    }
}

/// The full persisted state of the launcher, versioned for migration.
///
/// Hand-written `Codable` for the same reason as `GridSettings`/
/// `TriggerSettings` above: this is the outermost document, so any missing
/// key here (from a field added after real `layout.json` files already
/// existed) is what actually triggers the fall-through past the last-
/// known-good backup to `.empty` — the failure mode that motivated this
/// pattern in the first place.
public struct LayoutDocument: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var layoutMode: LayoutMode
    public var gridSettings: GridSettings
    public var pages: [[LayoutItem]]
    public var folders: [FolderID: Folder]
    public var aliases: [StableAppIdentifier: String]
    public var hiddenApplicationIDs: Set<StableAppIdentifier>
    public var customSources: [CustomSourceConfig]
    public var triggerSettings: TriggerSettings
    /// When on, the launcher paints *over* the real Dock (pre-Phase-14
    /// behavior) instead of sitting one level below it — see
    /// `LauncherWindow`'s level calculation.
    public var hideDockWhileLauncherOpen: Bool
    /// When each app was first placed onto a page/into a folder — the basis
    /// for `SortMode.dateAdded`. Apps placed before this field existed have
    /// no entry here; `GridModel.backfillMissingDateAdded()` fills those in
    /// lazily using each app's existing position as a proxy for "roughly
    /// when added," rather than leaving them all tied at "unknown."
    public var dateAddedByID: [StableAppIdentifier: Date]
    /// When each app was last actually launched — the basis for
    /// `SortMode.lastUsed`. An app never launched (or launched before this
    /// field existed) simply has no entry; sorting treats that as
    /// `.distantPast` (see `GridModel`'s sort comparators), so never-used
    /// apps sink to the end under a "most recent first" sort rather than
    /// contaminating the order of apps that do have real data.
    public var lastUsedByID: [StableAppIdentifier: Date]
    /// The app's own selected icon design — an app-wide preference (not a
    /// grid layout setting, so it lives as a top-level field rather than
    /// nested in `GridSettings`). Applied at runtime via
    /// `NSApp.applicationIconImage`; see `Settings.AppIconStyleApplier`.
    public var appIconStyle: AppIconStyle
    /// Whether the menu bar has a `NSStatusItem` for this app — see
    /// `Settings.MenuBarIconController`. On by default: with `LSUIElement`
    /// (no Dock icon), this is the one persistently-visible entry point
    /// while the launcher itself is hidden.
    public var showsMenuBarIcon: Bool
    /// Whether LSUIElement (menu-bar) applications are eligible for the grid
    /// and launcher search. LSBackgroundOnly records remain excluded
    /// regardless of this setting. Missing keys in older layout files decode
    /// to true so existing users see menu-bar apps after the upgrade.
    public var showMenuBarApplications: Bool
    /// When off (the default), hidden apps (`hiddenApplicationIDs`) are
    /// excluded from search results, matching how they're already excluded
    /// from the grid itself. Real, confirmed gap found while implementing
    /// this: no such exclusion existed before this field — hidden apps were
    /// always searchable regardless of this setting's absence.
    public var showsHiddenAppsInSearch: Bool
    public var backgroundMode: LauncherBackgroundMode
    /// 0...1 — only meaningful when `backgroundMode == .glass`; see
    /// `LauncherBackgroundView.Configuration.materialIntensity`.
    public var glassMaterialIntensity: Double
    /// Only meaningful when `backgroundMode == .wallpaper`; see
    /// `LauncherBackgroundView.Configuration.blursWallpaper`.
    public var blursWallpaper: Bool
    public var screenTarget: LauncherScreenTarget
    public var closeOnBackgroundClick: Bool
    public var returnToFirstPage: Bool
    public var wallpaperBlurRadius: Double
    public var menuIconVisibility: MenuIconVisibility
    /// Kept for every app currently known and every app the layout still refers
    /// to — see `KnownApplication`. Absent from a file written before it existed.
    public var knownApplications: [StableAppIdentifier: KnownApplication]

    public init(
        schemaVersion: Int,
        layoutMode: LayoutMode,
        gridSettings: GridSettings,
        pages: [[LayoutItem]],
        folders: [FolderID: Folder],
        aliases: [StableAppIdentifier: String],
        hiddenApplicationIDs: Set<StableAppIdentifier>,
        customSources: [CustomSourceConfig],
        triggerSettings: TriggerSettings,
        hideDockWhileLauncherOpen: Bool = false,
        dateAddedByID: [StableAppIdentifier: Date] = [:],
        lastUsedByID: [StableAppIdentifier: Date] = [:],
        appIconStyle: AppIconStyle = .classic,
        showsMenuBarIcon: Bool = true,
        showMenuBarApplications: Bool = true,
        showsHiddenAppsInSearch: Bool = false,
        backgroundMode: LauncherBackgroundMode = .glass,
        glassMaterialIntensity: Double = 0.35,
        blursWallpaper: Bool = true,
        wallpaperBlurRadius: Double = 8,
        returnToFirstPage: Bool = false,
        closeOnBackgroundClick: Bool = true,
        screenTarget: LauncherScreenTarget = .cursor,
        menuIconVisibility: MenuIconVisibility = .automatic,
        knownApplications: [StableAppIdentifier: KnownApplication] = [:]
    ) {
        self.knownApplications = knownApplications
        self.schemaVersion = schemaVersion
        self.layoutMode = layoutMode
        self.gridSettings = gridSettings
        self.pages = pages
        self.folders = folders
        self.aliases = aliases
        self.hiddenApplicationIDs = hiddenApplicationIDs
        self.customSources = customSources
        self.triggerSettings = triggerSettings
        self.hideDockWhileLauncherOpen = hideDockWhileLauncherOpen
        self.dateAddedByID = dateAddedByID
        self.lastUsedByID = lastUsedByID
        self.appIconStyle = appIconStyle
        self.showsMenuBarIcon = showsMenuBarIcon
        self.showMenuBarApplications = showMenuBarApplications
        self.showsHiddenAppsInSearch = showsHiddenAppsInSearch
        self.backgroundMode = backgroundMode
        self.glassMaterialIntensity = glassMaterialIntensity
        self.blursWallpaper = blursWallpaper
        self.screenTarget = screenTarget
        self.closeOnBackgroundClick = closeOnBackgroundClick
        self.returnToFirstPage = returnToFirstPage
        self.wallpaperBlurRadius = wallpaperBlurRadius.isFinite ? min(max(wallpaperBlurRadius, 0), 40) : 8
        self.menuIconVisibility = menuIconVisibility
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, layoutMode, gridSettings, pages, folders, aliases, hiddenApplicationIDs, customSources, triggerSettings, hideDockWhileLauncherOpen, dateAddedByID, lastUsedByID, appIconStyle, showsMenuBarIcon, showMenuBarApplications, showsHiddenAppsInSearch, backgroundMode, glassMaterialIntensity, blursWallpaper, wallpaperBlurRadius, returnToFirstPage, closeOnBackgroundClick, screenTarget, menuIconVisibility, knownApplications
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        layoutMode = (try? container.decode(LayoutMode.self, forKey: .layoutMode)) ?? .paged
        gridSettings = try container.decode(GridSettings.self, forKey: .gridSettings)
        pages = try container.decode([[LayoutItem]].self, forKey: .pages)
        folders = try container.decode([FolderID: Folder].self, forKey: .folders)
        aliases = try container.decode([StableAppIdentifier: String].self, forKey: .aliases)
        hiddenApplicationIDs = try container.decode(Set<StableAppIdentifier>.self, forKey: .hiddenApplicationIDs)
        // Duplicate IDs would trap later in CatalogSnapshotStore; keep the first occurrence.
        var seenCustomSourceIDs = Set<String>()
        customSources = try container.decode([CustomSourceConfig].self, forKey: .customSources)
            .filter { seenCustomSourceIDs.insert($0.id).inserted }
        triggerSettings = try container.decode(TriggerSettings.self, forKey: .triggerSettings)
        hideDockWhileLauncherOpen = try container.decodeIfPresent(Bool.self, forKey: .hideDockWhileLauncherOpen) ?? false
        dateAddedByID = try container.decodeIfPresent([StableAppIdentifier: Date].self, forKey: .dateAddedByID) ?? [:]
        lastUsedByID = try container.decodeIfPresent([StableAppIdentifier: Date].self, forKey: .lastUsedByID) ?? [:]
        appIconStyle = (try? container.decodeIfPresent(AppIconStyle.self, forKey: .appIconStyle)) ?? .classic
        showsMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .showsMenuBarIcon) ?? true
        showMenuBarApplications = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarApplications) ?? true
        showsHiddenAppsInSearch = try container.decodeIfPresent(Bool.self, forKey: .showsHiddenAppsInSearch) ?? false
        backgroundMode = (try? container.decodeIfPresent(LauncherBackgroundMode.self, forKey: .backgroundMode)) ?? .glass
        glassMaterialIntensity = min(max(try container.decodeIfPresent(Double.self, forKey: .glassMaterialIntensity) ?? 0.35, 0), 1)
        blursWallpaper = try container.decodeIfPresent(Bool.self, forKey: .blursWallpaper) ?? true
        let radius = (try? container.decodeIfPresent(Double.self, forKey: .wallpaperBlurRadius)) ?? 8
        wallpaperBlurRadius = radius.isFinite ? min(max(radius, 0), 40) : 8
        returnToFirstPage = (try? container.decodeIfPresent(Bool.self, forKey: .returnToFirstPage)) ?? false
        closeOnBackgroundClick = (try? container.decodeIfPresent(Bool.self, forKey: .closeOnBackgroundClick)) ?? true
        screenTarget = (try? container.decodeIfPresent(LauncherScreenTarget.self, forKey: .screenTarget)) ?? .cursor
        menuIconVisibility = (try? container.decodeIfPresent(MenuIconVisibility.self, forKey: .menuIconVisibility)) ?? .automatic
        knownApplications = (try? container.decodeIfPresent([StableAppIdentifier: KnownApplication].self, forKey: .knownApplications)) ?? [:]
    }

    public static let currentSchemaVersion = 1

    public static let empty = LayoutDocument(
        schemaVersion: currentSchemaVersion,
        layoutMode: .paged,
        gridSettings: .default,
        pages: [[]],
        folders: [:],
        aliases: [:],
        hiddenApplicationIDs: [],
        customSources: [],
        triggerSettings: .default,
        hideDockWhileLauncherOpen: false,
        dateAddedByID: [:],
        lastUsedByID: [:],
        appIconStyle: .classic,
        showMenuBarApplications: true
    )
}
