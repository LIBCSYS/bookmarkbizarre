import Foundation

// ============================================================================
// Headless.swift — `BookmarkBizarre --import <file.html> [--dir <dbdir>]`
// The whole import pipeline is drivable from a terminal, so the pipeline can
// be smoke-tested (and scripted) without anyone clicking through the UI.
// Output is one fact per line, grep-able, stable.
// ============================================================================

enum Headless {

    /// Called first thing from the App init. Returns immediately for a normal
    /// GUI launch; with --import or --import-browser it runs the pipeline and
    /// never returns.
    static func runIfNeeded() {
        let args = CommandLine.arguments
        if let lp = args.firstIndex(of: "--list-profiles") {
            // Diagnostic: what the Open sheet would list, written to a file so
            // it can be run under the GUI app's own identity via `open --args`
            // (a terminal launch inherits the terminal's permissions and lies).
            var out = "home=\(FileManager.default.homeDirectoryForCurrentUser.path)\n"
            for k in BrowserKind.allCases { out += "installed \(k.rawValue)=\(k.isInstalled)\n" }
            for p in BrowserImporter.detectProfiles() {
                let n = p.readable ? BrowserImporter.quickCount(p).map(String.init) ?? "nil" : "-"
                out += "profile \(p.kind.rawValue) '\(p.profileName)' readable=\(p.readable) size=\(BrowserImporter.fileSize(p.bookmarkFileURL)) count=\(n) path=\(p.bookmarkFileURL.path)\n"
            }
            let appSupport = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            for rel in ["Google/Chrome", "BraveSoftware/Brave-Browser", "Firefox/Profiles", "Google/Chrome Canary"] {
                do { let items = try FileManager.default.contentsOfDirectory(atPath: appSupport.appendingPathComponent(rel).path)
                     out += "dir \(rel): \(items.count) entries\n" }
                catch { out += "dir \(rel): ERROR \(error.localizedDescription)\n" }
            }
            if let o = args.firstIndex(of: "--out"), args.count > o + 1 {
                try? out.write(toFile: args[o + 1], atomically: true, encoding: .utf8)
            } else { print(out) }
            exit(0)
        }
        let fileFlag = args.firstIndex(of: "--import")
        let browserFlag = args.firstIndex(of: "--import-browser")
        guard let flag = fileFlag ?? browserFlag else { return }
        guard args.count > flag + 1 else { die("--import/--import-browser needs a file path") }

        let source = URL(fileURLWithPath: (args[flag + 1] as NSString).expandingTildeInPath)

        var directory = BMZ.librariesDirectory
        if let d = args.firstIndex(of: "--dir"), args.count > d + 1 {
            directory = URL(fileURLWithPath: (args[d + 1] as NSString).expandingTildeInPath,
                            isDirectory: true)
            // --dir is a test convenience; creating it beats erroring on a
            // path the caller clearly wants
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        do {
            let info: LibraryInfo
            do {
                info = fileFlag != nil
                    ? try Importer.importFile(at: source, into: directory)
                    : try importBrowserFile(at: source, into: directory)
            } catch let err as ImportError {
                die(String(describing: err))
            } catch let err as BrowserImportError {
                die(String(describing: err))
            }
            let store = try openLibrary(at: info.fileURL)
            let inv = try store.inventory()

            print("imported: \(info.fileURL.path)")
            print("bookmarks=\(inv.bookmarkCount) folders=\(inv.folderCount) " +
                  "hosts=\(inv.uniqueHosts) dupGroups=\(inv.dupGroups) dupExtras=\(inv.dupExtras) " +
                  "maxDepth=\(inv.maxDepth) vpn=\(inv.vpnCount) skipped=\(inv.skippedLines)")
            for s in inv.schemes { print("scheme \(s.name) \(s.count)") }
            for h in inv.topHosts { print("tophost \(h.name) \(h.count)") }
            exit(0)
        } catch {
            die("\(error)")
        }
    }

    /// --import-browser sniffs the format from the bytes, because the names
    /// lie: Chrome's file has no extension, Firefox's is .sqlite, and a
    /// Safari plist can be binary or XML under the same name.
    private static func importBrowserFile(at source: URL, into directory: URL) throws -> LibraryInfo {
        var head = Data()
        if let fh = FileHandle(forReadingAtPath: source.path) {
            head = (try? fh.read(upToCount: 16)) ?? Data()
            try? fh.close()
        }
        let kind: BrowserKind
        if head.starts(with: Array("SQLite format 3".utf8)) {
            kind = .firefox
        } else if head.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0a || $0 == 0x0d }).first
                    == UInt8(ascii: "{") {
            kind = .chrome
        } else {
            kind = .safari   // bplist00 and <?xml both land here; the parser validates
        }
        // --kind brave --profile "Profile 2" name the library the way the
        // Open sheet would; without them the sniffed kind and the file's
        // folder name stand in.
        let args = CommandLine.arguments
        var finalKind = kind
        if let k = args.firstIndex(of: "--kind"), args.count > k + 1, let named = BrowserKind(rawValue: args[k + 1]) {
            finalKind = named
        }
        var profileName = source.deletingLastPathComponent().lastPathComponent
        if let pn = args.firstIndex(of: "--profile"), args.count > pn + 1 { profileName = args[pn + 1] }
        let profile = BrowserProfile(kind: finalKind, profileName: profileName,
                                     bookmarkFileURL: source, readable: true)
        return try BrowserImporter.importProfile(profile, into: directory)
    }

    private static func die(_ message: String) -> Never {
        FileHandle.standardError.write("error: \(message)\n".data(using: .utf8)!)
        exit(1)
    }
}
