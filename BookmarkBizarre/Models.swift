import Foundation

// ============================================================================
// Models.swift — the shared contract between the data layer and the UI.
//
// This file is the single source of truth for what a "library" looks like.
// The data layer (NetscapeParser / SQLiteStore / Headless) implements the
// LibraryStore protocol and the two free functions declared at the bottom;
// the UI codes against the protocol only. Neither side edits the other's
// files — a mismatch gets fixed HERE first, then on both sides.
// ============================================================================

// MARK: - Library identity

/// One imported bookmark file = one SQLite database on disk. This is the
/// row the sidebar shows; everything heavier is read through LibraryStore.
struct LibraryInfo: Identifiable, Hashable {
    var id: String { fileURL.path }
    let fileURL: URL          // the .sqlite file
    let name: String          // display name — source file stem, not the DB filename
    let sourcePath: String    // where the .html came from, for provenance
    let bookmarkCount: Int
    let importedAt: Date?
}

// MARK: - Row types

/// A folder from the export's <H3> tree. `directCount` is bookmarks sitting
/// immediately inside — recursive totals are the UI's job if it wants them.
struct FolderRow: Identifiable, Hashable {
    let id: Int
    let parentID: Int?        // nil = top level of the file
    let name: String
    let depth: Int            // 1 = "Bookmarks Bar" tier
    let isToolbar: Bool
    let directCount: Int
}

/// A bookmark broken into its components. Mutable fields (`title`,
/// `markedForRemoval`, `requiresVPN`) are the ones the tile menu edits;
/// everything else is import-time fact and stays read-only.
struct BookmarkRow: Identifiable, Hashable {
    let id: Int
    var title: String
    let url: String
    let scheme: String?
    let host: String?
    var folderID: Int?        // nil = document root (var: Move to Folder re-parents in place)
    let position: Int         // original order in the file
    let addDate: Int?         // unix seconds as exported
    let dupGroup: Int?        // shared id when norm_url collides, else nil
    let iconURI: String?      // data: favicon Chrome embeds, verbatim
    var markedForRemoval: Bool
    var requiresVPN: Bool

    /// Identity of the PAGE rather than the string that was saved: the key
    /// thumbnails are cached under, so dup-group members that differ only
    /// cosmetically (utm_ trail, trailing slash, :443) share one capture.
    /// Computed, not stored — DBs imported before wave 2 carry norm_url
    /// values from the older rules, and the cache key must not depend on
    /// which app version did the import.
    var normURL: String { URLNormalizer.normalize(url) }
}

/// Which slice of the file a bookmark query covers. Explorer semantics per
/// J: selecting a folder means its whole subtree, and the tree root means
/// the whole file.
enum FolderScope: Hashable {
    case all            // whole file — the tree root, and search results
    case top            // document-root strays only (no UI uses this today)
    case folder(Int)    // one folder AND everything beneath it, recursively
}

// MARK: - Inventory

/// The evaluation pass over one library — computed live from SQL, never
/// cached, so it is always true to the current flags.
struct Inventory {
    var bookmarkCount = 0
    var folderCount = 0
    var uniqueHosts = 0
    var dupGroups = 0         // distinct norm_urls that collide
    var dupExtras = 0         // rows beyond the first in each group = deletable surplus
    var maxDepth = 0
    var untitled = 0          // empty titles
    var unparsedHosts = 0     // http(s) rows whose URL would not decompose
    var vpnCount = 0          // requires_vpn = 1
    var removalCount = 0      // marked_for_removal = 1
    var oldestAdd: Int?       // unix seconds, nil when the file carries no dates
    var newestAdd: Int?
    var schemes: [(name: String, count: Int)] = []   // descending by count
    var topHosts: [(name: String, count: Int)] = []  // top 15, descending
    var skippedLines = 0      // <DT> lines the parser refused to guess about
}

// MARK: - Store protocol (implemented by SQLiteStore.swift)

/// Handle to one library database. Cheap to open — the UI opens one per
/// selection and lets it die with the view. All methods throw on SQL error;
/// none return silently-wrong data.
protocol LibraryStore: AnyObject {
    var fileURL: URL { get }

    func inventory() throws -> Inventory
    func folders() throws -> [FolderRow]

    /// Filtered page of bookmarks. `search` matches title OR url OR host
    /// (LIKE, case-insensitive); empty string = no filter. `scope` picks the
    /// folder slice — the UI browses section-by-section (J: never load all
    /// 6,000 at once), so `.all` exists for search, not for browsing.
    /// Ordered by original file position.
    func bookmarks(search: String, scope: FolderScope, limit: Int, offset: Int) throws -> [BookmarkRow]
    func bookmarkTotal(search: String, scope: FolderScope) throws -> Int

