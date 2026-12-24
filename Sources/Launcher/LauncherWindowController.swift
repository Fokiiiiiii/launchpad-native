import AppKit
import Catalog
import CoreGraphics
import Diagnostics
import Grid
import Persistence

/// Owns the single launcher window instance for the whole app — callers
/// never create a second one, which is what satisfies "複数ディスプレイで
/// 同時に複数インスタンスを表示しない": there is exactly one window, moved
/// to whichever screen is relevant each time it opens.
@MainActor
public final class LauncherWindowController: NSObject, NSWindowDelegate {
    private var window: LauncherWindow?
    private var viewController: LauncherViewController?
    private var rootContentView: NSView?
    /// Held so `updateBackgroundSettings(mode:materialIntensity:blursWallpaper:)`
    /// can live-update the retained background when Settings' controls change.
    private var backgroundView: LauncherBackgroundView?
    private let viewModel = LauncherViewModel()
    private let gridModel: GridModel
    private let iconCache: IconCache
    private struct ShownGeometry: Equatable {
        let frame: NSRect
        let displayID: CGDirectDisplayID
    }
    private var lastShownGeometry: ShownGeometry?
    /// Pending delayed release of the decoded-icon memory cache — see
    /// `scheduleIconCacheEviction()`. Cancelled whenever the launcher reopens.
    private var iconEvictionTask: Task<Void, Never>?
    private static let iconEvictionDelayNanoseconds: UInt64 = 600_000_000_000
    private let menuBarVisibility = SystemMenuBarVisibility()
    private var hasAttemptedLegacyImport = false
    private var latestRecords: [ApplicationRecord] = []
    private var onOpenSettings: (() -> Void)?
    private var onRequestUninstall: ((ApplicationRecord) -> Void)?
    private var onDidHide: (() -> Void)?
    /// Incremented on every show()/hide() call — a hide() animation's
    /// completion handler checks this before calling `orderOut`, so an
    /// interrupting show() (same-trigger reopen mid-close-animation, or the
    /// pinch/spread gestures firing in quick succession) never has its
    /// window yanked back out from under it by a stale completion. This is
    /// the AppKit-reachable version of apple-design's interruptibility rule
    /// — there's no true velocity-carrying spring re-target across a
    /// reversal here, but a reversal can never leave the window in the
    /// wrong final state either.
    private var animationGeneration = 0
    /// True from `hide()` until the window is ordered out. The window still counts
    /// as visible to AppKit while it fades, and everything that dismisses the
    /// launcher (the launch itself, the other app activating, losing key) arrives
    /// during that fade: each one used to start the fade over, and a trigger
    /// pressed then closed the launcher again instead of bringing it back.
    private var isHiding = false
    /// The app that was in front when the launcher opened, to hand the keyboard
    /// back to when it is dismissed without launching anything.
    private var previousApplication: NSRunningApplication?
    public var isVisible: Bool {
        !isHiding && window?.isVisible ?? false
    }

    var windowForTesting: NSWindow? { window }

    public var currentScreen: NSScreen? {
        window?.screen
    }

    public init(iconCache: IconCache, layoutStore: LayoutStore) {
        self.iconCache = iconCache
        self.gridModel = GridModel(layoutStore: layoutStore)
        super.init()
    }

    deinit {
        let menuBarVisibility = menuBarVisibility
        Task { @MainActor in
            _ = menuBarVisibility.setHidden(false)
            NSApp.presentationOptions = []
        }
    }

    private func setLauncherPresentation(active: Bool) {
        let active = active && !gridModel.gridSettings.windowed
        NSApp.presentationOptions = active
            ? Self.launcherPresentationOptions(
                hideDock: gridModel.hideDockWhileLauncherOpen,
                menuBarHiddenPrivately: menuBarVisibility.isAvailable,
                suppressesScreenCorners: Self.suppressesScreenCorners
            )
            : []
        let menuBarStatus = menuBarVisibility.setHidden(active)
        if active, let menuBarStatus, menuBarStatus != 0 {
            NSApp.presentationOptions = Self.launcherPresentationOptions(
                hideDock: gridModel.hideDockWhileLauncherOpen,
                menuBarHiddenPrivately: false,
                suppressesScreenCorners: Self.suppressesScreenCorners
            )
        }
        if menuBarStatus == nil {
            DiagnosticsLog.launcher.error(
                "system menu-bar visibility API unavailable; using presentation-options fallback"
            )
        } else if let menuBarStatus, menuBarStatus != 0 {
            DiagnosticsLog.launcher.error(
                "system menu-bar visibility update failed with status \(menuBarStatus, privacy: .public)"
            )
        }
        DiagnosticsLog.launcher.info(
            "launcher presentation: active=\(active, privacy: .public), menuBarStatus=\(String(describing: menuBarStatus), privacy: .public), optionsRaw=\(NSApp.presentationOptions.rawValue, privacy: .public), currentSystemOptionsRaw=\(NSApp.currentSystemPresentationOptions.rawValue, privacy: .public), hideDock=\(self.gridModel.hideDockWhileLauncherOpen, privacy: .public), isActive=\(NSApp.isActive, privacy: .public), frontmostPID=\(Self.frontmostPID, privacy: .public)"
        )
    }

