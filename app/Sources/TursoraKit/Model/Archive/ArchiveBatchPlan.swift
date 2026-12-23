import Foundation

/// Planning what one batch asks bsdtar for. Pure, like the tree itself.
extension ArchiveTree {
    /// Everything one batch will ask bsdtar for, in at most three runs: leaves
    /// one by one with `-n`, packages whole, and one directory selection.
    struct BatchPlan: Equatable {
        var leaves: [ArchiveMemberSpelling] = []
        var packages: [ArchiveMemberSpelling] = []
        var packageExcludes: [String] = []
        var selection: DirectorySelection?
        /// What the selection is expected to write.
        var selected: [ArchiveMemberSpelling] = []
        var bytes: Int64 = 0

        var isEmpty: Bool { leaves.isEmpty && packages.isEmpty && selected.isEmpty }
        var runCount: Int { [!leaves.isEmpty, !packages.isEmpty, !selected.isEmpty].filter { $0 }.count }
        /// Every path this batch may publish.
        var publishes: [String] { (leaves + packages + selected).map(\.path) }

        /// The part of the plan that brings only these paths.
        func restricted(to paths: Set<String>) -> BatchPlan {
            var plan = self
            plan.leaves = leaves.filter { paths.contains($0.path) }
            plan.packages = packages.filter { paths.contains($0.path) }
            plan.selected = selected.filter { paths.contains($0.path) }
            if plan.selected.isEmpty { plan.selection = nil }
            return plan
        }
    }

    /// A folder's direct files, or everything below it, asked for in one run by
    /// naming the folder and leaving things out.
    struct DirectorySelection: Equatable {
        /// The folder as the tree shows it, empty for the archive's root.
        let directory: String
        var isRecursive = false
        /// Members that must never be asked for, or need not be.
        var exceptions: [String] = []

        /// None for the root: an empty include is refused ("pattern is empty").
        var include: String? { directory.isEmpty ? nil : ArchiveMemberName.escape(directory) }
        /// Everything two levels below the folder is excluded to leave its direct
        /// files; `*/*` alone selects the top-level files.
        var excludes: [String] {
            isRecursive ? exceptions : [(include.map { $0 + "/" } ?? "") + "*/*"] + exceptions
        }
    }

    /// Past this many requested files that are also most of their folder, one
    /// directory selection beats a member list: `-T` matching costs about
    /// 14 ns per (archive entry × pattern), so 20,000 names against a 50,000-
    /// entry archive take seconds to match before a byte is written (measured).
    static let selectionThreshold = 256

    /// A member bsdtar will not match through a directory include: measured,
    /// include `big` takes `./big/x`, `big//x` and `big/[x]`, but not `/big/x`
    /// or `C:/big/x` — nor `d/x` for a folder shown as `D`, since matching is
    /// case-sensitive while the volume is not. Such a member is always asked
    /// for by name.
    private static func isIrregular(_ node: Node) -> Bool {
        let raw = node.rawName
        return raw.hasPrefix("/") || ArchiveMemberName.hasDrivePrefix(raw) || ArchiveMemberName(raw)?.path != node.path
    }

    /// Adds a file or a package to a plan. A file goes to the selection it is
    /// part of, unless that would not match it.
    private func add(_ node: Node, to plan: inout BatchPlan) {
        if node.isPackage {
            plan.packages.append(spelling(of: node))
            plan.packageExcludes += inertMembers(inside: node.path)
            plan.bytes += packageBytes(node.path)
        } else if node.kind == .file {
            if Self.isIrregular(node) { plan.leaves.append(spelling(of: node)) }
            else { plan.selected.append(spelling(of: node)) }
            plan.bytes += node.uncompressedSize
        }
    }

    /// One folder's direct files, in one directory selection. For prefetching
    /// the folder the user is looking at, which leaves packages alone.
    func prefetchPlan(for directory: String, skipping published: Set<String> = []) -> BatchPlan {
        var plan = BatchPlan()
        guard let children = children(of: directory) else { return plan }
        var exceptions: [String] = []
        var skippedCount = 0
        for child in children {
            guard child.isExtractable else { exceptions.append(child.member); continue }
            guard !published.contains(child.path) else {
                if child.kind == .file { exceptions.append(child.member); skippedCount += 1 }
                continue
            }
            if !child.isPackage { add(child, to: &plan) }
        }
        // When most of the folder is already here, naming the rest is cheaper
        // than excluding what is here.
        if !plan.selected.isEmpty, skippedCount > plan.selected.count {
            plan.leaves += plan.selected
            plan.selected = []
        }
        if !plan.selected.isEmpty {
            exceptions += shadowedFiles(under: directory, recursive: false)
            plan.selection = DirectorySelection(directory: node(at: directory)?.path ?? "", exceptions: exceptions)
        }
        return plan
    }

