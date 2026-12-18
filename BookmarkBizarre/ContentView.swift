import SwiftUI
import UniformTypeIdentifiers

// ============================================================================
// ContentView — the window: sidebar of imported libraries on the left, the
// selected library (grid or inventory) on the right, one banner lane on top.
// ============================================================================

enum DetailMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case inventory = "Inventory"
    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject private var manager: LibraryManager
    @State private var mode: DetailMode = .grid
    @State private var search = ""
    @State private var showImporter = false
    @State private var showOpen = false
    // Explorer state: the folder cascade lives in the SIDEBAR (J: "have the
    // folders expand on the left side... Bookmarks Bar first"), so its state
    // lives here at window level, not inside the detail pane.
    @State private var folderID: Int?
    @State private var folderRows: [FolderRow] = []
    @State private var folderTree: [FolderNode] = []
    /// Library awaiting the "Remove Library" confirmation.
    @State private var pendingRemoval: LibraryInfo?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 270)
        } detail: {
            detail
        }
        .overlay(alignment: .top) { bannerLane }
        .task(id: manager.selectedID) { loadFolders() }
        .sheet(isPresented: $showOpen) {
            OpenSheet(showImporter: $showImporter).environmentObject(manager)
        }
        .fileImporter(
            isPresented: $showImporter,
            // Exports are .html, but Firefox occasionally hands out .txt —
            // accepting plain text costs nothing, the parser decides anyway.
            allowedContentTypes: [.html, .plainText]
        ) { result in
            if case .success(let url) = result { manager.importFile(url) }
        }
    }

    // MARK: - Sidebar

    /// Fresh cascade whenever the selected library changes. Read through a
    /// short-lived store handle — the detail pane owns its own.
    private func loadFolders() {
        folderID = nil
        folderRows = []
        folderTree = []
        guard let lib = manager.selected else { return }
        do {
            let db = try openLibrary(at: lib.fileURL)
            folderRows = try db.folders()
            folderTree = FolderNode.build(from: folderRows)
        } catch {
            manager.fail("Could not read folders: \(error.localizedDescription)")
        }
    }

    private var sidebar: some View {
        List(selection: $manager.selectedID) {
            Section("Libraries") {
                ForEach(manager.libraries) { lib in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lib.name)
                            .font(.body)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text("\(lib.bookmarkCount) bookmarks")
                            if let date = lib.importedAt {
                                Text("·")
                                Text(date, format: .dateTime.month(.abbreviated).day().year())
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .tag(lib.id)
                    .contextMenu {
                        Button("Export Library as Bookmarks File…", systemImage: "square.and.arrow.up") {
                            exportLibrary(lib)
                        }
                        Divider()
                        Button("Remove Library…", systemImage: "minus.circle") {
                            pendingRemoval = lib
                        }
                        Button("Show in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([lib.fileURL])
                        }
                    }
                }
            }

            // The explorer cascade: Bookmarks Bar first (file order), each
            // folder expanding in place. Selecting one shows its whole
            // subtree's pages in the portal; the root row shows everything.
            if !folderTree.isEmpty {
                Section("Folders") {
                    sideFolderRow(id: nil, name: "All Bookmarks",
                                  symbol: "house", count: nil)
                    OutlineGroup(folderTree, children: \.children) { node in
                        sideFolderRow(id: node.row.id,
                                      name: node.row.name.isEmpty ? "(untitled)" : node.row.name,
                                      symbol: node.row.isToolbar ? "menubar.rectangle" : "folder",
                                      count: node.row.directCount)
                    }
                }
            }
        }
        // Delete key on the selected library = the same confirmed removal
        .onDeleteCommand {
            if let lib = manager.selected { pendingRemoval = lib }
        }
        .confirmationDialog(
            "Remove “\(pendingRemoval?.name ?? "")” from BookmarkBizarre?",
            isPresented: Binding(get: { pendingRemoval != nil },
                                 set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { lib in
            Button("Remove Library", role: .destructive) { manager.removeLibrary(lib) }
            Button("Cancel", role: .cancel) {}
        } message: { lib in
            Text("It leaves the sidebar only. Nothing is deleted: the library database moves to Libraries/Removed (restore it from Open…), and your original bookmark file\(lib.sourcePath.isEmpty ? "" : " at \(lib.sourcePath)") is not touched.")
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button {
                    showOpen = true
                } label: {
                    Label("Open…", systemImage: "folder")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut("o", modifiers: .command)
                .help("Browsers on this Mac, bookmark files you have, or browse for one (⌘O)")
                Spacer()
                if folderID != nil {
                    // Sidebar-side clear for the folder filter, mirrored by
                    // the chip in the grid header.
                    Button {
                        folderID = nil
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Clear folder filter — show all bookmarks")
                }
                VPNSettingsButton()
            }
            .padding(10)
            .background(.bar)
        }
    }

    /// One row of the cascade. Plain buttons, not List selection — the List's
    /// selection already belongs to the library rows, and mixing two selection
    /// types in one List is how sidebars start fighting themselves.
    private func sideFolderRow(id: Int?, name: String, symbol: String, count: Int?) -> some View {
        Button {
            folderID = id
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(folderID == id ? Color.accentColor : Color.secondary)
                Text(name)
                    .lineLimit(1)
                Spacer()
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fontWeight(folderID == id ? .semibold : .regular)
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if manager.libraries.isEmpty {
            blankSlate
        } else if let lib = manager.selected {
            LibraryDetailView(library: lib, mode: $mode, search: $search,
                              folderID: $folderID, folderRows: folderRows)
                // Fresh state (store, pages, scroll) per library — .id() is
                // what prevents library A's grid bleeding into library B.
                .id(lib.id)
        } else {
            VStack(spacing: 12) {
                Image("Logo").resizable().scaledToFit().frame(width: 220)
                Text("Select a library").foregroundStyle(.secondary)
            }
        }
    }

    /// The curated library back out as one bookmark file: every folder and
    /// every bookmark not marked for removal. This is how edits made here
    /// reach the browser — import the file there.
    private func exportLibrary(_ lib: LibraryInfo) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = "\(lib.name)-curated.html"
        panel.title = "Export “\(lib.name)” as a bookmark file"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            let store = try openLibrary(at: lib.fileURL)
            let n = try store.exportLibrary(to: dest)
            manager.notice("Exported \(n) bookmarks to \(dest.lastPathComponent) — import that file in your browser")
        } catch {
            manager.fail("Export failed: \(error.localizedDescription)")
        }
    }

    /// First-launch view. The app owns no data until J hands it a file.
    private var blankSlate: some View {
        VStack(spacing: 14) {
            Image("Logo").resizable().scaledToFit().frame(width: 300)
            Text("Open a browser's bookmarks or a bookmark file to browse it as a wall of pages.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button {
                showOpen = true
            } label: {
                Label("Open…", systemImage: "folder")
                    .padding(.horizontal, 8)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Banner

    @ViewBuilder
    private var bannerLane: some View {
        if let b = manager.banner {
            HStack(spacing: 8) {
                Image(systemName: b.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(b.isError ? Color.orange : Color.accentColor)
                Text(b.text)
                    .lineLimit(2)
                Spacer(minLength: 12)
                if let undo = b.undo {
                    Button("Undo") {
                        manager.banner = nil
                        undo()
                    }
                }
                Button {
                    manager.banner = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: b) {
                // Notices clear themselves; errors stay until dismissed —
                // an error that vanishes on its own was never read.
                guard !b.isError else { return }
                // Undo offers linger: a 4-second window to change your mind
                // about a removal is a trap, not an affordance.
                try? await Task.sleep(for: .seconds(b.undo == nil ? 4 : 12))
                if manager.banner == b { manager.banner = nil }
            }
        }
    }
}

// MARK: - Library detail (store lifecycle + mode switch)

struct LibraryDetailView: View {
    let library: LibraryInfo
    @Binding var mode: DetailMode
    @Binding var search: String
    // Navigation belongs to the sidebar cascade now; the detail pane just
    // renders whatever slice it names.
    @Binding var folderID: Int?
    let folderRows: [FolderRow]
    @EnvironmentObject private var manager: LibraryManager
    @ObservedObject private var scan = ScanState.shared
    @State private var store: (any LibraryStore)?

    /// Everything in the current scope: the selected folder and its
    /// subfolders, or the whole library when none is selected.
    private func startScan() {
        guard let store else { return }
        let scope: FolderScope = folderID.map { .folder($0) } ?? .all
        let label = folderID.flatMap { id in folderRows.first { $0.id == id }?.name } ?? "whole library"
        let rows = (try? store.bookmarks(search: "", scope: scope, limit: 1_000_000, offset: 0)) ?? []
        ThumbnailProvider.shared.scan(rows: rows, label: label)
        if rows.isEmpty { manager.notice("Nothing to scan here") }
        else if !ScanState.shared.running { manager.notice("Every page here already has a picture") }
    }

    var body: some View {
        Group {
            if let store {
                switch mode {
                case .grid:
                    GridView(store: store, search: search,
                             folderID: $folderID, folderRows: folderRows)
                case .inventory:
                    // The inventory's folder tree drives the grid filter too:
                    // click a folder there and land on its pages.
                    InventoryView(store: store) { id in
                        folderID = id
                        search = ""
                        mode = .grid
                    }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search whole file")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $mode) {
                    ForEach(DetailMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
            }
            // Scan = capture every page in the current folder (or the whole
            // library) ahead of scrolling; Stop Scan drains it. Explicit
            // HStack labels: a toolbar Button with a Label collapses to its
            // icon on macOS, and J asked for the words (2026-12-18).
            ToolbarItem(placement: .primaryAction) {
                if scan.running {
                    Button {
                        ThumbnailProvider.shared.stopScan()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                            Text("Stop Scan")
                        }
                    }
                    .help("Stop capturing pages (\(scan.done) of \(scan.total) done)")
                } else {
                    Button {
                        startScan()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "camera.viewfinder")
                            Text("Scan")
                        }
                    }
                    .disabled(store == nil)
                    .help("Capture a picture of every page in this folder, or the whole library")
                }
            }
        }
        .navigationTitle(library.name)
        .onChange(of: library.id) { _, _ in ThumbnailProvider.shared.stopScan() }
        .task(id: library.id) {
            do {
                store = try openLibrary(at: library.fileURL)
            } catch {
                manager.fail("Could not open \(library.name): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - VPN client setting

/// The whole "Settings" surface for now: where the VPN client lives. Stored
/// in UserDefaults under BMZ.vpnClientPathKey; GridView reads it at click
/// time, so changes apply immediately with no relaunch.
struct VPNSettingsButton: View {
    @AppStorage(BMZ.vpnClientPathKey) private var vpnClientPath = ""
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover = true
        } label: {
            Image(systemName: "gearshape")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("VPN client for gated bookmarks")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("VPN client application")
                    .font(.headline)
                Text("Launched before opening any bookmark flagged “requires VPN”. Leave empty to open links directly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 300, alignment: .leading)
                HStack {
                    TextField("/Applications/YourVPN.app", text: $vpnClientPath)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                    Button("Choose…") { choose() }
                }
            }
            .padding(14)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url {
            vpnClientPath = url.path
        }
    }
}
