import Foundation

/// A file the crawler decided to index.
public struct Candidate: Sendable {
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let mtime: Double
    public var inode: UInt64
    public var device: UInt64
    /// A recording its folder reads by tags alone (`RootRule.audioTags` and the type is in `IndexOptions.tagTypes`).
    /// Kept in the index (`files.tags_only`), so `Indexer.prepare` reads it the same way after a restart, and so a rule
    /// change re-reads exactly the recordings whose way of being read changed.
    public let tagsOnly: Bool
    /// Text on this picture (`RootRule.picturesText`): screenshots alone, every picture, or none.
    public let ocrPictures: PictureText
    /// Index this picture's look (`RootRule.readsPicturesByLook`): its image vector and its place in Images.
    public let looksPictures: Bool
    /// Index this document as a document (`RootRule.readsDocumentsAsDocuments`); false for a PDF kept only for its
    /// scanned pages' text.
    public let looksDocuments: Bool
    /// Read the words on this PDF's scanned pages (`RootRule.ocrScans`).
    public let ocrScans: Bool
    /// Find faces in this picture (`RootRule.readsFaces`): kept with the row so the face backfill skips a folder that
    /// said no, even when nothing about the file's other readings changed.
    public let facesPictures: Bool
    /// A video's reading (`RootRule`): only keyframes, at most this many, and whether its soundtrack is read too.
    public let videoKeyframes: Bool
    public let videoMaxFrames: Int
    public let videoSound: Bool

    public init(path: String, kind: FileKind, size: Int64, mtime: Double, inode: UInt64, device: UInt64,
                tagsOnly: Bool = false, ocrPictures: PictureText = .off, looksPictures: Bool = true,
                looksDocuments: Bool = true, ocrScans: Bool = false, facesPictures: Bool = true,
                videoKeyframes: Bool = false, videoMaxFrames: Int = 1200, videoSound: Bool = true) {
        self.path = path
        self.kind = kind
        self.size = size
        self.mtime = mtime
        self.inode = inode
        self.device = device
        self.tagsOnly = tagsOnly
        self.ocrPictures = ocrPictures
        self.looksPictures = looksPictures
        self.looksDocuments = looksDocuments
        self.ocrScans = ocrScans
        self.facesPictures = facesPictures
        self.videoKeyframes = videoKeyframes
        self.videoMaxFrames = videoMaxFrames
        self.videoSound = videoSound
    }
}

public struct CrawlReport: Sendable {
    public var candidates: [Candidate] = []
    public var skipped: [String: Int] = [:]          // reason → files
    public var skippedFolders: [String: Int] = [:]   // reason → folders not walked into
    public var datasets: [String: Int] = [:]         // folder → files skipped as a dataset
    /// What each chosen folder left out, by reason (the same counts as `skipped`, split by folder), so the apps can
    /// say why a folder shows fewer files than it holds.
    public var leftOut: [String: [String: Int]] = [:]
    /// The dates of the folders a fast-start check looked at, to keep for the next start.
    public var directoryMtimes: [String: Double] = [:]
    /// Folders whose own mtime did not change: their files were not looked at and their rows must stay.
    public var trustedFolders: Set<String> = []
}

/// Entries checked during a folder walk, including files that may later be skipped.
/// The count is cumulative across roots and is not an indexing total.
public struct CrawlProgress: Sendable, Equatable {
    public let checked: Int
    public let root: String?

    public init(checked: Int, root: String?) {
        self.checked = checked
        self.root = root
    }
}

/// Walks the chosen folders and applies `Rules`. Reads metadata only, never file contents (except the 600-byte
/// sniff that tells a real MPEG-TS video from a TypeScript file).
///
/// For the code index (`IndexOptions.code`) it walks the code folders instead: code files only (`Rules.classifyCode`),
/// in a git repo only those git keeps (`GitFiles`), and none in vendored or built folders.
public enum Crawler {
    /// The folder can be opened for listing, as a walk of it would (a folder macOS won't let us read, or one that's
    /// gone, says no). Opening is enough: listing a cloud folder's top level could take a while.
    public static func canList(_ url: URL) -> Bool { FileSystem.canList(url.path) }

