import AppKit
import Catalog
import DesignSystem
import Diagnostics
import Localization
import Persistence
import WindowBrowser


public final class GridViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private let itemIdentifier = NSUserInterfaceItemIdentifier("GridCellItem")

    private let model: GridModel
    private let iconCache: IconCache
    private var prefetchTask: Task<Void, Never>?
    private var prefetchGeneration = 0
    /// Bounds the usual four-page working set (35 items per page by default)
    /// with room for folder previews; larger/custom pages may exceed it.
    private static let maxPrefetchIcons = 160
    private let onLaunch: (ApplicationRecord) -> Void
    private let onBackgroundClick: () -> Void
    private let onDismiss: () -> Void
    private let onRequestUninstall: (ApplicationRecord) -> Void

    private let collectionView = GridCollectionView()
    private let scrollView = NSScrollView()
    private let pageControl = PageControlView()
    private var pageControlBottomConstraint: NSLayoutConstraint?
    private let layout = PagedGridLayout()
    private var dockReservedHeight: CGFloat = 0
    private var dockLayoutNeedsPass = false

    private var currentPage = 0
    private lazy var folderOverlay = FolderOverlayPresenter(model: model, iconCache: iconCache)
    private let windowThumbnailService = WindowThumbnailService()


    /// Only the one neighbouring page actually needed (whichever side the
    /// drag direction reveals), built once the direction is known — not for
    /// both sides up front.
    private var dragNeighborView: NSView?
    /// `0` = direction not yet known this gesture, `1` = revealing the next
    /// page, `-1` = revealing the previous page.
    private var dragDirection = 0
    private var dragHasPrev = false
    private var dragHasNext = false
    /// Bumped on every begin/finish/force-reset so a stale fallback timer
    /// or settle callback from a previous gesture can recognize it's stale
    /// and no-op instead of undoing a newer gesture's state.
    private var dragGeneration = 0
    /// The page `endPageDrag` has already committed to (or `nil` if the
    /// current/most recent drag settled with no page change) — set right
    /// before scheduling `finishPageDrag`'s async settle-timed call, so
    /// `beginPageDrag` can complete a still-settling previous drag
    /// *immediately and correctly* (landing on the page it actually
    /// committed to) instead of either dropping the new swipe or finishing
    /// onto the stale pre-transition page.
    private var pendingPageDragTargetPage: Int?
    /// Last-resort recovery bound for `beginPageDrag`'s fallback timer —
    /// see the doc comment there for why this must be far longer than any
    /// real gesture, not a tight "feels responsive" value.
    private static let dragSafetyNetTimeout: TimeInterval = 30.0

    public init(
        model: GridModel,
        iconCache: IconCache,
        onLaunch: @escaping (ApplicationRecord) -> Void,
        onBackgroundClick: @escaping () -> Void,
        onDismiss: @escaping () -> Void = {},
        onRequestUninstall: @escaping (ApplicationRecord) -> Void = { _ in }
    ) {
        self.model = model
        self.iconCache = iconCache
        self.onLaunch = onLaunch
        self.onBackgroundClick = onBackgroundClick
        self.onDismiss = onDismiss
        self.onRequestUninstall = onRequestUninstall
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unavailable") }

    deinit {
        prefetchTask?.cancel()
    }

    private var displayedLayoutMode: LayoutMode?
    private lazy var verticalGrid = VerticalGridViewController(
        model: model, iconCache: iconCache,
        onActivate: { [weak self] item in self?.activateItem(item) },
        onContext: { [weak self] item, anchor in self?.verticalContextMenu(item, anchor: anchor) },
        onBackground: { [weak self] in self?.onBackgroundClick() },
        getSelection: { [weak self] in self?.itemDrag.groupSelection ?? [] },
        setSelection: { [weak self] selection in self?.itemDrag.setGroupSelection(selection) }
    )

    private func location(of item: LayoutItem) -> (page: Int, index: Int)? {
        for (page, items) in model.pages.enumerated() {
            if let index = items.firstIndex(of: item) { return (page, index) }
        }
        return nil
    }

    private func activateItem(_ item: LayoutItem) {
        switch item {
        case .app(let id):
            guard let record = model.record(for: id) else { return }
            onLaunch(record)
        case .folder(let id):
            guard let position = location(of: item) else { return }
            currentPage = position.page
            openFolder(id)
        }
    }

    private func verticalContextMenu(_ item: LayoutItem, anchor: NSView?) -> NSMenu? {
        guard let position = location(of: item) else { return nil }
        currentPage = position.page
        return contextMenu(for: IndexPath(item: position.index, section: 0), anchorView: anchor)
    }

    public override func loadView() {
        let root = NSView()
        root.wantsLayer = true

        layout.settings = model.gridSettings
        collectionView.collectionViewLayout = layout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(GridCellItem.self, forItemWithIdentifier: itemIdentifier)
        collectionView.isSelectable = true
        collectionView.backgroundColors = [.clear]
        collectionView.menuProvider = { [weak self] indexPath in self?.contextMenu(for: indexPath) }
        // All four bail while an icon is being dragged. A page change from
        // here does not tell the drag session about itself, so the dragged
        // item's cell — hidden on its own page by `beginItemDrag` — is rebuilt
        // at full opacity by `reloadData`, and the user sees the app twice:
        // once under the pointer, once back in its old slot. The page-swipe
        // machinery also drives the collection view's own transform, which the
        // drag's edge peek is already using. Dragging to a page edge is the
        // supported way to change pages mid-drag.
        collectionView.onSwipePage = { [weak self] delta in
            guard let self, !self.itemDrag.isDragging, !self.collectionView.isMarqueeActive else { return }
            self.jumpToAdjacentPage(delta: delta)
        }
        collectionView.onSwipeBegan = { [weak self] in
            guard let self, !self.itemDrag.isDragging, !self.collectionView.isMarqueeActive else { return }
            self.beginPageDrag()
        }
        collectionView.onSwipeChanged = { [weak self] delta in
            guard let self, !self.itemDrag.isDragging, !self.collectionView.isMarqueeActive else { return }
            self.updatePageDrag(deltaX: delta)
        }
        collectionView.onSwipeEnded = { [weak self] delta, velocity in
            guard let self, !self.itemDrag.isDragging, !self.collectionView.isMarqueeActive else { return }
            self.endPageDrag(deltaX: delta, velocity: velocity)
        }
        collectionView.onItemMouseDown = { [weak self] indexPath, event in self?.itemDrag.handleItemMouseDown(indexPath: indexPath, event: event) }
        collectionView.onItemMouseDragged = { [weak self] event in self?.itemDrag.handleItemMouseDragged(event: event) }
        collectionView.onItemMouseUp = { [weak self] event in self?.itemDrag.handleItemMouseUp(event: event) }
        collectionView.onMarqueeBegin = { [weak self] additive in
            guard let self else { return }
            self.resetDragStateIfNeeded()
            self.itemDrag.cancelItemDragIfNeeded()
            self.clearKeyboardSelection()
            self.marqueeBase = additive ? self.itemDrag.groupSelection : []
            self.itemDrag.setGroupSelection(self.marqueeBase)
        }
        collectionView.onMarqueeChange = { [weak self] rect in self?.updateMarqueeSelection(in: rect) }
        collectionView.onMarqueeEnd = { [weak self] in self?.marqueeBase.removeAll() }
        collectionView.onBackgroundClick = { [weak self] in
            // Extra safety-net opportunity for the page-drag machinery (see
            // `resetDragStateIfNeeded`'s doc comment) — harmless no-op if
            // no drag is active.
            self?.resetDragStateIfNeeded()
            self?.itemDrag.cancelItemDragIfNeeded()
            self?.itemDrag.clearGroupSelection()
            self?.onBackgroundClick()
        }

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = collectionView
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none

        pageControl.translatesAutoresizingMaskIntoConstraints = false
        pageControl.onSelectPage = { [weak self] index in self?.jumpToPage(index) }
        pageControl.onPrevious = { [weak self] in self?.jumpToAdjacentPage(delta: -1) }
        pageControl.onNext = { [weak self] in self?.jumpToAdjacentPage(delta: 1) }

        root.addSubview(scrollView)
        addChild(verticalGrid)
        verticalGrid.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(verticalGrid.view)
        root.addSubview(pageControl)
        let pageControlBottom = pageControl.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24)
        self.pageControlBottomConstraint = pageControlBottom
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: pageControl.topAnchor, constant: -8),
            verticalGrid.view.topAnchor.constraint(equalTo: scrollView.topAnchor),
            verticalGrid.view.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            verticalGrid.view.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            verticalGrid.view.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),

            pageControl.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            pageControlBottom,
            pageControl.widthAnchor.constraint(equalToConstant: 240),
            pageControl.heightAnchor.constraint(equalToConstant: 32)
        ])

        view = root
        model.onChange = { [weak self] in self?.reload() }
        reload()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        // refreshDockLayout() owns the Dock constraint and settles it before a
        // presentation pass. This hook only applies the already-settled cell
        // geometry after AppKit has committed the current viewport.
        refreshVisibleIconSizes()
    }

    /// Pushes the settled icon geometry onto cells built before it was known.
    ///
    /// A cell keeps its creation-time size until `reloadData()` replaces it, and
    /// the first layout pass runs before the Dock has been measured. On a cold
    /// start the reload that would fix that is the full catalog scan a second
    /// later, so icons sat oversized on screen and then snapped down
    /// ("初回起動時にアプリが一瞬だけ大きくなってから元のサイズに戻る").
    private func refreshVisibleIconSizes() {
        let cellSize = layout.currentCellSize
        guard cellSize.width > 0, cellSize.height > 0 else { return }
        let metrics = currentIconLayoutMetrics
        let iconSize = metrics.baseSize
        let visualScale = metrics.visualScale
        var changed = false
        for case let cell as GridCellItem in collectionView.visibleItems() {
            if cell.refreshIconSize(iconSize, visualScale: visualScale) {
                changed = true
            }
        }
        // Only when something actually moved: resolving the new constraints now
        // — rather than leaving `needsLayout` for the next pass — is what keeps
        // the correction from being visible. `refreshIconSize` reports no change
        // once the cells match, so this settles in one step instead of looping.
        guard changed else { return }
        collectionView.layoutSubtreeIfNeeded()
    }

    @discardableResult
    private func updatePageControlBottomMargin() -> CGFloat {
        guard let window = view.window, let screen = window.screen else { return dockReservedHeight }
        let screenDockReservedHeight = DockSafeArea.bottomInset(
            hideDock: model.hideDockWhileLauncherOpen,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            dockFrames: DockSafeArea.visibleDockFrames(on: screen)
        )
        let windowBottomInset = max(window.frame.minY - screen.frame.minY, 0)
        let dockReservedHeight = max(screenDockReservedHeight - windowBottomInset, 0)
        self.dockReservedHeight = dockReservedHeight
        let bottomConstant = -(dockReservedHeight + 24)
        guard abs((pageControlBottomConstraint?.constant ?? bottomConstant) - bottomConstant) > 0.5 else {
            return dockReservedHeight
        }
        pageControlBottomConstraint?.constant = bottomConstant
        dockLayoutNeedsPass = true
        DiagnosticsLog.grid.info(
            "page control inset: hideDock=\(self.model.hideDockWhileLauncherOpen, privacy: .public), screenDockReservedHeight=\(screenDockReservedHeight, privacy: .public), windowBottomInset=\(windowBottomInset, privacy: .public), dockReservedHeight=\(dockReservedHeight, privacy: .public), bottomConstant=\(bottomConstant, privacy: .public), screenFrame=\(String(describing: screen.frame), privacy: .public), visibleFrame=\(String(describing: screen.visibleFrame), privacy: .public)"
        )
        return dockReservedHeight
    }

    /// Re-samples the real Dock frame after WindowServer has settled a newly
    /// shown launcher. The public hook lets the window controller request a
    /// second pass without exposing the collection view or its layout.
    @discardableResult
    public func refreshDockLayout() -> CGFloat {
        let dockInset = updatePageControlBottomMargin()
        guard dockLayoutNeedsPass else { return dockInset }
        dockLayoutNeedsPass = false

        // The constraint change above must be consumed before any cell is
        // created. Invalidate first, then run one synchronous layout pass;
        // this replaces the old 40ms delayed reflow that made the first frame
        // use a larger cell and the next frame use a smaller one.
        layout.invalidateLayout()
        collectionView.collectionViewLayout?.invalidateLayout()
        view.layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
        refreshVisibleIconSizes()
        return dockInset
    }

    public func reload() {
        if displayedLayoutMode != model.layoutMode {
            if displayedLayoutMode == .verticalScroll, model.layoutMode == .paged, let page = verticalGrid.visiblePage {
                currentPage = page
            }
            displayedLayoutMode = model.layoutMode
            cancelPendingJump()
            forceResetPageDrag()
            collectionView.cancelMarquee()
            itemDrag.cancelItemDragIfNeeded()
            verticalGrid.cancelDrag()
        }
        let vertical = model.layoutMode == .verticalScroll
        scrollView.isHidden = vertical
        pageControl.isHidden = vertical
        verticalGrid.view.isHidden = !vertical
        if vertical { verticalGrid.reload() }
        layout.settings = model.gridSettings
        if currentPage >= model.pages.count {
            currentPage = max(model.pages.count - 1, 0)
        }
        collectionView.reloadData()
        pageControl.numberOfPages = model.pages.count
        pageControl.currentPage = currentPage
        // The bottom inset depends only on the Dock, never on the model, and
        // computing it enumerates every window on the system plus a
        // LaunchServices lookup. `model.onChange` routes here from 20-odd
        // mutations (every icon move, folder edit, rename, catalog reconcile),
        // so recomputing it here made a single drag-and-drop pay that cost.
        // The paths where the Dock can actually differ — `viewDidAppear`,
        // `viewDidLayout`, `refreshDockLayout` — still recompute it.
        prefetchAdjacentPageIcons()
    }

    private func prefetchAdjacentPageIcons(including targetPage: Int? = nil) {
        prefetchGeneration &+= 1
        let generation = prefetchGeneration
        prefetchTask?.cancel()

        var records: [ApplicationRecord] = []
        records.reserveCapacity(Self.maxPrefetchIcons)
        var seenIconKeys = Set<String>()
        var primaryApps: [ApplicationRecord] = []
        var remainingApps: [ApplicationRecord] = []
        var folderPreviews: [ApplicationRecord] = []
        func append(_ record: ApplicationRecord, to cohort: inout [ApplicationRecord]) {
            guard records.count < Self.maxPrefetchIcons,
                  seenIconKeys.insert(record.iconCacheKey).inserted else { return }
            // An icon already in memory needs no prefetch. `reload()` runs on
            // every model mutation — an icon moved, a folder renamed, a
            // catalog reconcile — so without this the warm case rebuilt a
            // task group of ~100 awaits that each resolved to a cache hit.
            guard iconCache.cachedIconIfAvailable(for: record) == nil else { return }
            records.append(record)
            cohort.append(record)
        }
        // Warm the visible page as well as likely targets. Explicit targets
        // come first so a jump spends the bounded budget on what will render.
        var pages = [currentPage, currentPage + 1, currentPage - 1]
        if let targetPage {
            pages.removeAll { $0 == targetPage }
            pages.insert(targetPage, at: 0)
        }
        // Then everything else, still in priority order. Paging is not the
        // only way onto a page — the dots jump straight to one — and a page
        // reached that way had never been warmed at all, so its icons filled
        // in a moment after it appeared. The budget below is what bounds this;
        // for an ordinary catalog it covers every page.
        pages.append(contentsOf: model.pages.indices)
        var seenPages = Set<Int>()
        let selectedPages = pages.filter {
            model.pages.indices.contains($0) && seenPages.insert($0).inserted
        }
        // Top-level apps from the target/current page get the first cohort.
        if let page = selectedPages.first {
            for item in model.pages[page] {
                guard case .app(let id) = item,
                      let record = model.record(for: id) else { continue }
                append(record, to: &primaryApps)
                if records.count == Self.maxPrefetchIcons { break }
            }
        }
        if records.count < Self.maxPrefetchIcons {
            // Remaining pages form the second cohort. Folder previews stay
            // last so they cannot delay primary icon loads.
            for page in selectedPages.dropFirst() {
                for item in model.pages[page] {
                    guard case .app(let id) = item,
                          let record = model.record(for: id) else { continue }
                    append(record, to: &remainingApps)
                    if records.count == Self.maxPrefetchIcons { break }
                }
                if records.count == Self.maxPrefetchIcons { break }
            }
        }
        if records.count < Self.maxPrefetchIcons {
            for page in selectedPages {
                for item in model.pages[page] {
                    guard case .folder(let folderID) = item,
                          let folder = model.folders[folderID] else { continue }
                    for child in folder.pages.flatMap({ $0 }).prefix(9) {
                        guard case .app(let id) = child,
                              let record = model.record(for: id) else { continue }
                        append(record, to: &folderPreviews)
                        if records.count == Self.maxPrefetchIcons { break }
                    }
                    if records.count == Self.maxPrefetchIcons { break }
                }
                if records.count == Self.maxPrefetchIcons { break }
            }
        }
        let cohorts = [primaryApps, remainingApps, folderPreviews].filter { !$0.isEmpty }
        guard !cohorts.isEmpty else { return }

        let cache = iconCache
        prefetchTask = Task { @MainActor [weak self, cache, cohorts] in
            // Start immediately. The old fixed delay left the first frame of
            // the next page cold, which was the visible icon pop-in.
            // IconCache already caps its worker queue at a finite number of
            // operations.
            // Keep priority cohorts sequential while each cohort remains
            // concurrent; this preserves target-first warmup under load.
            for cohort in cohorts {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    for record in cohort {
                        // An earlier cohort — or a cell that scrolled into
                        // view while this one waited — may have warmed it
                        // since the list was built.
                        guard cache.cachedIconIfAvailable(for: record) == nil else { continue }
                        group.addTask {
                            _ = await cache.icon(for: record)
                        }
                    }
                }
            }

            guard let self, self.prefetchGeneration == generation else { return }
            self.prefetchTask = nil
        }
    }

    private var keyboardSelectionActive = false


    public func moveSelection(deltaColumns: Int, deltaRows: Int) {
        if model.layoutMode == .verticalScroll {
            verticalGrid.moveSelection(columns: deltaColumns, rows: deltaRows)
            return
        }
        guard pendingEdgeSelection == nil else { return }
        guard let current = collectionView.selectionIndexPaths.first else {
            select(IndexPath(item: 0, section: 0))
            return
        }
        let columns = max(model.gridSettings.columns, 1)
        let flat = current.item + deltaColumns + deltaRows * columns
        let count = model.pages.indices.contains(currentPage) ? model.pages[currentPage].count : 0

        // Left and right stay on their row. Past the end of it they turn the page,
        // landing on the same row, rather than dropping to the row below (or
        // climbing to the one above) as a flat walk through the items would.
        if deltaRows == 0, abs(deltaColumns) == 1 {
            let row = current.item / columns
            if deltaColumns > 0, current.item % columns == columns - 1 || current.item + 1 >= count {
                guard currentPage < model.pages.count - 1 else { return }
                jumpToPage(currentPage + 1, landingOn: .startOfRow(row))
                return
            }
            if deltaColumns < 0, current.item % columns == 0 {
                guard currentPage > 0 else { return }
                jumpToPage(currentPage - 1, landingOn: .endOfRow(row))
                return
            }
        }

        if flat < 0 {
            guard currentPage > 0 else { return }
            jumpToPage(currentPage - 1, landingOn: .last)
            return
        } else if flat >= count {
            guard currentPage < model.pages.count - 1 else { return }
            jumpToPage(currentPage + 1, landingOn: .first)
            return
        }
        select(IndexPath(item: flat, section: 0))
    }

    public func launchSelection() {
        if model.layoutMode == .verticalScroll { verticalGrid.launchSelection(); return }
        guard pendingEdgeSelection == nil, let indexPath = collectionView.selectionIndexPaths.first else { return }
        activate(at: indexPath)
    }

    private func select(_ indexPath: IndexPath) {
        guard model.pages.indices.contains(currentPage),
              model.pages[currentPage].indices.contains(indexPath.item) else { return }
        if hasItemSelection { itemDrag.clearGroupSelection() }
        keyboardSelectionActive = true
        let previous = collectionView.selectionIndexPaths
        collectionView.selectionIndexPaths = [indexPath]
        applySelectionToLiveCells(selected: indexPath, clearing: previous)
        collectionView.scrollToItems(at: [indexPath], scrollPosition: .nearestHorizontalEdge)
    }

    /// Paints the selection onto the cells that already exist rather than
    /// reloading them. `reloadItems` replaces the view a cell is made of, and
    /// asking for that mid-interaction is what once broke item dragging
    /// outright — but it also simply does not repaint here: the reload is
    /// batched, so a selection moved by the arrow keys did not appear until
    /// something else happened to rebuild the page.
    private func applySelectionToLiveCells(selected: IndexPath, clearing previous: Set<IndexPath>) {
        for path in previous.union([selected]) {
            (collectionView.item(at: path) as? GridCellItem)?.applySelection(path == selected)
        }
    }

    /// Drops the keyboard selection and its highlight. Clicking or launching
    /// ends keyboard navigation; leaving the tile behind would suggest the
    /// arrow keys were still somewhere they are not.
    private func clearKeyboardSelection() {
        keyboardSelectionActive = false
        let previous = collectionView.selectionIndexPaths
        collectionView.selectionIndexPaths = []
        for path in previous {
            (collectionView.item(at: path) as? GridCellItem)?.applySelection(false)
        }
    }

    /// Pages by swapping the data source, not by scrolling — see this file's
    /// top-level comment for why the scroll-based version never worked live.
    /// The swap is wrapped in a short directional slide (later page slides in
    /// from the right, mirrored going back) while the collection view stays
    /// opaque, so there is no fade-to-black frame between pages.
    /// No slide under Reduce Motion: the page still changes, without travelling.
    private static var pageSlideOffset: CGFloat {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 18
    }
    private var pageTransitionGeneration = 0
    /// The page a jump is on its way to, until it is swapped in.
    private var pendingJumpPage: Int?

    /// Where the keyboard selection lands on a page the arrow keys are still
    /// turning to. The page is swapped in a third of a second after the key, so
    /// the selection cannot be set at the key press: it would be painted on the
    /// page that is leaving and lost by the reload. Non-nil exactly while such a
    /// turn is in flight, and arrow keys and Return are held off until it lands.
    private enum PageEdge {
        case first, last
        /// The same row of the page being entered, at its left or right end. A row
        /// the page does not have lands on its last item.
        case startOfRow(Int), endOfRow(Int)
    }
    private var pendingEdgeSelection: PageEdge?

    /// Timings for moving between pages, gathered in one place because they
    /// have to move together: the data swap is scheduled off the same
    /// `response` that drives the spring, so changing one alone either shows
    /// the swap mid-flight or leaves the page sitting still after it lands.
    enum PageTransition {
        /// Just short of critically damped. No overshoot: a page that drifts
        /// back at the edge reads as the transition catching.
        static let damping: CGFloat = 0.98

        /// A page leaving, and the same page coming back when a drag is
        /// abandoned.
        static let exitResponse: CGFloat = 0.22
        /// A page arriving. Slightly longer than the exit so the incoming page
        /// settles rather than snapping into place.
        static let entryResponse: CGFloat = 0.30
        /// A trackpad swipe carried far enough to commit.
        static let commitResponse: CGFloat = 0.28

        /// How long to let the spring run before swapping the data source
        /// under it. A critically damped spring has visually arrived after
        /// roughly one `response`; the margin covers the last of the ease.
        static func swapDelay(response: CGFloat) -> TimeInterval {
            TimeInterval(min(max(response * 1.15, 0.12), 0.5))
        }
    }

    private func cancelPendingJump() {
        pageTransitionGeneration &+= 1
        pendingEdgeSelection = nil
        pendingJumpPage = nil
    }

    private func jumpToPage(_ index: Int, landingOn edge: PageEdge? = nil) {
        guard model.pages.indices.contains(index),
              index != (pendingJumpPage ?? currentPage) || collectionView.numberOfSections == 0 else { return }
        // Page dots and the arrow keys reach here too, and mid-drag they have
        // the same problem as a swipe — see the swipe wiring in `loadView`.
        guard !itemDrag.isDragging, !collectionView.isMarqueeActive else { return }
        let start = DispatchTime.now()
        pageTransitionGeneration &+= 1
        let generation = pageTransitionGeneration
        pendingEdgeSelection = edge
        pendingJumpPage = index
        prefetchAdjacentPageIcons(including: index)
        collectionView.wantsLayer = true
        collectionView.alphaValue = 1

        let direction: CGFloat = index >= currentPage ? 1 : -1
        let offset = Self.pageSlideOffset

        let layer = collectionView.layer
        let presentationOffset = layer?.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat
        let currentOffset = presentationOffset ?? (layer?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0)
        layer?.removeAnimation(forKey: "pageSlideOut")
        layer?.removeAnimation(forKey: "pageSlideIn")
        let exitTarget = -direction * offset
        let exitSpring = GridSpring.animation(
            keyPath: "transform.translation.x",
            from: currentOffset,
            to: exitTarget,
            damping: PageTransition.damping,
            response: PageTransition.exitResponse
        )
        layer?.add(exitSpring, forKey: "pageSlideOut")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.setValue(exitTarget, forKeyPath: "transform.translation.x")
        CATransaction.commit()

        let settleDelay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? 0.05
            : PageTransition.swapDelay(response: PageTransition.exitResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
            Task { @MainActor in
                guard let self, self.pageTransitionGeneration == generation else { return }
                self.pendingJumpPage = nil

                // The model can lose pages while the exit animation runs (a
                // catalog update removes an emptied one), and `reload()` does not
                // end the transition, so the target is checked again here. A page
                // that no longer exists lands on the last one, with no selection
                // carried over from the page that was meant.
                let target = min(index, max(self.model.pages.count - 1, 0))
                if target != index { self.pendingEdgeSelection = nil }

                // Prepare the new page while it is still off the visible
                // side. Keeping the layout settings and reload in this
                // order prevents one frame of the previous icon size.
                self.currentPage = target
                self.layout.settings = self.model.gridSettings
                self.layout.invalidateLayout()
                self.collectionView.collectionViewLayout?.invalidateLayout()
                self.collectionView.reloadData()
                self.collectionView.layoutSubtreeIfNeeded()
                self.collectionView.displayIfNeeded()
                self.collectionView.alphaValue = 1
                self.resetScrollPosition()
                self.pageControl.currentPage = target
                self.prefetchAdjacentPageIcons()
                if let edge = self.pendingEdgeSelection {
                    self.pendingEdgeSelection = nil
                    let count = self.model.pages.indices.contains(target) ? self.model.pages[target].count : 0
                    let columns = max(self.model.gridSettings.columns, 1)
                    let item: Int
                    switch edge {
                    case .first: item = 0
                    case .last: item = count - 1
                    case .startOfRow(let row): item = min(row * columns, count - 1)
                    case .endOfRow(let row): item = min(row * columns + columns - 1, count - 1)
                    }
                    if count > 0 { self.select(IndexPath(item: item, section: 0)) }
                }

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.collectionView.layer?.removeAllAnimations()
                self.collectionView.layer?.setValue(direction * offset, forKeyPath: "transform.translation.x")
                CATransaction.commit()

                let entrySpring = GridSpring.animation(
                    keyPath: "transform.translation.x",
                    from: direction * offset,
                    to: 0,
                    damping: PageTransition.damping,
                    response: PageTransition.entryResponse
                )
                self.collectionView.layer?.add(entrySpring, forKey: "pageSlideIn")
                self.collectionView.layer?.setValue(0, forKeyPath: "transform.translation.x")
            }
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        DiagnosticsLog.launcher.info("page transition: reloadData took \(ms, privacy: .public)ms")
    }

    private func jumpToAdjacentPage(delta: Int) {
        // Counted from the page a turn in progress is going to: from the one still
        // showing, a second click in that quarter of a second went nowhere new.
        jumpToPage((pendingJumpPage ?? currentPage) + delta)
    }


    /// Fires once a swipe has been confirmed and has cleared the minimum
    /// engage distance (see `GridCollectionView`). Only arms bookkeeping
    /// and the hard fallback timer — the neighbouring page is built in
    /// `updatePageDrag` once the direction is known.
    private func beginPageDrag() {
        if dragDirection != 0 || dragNeighborView != nil {
            DiagnosticsLog.grid.notice("beginPageDrag: previous drag still settling, finishing it immediately so this swipe isn't dropped")
            finishPageDrag(targetPage: pendingPageDragTargetPage ?? currentPage)
        }
        // A jump still on its way would swap its page in under the fingers.
        if let target = pendingJumpPage {
            cancelPendingJump()
            finishPageDrag(targetPage: min(target, max(model.pages.count - 1, 0)))
        }
        guard collectionView.bounds.width > 0 else {
            DiagnosticsLog.grid.notice("beginPageDrag: bailed, collectionView.bounds.width <= 0")
            return
        }
        collectionView.wantsLayer = true
        dragHasPrev = currentPage > 0
        dragHasNext = currentPage < model.pages.count - 1
        DiagnosticsLog.grid.notice("beginPageDrag: armed at page \(self.currentPage, privacy: .public), hasPrev=\(self.dragHasPrev, privacy: .public), hasNext=\(self.dragHasNext, privacy: .public)")
        dragGeneration += 1
        let generation = dragGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dragSafetyNetTimeout) { [weak self] in
            Task { @MainActor in
                guard let self, self.dragGeneration == generation else { return }
                self.forceResetPageDrag()
            }
        }
    }

    /// Called continuously while the gesture is in progress — `deltaX` is
    /// the *cumulative* horizontal delta since the gesture began, applied
    /// 1:1 to both the live grid's and (once created) the neighbouring
    /// page's transform, so both track the fingers exactly. Rubber-
    /// bands (apple-design's resistance formula) when there's no adjacent
    /// page to reveal in that direction.
    private func updatePageDrag(deltaX: CGFloat) {
        let width = max(collectionView.bounds.width, 1)

        if dragDirection == 0 {
            // Direction is now known from the sign of this first real
            // delta — matches the existing convention (negative -> next
            // page, see `GridCollectionView`'s original threshold logic).
            dragDirection = deltaX < 0 ? 1 : -1
            let hasNeighbor = dragDirection > 0 ? dragHasNext : dragHasPrev
            DiagnosticsLog.grid.notice("updatePageDrag: direction resolved to \(self.dragDirection, privacy: .public), hasNeighbor=\(hasNeighbor, privacy: .public)")
            if hasNeighbor, dragNeighborView == nil {
                prefetchAdjacentPageIcons(including: currentPage + dragDirection)
                let start = DispatchTime.now()
                if let neighbor = makeNeighborPageView(forPage: currentPage + dragDirection) {
                    view.addSubview(neighbor, positioned: .above, relativeTo: scrollView)
                    neighbor.layoutSubtreeIfNeeded()
                    dragNeighborView = neighbor
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
                    DiagnosticsLog.grid.notice("updatePageDrag: neighbor page created for page \(self.currentPage + self.dragDirection, privacy: .public) in \(ms, privacy: .public)ms")
                } else {
                    DiagnosticsLog.grid.notice("updatePageDrag: no neighbor page for page \(self.currentPage + self.dragDirection, privacy: .public)")
                }
            }
        }

        let hasNeighborPage = dragNeighborView != nil
        let effective = hasNeighborPage ? deltaX : Self.edgePullOffset(for: deltaX)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.layer?.setValue(effective, forKeyPath: "transform.translation.x")
        // The neighbouring page sits over the grid and is kept a page away by
        // its own translation (see `NeighborPage`).
        dragNeighborView?.layer?.setValue(CGFloat(dragDirection) * width + effective, forKeyPath: "transform.translation.x")
        CATransaction.commit()
    }

    private static let pageDragCommitDistance: CGFloat = 20

    /// The most the grid can be drawn past the first or last page. An edge pull is
    /// a hint, not a second page-sized animation: using the viewport width as the
    /// rubber-band dimension made the terminal page travel far enough to look like
    /// a broken page turn.
    static let edgePullLimit: CGFloat = 24

    /// What a swipe of `deltaX` shows when there is no page to reveal. Resisted, so
    /// it keeps following the fingers but never goes far.
    static func edgePullOffset(for deltaX: CGFloat) -> CGFloat {
        let resisted = GridSpring.rubberBand(abs(deltaX), dimension: edgePullLimit)
        return min(resisted, edgePullLimit) * (deltaX < 0 ? -1 : 1)
    }

    /// The pull at which the return is as springy as it gets. Short of that the
    /// return grows into it smoothly.
    private static let edgePullFullStrength: CGFloat = 16

    /// The spring a released edge pull returns on, by how far it was drawn. A light
    /// tug settles softly and without overshoot; the further it was drawn the
    /// quicker and bouncier it snaps back, as stretched rubber does. Every pull
    /// used to return on the same spring, which read as mechanical.
    static func edgeReturnSpring(pull: CGFloat) -> (damping: CGFloat, response: CGFloat) {
        let strength = min(abs(pull) / edgePullFullStrength, 1)
        return (damping: PageTransition.damping - 0.28 * strength, response: 0.30 - 0.12 * strength)
    }

    private func endPageDrag(deltaX: CGFloat, velocity: CGFloat) {
        let width = max(collectionView.bounds.width, 1)
        let hasNeighbor = dragNeighborView != nil
        let distanceThreshold = Self.pageDragCommitDistance
        let flickVelocityThreshold: CGFloat = 400 // points/sec

        var commit = false
        if hasNeighbor {
            if dragDirection > 0, deltaX <= -distanceThreshold || velocity <= -flickVelocityThreshold {
                commit = true
            } else if dragDirection < 0, deltaX >= distanceThreshold || velocity >= flickVelocityThreshold {
                commit = true
            }
        }

        DiagnosticsLog.grid.notice("endPageDrag: hasNeighbor=\(hasNeighbor, privacy: .public), deltaX=\(deltaX, privacy: .public), velocity=\(velocity, privacy: .public), commit=\(commit, privacy: .public)")

        let targetTranslation: CGFloat = commit ? (dragDirection > 0 ? -width : width) : 0
        // Where the grid actually is. With no page beyond, that is the resisted pull
        // that was on screen, not the distance the fingers travelled: starting the
        // return from the latter made the grid jump the moment it was let go.
        let shownTranslation = hasNeighbor ? deltaX : Self.edgePullOffset(for: deltaX)
        let distanceRemaining = targetTranslation - shownTranslation

        let edgeReturn = hasNeighbor ? nil : Self.edgeReturnSpring(pull: shownTranslation)
        let response = commit ? PageTransition.commitResponse : (edgeReturn?.response ?? PageTransition.exitResponse)
        let damping = edgeReturn?.damping ?? PageTransition.damping
        // The finger's speed is in the units of the fingers' travel, which is not
        // the grid's at an edge; the pull alone sets how it returns there.
        let boundedVelocity = hasNeighbor ? min(max(velocity, -1600), 1600) : 0
        let relativeVelocity = abs(distanceRemaining) > 1 ? boundedVelocity / distanceRemaining : 0

        let spring = GridSpring.animation(
            keyPath: "transform.translation.x",
            from: shownTranslation,
            to: targetTranslation,
            damping: damping,
            response: response,
            initialVelocity: relativeVelocity
        )
        collectionView.layer?.add(spring, forKey: "pageDragSettle")
        // The neighbouring page travels the same distance a page away, so it
        // gets the same spring shifted by that page; the relative velocity is
        // unchanged, being a rate over the same distance.
        let neighborOffset = CGFloat(dragDirection) * width
        if let neighborLayer = dragNeighborView?.layer {
            let neighborSpring = GridSpring.animation(
                keyPath: "transform.translation.x",
                from: neighborOffset + shownTranslation,
                to: neighborOffset + targetTranslation,
                damping: damping,
                response: response,
                initialVelocity: relativeVelocity
            )
            neighborLayer.add(neighborSpring, forKey: "pageDragSettle")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.layer?.setValue(targetTranslation, forKeyPath: "transform.translation.x")
        dragNeighborView?.layer?.setValue(neighborOffset + targetTranslation, forKeyPath: "transform.translation.x")
        CATransaction.commit()

        let targetPage = commit ? currentPage + dragDirection : currentPage
        pendingPageDragTargetPage = targetPage
        let generation = dragGeneration
        // Timed off `response`, not `settlingDuration`. The latter is when the
        // spring stops *moving*, which is well past when it has visually
        // arrived — measured 417ms for a page that looked settled in about
        // half that, and the data swap sat waiting for all of it. That wait was
        // the lag: the swap itself takes ~7ms.
        // An edge return that bounces must be left to finish; nothing is swapped
        // there, so waiting costs no lag.
        let settleDuration = edgeReturn == nil
            ? PageTransition.swapDelay(response: response)
            : max(PageTransition.swapDelay(response: response), min(spring.settlingDuration, 0.45))
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDuration) { [weak self] in
            Task { @MainActor in
                guard let self, self.dragGeneration == generation else { return }
                self.finishPageDrag(targetPage: targetPage)
            }
        }
    }

    private func finishPageDrag(targetPage: Int) {
        currentPage = targetPage

        collectionView.isHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.layer?.removeAllAnimations()
        collectionView.layer?.setValue(0, forKeyPath: "transform.translation.x")
        CATransaction.commit()

        layout.settings = model.gridSettings
        layout.invalidateLayout()
        collectionView.collectionViewLayout?.invalidateLayout()
        collectionView.reloadData()
        collectionView.layoutSubtreeIfNeeded()
        collectionView.displayIfNeeded()
        collectionView.isHidden = false

        resetScrollPosition()
        pageControl.currentPage = currentPage
        dragNeighborView?.removeFromSuperview()
        dragNeighborView = nil
        dragDirection = 0
        pendingPageDragTargetPage = nil
        dragGeneration += 1
        prefetchAdjacentPageIcons()
    }

    private func resetScrollPosition() {
        guard scrollView.contentView.bounds.origin != .zero else { return }
        scrollView.contentView.bounds.origin = .zero
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    public func resetDragStateIfNeeded() {
        guard dragNeighborView != nil || dragDirection != 0 else { return }
        forceResetPageDrag()
    }

    public func resetToFirstPage() {
        cancelPendingJump()
        currentPage = 0
        verticalGrid.resetToTop()
        forceResetPageDrag()
        pageControl.numberOfPages = model.pages.count
        prefetchAdjacentPageIcons()
    }

    private func forceResetPageDrag() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.layer?.removeAllAnimations()
        collectionView.layer?.setValue(0, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        resetScrollPosition()
        dragNeighborView?.removeFromSuperview()
        dragNeighborView = nil
        dragDirection = 0
        pendingPageDragTargetPage = nil
        collectionView.reloadData()
        pageControl.currentPage = currentPage
        dragGeneration += 1
    }

    /// Page `page` as a live grid, laid over the current one for a drag to
    /// move a page away — see `NeighborPage`.
    private func makeNeighborPageView(forPage page: Int, hidingItemAt hiddenIndex: Int? = nil) -> NSView? {
        guard model.pages.indices.contains(page) else { return nil }
        let metrics = currentIconLayoutMetrics
        return NeighborPage.makeView(
            items: model.pages[page],
            model: model,
            iconCache: iconCache,
            itemIdentifier: itemIdentifier,
            iconSize: metrics.baseSize,
            visualScale: metrics.visualScale,
            size: collectionView.bounds.size,
            scrollViewFrame: scrollView.frame,
            hidingItemAt: hiddenIndex
        )
    }

    /// Test hook: a neighbouring page exactly as a drag builds it.
    func neighborPageForTesting(page: Int, hidingItemAt hiddenIndex: Int? = nil) -> NSView? {
        makeNeighborPageView(forPage: page, hidingItemAt: hiddenIndex)
    }

    /// Test hooks for a page turn that is still on its way.
    var currentPageForTesting: Int { currentPage }
    func jumpToAdjacentPageForTesting(delta: Int) { jumpToAdjacentPage(delta: delta) }

    /// Test hook: starts a page swipe and moves it by `deltaX`, as the
    /// trackpad would, and returns the neighbouring page it brought in. End it
    /// with `resetDragStateIfNeeded()`.
    func pageDragForTesting(deltaX: CGFloat) -> NSView? {
        beginPageDrag()
        updatePageDrag(deltaX: deltaX)
        return dragNeighborView
    }

#if LAUNCHPAD_DEBUG_HOOKS
    public func debugSimulatePageDrag(commit: Bool) {
        guard model.pages.count > 1 else {
            DiagnosticsLog.launcher.info("debugSimulatePageDrag: only \(self.model.pages.count, privacy: .public) page(s), nothing to drag between")
            return
        }
        let startPage = currentPage
        DiagnosticsLog.launcher.info("debugSimulatePageDrag: starting at page \(startPage, privacy: .public), commit=\(commit, privacy: .public)")
        beginPageDrag()
        let width = max(collectionView.bounds.width, 1)
        let commitTargetDeltaX: CGFloat = -width * 0.5
        let abortTargetDeltaX: CGFloat = -8
        let targetDeltaX = commit ? commitTargetDeltaX : abortTargetDeltaX
        let steps = 10
        for step in 1...steps {
            updatePageDrag(deltaX: targetDeltaX * CGFloat(step) / CGFloat(steps))
        }
        endPageDrag(deltaX: targetDeltaX, velocity: commit ? -900 : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                DiagnosticsLog.launcher.info("debugSimulatePageDrag: ended at page \(self.currentPage, privacy: .public) (was \(startPage, privacy: .public))")
            }
        }
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    public func debugOpenFolder(ordinal: Int) {
        guard model.pages.indices.contains(currentPage) else { return }
        let folderIndices = model.pages[currentPage].indices.filter {
            if case .folder = model.pages[currentPage][$0] { return true }
            return false
        }
        let position = max(ordinal, 1) - 1
        guard folderIndices.indices.contains(position),
              case .folder(let folderID) = model.pages[currentPage][folderIndices[position]] else {
            DiagnosticsLog.launcher.info("debugOpenFolder: page \(self.currentPage, privacy: .public) has \(folderIndices.count, privacy: .public) folder(s), no #\(ordinal, privacy: .public)")
            return
        }
        DiagnosticsLog.launcher.info("debugOpenFolder: opening folder #\(ordinal, privacy: .public) at index \(folderIndices[position], privacy: .public)")
        openFolder(folderID)
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    public func debugSimulateItemDrag(mode: String) {
        guard model.pages.indices.contains(currentPage), model.pages[currentPage].count > 1,
              let sourceFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame else {
            DiagnosticsLog.grid.notice("debugSimulateItemDrag: not enough items on the current page to drag")
            return
        }
        if mode == "interrupt" {
            debugSimulateInterruptedItemDrag()
            return
        }
        if mode == "pageturn-release" {
            debugSimulatePageTurnRelease()
            return
        }
        if mode == "wheel-during-drag" {
            debugSimulateWheelDuringDrag()
            return
        }
        let targetIndex = mode == "folder" ? 1 : model.pages[currentPage].count - 1
        guard let targetFrame = layout.layoutAttributesForItem(at: IndexPath(item: targetIndex, section: 0))?.frame else { return }
        // "folder" aims dead center (within the ~60% folder-candidate
        // zone); "reorder" aims just inside the trailing edge, outside
        // that zone, so it registers purely as an insertion point.
        let targetPoint = mode == "folder"
            ? NSPoint(x: targetFrame.midX, y: targetFrame.midY)
            : NSPoint(x: targetFrame.maxX - 2, y: targetFrame.midY)

        DiagnosticsLog.grid.notice("debugSimulateItemDrag: mode=\(mode, privacy: .public), source item 0 -> target item \(targetIndex, privacy: .public)")
        let startPoint = NSPoint(x: sourceFrame.midX, y: sourceFrame.midY)

        // Dispatched through window.sendEvent (a *real* AppKit event-
        // routing pass), not by calling handleItemMouseDown/Dragged/Up
        // directly — three prior "fixes" in this exact area all missed
        // real regressions because calling those methods directly bypasses
        // GridCollectionView's own mouseDown/mouseDragged/mouseUp overrides
        // entirely, so it could never have caught a bug in whether real
        // events even reach them (the same blind spot the search-field bug
        // exposed, caught there only via window.sendEvent). This is the
        // first version of this hook that actually exercises that path.
        guard let window = collectionView.window else {
            DiagnosticsLog.grid.notice("debugSimulateItemDrag: no window")
            return
        }
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDown, at: startPoint, in: collectionView))

        let steps = 6
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = NSPoint(x: startPoint.x + (targetPoint.x - startPoint.x) * t, y: startPoint.y + (targetPoint.y - startPoint.y) * t)
            window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: point, in: collectionView))
        }

        // Longer than both the reorder debounce and folder dwell delay, so
        // whichever candidate applies has already committed by the time
        // mouseUp fires — matching a real, deliberate (not flicked) drag.
        DispatchQueue.main.asyncAfter(deadline: .now() + ItemDrag.itemDragFolderHoverDelay + 0.15) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseUp, at: targetPoint, in: self.collectionView))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    Task { @MainActor in
                        let pageCounts = self.model.pages.map(\.count)
                        let folderCount = self.model.folders.count
                        DiagnosticsLog.grid.notice("debugSimulateItemDrag: settled — page counts=\(pageCounts, privacy: .public), folder count=\(folderCount, privacy: .public), activeDrag=\(self.itemDrag.isDragging, privacy: .public)")
                    }
                }
            }
        }
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Starts an item drag, then asks for a discrete page change the way a
    /// mouse wheel notch does, and logs whether the page moved.
    ///
    /// It must not: a page change from that path never tells the drag session,
    /// so the dragged item's own cell comes back at full opacity and the app
    /// appears twice. Repeats the same call once the drag is over to show the
    /// paging itself still works.
    private func debugSimulateWheelDuringDrag() {
        guard model.pages.count > 1,
              currentPage < model.pages.count - 1,
              model.pages.indices.contains(currentPage),
              !model.pages[currentPage].isEmpty,
              let sourceFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame,
              let window = collectionView.window else {
            DiagnosticsLog.grid.notice("debugSimulateWheelDuringDrag: needs a next page with items, and a window")
            return
        }
        let startPage = currentPage
        let start = NSPoint(x: sourceFrame.midX, y: sourceFrame.midY)
        // Stays away from both the edge zones and any other icon's centre, so
        // the drag is a plain reorder with no page turn or folder candidate.
        let middle = NSPoint(x: collectionView.bounds.midX, y: sourceFrame.midY)
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDown, at: start, in: collectionView))
        for step in 1...6 {
            let t = CGFloat(step) / 6
            let point = NSPoint(x: start.x + (middle.x - start.x) * t, y: start.y + (middle.y - start.y) * t)
            window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: point, in: collectionView))
        }
        DiagnosticsLog.grid.notice("debugSimulateWheelDuringDrag: dragging=\(self.itemDrag.isDragging, privacy: .public), page=\(self.currentPage, privacy: .public)")
        collectionView.onSwipePage?(1)

        // `jumpToPage` fades out before it swaps the page, so `currentPage`
        // is read after that has had time to happen — reading it straight
        // after the call reports the old page either way and proves nothing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                DiagnosticsLog.grid.notice("debugSimulateWheelDuringDrag: after a wheel notch mid-drag, page=\(self.currentPage, privacy: .public) (started at \(startPage, privacy: .public)), dragging=\(self.itemDrag.isDragging, privacy: .public)")
                window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseUp, at: middle, in: self.collectionView))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    Task { @MainActor in
                        DiagnosticsLog.grid.notice("debugSimulateWheelDuringDrag: drop settled, dragging=\(self.itemDrag.isDragging, privacy: .public), page=\(self.currentPage, privacy: .public)")
                        self.collectionView.onSwipePage?(1)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            Task { @MainActor in
                                DiagnosticsLog.grid.notice("debugSimulateWheelDuringDrag: same wheel notch with no drag, page=\(self.currentPage, privacy: .public)")
                            }
                        }
                    }
                }
            }
        }
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    /// Drags to the page edge, waits for the mid-drag page turn to start, then
    /// releases *while it is still sliding* — the window in which the turn's
    /// settle block bails out because the drag is already over.
    ///
    /// Logs the collection view's translation afterwards: anything but 0 means
    /// the grid is parked a page off-screen with nothing but wallpaper
    /// showing, which is exactly the state this hook exists to catch.
    private func debugSimulatePageTurnRelease() {
        guard model.pages.count > 1,
              currentPage < model.pages.count - 1,
              model.pages.indices.contains(currentPage),
              !model.pages[currentPage].isEmpty,
              let sourceFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame,
              let window = collectionView.window else {
            DiagnosticsLog.grid.notice("debugSimulatePageTurnRelease: needs a next page with items, and a window")
            return
        }
        let startPage = currentPage
        let start = NSPoint(x: sourceFrame.midX, y: sourceFrame.midY)
        // Well inside the trailing edge zone, so the dwell timer arms a turn.
        let edge = NSPoint(x: collectionView.bounds.width - 8, y: sourceFrame.midY)
        let hit = window.contentView?.hitTest(collectionView.convert(start, to: nil))
        DiagnosticsLog.grid.notice("debugSimulatePageTurnRelease: starting at page \(startPage, privacy: .public), grab point hits \(String(describing: hit), privacy: .public)")
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDown, at: start, in: collectionView))
        for step in 1...6 {
            let t = CGFloat(step) / 6
            let point = NSPoint(x: start.x + (edge.x - start.x) * t, y: start.y + (edge.y - start.y) * t)
            window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: point, in: collectionView))
        }

        // Just past the dwell delay: the turn has committed and its spring is
        // still running (response 0.30, so its settle block is a good 0.5s
        // out). Releasing here is the whole point of the hook.
        DispatchQueue.main.asyncAfter(deadline: .now() + ItemDrag.itemDragEdgeHoverDelay + 0.02) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseUp, at: edge, in: self.collectionView))
                DiagnosticsLog.grid.notice("debugSimulatePageTurnRelease: sent mouseUp, activeDrag=\(self.itemDrag.isDragging, privacy: .public), page=\(self.currentPage, privacy: .public), x=\(self.debugCollectionTranslationX, privacy: .public)")
                // Read back before the turn's own settle block would have run:
                // this is the window the bug lived in.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    Task { @MainActor in
                        DiagnosticsLog.grid.notice("debugSimulatePageTurnRelease: mid-transition x=\(self.debugCollectionTranslationX, privacy: .public) (width=\(self.collectionView.bounds.width, privacy: .public))")
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    Task { @MainActor in
                        DiagnosticsLog.grid.notice("debugSimulatePageTurnRelease: page \(startPage, privacy: .public) -> \(self.currentPage, privacy: .public), final x=\(self.debugCollectionTranslationX, privacy: .public), activeDrag=\(self.itemDrag.isDragging, privacy: .public)")
                    }
                }
            }
        }
    }

    private var debugCollectionTranslationX: CGFloat {
        (collectionView.layer?.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat)
            ?? (collectionView.layer?.value(forKeyPath: "transform.translation.x") as? CGFloat)
            ?? 0
    }
    #endif