    /// `suppressesScreenCorners` keeps the system's hot corners quiet while the
    /// launcher is open (macOS 27 and later). Dragging an icon to a page edge
    /// to turn the page ends near a screen corner often enough that Mission
    /// Control or Quick Note would fire mid-drag. The option only takes effect
    /// alongside `.autoHideDock` or `.hideDock`, so it is added only where one
    /// of those is already in the set — with the Dock left fully visible there
    /// is nothing for it to attach to.
    static func launcherPresentationOptions(
        hideDock: Bool,
        menuBarHiddenPrivately: Bool,
        suppressesScreenCorners: Bool = false
    ) -> NSApplication.PresentationOptions {
        var options: NSApplication.PresentationOptions
        if menuBarHiddenPrivately {
            options = hideDock ? [.hideDock] : []
        } else {
            options = hideDock ? [.autoHideMenuBar, .hideDock] : [.autoHideMenuBar, .autoHideDock]
        }
        if suppressesScreenCorners, !options.isDisjoint(with: [.autoHideDock, .hideDock]) {
            if #available(macOS 27, *) {
                options.insert(.disableScreenCornerInteractions)
            }
        }
        return options
    }

    private static var suppressesScreenCorners: Bool {
        if #available(macOS 27, *) { return true }
        return false
    }

    public func prepareForTermination() {
        setLauncherPresentation(active: false)
    }

    private static var frontmostPID: pid_t {
        NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    private func logOverlayState(_ event: String, window: NSWindow? = nil) {
        let target = window ?? self.window
        DiagnosticsLog.launcher.info(
            "overlay state: event=\(event, privacy: .public), styleMaskFullScreen=\(target?.styleMask.contains(.fullScreen) ?? false, privacy: .public), fullScreenPrimary=\(target?.collectionBehavior.contains(.fullScreenPrimary) ?? false, privacy: .public), optionsRaw=\(NSApp.presentationOptions.rawValue, privacy: .public), currentSystemOptionsRaw=\(NSApp.currentSystemPresentationOptions.rawValue, privacy: .public), isActive=\(NSApp.isActive, privacy: .public), frontmostPID=\(Self.frontmostPID, privacy: .public)"
        )
    }

    private func refreshOverlayLayout(reason: String) {
        if let window, let screen = window.screen {
            let origin = CGPoint(x: window.frame.minX - screen.frame.minX, y: window.frame.minY - screen.frame.minY)
            backgroundView?.update(screen: screen, viewportOrigin: origin)
        }
        viewController?.refreshDockLayout()
        logOverlayState(reason)
    }

    /// Set once by the composition root (`AppDelegate`) after both this
    /// controller and the Settings window controller exist — avoids a
    /// circular initializer dependency between the two.
    public func setOnOpenSettings(_ handler: @escaping () -> Void) {
        onOpenSettings = handler
    }

    /// Set once by the composition root, same reasoning as
    /// `setOnOpenSettings` — avoids a circular initializer dependency with
    /// the Uninstall panel window controller.
    public func setOnRequestUninstall(_ handler: @escaping (ApplicationRecord) -> Void) {
        onRequestUninstall = handler
    }

    /// Set once by the composition root, same reasoning as
    /// `setOnOpenSettings`/`setOnRequestUninstall`.
    public func setOnDidHide(_ handler: @escaping () -> Void) {
        onDidHide = handler
    }

    public func loadGridDocument() async {
        await gridModel.loadDocument()
        // The layout document owns this setting; synchronize the search
        // model before the first catalog snapshot arrives.
        viewModel.setShowMenuBarApplications(gridModel.showMenuBarApplications)
    }

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `AppDelegate`'s `LAUNCHPAD_DEBUG_SEARCH_QUERY` doc
    /// comment for why this exists (driving/screenshotting the search
    /// results layout without Accessibility/GUI-scripting permission).
    public func debugSetSearchQuery(_ query: String) {
        viewController?.debugSetSearchQuery(query)
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `AppDelegate`'s `LAUNCHPAD_DEBUG_CLICK_SEARCH_FIELD`
    /// doc comment.
    public func debugSimulateSearchFieldClick() {
        viewController?.debugSimulateSearchFieldClick()
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `AppDelegate`'s
    /// `LAUNCHPAD_DEBUG_RIGHT_CLICK_SEARCH_RESULT` doc comment.
    public func debugSimulateSearchResultRightClick() {
        viewController?.debugSimulateSearchResultRightClick()
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `AppDelegate`'s `LAUNCHPAD_DEBUG_TYPE_SEARCH_FIELD`
    /// doc comment (Round 13 §E).
    public func debugSimulateSearchFieldTyping(_ text: String) {
        viewController?.debugSimulateSearchFieldTyping(text)
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `GridViewController.debugSimulatePageDrag`'s doc
    /// comment for why this exists.
    public func debugSimulatePageDrag(commit: Bool) {
        viewController?.debugSimulatePageDrag(commit: commit)
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `GridViewController.debugOpenFolder`'s doc
    /// comment for why this exists.
    public func debugOpenFolder(ordinal: Int) {
        viewController?.debugOpenFolder(ordinal: ordinal)
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `GridViewController.debugSimulateItemDrag`'s doc
    /// comment for why this exists.
    public func debugSimulateItemDrag(mode: String) {
        viewController?.debugSimulateItemDrag(mode: mode)
    }
    #endif

    /// Exposed so composition-root code (`AppDelegate`, the Settings window)
    /// can read/mutate grid settings, custom sources, hidden apps, and
    /// aliases without this controller growing one pass-through accessor per
    /// concern.
    public var model: GridModel {
        gridModel
    }

    public var triggerSettings: TriggerSettings {
        gridModel.triggerSettings
    }

    public func updateTriggerSettings(_ settings: TriggerSettings) async {
        gridModel.updateTriggerSettings(settings)
        await gridModel.save()
    }

    /// Persists the Hide Dock preference and, if the launcher window
    /// already exists, re-applies its window level immediately — the
    /// window is created lazily on first `show()`, so there isn't always
    /// a live window to update yet, but there's nothing to lose either way
    /// since a freshly-created window already reads the persisted value.
    public func updateDockVisibilityPreference(_ hideDock: Bool) {
        gridModel.setHideDockWhileLauncherOpen(hideDock)
        Task { await gridModel.save() }
        if isVisible {
            setLauncherPresentation(active: true)
        }
        window?.applyDockVisibilityPreference(
            hideDock: hideDock && !gridModel.gridSettings.windowed,
            reason: "settings update",
            screenFrame: window?.screen.map { Self.launcherFrame(screenFrame: $0.frame, visibleFrame: $0.visibleFrame, windowed: gridModel.gridSettings.windowed) }
        )
        viewController?.refreshDockLayout()
    }

    private func currentBackgroundConfiguration() -> LauncherBackgroundView.Configuration {
        var config = LauncherBackgroundView.Configuration()
        config.mode = gridModel.backgroundMode
        config.materialIntensity = gridModel.glassMaterialIntensity
        config.blursWallpaper = gridModel.blursWallpaper
        config.wallpaperBlurRadius = gridModel.wallpaperBlurRadius
        return config
    }

    public func updateBackgroundSettings(mode: LauncherBackgroundMode, materialIntensity: Double, blursWallpaper: Bool, wallpaperBlurRadius: Double = 8) {
        var config = LauncherBackgroundView.Configuration()
        config.mode = mode
        config.materialIntensity = materialIntensity
        config.blursWallpaper = blursWallpaper
        config.wallpaperBlurRadius = wallpaperBlurRadius
        backgroundView?.update(configuration: config)
    }

    /// Called when Settings (which floats *above* the launcher without
    /// hiding it — see `SettingsWindowController`'s doc comment) closes —
    /// see `SettingsWindowController.windowWillClose`'s doc comment for the
    /// full explanation of why the launcher does not automatically regain
    /// key status on its own. A no-op if the
    /// launcher isn't currently visible (e.g. the user hid it first, then
    /// closed Settings separately) — nothing to reclaim in that case, and
    /// forcing a hidden window key/front would show it unexpectedly.
    public func reclaimKeyIfVisible() {
        guard let window, isVisible else {
            DiagnosticsLog.launcher.info("reclaimKeyIfVisible: bailed (window is nil or not visible)")
            return
        }
        // Confirmed via the `LAUNCHPAD_DEBUG_SETTINGS_KEY_RECLAIM` hook:
        // `makeKeyAndOrderFront` alone didn't stick — closing Settings (an
        // ordinary, activating window) can take the *application* itself
        // out of the active/frontmost state, same as `show()`'s own reason
        // for calling `NSApp.activate` before `makeKeyAndOrderFront` (see
        // that method's doc comment). Without reactivating the app first,
        // asking the launcher window to become key while some other app is
        // frontmost doesn't actually succeed.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DiagnosticsLog.launcher.info("reclaimKeyIfVisible: requested key, isKeyWindow now \(window.isKeyWindow, privacy: .public)")
    }

#if LAUNCHPAD_DEBUG_HOOKS
    /// Debug-only — see `AppDelegate`'s `LAUNCHPAD_DEBUG_SETTINGS_KEY_RECLAIM`
    /// doc comment.
    public func debugIsWindowKey() -> Bool {
        window?.isKeyWindow ?? false
    }
    #endif

    /// - Parameter isAuthoritative: `false` when `records` came from the
    ///   startup cache rather than a completed scan — see
    ///   `GridModel.reconcile(with:prunesMissingItems:)` for the grid-
    ///   reshuffling bug that distinction exists to prevent.
    public func updateRecords(_ records: [ApplicationRecord], isAuthoritative: Bool = true) {
        latestRecords = records

        // Legacy import must run BEFORE reconcile: `applyLegacyImportIfFirstRun`
        // only applies when the grid is still completely empty, and
        // `reconcile` itself fills the grid (alphabetically) with anything
        // unplaced — running reconcile first would make every subsequent
        // import attempt see a "non-empty" grid and silently no-op.
        // The startup cache can be partial. Importing against it would resolve only
        // the apps it holds and never try again, and filling the empty grid from it
        // would leave nothing for a later import to apply to; so a first run with
        // an empty layout waits for the first complete scan.
        if !hasAttemptedLegacyImport, !isAuthoritative, gridModel.hasNoArrangement {
            applySearchableRecords()
            return
        }
        if !hasAttemptedLegacyImport {
            hasAttemptedLegacyImport = true
            if let dbURL = LegacyLaunchpadImporter.defaultDatabaseURL() {
                let result = LegacyLaunchpadImporter.importLegacyLayout(from: dbURL, matching: records)
                if gridModel.applyLegacyImportIfFirstRun(result) {
                    DiagnosticsLog.launcher.info(
                        "Imported legacy Launchpad layout: \(result.folders.count, privacy: .public) folders, \(result.unresolvedBundleIDs.count, privacy: .public) unresolved bundle IDs"
                    )
                }
            }
        }

        if gridModel.reconcile(with: records, prunesMissingItems: isAuthoritative) {
            // An open folder's tiles remember where each app sat when it was drawn.
            // A change that came from outside, an app removed or added, leaves
            // them pointing at other apps, and "take out" or a reorder then acts on
            // the wrong one. Closing it is the cheap way to never get there.
            viewController?.closeOpenFolder()
            Task { await gridModel.save() }
        }
        // Reconcile first so search follows the same current page/folder order
        // as the visible grid, including newly imported or moved items.
        applySearchableRecords()
    }

    private func applySearchableRecords() {
        viewModel.setShowMenuBarApplications(gridModel.showMenuBarApplications)
        let orderedRecords = gridModel.orderedRecords(from: latestRecords)
        let searchable: [ApplicationRecord]
        if gridModel.showsHiddenAppsInSearch {
            searchable = orderedRecords
        } else {
            let hiddenValues = Set(gridModel.hiddenApplicationIdentifiers.map(\.value))
            searchable = orderedRecords.filter { !hiddenValues.contains($0.id.value) }
        }
        var aliases: [StableAppID: String] = [:]
        for record in searchable {
            if let alias = gridModel.alias(for: record.id) {
                aliases[record.id] = alias
            }
        }
        viewModel.setRecords(searchable, aliases: aliases)
    }

    /// Called from Settings when `showsHiddenAppsInSearch` changes, so the
    /// toggle takes effect immediately rather than waiting for the next
    /// catalog scan/FSEvents update.
    public func refreshSearchableRecords() {
        applySearchableRecords()
        viewController?.reloadGrid()
    }

    /// Same-trigger reinvocation closes it; otherwise it opens (or moves to
    /// the current pointer's screen if already open elsewhere).
    public func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    static func launcherFrame(screenFrame: NSRect, visibleFrame: NSRect, windowed: Bool) -> NSRect {
        guard windowed else { return screenFrame }
        let width = min(1100, visibleFrame.width * 0.85)
        let height = min(760, visibleFrame.height * 0.85)
        return NSRect(x: visibleFrame.midX - width / 2, y: visibleFrame.midY - height / 2, width: width, height: height).integral
    }

    public func show() {
        // Phase 9 measurement: "warm trigger to first frame" — the window
        // already exists on every call after the first, so this number
        // reflects steady-state (warm) open latency, not cold construction.
        let start = DispatchTime.now()
        guard let screen = Self.targetScreen(preference: gridModel.screenTarget) else {
            DiagnosticsLog.launcher.error("show(): aborted because no NSScreen is available")
            return
        }
        let window = window ?? makeWindow(on: screen)
        let wasVisible = window.isVisible
        let interruptsHide = isHiding
        isHiding = false
        // Opened from the Dock or Finder, this app is in front before it gets here, but
        // it has no menu bar of its own, so the app it came from still owns that.
        previousApplication = [NSWorkspace.shared.frontmostApplication, NSWorkspace.shared.menuBarOwningApplication]
            .compactMap { $0 }
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        // Reopening keeps the warm icon cache — only a launcher that stays
        // closed pays the eviction.
        iconEvictionTask?.cancel()
        iconEvictionTask = nil
        // Apply the valid menu-bar/Dock pair before ordering the overlay front.
        setLauncherPresentation(active: true)
        let frame = Self.launcherFrame(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, windowed: gridModel.gridSettings.windowed)
        window.hasShadow = gridModel.gridSettings.windowed
        window.setFrame(frame, display: true)
        window.applyDockVisibilityPreference(
            hideDock: gridModel.hideDockWhileLauncherOpen && !gridModel.gridSettings.windowed,
            reason: "show before frame",
            screenFrame: frame
        )
        viewController?.resetSearch()
        if !wasVisible && gridModel.returnToFirstPage {
            viewController?.resetToFirstPage()
        }
        viewModel.setLastLaunchDates(gridModel.lastLaunchDatesByRecordID)
        startDismissalMonitors()

        animationGeneration += 1

        // Only play the entrance animation on an actual hidden->shown
        // transition — real Launchpad semantics route the pinch gesture
        // straight to show() (not toggle()), so a redundant pinch while
        // already open must just refocus, not replay the animation.
        if !wasVisible {
            rootContentView?.layer?.removeAllAnimations()
            window.alphaValue = 0
        }
        // Setting the value alone does not stop a fade that is still running, and
        // that fade would go on to leave the reopened window invisible.
        if interruptsHide {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                window.animator().alphaValue = 1
            }
        }
        // A show that lands while a hide is still shrinking the content takes
        // over from it: the hide's own cleanup is cancelled by the new
        // generation, so nothing else would put the content back to full size.
        if let layer = rootContentView?.layer, !CATransform3DIsIdentity(layer.transform) {
            layer.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // An accessory app can be ordered while another app owns a fullscreen
        // Space. `makeKeyAndOrderFront` alone may leave the window attached to
        // that non-active Space; explicitly ordering it regardless of app
        // activation keeps this overlay on the current display/Space.
        window.orderFrontRegardless()
        // This is a same-desktop overlay, not an AppKit fullscreen
        // transition. Animate immediately so a missing WindowServer callback
        // can never leave the window at alpha 0 (the previous black-screen
        // failure mode).
        refreshOverlayLayout(reason: "show overlay")
        // Materialize the first cells while the window is still transparent,
        // then rebuild them with the settled layout metrics.
        viewController?.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        // The cells of the last time are still there and follow every change made while
        // hidden, so they are only rebuilt when the space they are laid out in is new.
        let shownIn = ShownGeometry(frame: frame, displayID: LauncherBackgroundView.displayID(of: screen))
        if lastShownGeometry != shownIn {
            lastShownGeometry = shownIn
            viewController?.reloadGrid()
            viewController?.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        // Do not rely on CA's animator to perform the first visibility
        // transition. If window ordering and app activation land in the same
        // event turn, the animation transaction can be deferred and
        // leave the whole-screen window at alpha 0. Make the visible state
        // authoritative first, then add the cosmetic animation.
        window.alphaValue = 1
        if !wasVisible { animateIn(window: window) }

        DiagnosticsLog.launcher.info("show(): after makeKeyAndOrderFront, isVisible=\(window.isVisible, privacy: .public), isKeyWindow=\(window.isKeyWindow, privacy: .public), windowFrame=\(String(describing: window.frame), privacy: .public), screenFrame=\(String(describing: screen.frame), privacy: .public), optionsRaw=\(NSApp.presentationOptions.rawValue, privacy: .public), currentSystemOptionsRaw=\(NSApp.currentSystemPresentationOptions.rawValue, privacy: .public), isActive=\(NSApp.isActive, privacy: .public), frontmostPID=\(Self.frontmostPID, privacy: .public)")

        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        DiagnosticsLog.launcher.info("warm open: trigger to makeKeyAndOrderFront took \(ms, privacy: .public)ms")
    }

    /// - Parameter returnsFocus: whether the app that was in front before takes the
    ///   keyboard again. Not after launching something: that app is about to come
    ///   to the front by itself, and may take longer than the fade to do so.
    public func hide(returnsFocus: Bool = true) {
        guard let window, window.isVisible else {
            isHiding = false
            stopDismissalMonitors()
            setLauncherPresentation(active: false)
            return
        }
        // A launch settles where the focus goes even when a dismissal came first.
        if !returnsFocus { previousApplication = nil }
        guard !isHiding else { return }
        isHiding = true
        onDidHide?()
        animationGeneration += 1
        let generation = animationGeneration

        // Reduce Motion keeps the fade and drops the shrink.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let layer = rootContentView?.layer {
            layer.removeAllAnimations()
            if !reduceMotion {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.transform = CATransform3DMakeScale(0.94, 0.94, 1)
                CATransaction.commit()
                layer.add(Self.springAnimation(keyPath: "transform.scale", from: 1.0, to: 0.94, damping: 1.0, response: 0.28), forKey: "scaleOut")
            }
        }

        NSAnimationContext.runAnimationGroup({ context in
            // Leaving is quicker than arriving: it is already decided, and
            // waiting on it is the only thing the user can feel.
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak window] in
            // `NSAnimationContext`'s completion handler type isn't
            // `@MainActor`-annotated in the SDK, so the compiler can't see
            // that this always actually runs on the main thread — hop
            // explicitly rather than accessing main-actor state from a
            // nominally-Sendable closure.
            Task { @MainActor in
                guard let self, self.animationGeneration == generation, let window else { return }
                self.finishHide(window: window, generation: generation)
            }
        })
    }

    /// Uses a short opacity transition only. A root scale animation changes
    /// every icon and label while the first layout is settling, which made a
    /// correct grid look like it grew and then shrank. Geometry must remain
    /// authoritative; animation is limited to visibility.
    private func animateIn(window: NSWindow) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    private func finishHide(window: LauncherWindow, generation: Int) {
        guard animationGeneration == generation else { return }
        isHiding = false
        window.orderOut(nil)
        stopDismissalMonitors()
        setLauncherPresentation(active: false)
        window.alphaValue = 1
        if let layer = rootContentView?.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
        logOverlayState("hide completed")
        returnFocusToPreviousApplication()
        scheduleIconCacheEviction()
    }

    /// Ordering the window out leaves this app, which then has no window at all, in
    /// front: typing went nowhere until the user clicked the app they had been in.
    private func returnFocusToPreviousApplication() {
        let previous = previousApplication
        previousApplication = nil
        guard Self.returnsFocus(
            appIsActive: NSApp.isActive,
            hasOtherActiveWindow: NSApp.keyWindow != nil || NSApp.modalWindow != nil,
            previousIsRunning: previous.map { !$0.isTerminated } ?? false
        ), let previous else { return }
        NSApp.yieldActivation(to: previous)
        previous.activate(from: .current, options: [])
    }

    /// Only while this app is still in front: another app taking over is itself what
    /// closed the launcher in most cases, and the focus is already where it belongs.
    static func returnsFocus(appIsActive: Bool, hasOtherActiveWindow: Bool, previousIsRunning: Bool) -> Bool {
        appIsActive && !hasOtherActiveWindow && previousIsRunning
    }

    /// Releases the decoded-icon and wallpaper caches once the launcher has
    /// stayed hidden for a while. The window and its views are kept: rebuilding
    /// them made the next open take 330-450 ms instead of 40-70 ms, to save
    /// about 15 MB.
    private func scheduleIconCacheEviction() {
        iconEvictionTask?.cancel()
        iconEvictionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.iconEvictionDelayNanoseconds)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.iconCache.evictMemoryCache()
            WallpaperImageCache.evictAll()
            DiagnosticsLog.launcher.info("icon and wallpaper memory caches evicted after idle")
            self.iconEvictionTask = nil
        }
    }

    /// Builds a `CASpringAnimation` from Apple's damping-ratio/response
    /// parameters (see apple-design's spring guidance) rather than the raw
    /// mass/stiffness/damping triplet `CASpringAnimation` actually takes —
    /// `mass` is fixed at 1, so `stiffness = (2π/response)²` and
    /// `damping = 2 × dampingRatio × sqrt(stiffness)`.
    private static func springAnimation(keyPath: String, from: CGFloat, to: CGFloat, damping dampingRatio: CGFloat, response: CGFloat) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        let angularFrequency = 2 * .pi / response
        let stiffness = angularFrequency * angularFrequency
        animation.mass = 1
        animation.stiffness = stiffness
        animation.damping = 2 * dampingRatio * sqrt(stiffness)
        animation.initialVelocity = 0
        animation.fromValue = from
        animation.toValue = to
        animation.duration = animation.settlingDuration
        return animation
    }

    private func makeWindow(on screen: NSScreen) -> LauncherWindow {
        let window = LauncherWindow(contentRect: screen.frame, hideDock: gridModel.hideDockWhileLauncherOpen)
        window.delegate = self
        window.onCancel = { [weak self] in self?.viewController?.cancelSearchOrDismiss() }
        window.onCloseWindow = { [weak self] in self?.hide() }
        window.onOpenSettings = { [weak self] in self?.onOpenSettings?() }
        window.onFocusSearch = { [weak self] in self?.viewController?.focusSearch() }
        window.onUndo = { [weak self] in self?.viewController?.undoLayoutChange() ?? false }
        window.onSelectAll = { [weak self] in self?.viewController?.selectAllGridItems() ?? false }

        // Hidden-app mutations can originate from the grid's context menu,
        // not only Settings. Attach a dedicated observer so an active search
        // query reflects hide/unhide immediately without waiting for a scan.
        gridModel.onSearchableRecordsChange = { [weak self] in
            self?.refreshSearchableRecords()
        }

        let content = LauncherViewController(
            viewModel: viewModel,
            gridModel: gridModel,
            iconCache: iconCache,
            onDidLaunch: { [weak self] in self?.hide(returnsFocus: false) },
            onDidCancel: { [weak self] in self?.hide() },
            onOpenSettings: { [weak self] in
                self?.onOpenSettings?()
            },
            onRequestUninstall: { [weak self] record in
                self?.onRequestUninstall?(record)
            }
        )

        let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        // Backs the open/close scale animation — animated on `root`'s own
        // layer, a level above `background`/`content.view`, so scaling
        // never fights with either of their own layer usage.
        root.wantsLayer = true
        let background = LauncherBackgroundView(
            screen: screen,
            configuration: currentBackgroundConfiguration()
        )
        background.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(background)
        backgroundView = background

        content.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content.view)

        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            background.topAnchor.constraint(equalTo: root.topAnchor),
            background.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            content.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.view.topAnchor.constraint(equalTo: root.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let containerController = NSViewController()
        containerController.view = root
        window.contentViewController = containerController

        self.window = window
        self.viewController = content
        self.rootContentView = root
        return window
    }

    /// `windowDidResignKey` alone turned out to be an unreliable dismiss
    /// signal for a full-screen launcher window (clicking another app's
    /// window didn't reliably resign key status during hands-on testing). A global
    /// mouse-down monitor is an explicit, direct signal: any click that
    /// lands outside this window's frame while it's visible closes it,
    /// independent of key-window bookkeeping.
    ///
    /// Both signals are system-wide — they wake this process for every click
    /// and every app switch anywhere — so they are held only while the
    /// launcher is on screen: installed by `show()`, removed once a hide has
    /// finished. They used to be installed with the window and never removed,
    /// so a closed launcher still woke up, and logged, on each of them all day.
    private var outsideClickMonitor: Any?
    private var appActivationObserver: Any?

    private func stopDismissalMonitors() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
        }
        appActivationObserver = nil
    }

    private func startDismissalMonitors() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                DiagnosticsLog.launcher.info("outsideClickMonitor fired, isVisible=\(self.isVisible, privacy: .public)")
                guard self.isVisible else { return }
                self.hide()
            }
        }
        DiagnosticsLog.launcher.info("outsideClickMonitor installed: \(self.outsideClickMonitor != nil, privacy: .public)")
        guard appActivationObserver == nil else { return }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedBundleID = activatedApp?.bundleIdentifier ?? "?"
            let isThisApp = activatedApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier

            Task { @MainActor [weak self] in
                guard let self else { return }
                DiagnosticsLog.launcher.info("appActivationObserver fired: activatedBundleID=\(activatedBundleID, privacy: .public), isThisApp=\(isThisApp, privacy: .public), isVisible=\(self.isVisible, privacy: .public)")
                guard self.isVisible, !isThisApp else { return }
                self.hide()
            }
        }
    }

    /// "ポインタまたはアクティブウインドウが存在するディスプレイ" — the
    /// pointer's screen is checked first; if that lookup fails for any
    /// reason, fall back to the key window's screen, then the main screen.
    private static func targetScreen(preference: LauncherScreenTarget) -> NSScreen? {
        let screens = NSScreen.screens
        let cursorScreen = screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        let mainScreen = screens.first
        let activeScreen: NSScreen? = {
            guard preference == .active,
                  let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
                  let primaryTop = mainScreen?.frame.maxY else { return nil }
            for info in list {
                guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                      (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      let dictionary = info[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                      rect.width >= 50, rect.height >= 50 else { continue }
                let appKitRect = CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
                if let index = screenIndex(intersecting: appKitRect, frames: screens.map(\.frame)) {
                    return screens[index]
                }
            }
            return nil
        }()
        let dockScreen = preference == .dock ? screens.first { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            return visible.minY > frame.minY + 2 || visible.minX > frame.minX + 2 || visible.maxX < frame.maxX - 2
        } : nil
        // shortcut: an auto-hidden Dock may not reserve space; use the cursor screen until its display can be identified.
        switch preference {
        case .cursor: return cursorScreen ?? NSApp.keyWindow?.screen ?? NSScreen.main ?? mainScreen
        case .main: return mainScreen ?? cursorScreen
        case .active: return activeScreen ?? cursorScreen ?? mainScreen
        case .dock: return dockScreen ?? cursorScreen ?? mainScreen
        }
    }

    static func screenIndex(intersecting window: CGRect, frames: [CGRect]) -> Int? {
        let areas = frames.map { frame -> CGFloat in
            let intersection = frame.intersection(window)
            return intersection.isNull ? 0 : max(0, intersection.width) * max(0, intersection.height)
        }
        guard let index = areas.indices.max(by: { areas[$0] < areas[$1] }), areas[index] > 0 else { return nil }
        return index
    }

    // MARK: NSWindowDelegate

    public func windowDidResignKey(_ notification: Notification) {
        guard !NSApp.isActive else {
            DiagnosticsLog.launcher.info("windowDidResignKey fired, but app is still active (key moved to another of this app's windows) — not hiding")
            return
        }
        DiagnosticsLog.launcher.info("windowDidResignKey fired, app resigned active — hiding")
        hide()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? LauncherWindow else { return }
        guard isVisible else { return }
        setLauncherPresentation(active: true)
        applyFramePolicy(to: window, reason: "windowDidBecomeKey")
    }

    /// The frame and Dock level the launcher takes on its screen. Windowed mode
    /// keeps the Dock and the visible area; becoming key used to apply the
    /// full-screen policy regardless and put the window back to the whole display.
    private func applyFramePolicy(to window: LauncherWindow, reason: String) {
        let windowed = gridModel.gridSettings.windowed
        window.applyDockVisibilityPreference(
            hideDock: gridModel.hideDockWhileLauncherOpen && !windowed,
            reason: reason,
            screenFrame: window.screen.map { Self.launcherFrame(screenFrame: $0.frame, visibleFrame: $0.visibleFrame, windowed: windowed) }
        )
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        guard let window = notification.object as? LauncherWindow else { return }
        guard isVisible else { return }
        setLauncherPresentation(active: true)
        applyFramePolicy(to: window, reason: "windowDidChangeScreen")
        refreshOverlayLayout(reason: "did change screen")
    }
}
