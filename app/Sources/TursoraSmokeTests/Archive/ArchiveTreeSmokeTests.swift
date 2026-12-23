import Foundation
@testable import TursoraKit

/// The browsable shape built from a table of contents alone. Pure: every rule
/// is a measured property of what bsdtar will do on extraction, and a tree that
/// disagrees with the extractor produces rows that can never be opened.
enum ArchiveTreeSmokeTests: SmokeSuite {
    static let name = "Archive tree"
    static let checkPrefix = "archive tree: "

    @MainActor static func run() async throws {
        structure()
        memberNames()
        unextractableEntries()
        packages()
        reachability()
        plans()
        foldedNames()
        links()
    }

    private static func entry(_ name: String, _ size: Int64 = 0, _ kind: ArchiveEntrySummary.Kind = .file) -> ArchiveEntrySummary {
        ArchiveEntrySummary(name: name, uncompressedSize: size, kind: kind)
    }

    private static func structure() {
        // A Python-written ZIP stores no directory records at all (measured),
        // so the hierarchy has to be synthesized or nothing is navigable.
        let bare = ArchiveTree(entries: [entry("a/b/c/deep.txt", 4), entry("a/other.txt", 5), entry("top.txt", 3)])
        check("intermediate directories absent from the archive are synthesized",
              bare.node(at: "a")?.isDirectory == true && bare.node(at: "a/b")?.isDirectory == true
              && bare.node(at: "a/b/c")?.isDirectory == true)
        check("the root lists the archive's top level",
              Set((bare.children(of: "") ?? []).map(\.name)) == ["a", "top.txt"],
              "\((bare.children(of: "") ?? []).map(\.name))")
        check("a file has no children, a directory does",
              bare.children(of: "top.txt") == nil && bare.children(of: "a")?.count == 2)
        check("a directory reports its direct child count for an unstaged listing",
              bare.children(of: "a")?.count == 2 && bare.children(of: "a/b")?.count == 1)

        // An explicit directory record and an implied one must not both appear.
        let explicitDir = ArchiveTree(entries: [entry("a/", 0, .directory), entry("a/inside.txt", 2)])
        check("an explicit directory record does not duplicate the implied one",
              explicitDir.children(of: "")?.count == 1 && explicitDir.node(at: "a")?.isDirectory == true)

        // Two entries of one name are legal; extraction yields the later one.
        let duplicates = ArchiveTree(entries: [entry("dup.txt", 5), entry("dup.txt", 6)])
        check("a duplicated name collapses to the entry extraction would win with",
              duplicates.children(of: "")?.count == 1 && duplicates.node(at: "dup.txt")?.uncompressedSize == 6)

        // A file entry and a directory implied by another entry's path.
        let clash = ArchiveTree(entries: [entry("clash", 11), entry("clash/inside.txt", 6)])
        check("a real file beats a directory implied by another entry",
              clash.node(at: "clash")?.kind == .file, "\(String(describing: clash.node(at: "clash")?.kind))")

        check("the skeleton lists parents before children",
              bare.directoryPaths == ["a", "a/b", "a/b/c"], "\(bare.directoryPaths)")

        check("an empty archive yields an empty tree", ArchiveTree(entries: []).count == 0)
    }

