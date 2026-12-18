import SwiftUI
import AppKit

// ============================================================================
// GridView — J's "sheet of web pages": a borderless wall of page tiles.
// Rest the pointer on a tile and it grows to reading size; right-click any
// tile (or hit the ⋯ on the zoomed copy) for everything a bookmark can do:
// open, copy, rename, move, collect, flag, delete. Click opens the browser.
//
// Hover model (wave 3, after J's "it blinked like it was trying to give me
// seizures"): the old code reacted to enter/exit EVENTS from two stacked
// views and a dismiss timer, which fed back on itself — removing the zoom
// re-exposed the cell under the pointer, which re-entered, which re-zoomed.
// Now there is ONE source of truth: the pointer's position, hit-tested
// against the tiles' reported frames. The zoom is a pure render of "the
// tile under the pointer, or the tile whose grown rect still contains it".
// No events to race, no timer to misfire, nothing to loop.
// ============================================================================

/// Each tile reports its frame (in the grid's coordinate space) up to the
/// grid through this preference, keyed by bookmark id.
private struct TileFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Reference box so a scroll tick (400 frames changing) does NOT re-render
/// the grid — only an actual hover change writes @State.
private final class FrameBox {
    var frames: [Int: CGRect] = [:]          // tile frames, CONTENT space
    var contentOrigin: CGPoint = .zero       // content's origin in VIEWPORT space (y goes negative as you scroll)
}

/// Where the scrolled content sits inside the viewport — read off the
/// content's own frame in the ScrollView's named space.
private struct ContentOriginKey: PreferenceKey {
    static var defaultValue: CGPoint = .zero
    static func reduce(value: inout CGPoint, nextValue: () -> CGPoint) { value = nextValue() }
}

struct GridView: View {
    let store: any LibraryStore
    let search: String
    /// Where J is standing in the folder tree. nil = the file's top level.
    @Binding var folderID: Int?
    let folderRows: [FolderRow]
    @EnvironmentObject private var manager: LibraryManager

    @State private var rows: [BookmarkRow] = []
    /// How many of the loaded rows already have a real page picture
    /// (J, 2026-12-18: "a status bar to show how many pages have completed").
    @State private var captured = 0
    @ObservedObject private var scan = ScanState.shared
    @State private var total = 0
    /// False until the first load lands — the empty-folder message must not
    /// flash during the 250 ms debounce on every library open.
    @State private var loaded = false

    // Hover state — see the header comment.
    @State private var box = FrameBox()
    /// Last pointer position in VIEWPORT space (stable across scrolling).
    @State private var lastPointer: CGPoint?
    @State private var settleTask: Task<Void, Never>?
    @State private var hoveredID: Int?
    @State private var hoveredFrame: CGRect = .zero
    @State private var zoomTarget: CGFloat = 1
    @State private var zoomAnchor: UnitPoint = .center
    @State private var viewportSize: CGSize = .zero
    /// Esc flattens the current tile; it stays flat until the pointer leaves it.
    @State private var suppressedID: Int?
    @State private var endGrace: Task<Void, Never>?
    /// Pointer is on the zoomed copy's action strip: hold the zoom whatever
    /// else is under the pointer, and ignore the `.ended` a menu hand-off fires.
    @State private var stripPinned = false
    @State private var keyMonitor: Any?

    // Sheets — a hover popover died the moment the pointer moved into it (J
    // could never use Rename). Sheets are window-modal and don't care.
    @State private var renameTarget: BookmarkRow?
    @State private var collectTarget: BookmarkRow?

    /// J's zoom dial: small = the whole section on one sheet, large = 3-5
    /// across. Persisted — the size he settles on is a preference.
    @AppStorage("gridTileSize") private var tileSize = 200.0

    private let pageSize = 400

    /// Hover growth shrinks as tiles grow — 1.6× of an already-large tile
    /// would punch past the window edge.
    private var hoverScale: CGFloat { min(1.6, max(1.2, 340 / tileSize)) }
    /// Dwell target: keep hovering and the tile keeps growing to reading
    /// size (~680pt wide whatever the slider says), capped at 4×.
    private var dwellScale: CGFloat { min(4.0, max(hoverScale + 0.4, 680 / tileSize)) }

