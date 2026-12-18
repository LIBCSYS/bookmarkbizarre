import SwiftUI
import AppKit

// ============================================================================
// OpenSheet — what "Open…" shows (J, 2026-12-18: "when I click to import a
// bookmark it should say Open, and then show me every browser installed, and
// the bookmarks I have, and the ability to search the filesystem for it").
//
// Three sections, all read-only until a row's button is pressed:
//   1. Browsers on this Mac — every installed browser; each profile that has
//      a bookmark file shows its live count and date. Installed browsers with
//      no bookmarks yet are listed too, dimmed, so the list is the whole truth.
//   2. Bookmark files on this Mac — libraries you removed (one click back),
//      then every exported bookmark file Spotlight can find in your home.
//   3. Browse… — the ordinary open panel, for anything the search missed.
// ============================================================================

struct OpenSheet: View {
    @EnvironmentObject private var manager: LibraryManager
    @Environment(\.dismiss) private var dismiss
    @Binding var showImporter: Bool

    @State private var profiles: [BrowserProfile] = []
    @State private var counts: [String: Int?] = [:]       // profile id → live count (nil = unreadable)
    @State private var quiet: [BrowserKind] = []           // installed, no bookmark file found
    @State private var absent: [BrowserKind] = []          // supported, not installed
    @State private var found: [FoundFile] = []
    @State private var searching = false
    @State private var query: NSMetadataQuery?
    @State private var observer: NSObjectProtocol?