    /// `chosenRoots` preserves selection boundaries and folder-level rules when `roots` are partial walk scopes.
    public static func crawl(_ roots: [URL], options: IndexOptions, chosenRoots: [URL]? = nil,
                             fastRoots: Set<String> = [], directoryMtimes: [String: Double] = [:],
                             progress: ((CrawlProgress) -> Void)? = nil) -> CrawlReport {
        let fm = FileManager.default
        let home = FolderSelection.crawlPath(fm.homeDirectoryForCurrentUser.path)
        let keys = FileSystem.crawlKeys
        var report = CrawlReport()
        let fast = Set(fastRoots.map(FolderSelection.crawlPath))
        var trusted = Set<String>()
        var projectRoots = Set<String>()
        var repos = GitRepos()
        var found: [Candidate] = []
        var foundRoot: [String: String] = [:]   // path → the chosen folder it was found under (a folder inside
                                                // another root would be walked twice)
        // A folder chosen inside another is walked twice too (once by each), so a file of the wrong kind is counted
        // once, by the walk that first meets it.
        var kindSkips = Set<String>()
        func leftOut(_ reason: String, under root: String) {
            report.skipped[reason, default: 0] += 1
            report.leftOut[root, default: [:]][reason, default: 0] += 1
        }
        let chosen = (chosenRoots ?? roots).map { FolderSelection.crawlPath($0.path) }
        let rootPaths = Set(chosen)
        let excluded = options.excludedFolders.map(FolderSelection.crawlPath)
        var rules: [String: RootRule] = [:]
        if !options.code {
            for rule in options.rootRules { rules[FolderSelection.crawlPath(rule.root)] = rule }
        }
        // A rule may sit on any folder inside a chosen one (a subfolder of an image store that holds screenshots, a
        // folder of recordings read by tags). An explicit rule on a folder beats every rule above it; choices on a
        // folder (checked, own rule) beat the defaults above them too.
        let rulePaths = Set(rules.keys)
        let rulePathList = Array(rulePaths)
        // A folder's own skipped types, on top of the ones skipped everywhere (Settings → Folders → Skip these types).
        let extraTypes: [String: Set<String>] = rules.compactMapValues { rule in
            let types = rule.skippedTypes
            return types.isEmpty ? nil : types
        }
        /// The options a file under `owner` is classified with: the folder's own skipped types added to everyone's.
        func fileOptions(_ owner: String) -> IndexOptions {
            guard let types = extraTypes[owner] else { return options }
            var copy = options
            copy.excludedExtensions.formUnion(types)
            return copy
        }
        // The chosen folder a path is searched as: the nearest one that contains it (a nested chosen root is its own).
        // Cached by folder: a file asks for its folder's owner, so the answer costs one pass over the folders per
        // folder walked.
        var owners: [String: String] = [:]        // folder → nearest chosen root
        var ruleOwners: [String: String] = [:]    // folder → nearest folder with an own rule
        func nearest(_ paths: [String], _ path: String, cache: inout [String: String]) -> String? {
            let found: String
            if let known = cache[path] {
                found = known
            } else {
                found = paths.filter { $0 == path || FolderSelection.isInside(path, $0) }
                    .max(by: { $0.count < $1.count }) ?? ""
                cache[path] = found
            }
            return found.isEmpty ? nil : found
        }
        func owner(of path: String) -> String? { nearest(chosen, path, cache: &owners) }
        /// The folder whose rule applies: the nearest folder with its own rule (chosen folders inherit the rule above
        /// them unless they have one of their own).
        func ruleOwner(of path: String) -> String? { nearest(rulePathList, path, cache: &ruleOwners) }
        /// A top-level-only folder stops at its own files, unless an explicitly chosen folder below it starts a branch
        /// of its own (its rule is skipped or its checkbox is read under the shallow one).
        func shallowStops(_ container: String) -> Bool {
            guard let owner = ruleOwner(of: container), let rule = rules[owner], rule.shallow,
                  FolderSelection.isInside(container, owner) else { return false }
            return !chosen.contains { boundary in
                FolderSelection.isInside(boundary, owner)
                    && (container == boundary || FolderSelection.isInside(container, boundary))
            }
        }
        var checked = 0
        let clock = ContinuousClock()
        var lastUpdate = clock.now

        for input in roots {
            let path = FolderSelection.crawlPath(input.path)
            let root = URL(fileURLWithPath: path, isDirectory: true)
            if fast.contains(where: { path == $0 || FolderSelection.isInside(path, $0) }),
               let mtime = FileSystem.info(of: path)?.mtime {
                report.directoryMtimes[path] = mtime
                if directoryMtimes[path] == mtime { trusted.insert(path) }
            }
            guard let context = chosen.filter({ path == $0 || FolderSelection.isInside(path, $0) })
                .max(by: { $0.count < $1.count }) else { continue }
            // A selection inside an excluded folder is still searched whole. Only its own descendant skips apply.
            let skips = excluded.filter { FolderSelection.isInside($0, context) }
            var folder = path
            var blocked = false
            // Check the scope and each ancestor strictly below the selected root. Full crawls never look above it.
            while folder != context {
                let url = URL(fileURLWithPath: folder, isDirectory: true)
                let values = try? url.resourceValues(forKeys: Set(keys))
                if url.lastPathComponent.hasPrefix(".") || FileSystem.isPackage(url, values)
                    || Rules.skipReason(forFolder: url, home: home, excluded: skips) != nil
                    || (options.code && Rules.codeSkipReason(forFolder: url) != nil) {
                    blocked = true
                    break
                }
                if !options.code && Rules.isProjectRoot(folder) { projectRoots.insert(folder) }
                let parent = FolderSelection.parent(folder)
                guard parent != folder else { blocked = true; break }
                folder = parent
            }
            if blocked { continue }
            progress?(CrawlProgress(checked: checked, root: root.path))
            lastUpdate = clock.now
            if Rules.isCacheDirectory(root) {
                report.skippedFolders["cache folder", default: 0] += 1
                continue
            }
            // A folder chosen on purpose is read whole, whatever markers it holds (a home folder with its dotfiles in
            // git, a repo of notes and pictures); the code-project rule applies to project folders found inside it.
            if options.code { repos.enterRoot(path) }
            #if os(Windows)
            guard let walker = FileSystem.walk(root) else { continue }
            #else
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                             errorHandler: { _, _ in true }) else { continue }
            #endif
            func visit(_ url: URL) {
                #if os(Windows)
                // Foundation's resource values can trap on 2–4 GiB files, even for isDirectory alone.
                // DirectoryWalk supplies this bit from WIN32_FIND_DATAW without asking Foundation.
                let values: URLResourceValues? = nil
                let isDirectory = url.hasDirectoryPath
                #else
                let values = try? url.resourceValues(forKeys: Set(keys))
                let isDirectory = values?.isDirectory == true
                #endif
                let isPackage = FileSystem.isPackage(url, values)
                let entryPath = FolderSelection.crawlPath(url.path)
                let fastHere = fast.contains { entryPath == $0 || FolderSelection.isInside(entryPath, $0) }
                if fastHere, isDirectory, let mtime = FileSystem.info(of: entryPath)?.mtime {
                    // The folder's own date is the whole check: unchanged means its files are not even classified.
                    report.directoryMtimes[entryPath] = mtime
                    if directoryMtimes[entryPath] == mtime { trusted.insert(entryPath) }
                } else if fastHere, !isDirectory,
                          trusted.contains((entryPath as NSString).deletingLastPathComponent) {
                    return
                }
                // The chosen folder this entry is searched as (for the reasons Settings shows), and the folder whose
                // rule applies (the nearest chosen folder or rule folder, which may be a subfolder with its own rule).
                let container = isDirectory ? url.path : (url.path as NSString).deletingLastPathComponent
                let reportOwner = owner(of: container) ?? root.path
                let ruleOwner = ruleOwner(of: container) ?? reportOwner
                // "Top level only": a folder's own files are read, nothing below it — not while walking it, and not
                // when a partial sync walks a folder deeper inside it on its own.
                if shallowStops(container) {
                    // Nothing below a "top level only" folder is read unless a branch below was explicitly chosen:
                    // a subfolder stops where it is, and a partial sync's scope (a folder deeper inside) reads none
                    // of its files.
                    walker.skipDescendants()
                    if isDirectory, !isPackage {
                        report.skippedFolders["beyond the top level", default: 0] += 1
                        report.leftOut[reportOwner, default: [:]]["folders beyond the top level", default: 0] += 1
                    } else {
                        leftOut("beyond the top level", under: reportOwner)
                    }
                    return
                }
                if isDirectory, !isPackage {
                    if let reason = Rules.skipReason(forFolder: url, home: home, excluded: skips)
                        ?? (options.code ? Rules.codeSkipReason(forFolder: url) : nil) {
                        walker.skipDescendants()
                        report.skippedFolders[reason, default: 0] += 1
                        report.leftOut[reportOwner, default: [:]]["folders " + reason, default: 0] += 1
                    } else if options.code {
                        repos.enter(url.path)
                    } else if Rules.isProjectRoot(url.path) {
                        projectRoots.insert(url.path)
                    }
                    return
                }
                if isPackage {
                    walker.skipDescendants()   // macOS's enumerator never enters one; elsewhere it would
                    let library = ["photoslibrary", "photolibrary"].contains(url.pathExtension.lowercased())
                    leftOut(library ? "Photos library" : "app or bundle", under: reportOwner)
                    return
                }
                if Rules.isJunk(url.lastPathComponent) {
                    leftOut("a program's leftover", under: reportOwner)
                    return
                }
                let classification = options.code ? Rules.classifyCode(url, options: fileOptions(ruleOwner))
                    : Rules.classify(url, values: values, options: fileOptions(ruleOwner))
                switch classification {
                case .ignore:
                    leftOut("other type", under: reportOwner)
                case .skip(let reason):
                    leftOut(reason, under: reportOwner)
                case .index(let kind):
                    // The folder's kinds ("" kinds in a rule: every kind, as no rule). Checked before the stat: a
                    // file of a kind the folder doesn't index isn't worth a look at the disk.
                    if let rule = rules[ruleOwner], let kinds = rule.kinds.flatMap({ $0.isEmpty ? nil : $0 }),
                       !kinds.contains(kind) {
                        guard kindSkips.insert(url.path).inserted else { return }
                        leftOut("of a kind this folder doesn't index", under: reportOwner)
                        return
                    }
                    // A recording's folder says how it's read: by tags (its type is in the tag list), by its sound,
                    // both (tags for the listed types, sound for the rest), or neither. Checked before the stat.
                    var tagsOnly = false
                    if !options.code, kind == .audio {
                        let rule = rules[ruleOwner]
                        let byTags = rule?.readsAudioByTags ?? true
                        let byContent = rule?.readsAudioByContent ?? true
                        if !byTags && !byContent {
                            leftOut("audio isn't read here", under: reportOwner)
                            return
                        }
                        if byTags && options.tagTypes.contains(url.pathExtension.lowercased()) {
                            tagsOnly = true
                        } else if !byContent {
                            leftOut("audio not in the tag list here", under: reportOwner)
                            return
                        }
                    }
                    // The folder's rule also says whether a picture is looked at (its vector, and its place in Images)
                    // and whether its words are read: two bits like a recording's tags and sound, carried with the row
                    // so a rule change re-reads exactly the pictures whose reading changed. A folder can read only the
                    // words (no image vector) — a screenshots folder shown as text, not as pictures.
                    var ocrPictures = PictureText.off   // only pictures set a choice; a document reads no picture words
                    var looksPictures = true
                    var looksDocuments = true
                    var ocrScans = false
                    var facesPictures = true
                    var videoKeyframes = false
                    var videoMaxFrames = 1200
                    var videoSound = true
                    if !options.code {
                        switch kind {
                        case .image, .screenshot:
                            let rule = rules[ruleOwner]
                            let looks = rule?.readsPicturesByLook ?? true
                            let text = rule?.picturesText ?? .off
                            let readsText = text.readsWords(for: kind)
                            if !looks && !readsText {
                                leftOut("pictures aren't read here", under: reportOwner)
                                return
                            }
                            looksPictures = looks
                            ocrPictures = text
                            // Faces are their own bit: a folder can keep its pictures searchable and ask not to
                            // have them scanned for people.
                            facesPictures = rule?.readsFaces ?? true
                        case .pdf:
                            let rule = rules[ruleOwner]
                            looksDocuments = rule?.readsDocumentsAsDocuments ?? true
                            ocrScans = rule?.readsScans ?? false
                            if !looksDocuments && !ocrScans {
                                leftOut("documents aren't read here", under: reportOwner)
                                return
                            }
                        case .doc:
                            // A text document only ever comes as a document; OCR Documents is for PDF scans.
                            if !(rules[ruleOwner]?.readsDocumentsAsDocuments ?? true) {
                                leftOut("documents aren't read here", under: reportOwner)
                                return
                            }
                            looksDocuments = true
                        case .video:
                            videoKeyframes = options.videoScan == .keyframes
                            videoMaxFrames = min(max(options.videoMaxFrames, 1), 20_000)
                            videoSound = options.videoSound
                            if let rule = rules[ruleOwner] {
                                if let scan = rule.videoScan { videoKeyframes = scan == .keyframes }
                                if let frames = rule.videoMaxFrames {
                                    videoMaxFrames = min(max(frames, 1), 20_000)
                                }
                                if let sound = rule.videoSound { videoSound = sound }
                            }
                        default: break
                        }
                    }
                    #if os(Windows)
                    // The directory listing already has size and date; a second open is only for identity, and only
                    // for a file that is new or changed (Indexer asks for that).
                    let info = walker.info(of: url.path) ?? FileSystem.info(of: url.path)
                    #else
                    let info = FileSystem.info(of: url.path)
                    #endif
                    guard let info, info.isRegular else {
                        leftOut("link or special file", under: reportOwner)
                        return
                    }
                    // Reading a dataless placeholder (iCloud "Optimize Mac Storage", File Providers) downloads it.
                    if info.dataless {
                        leftOut("in the cloud, not downloaded", under: reportOwner)
                        return
                    }
                    if options.code {
                        // Too big to be written by hand; a notebook's file holds its outputs too.
                        let limit = url.pathExtension.lowercased() == "ipynb" ? options.maxNotebookBytes
                            : options.maxCodeBytes
                        if info.size > limit {
                            leftOut("too big to be written by hand", under: reportOwner)
                            return
                        }
                        if repos.ignores(url.path) {
                            leftOut("ignored by git", under: reportOwner)
                            return
                        }
                    }
                    guard foundRoot[url.path] == nil else { return }
                    foundRoot[url.path] = reportOwner
                    found.append(Candidate(path: url.path, kind: kind, size: info.size, mtime: info.mtime,
                                           inode: info.inode, device: info.device, tagsOnly: tagsOnly,
                                           ocrPictures: ocrPictures, looksPictures: looksPictures,
                                           looksDocuments: looksDocuments, ocrScans: ocrScans,
                                           facesPictures: facesPictures, videoKeyframes: videoKeyframes,
                                           videoMaxFrames: videoMaxFrames, videoSound: videoSound))
                }
            }

            // URL resource values are autoreleased; draining per file keeps a big walk from piling them up (the app
            // crawls on a background queue whose pool only drains when the whole sync is done).
            while let url = autoreleasepool(invoking: { walker.nextObject() as? URL }) {
                if let progress {
                    checked += 1
                    let now = clock.now
                    if now - lastUpdate >= .milliseconds(250) {
                        progress(CrawlProgress(checked: checked, root: root.path))
                        lastUpdate = now
                    }
                }
                autoreleasepool {
                    visit(url)
                }
            }
        }