    /// bsdtar's own path rewrites and pattern matching, reproduced so a row
    /// resolves where the extraction will really write.
    private static func memberNames() {
        let rewritten = ArchiveTree(entries: [entry("/etc/evil.txt", 3), entry("C:/win.txt", 5), entry("./dotslash.txt", 3)])
        check("a leading slash is stripped, as the tool strips it",
              rewritten.node(at: "etc/evil.txt") != nil && rewritten.node(at: "/etc/evil.txt") != nil,
              "\(rewritten.node(at: "etc/evil.txt")?.path ?? "missing")")
        check("the member keeps the archive's own spelling while the path is the rewritten one",
              rewritten.node(at: "etc/evil.txt")?.member == "/etc/evil.txt")
        check("a drive-letter prefix is stripped, as the tool strips it",
              rewritten.node(at: "win.txt") != nil, "\((rewritten.children(of: "") ?? []).map(\.path))")
        check("a leading ./ is dropped", rewritten.node(at: "dotslash.txt") != nil)

        check("only an ASCII letter before a colon is a drive prefix, as the tool has it",
              ArchiveMemberName("上:下册.txt")?.components == ["上:下册.txt"]
              && ArchiveMemberName("é:B.txt")?.components == ["é:B.txt"]
              && ArchiveMemberName("C:/win.txt")?.components == ["win.txt"] && ArchiveMemberName("a:b.txt")?.components == ["b.txt"],
              "\(String(describing: ArchiveMemberName("上:下册.txt")?.components))")

        // Escaping is mandatory: unescaped star*.txt takes three files.
        check("glob metacharacters in a member are escaped",
              ArchiveMemberName.escape("star*.txt") == "star\\*.txt"
              && ArchiveMemberName.escape("brack[1].txt") == "brack\\[1\\].txt"
              && ArchiveMemberName.escape("q?.txt") == "q\\?.txt",
              ArchiveMemberName.escape("brack[1].txt"))
        check("characters a glob does not use are left alone",
              ArchiveMemberName.escape("a~{b}.txt") == "a~{b}.txt")

        check("the anchors of a pattern are escaped",
              ArchiveMemberName.escape("^a") == "\\^a" && ArchiveMemberName.escape("US$") == "US\\$",
              "\(ArchiveMemberName.escape("^a")) \(ArchiveMemberName.escape("US$"))")
    }

    /// Entries bsdtar will refuse are marked so they are never asked for: a
    /// request would only produce an error for the whole batch.
    private static func unextractableEntries() {
        let hostile = ArchiveTree(entries: [entry("up/../escape.txt", 3), entry("tab" + "\\" + "there.txt", 3), entry("safe.txt", 3)])
        let inert = hostile.descendants(of: "").filter { !$0.isExtractable }.map(\.path).sorted()
        check("a .. entry is listed and marked unextractable",
              hostile.node(at: "up/escape.txt")?.isExtractable == false
              || inert.contains { $0.hasSuffix("escape.txt") },
              "\(inert)")
        check("a name the listing had to escape is unextractable",
              inert.contains { $0.contains("here.txt") }, "\(inert)")
        check("an ordinary sibling of a hostile entry is unaffected",
              hostile.node(at: "safe.txt")?.isExtractable == true)

        // D94: the central directory's encryption flag makes a member inert,
        // so it is never put in a batch that would leave zeros behind.
        let encrypted = ArchiveTree(entries: [entry("d/a.txt", 9), entry("d/b.txt", 6), entry("d/c.txt", 11)],
                                    records: ["d/b.txt": ZIPCentralDirectory.Record(modificationDate: nil, isEncrypted: true)])
        check("an encrypted member is inert, for that reason",
              encrypted.node(at: "d/b.txt")?.inertReason == .encrypted
              && encrypted.node(at: "d/a.txt")?.inertReason == nil)
        let encryptedPlan = encrypted.prefetchPlan(for: "d")
        check("an encrypted member is left out of its folder's batch, and excluded from its run",
              Set(encryptedPlan.publishes) == ["d/a.txt", "d/c.txt"]
              && encryptedPlan.selection?.excludes.contains("d/b.txt") == true,
              "\(encryptedPlan.publishes) \(String(describing: encryptedPlan.selection))")

        // Rows: what cannot be extracted is not listed.
        check("listed children leave out what cannot be extracted",
              Set((hostile.listedChildren(of: "") ?? []).map(\.name)) == ["up", "safe.txt"]
              && hostile.listedChildren(of: "up")?.isEmpty == true
              && encrypted.listedChildren(of: "d")?.map(\.name).sorted() == ["a.txt", "c.txt"],
              "\((hostile.listedChildren(of: "") ?? []).map(\.name))")
    }