    struct FoundFile: Identifiable, Hashable {
        let url: URL
        let size: Int
        let modified: Date?
        var id: String { url.path }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    browsersSection
                    filesSection
                }
                .padding(20)
            }
            Divider()
            footer
        }
        .frame(width: 680, height: 600)
        .onAppear(perform: load)
        .onDisappear(perform: stopSearch)
    }

    // MARK: - Header / footer

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Open").font(.title2.weight(.semibold))
                Text("Every browser on this Mac, the bookmark files you already have, or browse for one.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private var footer: some View {
        HStack {
            Button {
                load()
            } label: {
                Label(searching ? "Searching…" : "Search This Mac Again", systemImage: "magnifyingglass")
            }
            .disabled(searching)
            Spacer()
            Button("Browse…") {
                // The file panel belongs to the window, not this sheet: close
                // first, then open it, or the two fight over presentation.
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showImporter = true }
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    // MARK: - Browsers

    private var browsersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Browsers on this Mac", systemImage: "globe")
            if profiles.isEmpty && quiet.isEmpty {
                Text("No browsers found.").foregroundStyle(.secondary)
            }
            if profiles.contains(where: { $0.blocked || !$0.readable }) {
                // The fix, where the problem shows. A grey row with no way
                // forward is what J hit on 2026-12-18.
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield").foregroundStyle(.orange)
                    Text("macOS is blocking this app from some browsers' bookmarks. Grant Full Disk Access to BookmarkBizarre, then press Search This Mac Again.")
                        .font(.callout)
                    Spacer()
                    Button("Open Settings…") { NSWorkspace.shared.open(BrowserImporter.fullDiskAccessSettingsURL) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
            ForEach(profiles) { p in
                row(symbol: p.kind.symbolName,
                    title: p.displayLabel,
                    detail: detail(for: p),
                    dim: !p.readable,
                    button: (p.blocked || !p.readable) ? "Grant Access…" : "Open") {
                    if p.blocked || !p.readable {
                        NSWorkspace.shared.open(BrowserImporter.fullDiskAccessSettingsURL)
                    } else {
                        manager.importBrowser(p)
                        dismiss()
                    }
                }
            }
            ForEach(quiet, id: \.self) { k in
                row(symbol: k.symbolName,
                    title: k.displayName,
                    detail: "Installed — no bookmarks saved yet",
                    dim: true, button: nil, action: {})
            }
            if !absent.isEmpty {
                // J (2026-12-18): "let the user know what is available to
                // download and install" — the rest of the supported list.
                Text("Also supported, not installed")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.top, 6)
                ForEach(absent, id: \.self) { k in
                    row(symbol: k.symbolName,
                        title: k.displayName,
                        detail: k.downloadURL?.host.map { "Download from \($0)" } ?? "",
                        dim: true, button: "Get…") {
                        if let u = k.downloadURL { NSWorkspace.shared.open(u) }
                    }
                }
            }
        }
    }

    private func detail(for p: BrowserProfile) -> String {
        if p.blocked || !p.readable {
            return "macOS is blocking access — grant Full Disk Access, then come back here"
        }
        let when = (try? p.bookmarkFileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .map { " · updated " + Self.date($0) } ?? ""
        switch counts[p.id] {
        case .none:            return "Counting…" + when
        case .some(.none):     return "Could not read" + when
        case .some(.some(let n)): return "\(n.formatted()) bookmarks" + when
        }
    }

    // MARK: - Files

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Bookmark files on this Mac", systemImage: "doc.text")
            ForEach(manager.removed, id: \.self) { url in
                row(symbol: "arrow.uturn.backward.circle",
                    title: Self.displayName(url),
                    detail: "Removed library — comes back with everything you changed",
                    dim: false, button: "Restore") {
                    manager.restoreLibrary(url)
                    dismiss()
                }
            }
            if found.isEmpty {
                Text(searching ? "Searching your home folder with Spotlight…"
                               : "No exported bookmark files found. Use Browse… if you know where one is.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
            // Privacy, stated where the search happens (J asked, 2026-12-18):
            // the same index Finder uses, only your home folder, only when you
            // open this sheet, and nothing is read in until you press Open.
            Text("Found with Spotlight in your home folder, only when this sheet is open. Nothing is read until you press Open, and nothing leaves this Mac.")
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.top, 2)
            ForEach(found) { f in
                row(symbol: "doc.text",
                    title: f.url.lastPathComponent,
                    detail: Self.pretty(f.url.deletingLastPathComponent().path)
                        + " · " + ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)
                        + (f.modified.map { " · " + Self.date($0) } ?? ""),
                    dim: false, button: "Open") {
                    manager.importFile(f.url)
                    dismiss()
                }
            }
        }
    }

    // MARK: - Pieces

    private func sectionTitle(_ t: String, systemImage: String) -> some View {
        Label(t, systemImage: systemImage)
            .font(.headline)
            .foregroundStyle(.secondary)
    }

    private func row(symbol: String, title: String, detail: String, dim: Bool,
                     button: String?, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .frame(width: 26)
                .foregroundStyle(dim ? .tertiary : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(dim ? .secondary : .primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let button {
                Button(button, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if button != nil { action() } }
    }

    // MARK: - Loading

    private func load() {
        profiles = BrowserImporter.detectProfiles()
        let haveData = Set(profiles.map(\.kind))
        quiet = BrowserKind.allCases.filter { $0.isInstalled && !haveData.contains($0) }
        absent = BrowserKind.allCases.filter { !$0.isInstalled && !haveData.contains($0) && $0.downloadURL != nil }
        // Live counts off the main thread; each lands as it finishes.
        for p in profiles where p.readable {
            Task.detached(priority: .userInitiated) {
                let n = BrowserImporter.quickCount(p)
                await MainActor.run { counts[p.id] = n }
            }
        }
        startSearch()
    }

    /// Spotlight for exported bookmark files anywhere under the home folder:
    /// HTML whose indexed text carries the Netscape marker, or named like an
    /// export. Content search is why files in odd corners still turn up.
    private func startSearch() {
        stopSearch()
        let q = NSMetadataQuery()
        let marker = NSPredicate(format: "kMDItemTextContent == %@", "NETSCAPE-Bookmark-file-1")
        let html = NSPredicate(format: "kMDItemFSName LIKE[c] %@ OR kMDItemFSName LIKE[c] %@", "*.html", "*.htm")
        let named = NSPredicate(format: "kMDItemFSName LIKE[c] %@", "*bookmark*.htm*")
        q.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSCompoundPredicate(andPredicateWithSubpredicates: [marker, html]), named])
        q.searchScopes = [NSMetadataQueryUserHomeScope]
        q.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)]
        observer = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering, object: q, queue: .main) { _ in
            q.disableUpdates()
            var out: [FoundFile] = []
            for i in 0..<q.resultCount {
                guard let item = q.result(at: i) as? NSMetadataItem,
                      let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
                // Our own libraries folder and app bundles are not "files you have".
                if path.contains("/BookmarkBizarre/Libraries/") || path.contains(".app/") { continue }
                let url = URL(fileURLWithPath: path)
                let size = (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.intValue ?? 0
                let mod = item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date
                out.append(FoundFile(url: url, size: size, modified: mod))
            }
            found = out
            searching = false
            q.stop()
        }
        query = q
        searching = true
        q.start()
    }

    private func stopSearch() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        query?.stop(); query = nil
        searching = false
    }

    // MARK: - Formatting

    /// "bookmarks_9_18_26__5fdb9af8.removed-17…" → "bookmarks_9_18_26"
    static func displayName(_ url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.components(separatedBy: "__").first ?? stem
    }

    static func pretty(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    static func date(_ d: Date) -> String {
        d.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