    private var searching: Bool { !search.isEmpty }
    private var scope: FolderScope {
        if searching { return .all }
        if let folderID { return .folder(folderID) }
        return .all
    }

    private var folderByID: [Int: FolderRow] {
        Dictionary(uniqueKeysWithValues: folderRows.map { ($0.id, $0) })
    }
    private var breadcrumb: [FolderRow] {
        var chain: [FolderRow] = []
        var cursor = folderID
        while let id = cursor, let row = folderByID[id] {
            chain.append(row)
            cursor = row.parentID
        }
        return chain.reversed()
    }
    private var hoveredRow: BookmarkRow? {
        guard let hoveredID else { return nil }
        return rows.first { $0.id == hoveredID }
    }

    var body: some View {
        let byParent = Dictionary(grouping: folderRows, by: { $0.parentID })
        GeometryReader { vp in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: tileSize, maximum: tileSize * 1.3), spacing: 6)],
                        spacing: 6
                    ) {
                        ForEach(rows) { row in
                            BookmarkTile(row: row, store: store, showStrip: false,
                                         actions: actions(for: row, byParent: byParent))
                                // The overlay copy is the visible one while hovered.
                                .opacity(hoveredID == row.id ? 0 : 1)
                                .onAppear {
                                    // Infinite scroll: the last materialized tile asks for the next page.
                                    if row.id == rows.last?.id { loadMore() }
                                }
                        }
                    }

                    if loaded && !searching && rows.isEmpty {
                        Text("Nothing under this folder")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(40)
                    }
                }
                .padding(12)
                .coordinateSpace(name: "bmzContent")
                // The one hover source, in CONTENT space (what the tiles measure in).
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let p): pointerMoved(toContent: p)
                    case .ended:         pointerEnded()
                    }
                }
                .onPreferenceChange(TileFrameKey.self) { box.frames = $0 }
                .background(GeometryReader { g in
                    Color.clear.preference(key: ContentOriginKey.self,
                                           value: g.frame(in: .named("bmzViewport")).origin)
                })
                .onPreferenceChange(ContentOriginKey.self) { origin in
                    box.contentOrigin = origin
                    // Scrolling slides tiles under a still pointer. Re-evaluate
                    // once the wheel settles — not per tick, or every tile that
                    // passes under the pointer would balloon mid-scroll.
                    settleTask?.cancel()
                    settleTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(160))
                        guard !Task.isCancelled, let p = lastPointer else { return }
                        // J (2026-12-18): "keep the focus where the mouse is, and
                        // that is what should resolve." After a scroll the tile
                        // under the pointer wins outright — the sticky grown-rect
                        // rule is for pointer travel, not for content sliding by.
                        resolveUnderPointer(content: CGPoint(x: p.x - box.contentOrigin.x,
                                                             y: p.y - box.contentOrigin.y))
                    }
                }
                // The zoom layer lives INSIDE the scroll content: anything drawn
                // over the ScrollView from outside swallows the scroll wheel (J
                // could never scroll — the pointer is always on a tile). In here
                // the wheel reaches the scroller, and the copy still draws above
                // every cell because it is the content's overlay.
                .overlay(alignment: .topLeading) {
                    if let hr = hoveredRow {
                        HoverZoom(row: hr, store: store,
                                  actions: actions(for: hr, byParent: byParent),
                                  baseFrame: hoveredFrame,
                                  hoverScale: hoverScale, dwellScale: dwellScale,
                                  anchor: zoomAnchor, zoom: $zoomTarget,
                                  onStripHover: { stripPinned = $0 })
                            // If a child view ever swallows hover, it reports the
                            // pointer too — same space, same handler, same truth.
                            // The copy owns hover while the pointer is on it, so
                            // its EXIT is the exit that matters: leaving the copy
                            // for the sidebar used to be heard by nobody, and the
                            // dwell crawl ran on to full size (J, 2026-12-18).
                            .onContinuousHover(coordinateSpace: .named("bmzContent")) { phase in
                                switch phase {
                                case .active(let p): pointerMoved(toContent: p)
                                case .ended:         pointerEnded()
                                }
                            }
                            .id(hr.id)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: hoveredID)
            }
            .coordinateSpace(name: "bmzViewport")
            .safeAreaInset(edge: .bottom) { bottomBar }
            .onChange(of: rows.map(\.id), initial: true) { _, _ in recount() }
            .onChange(of: scan.done) { _, _ in recount() }
            .onChange(of: scan.running) { _, _ in recount() }
            .onChange(of: vp.size, initial: true) { _, s in viewportSize = s }
        }
        .task(id: "\(search)|\(folderID.map(String.init) ?? "top")") {
            // Debounce: typing "github" is 6 keystrokes, not 6 SQL sweeps.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            reload()
        }
        .onAppear { installKeyMonitor() }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
        .sheet(item: $renameTarget) { row in
            RenameSheet(row: row, store: store) { apply($0) }
        }
        .sheet(item: $collectTarget) { row in
            CollectionsPanel(row: row, store: store,
                             onNotice: { manager.notice($0) },
                             onError: { manager.fail($0) },
                             onUndoable: { manager.undoable($0, undo: $1) })
        }
    }

    // MARK: - Hover engine

    /// Pointer at `p` (CONTENT coordinates). Keep the current zoom while the
    /// pointer is anywhere inside its GROWN rect; otherwise whichever tile
    /// is under the pointer wins; otherwise nothing.
    private func pointerMoved(toContent p: CGPoint) {
        endGrace?.cancel(); endGrace = nil
        lastPointer = CGPoint(x: p.x + box.contentOrigin.x, y: p.y + box.contentOrigin.y)
        if stripPinned, hoveredID != nil { return }
        if let id = hoveredID, let f = box.frames[id] {
            // The keep zone is the FIRST-stage zoom only (≤ 1.6×), never the
            // dwell size: at 4× it covered a dozen neighbours, so "moving off"
            // still counted as "on" and the page kept growing (J, 2026-12-18).
            // Beyond that zone the tile under the pointer wins, full stop.
            let keep = Self.scaledRect(f, zoom: hoverScale, anchor: zoomAnchor)
            if keep.contains(p) {
                if hoveredFrame != f { hoveredFrame = f }   // scrolled under a still pointer
                return
            }
        }
        let hit = box.frames.first { $0.value.contains(p) }?.key
        if let s = suppressedID {
            if hit == s { if hoveredID != nil { setHovered(nil) }; return }
            suppressedID = nil
        }
        if hit != hoveredID { setHovered(hit) }
    }

    /// `.ended` arrives both when the pointer truly leaves the grid AND as a
    /// hand-off when a sheet, menu or child view takes over tracking. Only a
    /// real exit — last point near the viewport edge, or outside the grown
    /// tile — clears the zoom, and only after a short grace so a hand-off
    /// can never flicker.
    /// Whichever tile contains `p` (CONTENT space) becomes the zoom, or none.
    /// No stickiness: used when the content moved under a still pointer.
    private func resolveUnderPointer(content p: CGPoint) {
        endGrace?.cancel(); endGrace = nil
        let hit = box.frames.first { $0.value.contains(p) }?.key
        if hit != hoveredID { setHovered(hit) }
    }

    /// The pointer left the grid (sidebar, toolbar, out the window) or a menu
    /// took over tracking. Either way the zoom goes after a short grace unless
    /// a new `.active` arrives first — the old "still inside the grown rect"
    /// exemption is what left a full-size page parked on screen.
    private func pointerEnded() {
        if stripPinned, hoveredID != nil { return }   // menu opened from the strip
        scheduleClear()
    }

    private func scheduleClear() {
        endGrace?.cancel()
        endGrace = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            lastPointer = nil
            setHovered(nil)
        }
    }

    private func setHovered(_ id: Int?) {
        zoomTarget = 1
        hoveredID = id
        if let id, let f = box.frames[id] {
            hoveredFrame = f
            // Edge-awareness is about the VIEWPORT's edges, so convert first.
            let inViewport = f.offsetBy(dx: box.contentOrigin.x, dy: box.contentOrigin.y)
            zoomAnchor = HoverZoom.edgeAwareAnchor(frame: inViewport, viewport: viewportSize, zoom: dwellScale)
        }
    }

    /// `frame` scaled by `zoom` about `anchor` — where the grown tile sits.
    static func scaledRect(_ f: CGRect, zoom z: CGFloat, anchor a: UnitPoint) -> CGRect {
        let ax = f.minX + f.width * a.x, ay = f.minY + f.height * a.y
        return CGRect(x: ax - f.width * z * a.x, y: ay - f.height * z * a.y,
                      width: f.width * z, height: f.height * z)
    }

    /// Esc flattens the zoom. A local monitor, not .onKeyPress: the grid
    /// never holds keyboard focus and shouldn't have to.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, hoveredID != nil else { return event }   // 53 = Esc
            suppressedID = hoveredID
            setHovered(nil)
            return nil
        }
    }

    // MARK: - Chrome

    /// Breadcrumb while browsing; a plain banner while searching, because
    /// search results come from everywhere and a folder trail would lie.
    @ViewBuilder
    private var header: some View {
        if searching {
            Label("Search results — whole file", systemImage: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 4) {
                crumb(name: "Library", symbol: "house.fill", isCurrent: folderID == nil) { folderID = nil }
                ForEach(breadcrumb) { f in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    crumb(name: f.name.isEmpty ? "(untitled)" : f.name, symbol: nil,
                          isCurrent: f.id == folderID) { folderID = f.id }
                }
                if folderID != nil {
                    Spacer(minLength: 12)
                    Button {
                        folderID = nil
                    } label: {
                        HStack(spacing: 4) {
                            Text("Filtered: this folder + subfolders")
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Clear the folder filter — show the whole library")
                }
            }
            .lineLimit(1)
        }
    }

    private func crumb(name: String, symbol: String?, isCurrent: Bool,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
                Text(name)
            }
            .font(.callout.weight(isCurrent ? .semibold : .regular))
            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .disabled(isCurrent)
    }

    /// Count readout, the discoverability hint, and the size dial.
    private var bottomBar: some View {
        HStack(spacing: 10) {
            Text(countLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            if scan.running {
                // Live scan progress: enumerable, so a real bar, not a spinner.
                ProgressView(value: Double(scan.done), total: Double(max(scan.total, 1)))
                    .frame(width: 160)
                    .controlSize(.small)
                Text("\(scan.done) of \(scan.total) captured · \(scan.label)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if !rows.isEmpty {
                Text("·  \(captured) of \(rows.count) shown have pictures")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if total > 0 && !scan.running {
                Text("·  right-click a page to copy, move, rename or delete it  ·  Esc flattens the zoom")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: "square.grid.4x3.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Slider(value: $tileSize, in: 90...340)
                .frame(width: 160)
                .controlSize(.small)
                .help("Tile size — small shows everything, large shows a few across")
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func recount() {
        let p = ThumbnailProvider.shared
        captured = rows.reduce(0) { $0 + (p.hasPicture(for: $1) ? 1 : 0) }
    }

    private var countLine: String {
        if searching {
            return total == 0 ? "No bookmarks match" : "\(total) matches across the file"
        }
        guard loaded else { return "" }
        guard total > 0 else { return "Nothing under this folder" }
        return rows.count < total ? "showing \(rows.count) of \(total) pages" : "\(total) pages"
    }

    // MARK: - Data

    /// `flushThumbnails`: true when the folder changed (its leftover captures
    /// must give the slots back); false after an edit, where the same tiles
    /// are about to be shown again.
    private func reload(flushThumbnails: Bool = true) {
        if flushThumbnails { ThumbnailProvider.shared.flushPending() }
        do {
            total = try store.bookmarkTotal(search: search, scope: scope)
            rows = try store.bookmarks(search: search, scope: scope, limit: pageSize, offset: 0)
            loaded = true
        } catch {
            manager.fail("Load failed: \(error.localizedDescription)")
        }
        // A zoom of a tile that just left the page would be a ghost.
        if let hoveredID, !rows.contains(where: { $0.id == hoveredID }) { setHovered(nil) }
    }

    private func loadMore() {
        guard rows.count < total else { return }
        do {
            let next = try store.bookmarks(search: search, scope: scope, limit: pageSize, offset: rows.count)
            rows.append(contentsOf: next)
        } catch {
            manager.fail("Load failed: \(error.localizedDescription)")
        }
    }

    /// A tile edited itself (rename/flag) — patch the row in place.
    private func apply(_ updated: BookmarkRow) {
        if let i = rows.firstIndex(where: { $0.id == updated.id }) { rows[i] = updated }
    }

    private func actions(for row: BookmarkRow, byParent: [Int?: [FolderRow]]) -> BookmarkActions {
        BookmarkActions(
            row: row, store: store, byParent: byParent,
            onChanged: { apply($0) },
            onMoved: { reload(flushThumbnails: false) },
            onDeleted: { gone in
                if hoveredID == gone.id { setHovered(nil) }
                rows.removeAll { $0.id == gone.id }
                total = max(0, total - 1)
            },
            onRestored: { reload(flushThumbnails: false) },
            onNotice: { manager.notice($0) },
            onError: { manager.fail($0) },
            onUndoable: { manager.undoable($0, undo: $1) },
            onRename: { renameTarget = $0 },
            onCollections: { collectTarget = $0 })
    }
}

// MARK: - Everything one bookmark can do

/// One definition of the per-bookmark actions, used by the context menu on
/// the grid cell, the context menu on the zoomed copy, and the ⋯ button in
/// its strip. Each action is a closure over row + store, so it still works
/// if the view that opened the menu has gone away by the time it fires.
struct BookmarkActions {
    let row: BookmarkRow
    let store: any LibraryStore
    let byParent: [Int?: [FolderRow]]
    let onChanged: (BookmarkRow) -> Void
    let onMoved: () -> Void
    let onDeleted: (BookmarkRow) -> Void
    let onRestored: () -> Void
    let onNotice: (String) -> Void
    let onError: (String) -> Void
    let onUndoable: (String, @escaping () -> Void) -> Void
    let onRename: (BookmarkRow) -> Void
    let onCollections: (BookmarkRow) -> Void

    @ViewBuilder var menu: some View {
        Button("Open in Browser", systemImage: "safari") { open() }
        Button("Recapture Page", systemImage: "arrow.clockwise") { ThumbnailProvider.shared.recapture(row) }
        Divider()
        Button("Copy URL", systemImage: "link") { copy(row.url) }
        Button("Copy Title", systemImage: "textformat") { copy(displayTitle) }
        Button("Copy as Markdown Link", systemImage: "text.quote") { copy("[\(displayTitle)](\(row.url))") }
        Divider()
        Button("Rename…", systemImage: "pencil") { onRename(row) }
        Menu("Move to Folder", systemImage: "folder") {
            Button("Library top level") { move(to: nil) }
                .disabled(row.folderID == nil)
            Divider()
            folderItems(parent: nil)
        }
        collectionsMenu
        Divider()
        Button(row.requiresVPN ? "Clear VPN Flag" : "Flag as VPN-required",
               systemImage: row.requiresVPN ? "lock.open" : "lock.shield") { toggleVPN() }
        Button(row.markedForRemoval ? "Unmark for Removal" : "Mark for Removal",
               systemImage: row.markedForRemoval ? "arrow.uturn.backward" : "xmark.bin") { toggleRemoval() }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { delete() }
    }

    private var displayTitle: String { row.title.isEmpty ? (row.host ?? row.url) : row.title }

    /// The folder tree as nested menus. AnyView because the recursion can't
    /// be expressed with an opaque return type.
    private func folderItems(parent: Int?) -> AnyView {
        let kids = byParent[parent] ?? []
        return AnyView(ForEach(kids) { f in
            let name = f.name.isEmpty ? "(untitled)" : f.name
            if (byParent[f.id] ?? []).isEmpty {
                Button(name) { move(to: f.id) }.disabled(row.folderID == f.id)
            } else {
                Menu(name) {
                    Button("Move into “\(name)”") { move(to: f.id) }.disabled(row.folderID == f.id)
                    Divider()
                    folderItems(parent: f.id)
                }
            }
        })
    }

    @ViewBuilder private var collectionsMenu: some View {
        let names = (try? store.collections()) ?? []
        Menu("Collections", systemImage: "square.stack") {
            if names.isEmpty {
                Text("No collections yet")
            }
            ForEach(names, id: \.self) { name in
                let member = (try? store.collectionMembers(name: name).contains(row.id)) ?? false
                Button {
                    toggleCollection(name, member: member)
                } label: {
                    if member { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
            Divider()
            Button("New Collection / Manage…") { onCollections(row) }
        }
    }

    // MARK: actions

    func open() {
        guard let url = URL(string: row.url) ?? URL(string: row.url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else {
            onError("Not an openable URL: \(row.url)")
            return
        }
        if let scheme = row.scheme, scheme == "chrome" || scheme == "chrome-extension" {
            copy(row.url)
            onNotice("Chrome-internal page — URL copied; paste it into Chrome's address bar")
            return
        }
        if row.requiresVPN {
            let vpnClientPath = UserDefaults.standard.string(forKey: BMZ.vpnClientPathKey) ?? ""
            if !vpnClientPath.isEmpty {
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: vpnClientPath),
                                                   configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                onNotice("Launching VPN client, then opening \(row.host ?? "page")…")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSWorkspace.shared.open(url) }
            } else {
                onNotice("VPN required — no client configured (gear icon, bottom of sidebar)")
                NSWorkspace.shared.open(url)
            }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func copy(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        onNotice("Copied")
    }

    private func move(to folder: Int?) {
        do {
            try store.move(bookmarkID: row.id, toFolder: folder)
            var r = row
            r.folderID = folder
            onChanged(r)
            onMoved()
            onNotice("Moved “\(displayTitle)”")
        } catch {
            onError("Move failed: \(error.localizedDescription)")
        }
    }

    private func toggleCollection(_ name: String, member: Bool) {
        do {
            if member { try store.removeFromCollection(bookmarkID: row.id, name: name) }
            else { try store.addToCollection(bookmarkID: row.id, name: name) }
            onNotice(member ? "Removed from “\(name)”" : "Added to “\(name)”")
        } catch {
            onError("Collection update failed: \(error.localizedDescription)")
        }
    }

    func toggleRemoval() {
        do {
            try store.setRemoval(bookmarkID: row.id, !row.markedForRemoval)
            var r = row
            r.markedForRemoval.toggle()
            onChanged(r)
        } catch {
            onError("Flag failed: \(error.localizedDescription)")
        }
    }

    func toggleVPN() {
        do {
            try store.setVPN(bookmarkID: row.id, !row.requiresVPN)
            var r = row
            r.requiresVPN.toggle()
            onChanged(r)
        } catch {
            onError("Flag failed: \(error.localizedDescription)")
        }
    }

    private func delete() {
        do {
            let snap = try store.delete(bookmarkID: row.id)
            onDeleted(row)
            let store = self.store, restored = onRestored, fail = onError
            onUndoable("Deleted “\(displayTitle)”") {
                do { try store.restore(snap); restored() }
                catch { fail("Undo failed: \(error.localizedDescription)") }
            }
        } catch {
            onError("Delete failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Hover zoom overlay

/// The enlarged page: a pure render positioned over the hovered cell. Pops
/// to hoverScale on appear, crawls to dwellScale after a beat of stillness.
/// It owns no dismissal — the grid's pointer engine decides when it goes.
struct HoverZoom: View {
    let row: BookmarkRow
    let store: any LibraryStore
    let actions: BookmarkActions
    let baseFrame: CGRect
    let hoverScale: CGFloat
    let dwellScale: CGFloat
    let anchor: UnitPoint
    @Binding var zoom: CGFloat
    var onStripHover: (Bool) -> Void = { _ in }

    @State private var dwellTask: Task<Void, Never>?

    var body: some View {
        BookmarkTile(row: row, store: store, showStrip: true, actions: actions, onStripHover: onStripHover)
            .frame(width: baseFrame.width, height: baseFrame.height)
            .scaleEffect(zoom, anchor: anchor)
            .shadow(color: .black.opacity(zoom > 1 ? 0.35 : 0), radius: zoom > 1 ? 18 : 0, y: 4)
            .position(x: baseFrame.midX, y: baseFrame.midY)
            .onAppear {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { zoom = hoverScale }
                dwellTask = Task { @MainActor in
                    // Beat of stillness before the crawl, so sweeping across the
                    // sheet doesn't balloon every tile crossed.
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1.6)) { zoom = dwellScale }
                }
            }
            .onDisappear { dwellTask?.cancel(); onStripHover(false) }
    }

    /// Picks the scale anchor that keeps the fully-grown tile inside the
    /// viewport: per axis, clamp the anchor into the band where both sides
    /// fit, prefer center, fall back to center when it simply can't fit.
    static func edgeAwareAnchor(frame: CGRect, viewport: CGSize, zoom: CGFloat) -> UnitPoint {
        guard zoom > 1 else { return .center }
        func axis(lead: CGFloat, trail: CGFloat, grow: CGFloat) -> CGFloat {
            guard grow > 0 else { return 0.5 }
            let lo = max(0, 1 - trail / grow)
            let hi = min(1, lead / grow)
            guard lo <= hi else { return 0.5 }
            return min(max(0.5, lo), hi)
        }
        return UnitPoint(
            x: axis(lead: frame.minX, trail: viewport.width - frame.maxX, grow: frame.width * (zoom - 1)),
            y: axis(lead: frame.minY, trail: viewport.height - frame.maxY, grow: frame.height * (zoom - 1)))
    }
}

// MARK: - Tile

struct BookmarkTile: View {
    let row: BookmarkRow
    let store: any LibraryStore
    /// Grid cells pass false; the zoomed overlay copy passes true.
    let showStrip: Bool
    let actions: BookmarkActions
    var onStripHover: ((Bool) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            TileThumbnail(row: row)
            caption
            badges
            if showStrip { controlStrip }
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
        // Marked-for-removal reads as "going away" without hiding it.
        .opacity(row.markedForRemoval ? 0.35 : 1)
        .background(GeometryReader { geo in
            // Frame reporter — the grid's hover engine hit-tests against these.
            Color.clear.preference(key: TileFrameKey.self,
                                   value: [row.id: geo.frame(in: .named("bmzContent"))])
        })
        .onTapGesture { actions.open() }
        .contextMenu { actions.menu }
    }

    fileprivate var caption: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.title.isEmpty ? (row.host ?? row.url) : row.title)
                .font(.caption.weight(.medium))
                .strikethrough(row.markedForRemoval)
                .lineLimit(1)
                .foregroundStyle(.white)
            if let host = row.host {
                Text(host)
                    .font(.caption2)
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0)],
                                   startPoint: .bottom, endPoint: .top))
    }

    private var badges: some View {
        HStack(spacing: 4) {
            if row.requiresVPN {
                badge("lock.shield.fill", tint: .orange)
                    .help("VPN-required — the page is never fetched, so this tile stays a card")
            }
            if row.markedForRemoval { badge("trash.fill", tint: .red).help("Marked for removal") }
            if row.dupGroup != nil { badge("doc.on.doc.fill", tint: .blue).help("Has duplicates") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(6)
    }

    private func badge(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .padding(4)
            .background(tint.opacity(0.85), in: Circle())
    }

    /// The right-edge strip on the zoomed copy: the ⋯ opens the full menu
    /// (the same one right-click gives), plus three one-click shortcuts.
    private var controlStrip: some View {
        VStack(spacing: 6) {
            Menu {
                actions.menu
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.system(size: 14))
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("All actions for this bookmark")

            stripButton("pencil", help: "Rename") { actions.onRename(row) }
            stripButton(row.markedForRemoval ? "arrow.uturn.backward" : "xmark.bin",
                        help: row.markedForRemoval ? "Unmark removal" : "Mark for removal") { actions.toggleRemoval() }
            stripButton("square.stack", help: "Collections…") { actions.onCollections(row) }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .onHover { onStripHover?($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .padding(.trailing, 4)
    }

    private func stripButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

// MARK: - Rename sheet

struct RenameSheet: View {
    let row: BookmarkRow
    let store: any LibraryStore
    let onChanged: (BookmarkRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var manager: LibraryManager
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename bookmark").font(.headline)
            Text(row.url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            TextField("Title", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { text = row.title; focused = true }
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { dismiss() }
        guard trimmed != row.title else { return }
        do {
            try store.rename(bookmarkID: row.id, to: trimmed)
            var r = row
            r.title = trimmed
            onChanged(r)
        } catch {
            manager.fail("Rename failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Collections panel (sheet)

/// "Save this link in a new bookmark file" — a collection is the staging
/// area, export writes the actual .html. Kept per-library (in the same DB)
/// so the file travels with the data it came from.
struct CollectionsPanel: View {
    let row: BookmarkRow
    let store: any LibraryStore
    let onNotice: (String) -> Void
    let onError: (String) -> Void
    let onUndoable: (String, @escaping () -> Void) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var names: [String] = []
    @State private var membership: Set<String> = []
    @State private var newName = ""
    @State private var confirmingDelete: String?
    @State private var memberCounts: [String: Int] = [:]
    @State private var lastDeleted: (name: String, members: Set<Int>)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Collections").font(.headline)
            Text("Tick a collection to put “\(row.title.isEmpty ? (row.host ?? row.url) : row.title)” in it. Export writes a bookmark file any browser can import.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if names.isEmpty {
                Text("No collections yet — name one below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(names, id: \.self) { name in
                    if confirmingDelete == name {
                        HStack {
                            Text("Delete “\(name)”? Its \(memberCounts[name] ?? 0) links stay in the library.")
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Cancel") { confirmingDelete = nil }.controlSize(.small)
                            Button("Delete", role: .destructive) { deleteCollection(name) }.controlSize(.small)
                        }
                    } else {
                        HStack {
                            Button { toggle(name) } label: {
                                Label("\(name)  (\(memberCounts[name] ?? 0))",
                                      systemImage: membership.contains(name) ? "checkmark.square.fill" : "square")
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button("Export…") { exportFile(name) }.controlSize(.small)
                            Button { confirmingDelete = name } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                                .help("Delete this collection (the bookmarks themselves stay)")
                        }
                    }
                }
            }

            if let last = lastDeleted {
                HStack {
                    Text("Deleted “\(last.name)”").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Undo") { restore(last.name, last.members) }.controlSize(.small)
                }
            }

            Divider()

            HStack {
                TextField("New collection name", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addToNew)
                Button("Add", action: addToNew)
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task { load() }
    }

    private func load() {
        do {
            names = try store.collections()
            var counts: [String: Int] = [:]
            var mine: Set<String> = []
            for name in names {
                let members = try store.collectionMembers(name: name)
                counts[name] = members.count
                if members.contains(row.id) { mine.insert(name) }
            }
            memberCounts = counts
            membership = mine
        } catch {
            onError("Collections failed: \(error.localizedDescription)")
        }
    }

    private func deleteCollection(_ name: String) {
        confirmingDelete = nil
        do {
            let members = try store.deleteCollection(name: name)
            lastDeleted = (name, members)
            load()
            let store = self.store
            onUndoable("Deleted collection “\(name)” — its \(members.count) bookmarks are untouched") {
                try? store.restoreCollection(name: name, members: members)
            }
        } catch {
            onError("Delete failed: \(error.localizedDescription)")
        }
    }

    private func restore(_ name: String, _ members: Set<Int>) {
        do {
            try store.restoreCollection(name: name, members: members)
            lastDeleted = nil
            load()
            onNotice("Restored collection “\(name)”")
        } catch {
            onError("Restore failed: \(error.localizedDescription)")
        }
    }

    private func toggle(_ name: String) {
        do {
            if membership.contains(name) {
                try store.removeFromCollection(bookmarkID: row.id, name: name)
                membership.remove(name)
            } else {
                try store.addToCollection(bookmarkID: row.id, name: name)
                membership.insert(name)
            }
            load()
        } catch {
            onError("Collection update failed: \(error.localizedDescription)")
        }
    }

    private func addToNew() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            try store.addToCollection(bookmarkID: row.id, name: name)
            newName = ""
            load()
        } catch {
            onError("Collection update failed: \(error.localizedDescription)")
        }
    }

    private func exportFile(_ name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = "\(name).html"
        panel.title = "Export “\(name)” as a bookmark file"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            let count = try store.exportCollection(name: name, to: dest)
            onNotice("Exported \(count) links to \(dest.lastPathComponent)")
        } catch {
            onError("Export failed: \(error.localizedDescription)")
        }
    }
}