    private static func packages() {
        // UTType(filenameExtension:) alone calls .app an application-FILE,
        // which is not a package; conforming the lookup to .directory is what
        // matches the real isPackageKey.
        check("a bundle extension is recognised as a package",
              ArchiveTree.isPackage("My.app") && ArchiveTree.isPackage("doc.rtfd") && ArchiveTree.isPackage("p.pages"))
        check("a framework and a plain folder are not packages",
              !ArchiveTree.isPackage("f.framework") && !ArchiveTree.isPackage("plaindir"))

        // A package has to be pulled whole or the app it represents is broken.
        let bundle = ArchiveTree(entries: [entry("Demo.app/Contents/Info.plist", 5),
                                           entry("Demo.app/Contents/MacOS/Demo", 3),
                                           entry("note.txt", 4)])
        check("a bundle is one package node, not a directory to walk into",
              bundle.node(at: "Demo.app")?.isPackage == true)
        let plan = bundle.subtreePlan(for: "")
        check("the root's plan selects its files and takes its packages whole",
              plan.selected.map(\.path) == ["note.txt"] && plan.packages.map(\.path) == ["Demo.app"],
              "selected=\(plan.selected.map(\.path)) packages=\(plan.packages.map(\.path))")
        check("a package is not in the directory skeleton — it arrives whole",
              !bundle.directoryPaths.contains("Demo.app"), "\(bundle.directoryPaths)")

        // A package's descendants are never created on their own: not in the
        // skeleton, and not as a mount-time link, or the package would exist as
        // an empty shell before it was ever extracted.
        let shell = ArchiveTree(entries: [entry("Demo.app/Contents/Info.plist", 5),
                                          entry("Demo.app/Contents/Frameworks/K.framework/Versions/A/K", 3),
                                          entry("Demo.app/Contents/Frameworks/K.framework/K", 0, .symbolicLink),
                                          entry("plain/x.txt", 1)])
        check("nothing inside a package is in the directory skeleton",
              !shell.directoryPaths.contains { $0.hasPrefix("Demo.app") }, "\(shell.directoryPaths)")
        check("a link inside a package is not a mount-time link",
              shell.symbolicLinkMembers.isEmpty, "\(shell.symbolicLinkMembers)")
        check("a package's descendants know they are inside it",
              shell.node(at: "Demo.app/Contents")?.insidePackage == true
              && shell.node(at: "plain")?.insidePackage == false)
        let packageWithSecret = ArchiveTree(entries: [entry("Demo.app/Contents/Info.plist", 5),
                                                      entry("Demo.app/Contents/bin", 4)],
                                            records: ["Demo.app/Contents/bin": ZIPCentralDirectory.Record(isEncrypted: true)])
        check("a package names its encrypted members so they can be excluded",
              packageWithSecret.inertMembers(inside: "Demo.app") == ["Demo.app/Contents/bin"])

        let strays = ArchiveTree(entries: [entry("Demo.app/Contents/Info.plist", 1), entry("demo.app/Contents/extra", 1)],
                                 caseInsensitive: true)
        check("a member spelled differently from its package is named with the package",
              strays.packageMembers("Demo.app") == ["Demo.app", "demo.app/Contents/extra"],
              "\(strays.packageMembers("Demo.app"))")
        check("every spelling inside a package is attributed to the package",
              Set(strays.packageSpellings("demo.app").map(\.path)) == ["Demo.app"]
              && strays.packageSpellings("Demo.app").contains { $0.raw == "demo.app/Contents/extra" })
    }

    /// Publication is refused under a link and inside a package.
    private static func reachability() {
        let reach = ArchiveTree(entries: [entry("ok/file.txt", 1), entry("link", 0, .symbolicLink),
                                          entry("link/through.txt", 1), entry("Demo.app/Contents/Info.plist", 1),
                                          entry("up/../escape.txt", 1)])
        check("an ordinary file is reachable", reach.isReachable("ok/file.txt"))
        check("nothing under a symbolic link is reachable — staging would bypass bsdtar's own check",
              !reach.isReachable("link/through.txt"))
        check("a package is reachable as a whole, its insides are not",
              reach.isReachable("Demo.app") && !reach.isReachable("Demo.app/Contents/Info.plist"))
        check("an inert entry is never reachable", !reach.isReachable("up/escape.txt"))
    }