        // Inside a code project only screenshots count (assets, fixtures and datasets don't).
        var inProject: [String: Bool] = [:]
        func isInProject(_ folder: String) -> Bool {
            if let known = inProject[folder] { return known }
            let parent = (folder as NSString).deletingLastPathComponent
            let answer = projectRoots.contains(folder) || (parent != folder && parent.count > 1 && isInProject(parent))
            inProject[folder] = answer
            return answer
        }
        var kept: [Candidate] = []
        for file in found {
            if !options.code, file.kind != .screenshot, isInProject((file.path as NSString).deletingLastPathComponent) {
                leftOut("inside a code project", under: foundRoot[file.path] ?? "")
            } else {
                kept.append(file)
            }
        }

        if !options.includeDatasets, !options.code {
            let datasets = Rules.datasetFolders(kept.map {
                (($0.path as NSString).deletingLastPathComponent,
                 (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension, $0.kind)
            }, roots: rootPaths)
            if !datasets.isEmpty {
                report.datasets = datasets
                kept.removeAll { file in
                    let skip = datasets[(file.path as NSString).deletingLastPathComponent] != nil
                        && [.image, .audio, .video].contains(file.kind)
                    if skip { leftOut("dataset", under: foundRoot[file.path] ?? "") }
                    return skip
                }
            }
        }
        report.candidates = kept
        report.trustedFolders = trusted
        progress?(CrawlProgress(checked: checked, root: nil))
        return report
    }
}