    // Tile-menu edits — each is one UPDATE, no batching needed at this scale.
    func rename(bookmarkID: Int, to title: String) throws
    func setRemoval(bookmarkID: Int, _ flag: Bool) throws
    func setVPN(bookmarkID: Int, _ flag: Bool) throws

    // Collections: the "save this link into a new bookmark file" flow.
    // A collection is a named set of bookmark ids inside the same library DB;
    // export writes it back out as a NETSCAPE-Bookmark-file-1 .html that any
    // browser can re-import.
    func collections() throws -> [String]
    func addToCollection(bookmarkID: Int, name: String) throws
    func removeFromCollection(bookmarkID: Int, name: String) throws
    func collectionMembers(name: String) throws -> Set<Int>
    @discardableResult
    func exportCollection(name: String, to destination: URL) throws -> Int  // returns links written

    /// Drops a collection. Only the grouping goes — every member bookmark
    /// stays in the library untouched. Returns the member ids so the caller
    /// can offer Undo by handing them straight back to restoreCollection.
    @discardableResult
    func deleteCollection(name: String) throws -> Set<Int>
    /// Re-creates a collection from a deleteCollection result, in one
    /// transaction. Ids that no longer exist are skipped, not fatal.
    func restoreCollection(name: String, members: Set<Int>) throws

    // Wave 3 (J, 2026-12-18: "each bookmark should be its own object and be
    // malleable") — move, delete-with-undo, and whole-library export.

    /// Re-parent one bookmark. nil = the library's top level. Position is
    /// kept, so it sorts among its new siblings by original file order.
    func move(bookmarkID: Int, toFolder: Int?) throws
    /// Hard delete of one bookmark row (and its collection memberships).
    /// Returns everything needed to put it back — the Undo payload.
    /// The dup group it belonged to is recomputed so the badge stays honest.
    @discardableResult
    func delete(bookmarkID: Int) throws -> BookmarkSnapshot
    /// Undo of delete: re-inserts the row under its original id, restores
    /// its collection memberships, recomputes its dup group.
    func restore(_ snapshot: BookmarkSnapshot) throws
    /// The whole library — folder tree and every bookmark NOT marked for
    /// removal — as a NETSCAPE-Bookmark-file-1 .html any browser re-imports.
    /// This is how a curated library gets back into Chrome. Returns links written.
    @discardableResult
    func exportLibrary(to destination: URL) throws -> Int
}

/// Everything about one bookmark row, verbatim, so a delete can be undone
/// exactly. Built by LibraryStore.delete, consumed by LibraryStore.restore.
struct BookmarkSnapshot {
    let id: Int
    let folderID: Int?
    let position: Int
    let title: String
    let url: String
    let scheme: String?
    let host: String?
    let path: String?
    let query: String?
    let fragment: String?
    let normURL: String
    let addDate: Int?
    let lastModified: Int?
    let iconURI: String?
    let tags: String?
    let markedForRemoval: Bool
    let requiresVPN: Bool
    let collections: [String]
}

// MARK: - Data-layer entry points (implemented in SQLiteStore.swift / Headless.swift)
//
//   func openLibrary(at url: URL) throws -> any LibraryStore
//
//   enum Importer {
//       /// Parses `source` (Netscape bookmark HTML), creates a NEW .sqlite in
//       /// `directory` named "<stem>__<sha8>.sqlite", fills it, and returns
//       /// its LibraryInfo. Re-importing the identical file (same sha) throws
//       /// ImportError.alreadyImported(existing:) rather than duplicating.
//       static func importFile(at source: URL, into directory: URL) throws -> LibraryInfo
//       /// Reads LibraryInfo back off an existing .sqlite (sidebar rescan).
//       static func info(for dbURL: URL) throws -> LibraryInfo
//       /// "Remove Library": MOVES the .sqlite into BMZ.removedLibrariesDirectory
//       /// (out of the sidebar scan, nothing deleted) and returns where it went.
//       /// The original bookmark .html is never touched — the app never owned it.
//       static func remove(dbURL: URL, parkingIn: URL = BMZ.removedLibrariesDirectory) throws -> URL
//       /// Undo of remove: moves a parked .sqlite back into the scan directory.
//       /// Throws if an identical import has reappeared there since.
//       static func restore(removedURL: URL, into directory: URL) throws -> LibraryInfo
//   }
//
//   enum Headless {
//       /// `BookmarkBizarre --import <file.html> [--dir <dbdir>]` — runs the
//       /// full import, prints a one-line-per-fact inventory to stdout, exits.
//       /// Called first thing from the App init; returns immediately when the
//       /// process has no --import argument.
//       static func runIfNeeded()
//   }