    private static func plans() {
        // Sub-directories need nothing: the skeleton already holds them.
        let nested = ArchiveTree(entries: [entry("dir/inner/x.txt", 1), entry("dir/y.txt", 2)])
        let dirPlan = nested.prefetchPlan(for: "dir")
        check("a directory's plan takes its own files and not its subtree",
              dirPlan.publishes == ["dir/y.txt"] && dirPlan.packages.isEmpty,
              "publishes=\(dirPlan.publishes)")

        // Prefetch: one folder's direct files in one selection.
        let folder = ArchiveTree(entries: [entry("big/a.txt", 3), entry("big/b.txt", 4), entry("big/sub/deep.txt", 5),
                                           entry("big/Demo.app/Contents/Info.plist", 6), entry("/big/abs.txt", 7),
                                           entry("big/secret.txt", 8)],
                                 records: ["big/secret.txt": ZIPCentralDirectory.Record(isEncrypted: true)])
        let prefetch = folder.prefetchPlan(for: "big")
        check("a folder's direct files are one selection, excluding two levels down and the inert",
              prefetch.selection == ArchiveTree.DirectorySelection(directory: "big", exceptions: ["big/secret.txt"])
              && Set(prefetch.selected.map(\.path)) == ["big/a.txt", "big/b.txt"],
              "\(String(describing: prefetch.selection)) \(prefetch.selected.map(\.path))")
        check("a member bsdtar will not match through an include is asked for by name",
              prefetch.leaves.map(\.path) == ["big/abs.txt"] && prefetch.leaves.first?.raw == "/big/abs.txt",
              "\(prefetch.leaves.map(\.path))")
        check("a package in the folder comes whole, in its own run",
              folder.batchPlan(for: ["big"]).packages.map(\.path) == ["big/Demo.app"] && prefetch.packages.isEmpty)
        check("a folder's plan never reaches into a subfolder",
              !prefetch.publishes.contains("big/sub/deep.txt"))
        check("the archive root is selected with no include",
              folder.prefetchPlan(for: "").selection?.include == nil)
        let mostlyThere = folder.prefetchPlan(for: "big", skipping: ["big/a.txt", "big/b.txt", "big/abs.txt"])
        check("a folder already mostly here names the rest instead of excluding what is here",
              mostlyThere.selection == nil && mostlyThere.selected.isEmpty,
              "\(String(describing: mostlyThere.selection))")

        // Subtree: a folder and everything below it, for copying it out whole.
        let subtree = folder.subtreePlan(for: "big")
        check("a folder's subtree plan reaches every file below it, never the inert",
              Set(subtree.publishes) == ["big/a.txt", "big/b.txt", "big/sub/deep.txt", "big/Demo.app", "big/abs.txt"],
              "\(subtree.publishes.sorted())")
        check("a subtree selection keeps packages for their own run",
              subtree.selection?.excludes.contains("big/Demo.app") == true
              && subtree.selection?.excludes.contains("big/secret.txt") == true,
              "\(String(describing: subtree.selection))")

        // An explicit request names files; a large request that is most of a
        // folder becomes that folder's selection.
        let named = folder.batchPlan(for: ["big/a.txt", "big/Demo.app"])
        check("an explicit request names its files and takes packages whole",
              named.leaves.map(\.path) == ["big/a.txt"] && named.packages.map(\.path) == ["big/Demo.app"]
              && named.selection == nil)
        let many = ArchiveTree(entries: (0..<300).map { entry("m/f\($0).txt", 1) })
        let bulk = many.batchPlan(for: (0..<290).map { "m/f\($0).txt" })
        check("requesting most of a large folder becomes one selection, not 290 names",
              bulk.selection?.include == "m" && bulk.selected.count == 290 && bulk.leaves.isEmpty
              && bulk.selection?.excludes.count == 11,   // m/*/* and the ten not asked for
              "sel=\(String(describing: bulk.selection?.excludes.count)) leaves=\(bulk.leaves.count)")

        // What the runs of a plan ask for and announce.
        let runs = folder.toolRequests(for: subtree)
        check("a plan runs its named files, then its packages, then its selection",
              runs.map(\.brings) == [["big/abs.txt"], ["big/Demo.app"], ["big/a.txt", "big/b.txt", "big/sub/deep.txt"]]
              && runs.map(\.noRecursion) == [true, false, false] && runs[2].includes == ["big"],
              "\(runs.map { $0.brings.sorted() })")
        let patterned = ArchiveTree(entries: [entry("US$ [1]/a.txt", 1), entry("US$ [1]/in/b.txt", 1)])
        let direct = patterned.toolRequests(for: patterned.prefetchPlan(for: "US$ [1]"))
        let whole = patterned.toolRequests(for: patterned.subtreePlan(for: "US$ [1]"))
        check("a folder named like a pattern is selected by its escaped name",
              direct.map(\.includes) == [["US\\$ \\[1\\]"]] && direct.first?.excludes == ["US\\$ \\[1\\]/*/*"]
              && whole.first?.excludes == [], "\(direct) \(whole)")
        check("a selection knows every line it may cause, its own folder's included",
              Set(direct.flatMap(\.announces).map(\.path)) == ["US$ [1]", "US$ [1]/a.txt", "US$ [1]/in"]
              && Set(whole.flatMap(\.announces).map(\.path)) == ["US$ [1]", "US$ [1]/a.txt", "US$ [1]/in", "US$ [1]/in/b.txt"],
              "\(direct.flatMap(\.announces).map(\.path)) \(whole.flatMap(\.announces).map(\.path))")
    }