/// The git repos a code crawl walks through, and the files each keeps (`GitFiles`): a file git ignores (a build, an
/// environment, data, a secret listed in .gitignore) isn't code search's to read. A folder that isn't in a repo, or a
/// Mac without git, has no list: everything there counts.
struct GitRepos {
    /// Repo folder → the files git keeps in it (paths relative to it), or nil when git couldn't say.
    private var files: [String: Set<String>?] = [:]
    /// Folder → the repo it's in (nil: none), as the walk found them.
    private var repoOf: [String: String?] = [:]

    /// A chosen folder: a repo itself, or inside one (a repo's subfolder chosen on its own).
    mutating func enterRoot(_ path: String) {
        var folder = path
        while true {
            if FileManager.default.fileExists(atPath: folder + "/.git") {
                files[folder] = GitFiles.list(folder)
                repoOf[path] = folder
                return
            }
            let parent = (folder as NSString).deletingLastPathComponent
            guard parent != folder, parent.count > 1 else { break }
            folder = parent
        }
        repoOf[path] = .some(nil)
    }

    /// A folder the walk goes into: a repo of its own when it has a .git folder (a submodule's or a worktree's .git
    /// file keeps it out of the walk: `Rules.codeSkipReason`).
    mutating func enter(_ path: String) {
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isFolder), isFolder.boolValue {
            files[path] = GitFiles.list(path)
            repoOf[path] = path
        }
    }

    /// The repo `folder` is in, from the closest folder the walk has seen.
    private mutating func repo(of folder: String) -> String? {
        if let known = repoOf[folder] { return known }
        let parent = (folder as NSString).deletingLastPathComponent
        let answer = parent != folder && parent.count > 1 ? repo(of: parent) : nil
        repoOf[folder] = answer
        return answer
    }

    /// Whether git ignores the file at `path` (in a repo whose files git listed).
    mutating func ignores(_ path: String) -> Bool {
        guard let repo = repo(of: (path as NSString).deletingLastPathComponent), let kept = files[repo] ?? nil
        else { return false }
        return !kept.contains(String(path.dropFirst(repo.count + 1)))
    }
}

/// The files git keeps in a repo: tracked ones, and new ones its .gitignore doesn't leave out.
enum GitFiles {
    /// Paths relative to `repo`, or nil when git can't say (no git, not a repo, an error). The git is `FileSystem.git`.
    static func list(_ repo: String) -> Set<String>? {
        guard let git = FileSystem.git else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        // A repo that arrived unzipped or copied keeps its own .git/config, which can name a program (core.fsmonitor
        // runs for ls-files; hooks could for anything else): those settings are overridden, and the system's and
        // the user's config files are left out, so no config git reads here can run anything.
        #if os(Windows)
        let nullDevice = "NUL"
        #else
        let nullDevice = "/dev/null"
        #endif
        process.arguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=\(nullDevice)", "-C", repo,
                             "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
        // Reading only: never wait for, or take, the repo's lock (an editor's git may be busy in it).
        process.environment = ["GIT_OPTIONAL_LOCKS": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": nullDevice,
                               "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return Set(data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) })
    }
}