    /// A folder and everything below it, for copying or dragging it out whole.
    /// Its subfolders are already in the skeleton; this fills them.
    func subtreePlan(for directory: String, skipping published: Set<String> = []) -> BatchPlan {
        var plan = BatchPlan()
        let folder = node(at: directory)
        if let folder, folder.isPackage {
            if folder.isExtractable, !published.contains(folder.path) { add(folder, to: &plan) }
            return plan
        }
        guard directory.isEmpty || folder?.isDirectory == true else { return plan }
        var exceptions: [String] = []
        for node in descendants(of: directory) {
            guard node.isExtractable else { exceptions.append(node.member); continue }
            if !node.insidePackage, !published.contains(node.path) { add(node, to: &plan) }
        }
        // Packages are extracted in their own run; keep them out of this one.
        exceptions += plan.packages.map(\.escaped)
        exceptions += shadowedFiles(under: directory, recursive: true)
        if !plan.selected.isEmpty {
            plan.selection = DirectorySelection(directory: folder?.path ?? "", isRecursive: true, exceptions: exceptions.sorted())
        }
        plan.leaves.sort { $0.path < $1.path }
        plan.packages.sort { $0.path < $1.path }
        plan.selected.sort { $0.path < $1.path }
        return plan
    }

    /// Specific entries, for Open, Copy, Quick Look and the like. Files are
    /// asked for by name; a package comes whole; a folder brings its subtree,
    /// and the root everything.
    func batchPlan(for paths: [String], skipping published: Set<String> = []) -> BatchPlan {
        if paths.contains("") { return subtreePlan(for: "", skipping: published) }
        var plan = BatchPlan()
        var seen = Set<String>()
        var fileGroups: [String: [Node]] = [:]
        for path in paths {
            guard let node = node(at: path), seen.insert(node.path).inserted, isReachable(node.path),
                  !published.contains(node.path) else { continue }
            if node.isPackage {
                add(node, to: &plan)
            } else if node.isDirectory {
                let sub = subtreePlan(for: node.path, skipping: published)
                plan.leaves += sub.leaves
                plan.packages += sub.packages
                plan.packageExcludes += sub.packageExcludes
                plan.bytes += sub.bytes
                if plan.selection == nil, sub.selection != nil {
                    plan.selection = sub.selection
                    plan.selected = sub.selected
                } else {
                    plan.leaves += sub.selected
                }
            } else if node.kind == .file {
                fileGroups[Self.parent(of: node.path), default: []].append(node)
                plan.bytes += node.uncompressedSize
            }
        }
        // A large request that is most of one folder becomes that folder's
        // selection; everything else is named.
        let folderFiles: (String) -> Int = { self.children(of: $0)?.filter { $0.kind == .file && $0.isExtractable }.count ?? 0 }
        let best = fileGroups.filter { $0.value.count >= Self.selectionThreshold
                                       && $0.value.count * 2 >= folderFiles($0.key) }
            .max { $0.value.count < $1.value.count }
        for (folder, group) in fileGroups {
            if plan.selection == nil, let best, best.key == folder {
                let requested = Set(group.map(\.path))
                let exceptions = (children(of: folder) ?? [])
                    .filter { $0.kind == .file && (!$0.isExtractable || !requested.contains($0.path)) }
                    .map(\.member) + shadowedFiles(under: folder, recursive: false)
                plan.leaves += group.filter(Self.isIrregular).map(spelling(of:))
                plan.selected = group.filter { !Self.isIrregular($0) }.map(spelling(of:))
                plan.selection = DirectorySelection(directory: node(at: folder)?.path ?? "", exceptions: exceptions)
            } else {
                plan.leaves += group.map(spelling(of:))
            }
        }
        plan.leaves.sort { $0.path < $1.path }
        return plan
    }

    /// The runs of bsdtar that carry out a plan, in order.
    func toolRequests(for plan: BatchPlan) -> [ArchiveToolRequest] {
        var requests: [ArchiveToolRequest] = []
        if !plan.leaves.isEmpty { requests.append(.naming(plan.leaves)) }
        if !plan.packages.isEmpty {
            // Whole, less their inert members. A member spelled differently
            // from its package is named too: matching is case-sensitive, the
            // volume is not.
            let packages = plan.packages.map(\.path)
            requests.append(ArchiveToolRequest(members: packages.flatMap(packageMembers), excludes: plan.packageExcludes,
                                               announces: packages.flatMap(packageSpellings), packages: packages,
                                               brings: Set(packages)))
        }
        if let selection = plan.selection, !plan.selected.isEmpty {
            // Anything the selection may announce is a known name, directory
            // records included, so none of it reads as an unplaced line. The
            // selected folder announces its own record too (`x F/`).
            let own = node(at: selection.directory).map { [spelling(of: $0)] } ?? []
            requests.append(ArchiveToolRequest(includes: selection.include.map { [$0] } ?? [], excludes: selection.excludes,
                                               announces: own + spellings(within: selection.directory, recursive: selection.isRecursive),
                                               brings: Set(plan.selected.map(\.path))))
        }
        return requests
    }
}

/// One run of bsdtar within a batch: what to ask for, and how to read its log.
struct ArchiveToolRequest {
    /// Named in a member list, one pattern each.
    var members: [String] = []
    /// Selected on the command line, less `excludes`.
    var includes: [String] = []
    var excludes: [String] = []
    var noRecursion = false
    /// Every entry the run may name in its log.
    let announces: [ArchiveMemberSpelling]
    /// The paths extracted whole: a line about anything inside one is about it.
    var packages: [String] = []
    /// The paths the run is for. Nothing else it writes is published.
    let brings: Set<String>

    /// Files one by one, with `-n`.
    static func naming(_ files: [ArchiveMemberSpelling]) -> ArchiveToolRequest {
        ArchiveToolRequest(members: files.map(\.escaped), noRecursion: true, announces: files, brings: Set(files.map(\.path)))
    }
}