    /// D97: names the volume holds as one are one row. Measured on APFS:
    /// `c/A.txt` then `c/a.txt` leaves one file, `a.txt`, with the later
    /// bytes; `D/one.txt` then `d/two.txt` puts both in `D`.
    private static func foldedNames() {
        let pairs = [entry("c/A.txt", 5), entry("c/a.txt", 6), entry("D/one.txt", 1), entry("d/two.txt", 2)]
        let folded = ArchiveTree(entries: pairs, caseInsensitive: true)
        check("A.txt and a.txt are one row, with the later entry's spelling and size",
              folded.listedChildren(of: "c")?.map(\.name) == ["a.txt"] && folded.node(at: "c/A.txt")?.uncompressedSize == 6,
              "\(String(describing: folded.listedChildren(of: "c")?.map(\.name)))")
        check("a folder keeps its first spelling, and a later spelling lands in it",
              Set((folded.children(of: "") ?? []).map(\.name)) == ["c", "D"]
              && folded.node(at: "d/two.txt")?.path == "D/two.txt" && folded.children(of: "d")?.count == 2,
              "\((folded.children(of: "") ?? []).map(\.name)) \(folded.node(at: "d/two.txt")?.path ?? "nil")")
        check("the skeleton has one folder per folded name",
              folded.directoryPaths.sorted() == ["D", "c"], "\(folded.directoryPaths)")
        let foldedPrefetch = folded.prefetchPlan(for: "d")
        check("a member spelled differently from its folder is asked for by name",
              foldedPrefetch.leaves.map(\.raw) == ["d/two.txt"] && foldedPrefetch.selected.map(\.path) == ["D/one.txt"]
              && foldedPrefetch.selection?.include == "D",
              "leaves=\(foldedPrefetch.leaves.map(\.raw)) selected=\(foldedPrefetch.selected.map(\.path)) \(String(describing: foldedPrefetch.selection))")
        let shadowPlan = folded.prefetchPlan(for: "c")
        check("the replaced spelling is excluded by name from its folder's selection",
              shadowPlan.selected.map(\.path) == ["c/a.txt"] && shadowPlan.selection?.excludes.contains("c/A.txt") == true,
              "\(String(describing: shadowPlan.selection))")
        check("on a case-sensitive volume both spellings are rows",
              ArchiveTree(entries: pairs, caseInsensitive: false).children(of: "c")?.count == 2)
        let german = ArchiveTree(entries: [entry("Straße.txt", 1), entry("STRASSE.txt", 2)], caseInsensitive: true)
        check("names fold as APFS folds them, not merely lowercased",
              german.children(of: "")?.count == 1 && german.node(at: "strasse.txt")?.uncompressedSize == 2)
        // libarchive hands names over in NFD, and Swift compares strings by
        // canonical equivalence, so the two forms of one name meet.
        let composed = ArchiveTree(entries: [entry("caf\u{E9}.txt", 3), entry("cafe\u{301}.txt", 4)],
                                   records: ["caf\u{E9}.txt": ZIPCentralDirectory.Record(isEncrypted: true)])
        check("the NFC and NFD spellings of one name are one row",
              composed.children(of: "")?.count == 1 && composed.node(at: "caf\u{E9}.txt")?.uncompressedSize == 4)
        check("a central-directory record joins across normalization forms",
              composed.node(at: "cafe\u{301}.txt")?.inertReason == .encrypted)
    }