#if LAUNCHPAD_DEBUG_HOOKS
    private func debugSimulateInterruptedItemDrag() {
        guard model.pages.indices.contains(currentPage), model.pages[currentPage].count > 2,
              let firstFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame,
              let secondFrame = layout.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))?.frame,
              let window = collectionView.window else {
            DiagnosticsLog.grid.notice("debugSimulateInterruptedItemDrag: not enough items on the current page, or no window")
            return
        }
        let firstStart = NSPoint(x: firstFrame.midX, y: firstFrame.midY)
        let firstMidDrag = NSPoint(x: firstFrame.midX + 20, y: firstFrame.midY)
        let secondStart = NSPoint(x: secondFrame.midX, y: secondFrame.midY)
        let secondEnd = NSPoint(x: secondFrame.midX + 40, y: secondFrame.midY)

        DiagnosticsLog.grid.notice("debugSimulateInterruptedItemDrag: starting — item 0 drag begins, then item 2 mouseDown interrupts before item 0's mouseUp")

        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDown, at: firstStart, in: collectionView))
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: firstMidDrag, in: collectionView))
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: NSPoint(x: firstMidDrag.x + 10, y: firstMidDrag.y), in: collectionView))

        // No mouseUp here — this is the interruption under test.
        window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDown, at: secondStart, in: collectionView))

        let steps = 6
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = NSPoint(x: secondStart.x + (secondEnd.x - secondStart.x) * t, y: secondStart.y + (secondEnd.y - secondStart.y) * t)
            window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseDragged, at: point, in: collectionView))
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + ItemDrag.itemDragFolderHoverDelay + 0.15) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                window.sendEvent(Self.syntheticMouseEvent(type: .leftMouseUp, at: secondEnd, in: self.collectionView))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    Task { @MainActor in
                        let pageCounts = self.model.pages.map(\.count)
                        DiagnosticsLog.grid.notice("debugSimulateInterruptedItemDrag: settled — page counts=\(pageCounts, privacy: .public), activeDrag=\(self.itemDrag.isDragging, privacy: .public)")
                    }
                }
            }
        }
    }
    #endif

    private static func syntheticMouseEvent(type: NSEvent.EventType, at point: NSPoint, in view: NSView) -> NSEvent {
        let windowPoint = view.convert(point, to: nil)
        return NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0.0 : 1.0
        ) ?? NSEvent()
    }

    private func activate(at indexPath: IndexPath) {
        guard model.pages.indices.contains(currentPage),
              model.pages[currentPage].indices.contains(indexPath.item) else { return }
        let item = model.pages[currentPage][indexPath.item]
        switch item {
        case .app(let id):
            guard let record = model.record(for: id) else { return }
            onLaunch(record)
        case .folder(let folderID):
            openFolder(folderID)
        }
    }

    private func openFolder(_ folderID: FolderID) {
        // Without a panel nothing would bring the grid hidden below back.
        guard model.folders[folderID] != nil else { return }
        let metrics = currentIconLayoutMetrics
        // Whatever a previous open left behind, start from visible.
        collectionView.alphaValue = 1
        pageControl.alphaValue = 1
        let host = view.window?.contentView ?? view
        folderOverlay.open(
            folderID,
            in: host,
            metrics: FolderOverlayPresenter.Metrics(
                iconSize: metrics.baseSize * metrics.visualScale,
                configuredColumns: model.gridSettings.columns
            ),
            onLaunch: { [weak self] record in self?.onLaunch(record) },
            onItemDraggedOut: { [weak self] folderPage, folderIndex in
                guard let self else { return }
                self.model.removeFromFolder(
                    folderID,
                    folderPage: folderPage,
                    folderIndex: folderIndex,
                    toPage: self.currentPage
                )
                Task { await self.model.save() }
            },
            onDidClose: { [weak self] in self?.setGridContentHidden(false) }
        )
        setGridContentHidden(true)
    }

    /// Hides the grid while a folder is open, leaving the wallpaper.
    ///
    /// A dimmed but visible grid left the apps behind the panel competing with
    /// the ones inside it. Hiding it outright is what lets the panel be a light
    /// surface instead of needing a near-blackout behind it.
    ///
    /// Uses opacity, not `isHidden`: this project has twice shipped a stuck
    /// `isHidden` that left the grid permanently blank. `openFolder` also resets
    /// it on every open, and the launcher restores it whenever it is shown.
    /// Takes an open folder panel away at once. The launcher calls this when it
    /// is reset: a folder left open when the launcher was dismissed would
    /// otherwise be waiting, with its backdrop, the next time it opens.
    public func closeFolderIfOpen() {
        folderOverlay.close(animated: false)
    }

    private var marqueeBase: Set<LayoutItem> = []

    private func updateMarqueeSelection(in rect: NSRect) {
        guard model.pages.indices.contains(currentPage) else { return }
        var selected = marqueeBase
        for (index, item) in model.pages[currentPage].enumerated() {
            let path = IndexPath(item: index, section: 0)
            guard let attributes = collectionView.layoutAttributesForItem(at: path) else { continue }
            let hitFrame: NSRect
            if let cell = collectionView.item(at: path) as? GridCellItem {
                hitFrame = collectionView.convert(cell.contentHitTestFrame, from: cell.view)
            } else {
                hitFrame = attributes.frame
            }
            if rect.intersects(hitFrame) { selected.insert(item) }
        }
        itemDrag.setGroupSelection(selected)
    }

    public func selectAllItems() -> Bool {
        guard !folderOverlay.isOpen else { return false }
        if model.layoutMode == .verticalScroll { return verticalGrid.selectAllItems() }
        return itemDrag.selectAllItems()
    }

    public func setGridContentHidden(_ hidden: Bool) {
        let target: CGFloat = hidden ? 0 : 1
        guard abs(collectionView.alphaValue - target) > 0.001 || abs(verticalGrid.view.alphaValue - target) > 0.001 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            collectionView.animator().alphaValue = target
            verticalGrid.view.animator().alphaValue = target
            pageControl.animator().alphaValue = target
        }
    }

    private func showWindows(for record: ApplicationRecord, anchorView: NSView) {
        // A reload while the menu was open replaces the cell, and a popover on a view
        // that is no longer in a window is an exception.
        guard view.window != nil else { return }
        let anchorView = anchorView.window == nil ? view : anchorView
        let popover = NSPopover()
        let browserVC = WindowBrowserPopoverController(
            bundleIdentifier: record.bundleIdentifier,
            thumbnailService: windowThumbnailService,
            onDismiss: { [weak popover] in popover?.close() }
        )
        popover.contentViewController = browserVC
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 320, height: 280)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
    }

    private func contextMenu(for indexPath: IndexPath, anchorView: NSView? = nil) -> NSMenu? {
        guard model.pages.indices.contains(currentPage),
              model.pages[currentPage].indices.contains(indexPath.item) else { return nil }
        let item = model.pages[currentPage][indexPath.item]
        let selected = itemDrag.groupSelection
        if selected.count > 1, selected.contains(item) {
            let menu = NSMenu()
            let move = NSMenuItem(title: L10n.moveToPage, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for page in model.pages.indices {
                let destination = ClosureMenuItem(title: L10n.pageNumberAccessibilityLabel(page + 1), action: #selector(ClosureMenuItem.invoke), keyEquivalent: "")
                destination.target = destination
                destination.actionClosure = { [weak self] in
                    guard let self, self.model.pages.indices.contains(page),
                          let result = self.model.moveItems(selected, leader: item, toPage: page, toIndex: self.model.pages[page].count) else { return }
                    self.itemDrag.clearGroupSelection()
                    self.verticalGrid.refreshSelection()
                    self.jumpToPage(result)
                    Task { await self.model.save() }
                }
                submenu.addItem(destination)
            }
            move.submenu = submenu
            menu.addItem(move)
            let records = model.pages.flatMap { $0 }.filter { selected.contains($0) }.compactMap { selectedItem -> ApplicationRecord? in
                guard case .app(let id) = selectedItem else { return nil }
                return model.record(for: id)
            }
            if records.count == selected.count {
                let folders = NSMenu()
                for (page, items) in model.pages.enumerated() {
                    for target in items {
                        guard case .folder(let id) = target, !selected.contains(target),
                              let folder = model.folders[id] else { continue }
                        let destination = ClosureMenuItem(title: folder.name, action: #selector(ClosureMenuItem.invoke), keyEquivalent: "")
                        destination.target = destination
                        destination.actionClosure = { [weak self] in
                            guard let self, self.model.pages.indices.contains(page),
                                  let result = self.model.moveItems(selected, leader: item, toPage: page, toIndex: 0, folderTarget: target) else { return }
                            self.itemDrag.clearGroupSelection()
                            self.verticalGrid.refreshSelection()
                            self.jumpToPage(result)
                            Task { await self.model.save() }
                        }
                        folders.addItem(destination)
                    }
                }
                if !folders.items.isEmpty {
                    let moveToFolder = NSMenuItem(title: L10n.moveToFolder, action: nil, keyEquivalent: "")
                    moveToFolder.submenu = folders
                    menu.addItem(moveToFolder)
                }
                let group = ClosureMenuItem(title: L10n.groupInNewFolder, action: #selector(ClosureMenuItem.invoke), keyEquivalent: "")
                group.target = group
                group.actionClosure = { [weak self] in
                    guard let self else { return }
                    let ordered = self.model.pages.flatMap { $0 }.filter { selected.contains($0) }
                    guard ordered.count == selected.count, let anchor = ordered.first,
                          let leader = ordered.dropFirst().first,
                          let page = self.model.pages.firstIndex(where: { $0.contains(anchor) }),
                          let result = self.model.moveItems(selected.subtracting([anchor]), leader: leader, toPage: page, toIndex: 0, folderTarget: anchor) else { return }
                    self.itemDrag.clearGroupSelection()
                    self.verticalGrid.refreshSelection()
                    self.jumpToPage(result)
                    Task { await self.model.save() }
                }
                menu.addItem(group)
                let open = ClosureMenuItem(title: L10n.menuOpen, action: #selector(ClosureMenuItem.invoke), keyEquivalent: "")
                open.target = open
                open.actionClosure = { [weak self] in
                    // Select All is one key press, and opening everything cannot be undone.
                    if records.count > 10 {
                        let alert = NSAlert()
                        alert.messageText = "\(L10n.menuOpen) (\(records.count))"
                        alert.addButton(withTitle: L10n.okButton)
                        alert.addButton(withTitle: L10n.cancelButton)
                        guard alert.runModalInFront() == .alertFirstButtonReturn else { return }
                    }
                    guard let self, selected.isSubset(of: Set(self.model.pages.flatMap { $0 })) else { return }
                    self.itemDrag.clearGroupSelection()
                    self.verticalGrid.refreshSelection()
                    for record in records { self.onLaunch(record) }
                }
                menu.addItem(open)
                let hide = ClosureMenuItem(title: L10n.menuHide, action: #selector(ClosureMenuItem.invoke), keyEquivalent: "")
                hide.target = hide
                hide.actionClosure = { [weak self] in
                    guard let self, selected.isSubset(of: Set(self.model.pages.flatMap { $0 })) else { return }
                    self.itemDrag.clearGroupSelection()
                    self.verticalGrid.refreshSelection()
                    self.model.hideApplications(records.map(\.id))
                    Task { await self.model.save() }
                }
                menu.addItem(hide)
            }
            return menu
        }
        switch item {
        case .folder(let folderID):
            return ContextMenuBuilder.folderMenu(
                open: { [weak self] in self?.openFolder(folderID) },
                rename: { [weak self] in self?.promptRenameFolder(folderID) },
                ungroup: { [weak self] in
                    guard let self else { return }
                    self.model.ungroupFolder(folderID)
                    Task { await self.model.save() }
                },
                iconVisibility: model.menuIconVisibility
            )
        case .app(let id):
            guard let record = model.record(for: id) else { return nil }
            return contextMenu(for: record, anchorView: anchorView ?? collectionView.item(at: indexPath)?.view)
        }
    }

    /// The same per-app menu the grid shows, for a record the caller addresses
    /// however it likes. The search results live in their own collection view
    /// and have no grid index path, but the menu they need is identical — so
    /// this is the one definition both surfaces build from.
    ///
    /// `anchorView` is what the window-browser popover attaches to. Without one
    /// the item is left out rather than shown with nowhere to open.
    public func contextMenu(for record: ApplicationRecord, anchorView: NSView?) -> NSMenu {
        var showWindows: (() -> Void)?
        if let anchorView {
            showWindows = { [weak self] in self?.showWindows(for: record, anchorView: anchorView) }
        }
        let running = runningApplications(for: record)
        let actions = ContextMenuBuilder.Actions(
            open: { [weak self] in self?.onLaunch(record) },
            openNewInstance: record.canOpenNewInstance ? { [weak self] in
                self?.model.recordLaunch(for: record.id)
                Task { await self?.model.save() }
                AppLauncher.launch(record, createsNewInstance: true)
            } : nil,
            showInFinder: { NSWorkspace.shared.activateFileViewerSelecting([record.bundleURL]) },
            rename: { [weak self] in self?.promptRenameApp(record: record) },
            hide: { [weak self] in self?.hideApp(record) },
            getInfo: { [weak self] in self?.showInfo(for: record) },
            showWindows: showWindows,
            // The record itself, not its bundle identifier: two copies of an app share
            // one, and the request has to name the one that was chosen.
            uninstall: { [weak self] in self?.onRequestUninstall(record) },
            quit: running.isEmpty ? nil : { [weak self] in self?.quitApplications(running, record: record, force: false) },
            forceQuit: running.isEmpty ? nil : { [weak self] in self?.quitApplications(running, record: record, force: true) }
        )
        return ContextMenuBuilder.menu(for: record, actions: actions, iconVisibility: model.menuIconVisibility)
    }


    /// Finder can keep the main thread waiting, the first time on a permission
    /// prompt too, so the launcher is gone (a 0.2 second fade) before it is asked.
    private func showInfo(for record: ApplicationRecord) {
        onDismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard !FinderInfoAction.show(record.bundleURL) else { return }
            let alert = NSAlert()
            alert.messageText = L10n.finderInfoFailed
            alert.runModalInFront()
        }
    }

    private func runningApplications(for record: ApplicationRecord) -> [NSRunningApplication] {
        let expected = record.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        return NSWorkspace.shared.runningApplications.filter { app in
            !app.isTerminated && app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == expected
        }
    }

    private func quitApplications(_ applications: [NSRunningApplication], record: ApplicationRecord, force: Bool) {
        let active = applications.filter { !$0.isTerminated }
        guard !active.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L10n.quitConfirmation(model.displayName(for: record))
        if force { alert.informativeText = L10n.forceQuitWarning }
        alert.addButton(withTitle: force ? L10n.menuForceQuit : L10n.menuBarQuitItem)
        alert.addButton(withTitle: L10n.cancelButton)
        if force {
            // Return must not discard unsaved work.
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[0].hasDestructiveAction = true
        }
        guard alert.runModalInFront() == .alertFirstButtonReturn else { return }
        var failed = false
        for app in active where !app.isTerminated {
            let accepted = force ? app.forceTerminate() : app.terminate()
            if !accepted && !app.isTerminated { failed = true }
        }
        if failed {
            let error = NSAlert()
            error.messageText = L10n.quitRequestFailed
            error.runModalInFront()
        }
    }

    /// Takes the folder itself, not where it was when the menu opened: a catalog update
    /// can move it, or take its page away, while the menu is up.
    private func promptRenameFolder(_ folderID: FolderID) {
        guard let folder = model.folders[folderID] else { return }
        RenamePrompt.run(currentName: folder.name) { [weak self] newName in
            self?.model.renameFolder(folderID, to: newName)
            Task { await self?.model.save() }
        }
    }

    private func promptRenameApp(record: ApplicationRecord) {
        RenamePrompt.run(currentName: model.displayName(for: record)) { [weak self] newName in
            guard let self else { return }
            self.model.setAlias(newName == record.displayName ? nil : newName, for: record.id)
            Task { await self.model.save() }
        }
    }

    private func hideApp(_ record: ApplicationRecord) {
        model.hideApplication(record.id)
        Task { await model.save() }
    }


    // MARK: Item drag

    /// Built lazily so it can capture the views `loadView` creates. Its
    /// callbacks are the complete list of what the drag needs from here.
    private lazy var itemDrag = ItemDragController(
        model: model,
        layout: layout,
        collectionView: collectionView,
        scrollView: scrollView,
        view: view,
        callbacks: ItemDragController.Callbacks(
            currentPage: { [unowned self] in currentPage },
            commitPageChange: { [unowned self] page in commitPageChangeDuringItemDrag(to: page) },
            prefetchIcons: { [unowned self] page in prefetchAdjacentPageIcons(including: page) },
            neighborPage: { [unowned self] page, hiddenIndex in makeNeighborPageView(forPage: page, hidingItemAt: hiddenIndex) },
            activateItem: { [unowned self] indexPath in activate(at: indexPath) },
            clearKeyboardSelection: { [unowned self] in clearKeyboardSelection() }
        )
    )

    /// Cancels any in-progress item drag, reverting to the original
    /// arrangement. Called when the launcher is shown so a drag left hanging
    /// by a previous session can never carry into the next one.
    public func cancelItemDragIfNeeded() {
        verticalGrid.cancelDrag()
        collectionView.cancelMarquee()
        itemDrag.cancelItemDragIfNeeded()
    }

    public var hasItemSelection: Bool { !itemDrag.groupSelection.isEmpty }

    public func clearItemSelection() {
        clearKeyboardSelection()
        itemDrag.clearGroupSelection()
        verticalGrid.clearSelection()
    }

    /// Swaps the grid to `targetPage` mid-drag.
    ///
    /// Kept here, out of `ItemDragController`, because the statement order is
    /// load-bearing and deliberately *not* the same as `finishPageDrag`'s: this
    /// path never hides the collection view and never resets the scroll
    /// position, while that one must do both. Unifying the two has been
    /// specifically avoided — whichever way they were merged, one of them
    /// regressed.
    private func commitPageChangeDuringItemDrag(to targetPage: Int) {
        currentPage = targetPage
        layout.settings = model.gridSettings
        layout.invalidateLayout()
        collectionView.collectionViewLayout?.invalidateLayout()
        collectionView.reloadData()
        collectionView.layoutSubtreeIfNeeded()
        collectionView.displayIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.layer?.setValue(0, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        pageControl.currentPage = targetPage
        prefetchAdjacentPageIcons()
    }

    /// The icon geometry for the current grid slot: `baseSize` is the safe
    /// size for the slot, `visualScale` the multiplier the inter-cell gap can
    /// still afford. `GridCellItem` applies the multiplier to the real icon
    /// constraint, so its centered icon+label group and hit region share this
    /// geometry, as do the neighbouring pages shown during a drag.
    ///
    /// Returned together, not as two properties: every caller needs both, and
    /// two properties meant deriving the same metrics twice per cell.
    public var currentIconLayoutMetrics: (baseSize: Double, visualScale: Double) {
        if model.layoutMode == .verticalScroll { return verticalGrid.iconMetrics }
        let cellSize = layout.currentCellSize
        guard cellSize.width > 0, cellSize.height > 0 else { return (96, 1) }

        let labelsVisible = model.gridSettings.labelVisible
        let labelAllowance: CGFloat = labelsVisible ? 23 : 8
        let gap = min(
            CGFloat(model.gridSettings.horizontalSpacing),
            CGFloat(model.gridSettings.verticalSpacing)
        )
        let metrics = GridIconLayoutPolicy.iconMetrics(
            cellSize: cellSize,
            labelAllowance: labelAllowance,
            requestedScale: model.gridSettings.iconScale,
            gap: gap
        )
        return (Double(metrics.baseSize), Double(metrics.visualScale))
    }

    public var currentCellSize: NSSize {
        model.layoutMode == .verticalScroll ? verticalGrid.cellSize : layout.currentCellSize
    }

    // MARK: NSCollectionViewDataSource
    //
    // Always exactly one section: `model.pages[currentPage]`. See the type's
    // doc comment for why pages are a data-source swap, not a scroll
    // position.

    public func numberOfSections(in collectionView: NSCollectionView) -> Int {
        model.pages.isEmpty ? 0 : 1
    }

    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        // Hidden in vertical mode, but AppKit builds a hidden view's cells all the same.
        guard model.layoutMode == .paged else { return 0 }
        return model.pages.indices.contains(currentPage) ? model.pages[currentPage].count : 0
    }

    public func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard let cell = collectionView.makeItem(withIdentifier: itemIdentifier, for: indexPath) as? GridCellItem,
              model.pages.indices.contains(currentPage),
              model.pages[currentPage].indices.contains(indexPath.item) else {
            return NSCollectionViewItem()
        }
        let isSelected = (keyboardSelectionActive && collectionView.selectionIndexPaths.contains(indexPath)) || itemDrag.isGroupSelected(model.pages[currentPage][indexPath.item])
        cell.setPressAction { [weak self, weak cell] in
            guard let self, let cell, let path = self.collectionView.indexPath(for: cell) else { return }
            self.activate(at: path)
        }
        let metrics = currentIconLayoutMetrics
        let iconSize = metrics.baseSize
        let visualScale = metrics.visualScale
        switch model.pages[currentPage][indexPath.item] {
        case .app(let id):
            guard let record = model.record(for: id) else { return cell }
            let cache = iconCache
            let displayName = model.displayName(for: record)
            let expectedKey = record.iconCacheKey
            if let cachedIcon = cache.cachedIconIfAvailable(for: record) {
                DiagnosticsLog.grid.debug("itemForRepresentedObjectAt: icon cache hit for \(record.bundleIdentifier, privacy: .public)")
                cell.configureAsApp(record: record, icon: cachedIcon, isSelected: isSelected, iconSize: iconSize, visualScale: visualScale, displayName: displayName, showsLabel: model.gridSettings.labelVisible)
            } else {
                DiagnosticsLog.grid.debug("itemForRepresentedObjectAt: icon cache miss for \(record.bundleIdentifier, privacy: .public), fetching async")
                cell.configureAsApp(record: record, icon: GridCellItem.loadingIcon, isSelected: isSelected, iconSize: iconSize, visualScale: visualScale, displayName: displayName, showsLabel: model.gridSettings.labelVisible)
                cell.setIconLoadTask(Task { @MainActor [weak cell] in
                    let icon = await cache.icon(for: record)
                    // The cell may have been recycled for a different record by
                    // the time this fetch completes (reloadData() fires on
                    // every grid-settings Apply and search keystroke) — only
                    // apply if it's still showing what we started fetching for.
                    guard !Task.isCancelled, let cell, cell.currentRequestKey == expectedKey else { return }
                    // The picture only: the selection captured above may be old by now.
                    cell.setIcon(icon)
                })
            }
        case .folder(let folderID):
            let folder = model.folders[folderID]
            let name = folder?.name ?? L10n.defaultFolderName
            let key = "folder:\(folderID.value)"
            let previews: [ApplicationRecord] = folder?.pages.flatMap { $0 }.compactMap { item in
                guard case .app(let id) = item else { return nil }
                return model.record(for: id)
            }.prefix(9).map { $0 } ?? []
            // Peek at whatever's already warm in IconCache so the very
            // first frame isn't all-placeholder for a folder the user has
            // already looked at — real icons for anything not yet cached
            // arrive moments later via the async fetch below.
            let warmIcons = previews.compactMap { iconCache.cachedIconIfAvailable(for: $0) }
            cell.configureAsFolder(name: name, isSelected: isSelected, iconSize: iconSize, visualScale: visualScale, icons: warmIcons, requestKey: key, showsLabel: model.gridSettings.labelVisible)
            // Every warm icon is already on the tile. Re-fetching them would
            // rebuild the same thumbnail from the same images — and this runs
            // for every folder cell on every `reloadData()`.
            if warmIcons.count < previews.count {
                let cache = iconCache
                cell.setIconLoadTask(Task { @MainActor [weak cell] in
                    var icons: [NSImage] = []
                    for record in previews {
                        guard !Task.isCancelled else { return }
                        icons.append(await cache.icon(for: record))
                    }
                    // Same cell-reuse guard as the app case above — the cell
                    // may have been recycled for a different folder (or an
                    // app) by the time these fetches complete.
                    guard !Task.isCancelled, let cell, cell.currentRequestKey == key else { return }
                    cell.setFolderIcons(icons)
                })
            }
        }
        if itemDrag.isGroupItemBeingDragged(model.pages[currentPage][indexPath.item]) { cell.view.layer?.opacity = 0 }
        return cell
    }

}

@MainActor
final class VerticalGridViewController: NSViewController, NSCollectionViewDataSource {
    private let model: GridModel
    private let iconCache: IconCache
    private let onActivate: (LayoutItem) -> Void
    private let onContext: (LayoutItem, NSView?) -> NSMenu?
    private let onBackground: () -> Void
    private let getSelection: () -> Set<LayoutItem>
    private let setSelection: (Set<LayoutItem>) -> Void
    private let collection = GridCollectionView()
    private let scroll = NSScrollView()
    private let flow = NSCollectionViewFlowLayout()
    private let cellIdentifier = NSUserInterfaceItemIdentifier("VerticalGridCell")
    private var pending: (item: LayoutItem, start: NSPoint, event: NSEvent)?
    private var dragging = false
    private var dragView: NSImageView?
    private var marqueeBase: Set<LayoutItem> = []
    private var keyboardSelection: LayoutItem?
    private var items: [LayoutItem] = []

    init(model: GridModel, iconCache: IconCache, onActivate: @escaping (LayoutItem) -> Void,
         onContext: @escaping (LayoutItem, NSView?) -> NSMenu?, onBackground: @escaping () -> Void,
         getSelection: @escaping () -> Set<LayoutItem>, setSelection: @escaping (Set<LayoutItem>) -> Void) {
        self.model = model
        self.iconCache = iconCache
        self.onActivate = onActivate
        self.onContext = onContext
        self.onBackground = onBackground
        self.getSelection = getSelection
        self.setSelection = setSelection
        super.init(nibName: nil, bundle: nil)
    }

    deinit { dragMonitor?.remove() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unavailable") }

    override func loadView() {
        flow.scrollDirection = .vertical
        collection.collectionViewLayout = flow
        collection.dataSource = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        collection.scrollsVertically = true
        collection.register(GridCellItem.self, forItemWithIdentifier: cellIdentifier)
        collection.menuProvider = { [weak self] path in
            guard let self, self.items.indices.contains(path.item) else { return nil }
            return self.onContext(self.items[path.item], self.collection.item(at: path)?.view)
        }
        collection.onItemMouseDown = { [weak self] path, event in self?.mouseDown(path, event: event) }
        collection.onItemMouseDragged = { [weak self] event in self?.handleVerticalDrag(event) }
        collection.onItemMouseUp = { [weak self] event in self?.handleVerticalUp(event) }
        collection.onBackgroundClick = { [weak self] in
            guard let self else { return }
            self.keyboardSelection = nil
            self.setSelection([])
            self.refreshSelection()
            self.onBackground()
        }
        collection.onMarqueeBegin = { [weak self] additive in
            guard let self else { return }
            self.resetItemDrag()
            self.keyboardSelection = nil
            self.marqueeBase = additive ? self.getSelection() : []
            self.setSelection(self.marqueeBase)
            self.refreshSelection()
        }
        collection.onMarqueeChange = { [weak self] rect in self?.select(in: rect) }
        collection.onMarqueePointer = { [weak self] point in self?.scrollNearEdge(point) }
        collection.onMarqueeEnd = { [weak self] in self?.marqueeBase.removeAll() }
        scroll.documentView = collection
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        view = scroll
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateMetrics()
    }

    private func updateMetrics(force: Bool = false) {
        var needsPrepare = force
        let settings = model.gridSettings
        let columns = max(settings.columns, 1)
        let rows = max(settings.rows, 1)
        let width = max(scroll.contentSize.width, 1)
        let height = max(scroll.contentSize.height, 1)
        let margin = CGFloat(settings.pageMargins)
        let horizontal = CGFloat(settings.horizontalSpacing)
        let vertical = CGFloat(settings.verticalSpacing)
        let size = NSSize(width: max((width - 2 * margin - horizontal * CGFloat(columns - 1)) / CGFloat(columns), 1),
                          height: max((height - 2 * margin - vertical * CGFloat(rows - 1)) / CGFloat(rows), 1))
        let insets = NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        if flow.itemSize != size || flow.minimumInteritemSpacing != horizontal || flow.minimumLineSpacing != vertical ||
            flow.sectionInset.top != margin || flow.sectionInset.left != margin || flow.sectionInset.bottom != margin || flow.sectionInset.right != margin {
            needsPrepare = true
            flow.itemSize = size
            flow.minimumInteritemSpacing = horizontal
            flow.minimumLineSpacing = vertical
            flow.sectionInset = insets
            flow.invalidateLayout()
        }
        if width > 1, height > 1 {
            if abs(collection.frame.width - width) > 0.5 {
                collection.setFrameSize(NSSize(width: width, height: collection.frame.height))
                flow.invalidateLayout()
                needsPrepare = true
            }
            if needsPrepare {
                flow.prepare()
                let contentHeight = max(height, flow.collectionViewContentSize.height)
                if abs(collection.frame.height - contentHeight) > 0.5 {
                    collection.setFrameSize(NSSize(width: width, height: contentHeight))
                }
            }
        }
        let metrics = iconMetrics
        var changed = false
        for case let cell as GridCellItem in collection.visibleItems() {
            if cell.refreshIconSize(metrics.baseSize, visualScale: metrics.visualScale) { changed = true }
        }
        if changed { collection.layoutSubtreeIfNeeded() }
    }

    var iconMetrics: (baseSize: Double, visualScale: Double) {
        let size = flow.itemSize
        guard size.width > 0, size.height > 0 else { return (96, 1) }
        let settings = model.gridSettings
        let metrics = GridIconLayoutPolicy.iconMetrics(cellSize: size, labelAllowance: settings.labelVisible ? 23 : 8,
            requestedScale: settings.iconScale, gap: min(CGFloat(settings.horizontalSpacing), CGFloat(settings.verticalSpacing)))
        return (Double(metrics.baseSize), Double(metrics.visualScale))
    }

    func reload() {
        guard isViewLoaded else { return }
        items = model.pages.flatMap { $0 }
        let valid = Set(items)
        if let keyboardSelection, !valid.contains(keyboardSelection) { self.keyboardSelection = nil }
        let selected = getSelection()
        let retained = selected.intersection(valid)
        if selected != retained { setSelection(retained) }
        collection.reloadData()
        updateMetrics(force: true)
    }

    var cellSize: NSSize { flow.itemSize }

    func resetToTop() {
        guard isViewLoaded else { return }
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        keyboardSelection = nil
        refreshSelection()
    }

    var visiblePage: Int? {
        guard isViewLoaded else { return nil }
        let visible = scroll.contentView.bounds
        guard let index = flow.layoutAttributesForElements(in: visible).compactMap({ $0.indexPath?.item }).min() else { return nil }
        var offset = 0
        for (page, entries) in model.pages.enumerated() {
            if index < offset + entries.count { return page }
            offset += entries.count
        }
        return nil
    }

    private var dragGeneration: UInt = 0
    private var dragMonitor: VerticalDragMonitor?
    private var dockFrames: [CGRect] = []
    private var dockOrientation = "bottom"
    private var lastDockCheck: CFTimeInterval = 0

    func cancelDrag() {
        resetItemDrag()
        collection.cancelMarquee()
    }

    private func resetItemDrag() {
        dragGeneration &+= 1
        dragMonitor?.remove()
        dragMonitor = nil
        pending = nil
        dragging = false
        dragView?.removeFromSuperview()
        dragView = nil
    }

    func selectAllItems() -> Bool {
        let all = items
        guard !all.isEmpty, !dragging else { return false }
        keyboardSelection = nil
        setSelection(Set(all))
        refreshSelection()
        return true
    }

    func clearSelection() {
        keyboardSelection = nil
        setSelection([])
        refreshSelection()
    }

    func moveSelection(columns: Int, rows: Int) {
        let all = items
        guard !all.isEmpty else { return }
        let delta = columns + rows * max(model.gridSettings.columns, 1)
        let index = keyboardSelection.flatMap { all.firstIndex(of: $0) }.map { min(max($0 + delta, 0), all.count - 1) } ?? 0
        keyboardSelection = all[index]
        setSelection([])
        refreshSelection()
        let path = IndexPath(item: index, section: 0)
        if let frame = collection.layoutAttributesForItem(at: path)?.frame {
            let visible = scroll.contentView.bounds
            var origin = visible.origin
            if frame.minY < visible.minY { origin.y = frame.minY }
            else if frame.maxY > visible.maxY { origin.y = frame.maxY - visible.height }
            origin.y = min(max(origin.y, 0), max(0, collection.bounds.height - visible.height))
            if origin != visible.origin {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        (collection.item(at: path) as? GridCellItem)?.applySelection(true)
    }

    func launchSelection() {
        let selected = getSelection()
        guard let item = keyboardSelection ?? (selected.count == 1 ? selected.first : nil), items.contains(item) else { return }
        onActivate(item)
    }

    func refreshSelection() {
        let selected = getSelection()
        let all = items
        for cell in collection.visibleItems() {
            guard let path = collection.indexPath(for: cell), all.indices.contains(path.item) else { continue }
            (cell as? GridCellItem)?.applySelection(selected.contains(all[path.item]) || keyboardSelection == all[path.item])
        }
    }

    private func select(in rect: NSRect) {
        let all = items
        var selected = marqueeBase
        for attributes in flow.layoutAttributesForElements(in: rect) {
            guard let path = attributes.indexPath, all.indices.contains(path.item) else { continue }
            let frame = (collection.item(at: path) as? GridCellItem).map { collection.convert($0.contentHitTestFrame, from: $0.view) } ?? attributes.frame
            if rect.intersects(frame) { selected.insert(all[path.item]) }
        }
        setSelection(selected)
        refreshSelection()
    }

    private func mouseDown(_ path: IndexPath, event: NSEvent) {
        resetItemDrag()
        let all = items
        guard all.indices.contains(path.item) else { return }
        let item = all[path.item]
        keyboardSelection = nil
        if event.modifierFlags.contains(.command) {
            var selected = getSelection()
            if !selected.insert(item).inserted { selected.remove(item) }
            setSelection(selected)
            refreshSelection()
            return
        }
        if !getSelection().contains(item) { setSelection([]); refreshSelection() }
        pending = (item, collection.convert(event.locationInWindow, from: nil), event)
    }

    private func handleVerticalDrag(_ event: NSEvent) {
        guard let pending else { return }
        let point = collection.convert(event.locationInWindow, from: nil)
        if !dragging {
            guard hypot(point.x - pending.start.x, point.y - pending.start.y) >= 4 else { return }
            dragging = true
            armDragSafety()
            if let index = items.firstIndex(of: pending.item),
               let cell = collection.item(at: IndexPath(item: index, section: 0)),
               let bitmap = cell.view.bitmapImageRepForCachingDisplay(in: cell.view.bounds) {
                cell.view.cacheDisplay(in: cell.view.bounds, to: bitmap)
                let image = NSImage(size: cell.view.bounds.size)
                image.addRepresentation(bitmap)
                let preview = NSImageView(frame: cell.view.frame)
                preview.image = image
                preview.alphaValue = 0.85
                collection.addSubview(preview)
                dragView = preview
            }
        }
        if handoffToDock(item: pending.item, downEvent: pending.event, dragEvent: event) { return }
        if let dragView { dragView.frame.origin = NSPoint(x: point.x - dragView.frame.width / 2, y: point.y - dragView.frame.height / 2) }
        scrollNearEdge(point)
    }

    private func scrollNearEdge(_ point: NSPoint) {
        let visible = scroll.contentView.bounds
        let edge: CGFloat = 36
        var origin = visible.origin
        if point.y < visible.minY + edge { origin.y = max(0, origin.y - 12) }
        if point.y > visible.maxY - edge { origin.y = min(max(0, collection.bounds.height - visible.height), origin.y + 12) }
        if origin != visible.origin { scroll.contentView.scroll(to: origin); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    private func armDragSafety() {
        dragGeneration &+= 1
        let generation = dragGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + ItemDrag.itemDragSafetyNetTimeout) { [weak self] in
            Task { @MainActor in
                guard let self, self.dragging, self.dragGeneration == generation else { return }
                self.cancelDrag()
            }
        }
        guard collection.window != nil else { return }
        if let token = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp], handler: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.dragging, self.dragGeneration == generation else { return }
                self.cancelDrag()
            }
        }) { dragMonitor = VerticalDragMonitor(token) }
    }

    private func handoffToDock(item: LayoutItem, downEvent: NSEvent, dragEvent: NSEvent) -> Bool {
        guard case .app = item, let window = collection.window, let screen = window.screen else { return false }
        let point = window.convertPoint(toScreen: dragEvent.locationInWindow)
        let frame = screen.frame
        guard point.y <= frame.minY + frame.height * 0.25 || point.x <= frame.minX + frame.width * 0.25 || point.x >= frame.maxX - frame.width * 0.25 else { return false }
        let now = CACurrentMediaTime()
        if now - lastDockCheck >= 0.15 {
            dockFrames = DockSafeArea.visibleDockFrames(on: screen)
            dockOrientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom"
            lastDockCheck = now
        }
        let nearBottom = DockSafeArea.isHiddenBottomDockEdge(point: point, screenFrame: frame, orientation: dockOrientation, canReveal: true)
        guard nearBottom || DockSafeArea.containsDock(point: point, screenFrame: frame, dockFrames: dockFrames) else { return false }
        let all = items
        guard let index = all.firstIndex(of: item), let attributes = collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0)) else { return false }
        let selected = getSelection()
        let group: Set<LayoutItem> = selected.contains(item) && selected.count > 1 ? selected : [item]
        let records = all.filter { group.contains($0) }.compactMap { entry -> ApplicationRecord? in
            guard case .app(let id) = entry else { return nil }
            return model.record(for: id)
        }
        guard records.count == group.count else { return false }
        let draggingItems = records.map { record in
            DockDragSource.item(url: record.bundleURL, image: NSWorkspace.shared.icon(forFile: record.bundleURL.path), frame: attributes.frame)
        }
        let sourceView = collection.item(at: IndexPath(item: index, section: 0))?.view
        setSelection([])
        refreshSelection()
        cancelDrag()
        DockDragSource.shared.prepare(window: window, sourceView: sourceView)
        collection.beginDraggingSession(with: draggingItems, event: downEvent, source: DockDragSource.shared)
        return true
    }

    private func handleVerticalUp(_ event: NSEvent) {
        guard let pending else { return }
        let didDrag = dragging
        let point = collection.convert(event.locationInWindow, from: nil)
        resetItemDrag()
        if !didDrag { setSelection([]); refreshSelection(); onActivate(pending.item); return }
        guard scroll.contentView.bounds.contains(point) else { return }
        let all = items
        guard let source = all.firstIndex(of: pending.item), !all.isEmpty else { return }
        guard let index = collection.indexPathForItem(at: point)?.item ?? nearestItem(at: point), all.indices.contains(index) else { return }
        let target = all[index]
        var selection = getSelection()
        if !selection.contains(pending.item) { selection = [pending.item] }
        guard !selection.contains(target) else { return }
        var offset = 0
        for page in model.pages.indices {
            let count = model.pages[page].count
            if index < offset + count {
                let local = index - offset
                let path = IndexPath(item: index, section: 0)
                let frame = collection.layoutAttributesForItem(at: path)?.frame ?? .zero
                let center = frame.insetBy(dx: frame.width * 0.3, dy: frame.height * 0.3)
                let folderTarget: LayoutItem? = center.contains(point) && selection.allSatisfy { if case .app = $0 { return true }; return false } ? target : nil
                let after = point.y > frame.maxY || (point.y >= frame.minY && point.x > frame.midX)
                var insertion = local + (after ? 1 : 0)
                if source >= offset, source < offset + count, source - offset < insertion { insertion -= 1 }
                if model.moveItems(selection, leader: pending.item, toPage: page, toIndex: insertion, folderTarget: folderTarget) != nil {
                    setSelection([])
                    Task { await model.save() }
                }
                return
            }
            offset += count
        }
    }

    private func nearestItem(at point: NSPoint) -> Int? {
        let count = items.count
        return flow.layoutAttributesForElements(in: scroll.contentView.bounds).compactMap { attributes -> (Int, CGFloat)? in
            guard let index = attributes.indexPath?.item, index >= 0, index < count else { return nil }
            let frame = attributes.frame
            let dx = max(max(frame.minX - point.x, point.x - frame.maxX), 0)
            let dy = max(max(frame.minY - point.y, point.y - frame.maxY), 0)
            return (index, dx * dx + dy * dy)
        }.min { lhs, rhs in lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1 }?.0
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard let cell = collectionView.makeItem(withIdentifier: cellIdentifier, for: indexPath) as? GridCellItem,
              items.indices.contains(indexPath.item) else { return NSCollectionViewItem() }
        let item = items[indexPath.item]
        let metrics = iconMetrics
        let selected = getSelection().contains(item) || keyboardSelection == item
        cell.setPressAction { [weak self] in self?.onActivate(item) }
        switch item {
        case .app(let id):
            guard let record = model.record(for: id) else { return cell }
            let cache = iconCache
            let key = record.iconCacheKey
            let cached = cache.cachedIconIfAvailable(for: record)
            cell.configureAsApp(record: record, icon: cached ?? GridCellItem.loadingIcon,
                isSelected: selected, iconSize: metrics.baseSize, visualScale: metrics.visualScale,
                displayName: model.displayName(for: record), showsLabel: model.gridSettings.labelVisible)
            if cached == nil {
                cell.setIconLoadTask(Task { @MainActor [weak cell] in
                    let icon = await cache.icon(for: record)
                    guard !Task.isCancelled, let cell, cell.currentRequestKey == key else { return }
                    cell.setIcon(icon)
                })
            }
        case .folder(let id):
            let folder = model.folders[id]
            let key = "folder:" + id.value
            let records = folder?.pages.flatMap { $0 }.compactMap { item -> ApplicationRecord? in
                guard case .app(let id) = item else { return nil }
                return model.record(for: id)
            }.prefix(9).map { $0 } ?? []
            let cache = iconCache
            let icons = records.compactMap { cache.cachedIconIfAvailable(for: $0) }
            cell.configureAsFolder(name: folder?.name ?? L10n.defaultFolderName, isSelected: selected,
                iconSize: metrics.baseSize, visualScale: metrics.visualScale, icons: icons, requestKey: key,
                showsLabel: model.gridSettings.labelVisible)
            if icons.count < records.count {
                cell.setIconLoadTask(Task { @MainActor [weak cell] in
                    var loaded: [NSImage] = []
                    for record in records {
                        guard !Task.isCancelled else { return }
                        loaded.append(await cache.icon(for: record))
                    }
                    guard !Task.isCancelled, let cell, cell.currentRequestKey == key else { return }
                    cell.setFolderIcons(loaded)
                })
            }
        }
        return cell
    }
}

private final class VerticalDragMonitor: @unchecked Sendable {
    private let token: Any
    init(_ token: Any) { self.token = token }
    func remove() { NSEvent.removeMonitor(token) }
}