// MARK: - URL normalization (shared by import dedupe AND the thumbnail cache)

/// One definition of "the same page", used by both layers: the importer's
/// dup groups and the UI's thumbnail cache key. Two rules diverging is how
/// a dup group ends up capturing the same site twice.
///
/// Rules: lowercase scheme + host; drop default ports (80/443/21) but KEEP
/// any other port (example.com:8080 is a different server); drop user:pass;
/// drop trailing slashes on the path; drop the fragment; drop click-tracking
/// query params (utm_*, fbclid, gclid, ...); sort what's left so param order
/// can't split a group. Path and query case are preserved — servers are
/// allowed to treat them as case-sensitive, and many do.
enum URLNormalizer {

    /// Params that identify a CLICK, not a page.
    static let trackingParams: Set<String> =
        ["gclid", "gclsrc", "dclid", "fbclid", "msclkid", "mc_cid", "mc_eid", "igshid", "ref_src"]

    private static let defaultPorts: [String: Int] = ["http": 80, "https": 443, "ftp": 21]

    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed),
              let scheme = c.scheme?.lowercased(),
              let rawHost = c.percentEncodedHost, !rawHost.isEmpty else {
            return fallback(trimmed)
        }
        var host = rawHost.lowercased()
        // URLComponents hands IPv6 literals back without brackets on some
        // OS versions; the brackets are what keep the port parseable.
        if host.contains(":") && !host.hasPrefix("[") { host = "[\(host)]" }

        var port = ""
        if let p = c.port, defaultPorts[scheme] != p { port = ":\(p)" }

        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }   // "/", "/a/" → "", "/a"

        var query = ""
        if let q = c.percentEncodedQuery, !q.isEmpty {
            let kept = q.split(separator: "&").filter { pair in
                let name = pair.split(separator: "=", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
                return !name.isEmpty && !(name.hasPrefix("utm_") || trackingParams.contains(name))
            }.map(String.init).sorted()
            if !kept.isEmpty { query = "?" + kept.joined(separator: "&") }
        }
        return "\(scheme)://\(host)\(port)\(path)\(query)"
    }

    /// Malformed URLs (spaces, stray unicode) that URLComponents refuses.
    /// With a recoverable scheme + host → "scheme://host"; without one
    /// (javascript:, data:, mailto:) the raw string IS the identity —
    /// lowercasing a bookmarklet would corrupt it.
    private static func fallback(_ raw: String) -> String {
        guard let (scheme, host) = schemeAndHost(ofMalformed: raw) else { return raw }
        return "\(scheme)://\(host)"
    }

    /// Regex salvage of scheme + host from a string URLComponents rejected:
    /// host = whatever sits between // and the next / ? #, with user:pass@
    /// and :port peeled off. Shared with URLParts so the two never disagree.
    static func schemeAndHost(ofMalformed raw: String) -> (scheme: String, host: String)? {
        guard let s = raw.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression),
              let h = raw.range(of: #"//[^/?#]+"#, options: .regularExpression) else { return nil }
        var host = String(raw[h].dropFirst(2))
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        guard !host.isEmpty else { return nil }
        return (String(raw[s].dropLast()).lowercased(), host.lowercased())
    }
}

// MARK: - VPN heuristic (import-time, data layer owns it)
//
// requires_vpn is seeded at import when the host pattern says "not reachable
// from the open internet": bare hostnames with no dot, *.local / *.internal /
// *.corp / *.lan suffixes, RFC1918 / loopback IP literals, and *.nyp.org
// (J's corporate estate — metadata only, the app never touches those hosts
// itself). The UI toggle overrides it per bookmark afterwards; a manual edit
// is never re-clobbered by re-inspection because import happens exactly once.

// MARK: - Shared constants

enum BMZ {
    /// Application Support/BookmarkBizarre/Libraries — every imported DB
    /// lives here; first launch finds it empty, which IS the blank slate.
    static var librariesDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("BookmarkBizarre/Libraries", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    /// "Remove Library" parking lot. A subfolder on purpose: the sidebar scan
    /// and the import dedupe both list Libraries/ non-recursively, so a parked
    /// DB is invisible to both, yet one Finder hop from recovery.
    static var removedLibrariesDirectory: URL {
        let dir = librariesDirectory.appendingPathComponent("Removed", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    /// Thumbnail PNG cache, keyed by sha256(URLNormalizer.normalize(url))@800.png — UI layer owns
    /// writes, but the path lives here so a future cleanup pass can find it.
    static var thumbnailDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("BookmarkBizarre/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    /// UserDefaults key holding the path to the VPN client app. When set and
    /// a requires_vpn bookmark is opened, the client is launched first.
    static let vpnClientPathKey = "vpnClientPath"
}