    /// Links, followed lexically through the tree as the kernel would on disk.
    private static func links() {
        var linkEntries = [entry("docs/a.txt", 1), entry("sub/deep/x.txt", 1), entry("Demo.app/Contents/Info.plist", 1),
                           entry("secret.txt", 1), entry("secret-link", 0, .symbolicLink)]
        var targets = ["to-file": "docs/a.txt", "to-dir": "sub/deep", "abs": "/etc/hosts", "up": "../outside",
                       "gone": "docs/missing.txt", "loop1": "loop2", "loop2": "loop1",
                       "via-pkg": "Demo.app/Contents/Info.plist", "chain": "to-dir/x.txt", "docs/rel": "../to-file",
                       "through-file": "docs/a.txt/inner", "dot": ".", "secret-link": "secret.txt"]
        for index in 0...32 {
            targets["h\(index)"] = index == 32 ? "docs/a.txt" : "h\(index + 1)"
        }
        linkEntries += targets.keys.filter { $0 != "secret-link" }.map { entry($0, 0, .symbolicLink) }
        let linked = ArchiveTree(entries: linkEntries,
                                 records: ["secret-link": ZIPCentralDirectory.Record(isEncrypted: true)])
        let readLink: (String) -> String? = { targets[$0] }
        let resolutions: [(String, ArchiveTree.LinkResolution)] = [
            ("to-file", .inside("docs/a.txt")), ("to-dir", .inside("sub/deep")), ("to-dir/x.txt", .inside("sub/deep/x.txt")),
            ("abs", .escapes), ("up", .escapes), ("gone", .dangling), ("loop1", .loop),
            ("via-pkg", .inside("Demo.app/Contents/Info.plist")), ("chain", .inside("sub/deep/x.txt")),
            ("docs/rel", .inside("docs/a.txt")), ("through-file", .dangling), ("dot", .inside("")),
            ("h1", .inside("docs/a.txt")), ("h0", .loop), ("secret-link", .dangling), ("docs/a.txt", .inside("docs/a.txt")),
        ]
        for (path, expected) in resolutions {
            let actual = linked.resolve(path, readLink: readLink)
            check("link resolution of \(path) is \(expected)", actual == expected, "\(actual)")
        }

        let links = ArchiveTree(entries: [entry("alias", 0, .symbolicLink), entry("real.txt", 4)])
        check("symbolic links are named for materialization at mount",
              links.symbolicLinkMembers == ["alias"], "\(links.symbolicLinkMembers)")
    }
}
