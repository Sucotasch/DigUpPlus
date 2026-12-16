import DigUpKit
import Foundation
#if os(Windows)
import WinSDK
#endif

/// `digup index-service`: the app's indexing helper, one process per stretch of work.
///
/// Extraction (Vision OCR, ImageIO, PDFKit, AVFoundation) runs here and not in the app. Vision alone keeps ~100 MB
/// of models cached in whatever process ran OCR (measured: the app went from 16 to 93 MB after indexing 11
/// screenshots, and stayed there), and all of it goes back to the system when this process exits.
///
/// Protocol: one command per line on stdin, one JSON event per line on stdout.
///   stdin:  sync [JSON paths] | sync code [JSON paths] | reread [JSON paths] | stop | backfill on | backfill off
///           | speed full | speed auto   (EOF = stop)
///   stdout: {"event": "missing" | "pruned" | "scanning" | "sync" | "reading" | "file" | "rest" | "summary" | "waiting" | "idle" | "error" |
///            "exit", ...}; events about the code index say "code": true
///
/// The loop: sync, index what the sync just queued (if it's a few files: new files go first, on any power source),
/// then the backfill if allowed; then the code index the same way (`--code-root`: its own sync, asked for with
/// "sync code"; its folders are crawled with the first sync, so their counts show at once); then the rest of long
/// files (`Indexer.finishLongFiles`) under the same rules. Between batches it yields to stop and to "backfill off" at
/// once, and to a new sync once indexing has had about as long as the last sync took (`yieldAt`). When it's done it
/// keeps a warm worker for `linger` seconds (screenshots come in bursts), then exits.
///
/// Before the model has downloaded it only syncs (file names are searchable at once), says it's "waiting", and exits.
/// Folders that aren't there (an unplugged drive) or can't be read are skipped, and what was indexed from them stays.
/// That's checked before every sync, not once: a drive ejected while this runs must not crawl as "all deleted".
final class IndexService: @unchecked Sendable {
    /// One index: its store, its indexer, its folders.
    struct Part {
        let store: IndexStore
        let indexer: Indexer
        /// The chosen folders, there or not.
        let roots: [URL]
        /// When set, files under none of these folders leave the index (folders taken out of the app).
        let keepOnly: [URL]?
        var code: Bool { store.file.lastPathComponent == IndexStore.codeFile }
    }

    private let main: Part
    /// The code index (`--code-root`), when there are code folders.
    private let code: Part?
    /// The index folder (where `Watchdog` leaves a note about a file it stopped on).
    private let folder: URL
    /// The face step, when the person turned faces on; nil keeps every photo's face data untouched.
    private let faces: FaceStep?
    private let model: SharedEmbedder
    /// The last report of folders that aren't there or can't be read, by index (said again only when it changes).
    private var unavailable: [Bool: (missing: [String], unreadable: [String])] = [:]
    private let modelReady: () -> Bool
    private let newFilesLimit: Int
    /// A pass's progress by index (code or not): files done and the total so far, across the runs a pass takes (a sync
    /// between runs adds files and must not start the apps' bar over). Cleared when the index goes idle.
    private var pass: [Bool: (done: Int, total: Int)] = [:]
    private let linger: Double
    /// Read-only collections: a full startup sync compares these roots' folder dates and reads only the folders that
    /// changed. A scoped sync and Index Now always read their paths.
    private let stable: Set<String>
    /// Ignore the folder dates once (a rule or folder changed): read everything, then record fresh dates.
    private let recheck: Bool

    private let lock = NSLock()
    /// The first thing it does, unless the shell started it just to follow one file operation (`--skip-initial-sync`).
    private var syncRequested: Bool
    /// nil means a full walk; a set is the coalesced set of changed paths.
    private var changedPaths: Set<String>?
    /// Folders asked to be read again (Settings → Folders → Re-read): their rows are queued before the next sync.
    private var rereadRequested: [String]?
    /// Ids this helper's syncs queued (new or changed files): the person is waiting for them (a new folder, the first
    /// launch), so their media reads go full speed while they are at the computer.
    private var fresh: Set<Int64> = []
    private var codeSyncRequested: Bool
    private var codeChangedPaths: Set<String>?
    private var stopRequested = false
    private var backfillAllowed: Bool
    /// Seconds without keyboard or mouse input before the rest of long files may run (0: no gate). The shell asks for
    /// five minutes: a book's last pages aren't worth the fans while someone is reading their results.
    private let restWhenIdle: Double
    /// Index Now's mode for this helper (`ManualIndexing`): while on, nothing waits for an idle machine.
    private let speed: ManualIndexing
    /// A sync asked for while files are being indexed waits until then. A crawl of a big folder can take minutes, and
    /// a folder that keeps changing asks for the next one meanwhile: yielding at once, every pass went back to crawling
    /// before a single file was read. Indexing gets at least as long as the sync before it (2 s at the least).
    private var yieldAt = Date.distantPast
    private let wake = DispatchSemaphore(value: 0)

    init(main: Part, code: Part?, folder: URL, faces: FaceStep? = nil, model: SharedEmbedder,
         modelReady: @escaping () -> Bool, backfill: Bool, syncOnStart: Bool = true, newFilesLimit: Int,
         linger: Double, restWhenIdle: Double = 0, speed: ManualIndexing = ManualIndexing(),
         stable: Set<String> = [], recheck: Bool = false) {
        self.main = main
        self.code = code
        self.folder = folder
        self.faces = faces
        self.stable = stable
        self.recheck = recheck
        syncRequested = syncOnStart
        codeSyncRequested = syncOnStart
        self.model = model
        self.modelReady = modelReady
        self.backfillAllowed = backfill
        self.newFilesLimit = newFilesLimit
        self.linger = linger
        self.restWhenIdle = restWhenIdle
        self.speed = speed
    }

    private var parts: [Part] { [main] + (code.map { [$0] } ?? []) }

    /// How long the rest of long files waits for the computer to be idle, now: Index Now lifts the gate for this run.
    private var idleWait: Double { speed.isForced ? 0 : restWhenIdle }

    func serve() -> Int32 {
        removeStaleScratchFolders()
        do {
            // A file an earlier helper had to stop on (`Watchdog`) isn't read again until it changes.
            if let stopped = StoppedFile.take(from: folder), let path = stopped.path {
                for part in parts {
                    guard try part.store.markStopped(path, why: stopped.why) else { continue }
                    emit(["event": "stopped", "path": path, "why": stopped.why, "code": part.code])
                }
            }
            let again = try main.store.readAgainOnce()   // what older indexes couldn't read: scans' words, SVGs
            if again > 0 { emit(["event": "rescan", "files": again]) }
            for part in parts {
                try part.indexer.checkModel()   // a new model: everything is queued again
                if let keepOnly = part.keepOnly {
                    let pruned = try part.store.prune(keepingUnder: keepOnly.map(\.path))
                    if pruned > 0 { emit(["event": "pruned", "files": pruned, "code": part.code]) }
                    // The faces of a folder taken out go too; the code index has none. Faces being off for this run
                    // must not keep them.
                    if !part.code {
                        if let faces { faces.prune(keepingUnder: keepOnly.map(\.path)) }
                        else { FaceStep.prune(directory: folder, keepingUnder: keepOnly.map(\.path)) }
                    }
                }
            }
            // Photos deleted while nothing was watching (or while faces were off).
            faces?.pruneGone(under: main.roots.map(\.path))
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true])
            finish()
            return 1
        }
        Thread.detachNewThread { [self] in readCommands() }
        var newFiles = Set<Int64>(), newCode = Set<Int64>()
        var codeCounted = code == nil
        while true {
            // A folder asked for by Settings → Folders → Re-read: its rows go back to pending first, then the same
            // folder is walked again (a file that's gone drops out instead of staying pending forever).
            if let reread = lock.withLock({ () -> [String]? in
                let paths = rereadRequested
                rereadRequested = nil
                return paths
            }) {
                for path in reread { _ = try? main.store.requeue(under: [path]) }
                lock.withLock {
                    syncRequested = true
                    changedPaths = (changedPaths ?? []).union(reread)
                }
            }
            let mainChanges = lock.withLock { () -> (Bool, [String]?) in
                let requested = syncRequested
                let paths = changedPaths.map(Array.init)
                syncRequested = false
                changedPaths = nil
                return (requested, paths)
            }
            if mainChanges.0 {
                sync(main, changedPaths: mainChanges.1, into: &newFiles)
            }
            // The code folders are crawled with the first sync, so their counts show from the start (a big first pass
            // of the main index takes hours); their files are read once the main index has nothing waiting, below.
            if !codeCounted, let code {
                codeCounted = true
                let codeChanges = lock.withLock { () -> (Bool, [String]?) in
                    let requested = codeSyncRequested
                    let paths = codeChangedPaths.map(Array.init)
                    codeSyncRequested = false
                    codeChangedPaths = nil
                    return (requested, paths)
                }
                if codeChanges.0 {
                    sync(code, changedPaths: codeChanges.1, into: &newCode)
                }
            }
            if lock.withLock({ stopRequested }) { break }
            // Work that needs no model (a scoped sync the watcher or Settings asked for, a folder to re-read) is
            // applied before the helper decides it has nothing to do: a helper started just for that never starts a
            // model, and must not exit with the command still queued.
            if lock.withLock({ syncRequested || code != nil && codeSyncRequested || rereadRequested != nil }) {
                continue
            }
            guard modelReady() else {
                // Nothing to embed with yet; the app starts another helper once the download is done.
                emitCounts("waiting", ["for": "model"])
                break
            }
            if !newFiles.isEmpty {
                guard run(main, only: newFiles, fresh: fresh) else { break }
                newFiles = left(main, of: newFiles)
                continue
            }
            if (try? main.store.pendingCount()) ?? 0 > 0, lock.withLock({ backfillAllowed }) {
                guard run(main, only: nil, fresh: fresh) else { break }
                if lock.withLock({ syncRequested }) { continue }
            }
            // The code index once the main one has nothing waiting: its own sync (code changes come in a while after
            // they settle), what it just queued at once, the rest under the backfill's rules.
            if let code, (try? main.store.pendingCount()) ?? 1 == 0 || !lock.withLock({ backfillAllowed }) {
                let codeChanges = lock.withLock { () -> (Bool, [String]?) in
                    let requested = codeSyncRequested
                    let paths = codeChangedPaths.map(Array.init)
                    codeSyncRequested = false
                    codeChangedPaths = nil
                    return (requested, paths)
                }
                if codeChanges.0 {
                    sync(code, changedPaths: codeChanges.1, into: &newCode)
                }
                if !newCode.isEmpty {
                    guard run(code, only: newCode) else { break }
                    newCode = left(code, of: newCode)
                    continue
                }
                if (try? code.store.pendingCount()) ?? 0 > 0, lock.withLock({ backfillAllowed }) {
                    guard run(code, only: nil) else { break }
                    if lock.withLock({ syncRequested || codeSyncRequested }) { continue }
                }
            }
            // Once nothing is waiting: the rest of long PDFs and documents, the same way. Only while the person is
            // away: that pass alone keeps the workers on the graphics card at full tilt, and reading results doesn't
            // deserve the fans. The loop comes back after its usual wait; nothing is lost, `read_to` holds the place.
            if lock.withLock({ backfillAllowed }), (try? main.store.pendingCount()) ?? 1 == 0,
               (try? code?.store.pendingCount() ?? 0) ?? 1 == 0, (try? main.store.unfinishedCount().files) ?? 0 > 0 {
                if !RestPacing.mayStart(idle: Idle.seconds(), after: idleWait) {
                    let left = (try? main.store.unfinishedCount()) ?? (files: 0, left: 0)
                    emit(["event": "rest", "waiting": true, "files": left.files, "left": left.left, "done": 0, "total": 0])
                    guard waitUntilIdle() else { break }
                    continue
                }
                guard finishLongFiles() else { break }
                if lock.withLock({ syncRequested || codeSyncRequested }) { continue }
            }
            // Faces of photos indexed before faces were turned on, once everything else is done. The person asked
            // for them: two worker threads run below normal priority, so this does not wait for an idle machine.
            // Resumable: each photo's scan row is its place.
            if let faces, lock.withLock({ backfillAllowed }),
               (try? main.store.pendingCount()) ?? 1 == 0,
               (try? code?.store.pendingCount() ?? 0) ?? 1 == 0,
               (try? main.store.unfinishedCount().files) ?? 0 == 0 {
                faceBackfill(faces)
                if lock.withLock({ syncRequested || codeSyncRequested && code != nil }) { continue }
            }
            if code != nil, lock.withLock({ codeSyncRequested }) { continue }
            pass = [:]   // the pass is over: the next one counts from zero
            emitCounts("idle")
            // Nothing warm to keep around: leave now. Else wait a little for more work.
            guard model.isRunning, waitForWork() else { break }
        }
        finish()
        emit(["event": "exit"])
        return 0
    }

    private func finish() {
        for part in parts { part.indexer.finish() }
        model.close()
    }

    /// New files a run stopped before (a sync or stop came first): kept for the next round. Done: anything still
    /// pending joins the backfill.
    private func left(_ part: Part, of files: Set<Int64>) -> Set<Int64> {
        let yielded = lock.withLock { syncRequested || stopRequested || (part.code && codeSyncRequested) }
        return yielded ? Set((try? part.store.pending(limit: nil, only: files).map(\.id)) ?? []) : []
    }

    /// Scratch folders ($TMPDIR/DigUp-<pid>) of indexing processes that are gone (killed mid-batch).
    private func removeStaleScratchFolders() {
        let temp = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? [] {
            guard name.hasPrefix("DigUp-"), let pid = Int32(name.dropFirst("DigUp-".count)),
                  pid != ProcessInfo.processInfo.processIdentifier, Self.isGone(pid) else { continue }
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name))
        }
    }

    /// No process has this id now.
    private static func isGone(_ pid: Int32) -> Bool {
        #if os(Windows)
        guard let process = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else { return true }
        defer { CloseHandle(process) }
        var code: DWORD = 0
        return GetExitCodeProcess(process, &code) && code != 259   // STILL_ACTIVE
        #else
        return kill(pid, 0) != 0 && errno == ESRCH
        #endif
    }

    /// A part's chosen folders that are there and readable right now; also what `pending` and the counts look at.
    private func availableRoots(_ part: Part) -> [URL] {
        let missing = part.roots.filter { !Arguments.isFolder($0) }
        let unreadable = part.roots.filter { !missing.contains($0) && !Arguments.isReadable($0) }
        let report = (missing.map(\.path), unreadable.map(\.path))
        if unavailable[part.code].map({ $0 != report }) ?? !(missing.isEmpty && unreadable.isEmpty) {
            emit(["event": "missing", "folders": report.0, "unreadable": report.1, "code": part.code])
        }
        unavailable[part.code] = report
        let available = part.roots.filter { !missing.contains($0) && !unreadable.contains($0) }
        part.store.scope = available.map(\.path)
        return available
    }

    /// The bundle's manifest: the chosen roots and a stable collection id. The shell reads it when the person points
    /// at this index; it never rewrites the roots from the current settings, so a bundle that travels keeps its own.
    private func writeManifest() {
        let file = folder.appendingPathComponent("manifest.json")
        var collectionId: String?
        if let data = try? Data(contentsOf: file),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            collectionId = object["collectionId"] as? String
        }
        let object: [String: Any] = [
            "version": 1,
            "collectionId": collectionId ?? UUID().uuidString,
            "roots": main.roots.map(\.path),
            "features": ["tags", "faces"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func sync(_ part: Part, changedPaths: [String]? = nil, into newFiles: inout Set<Int64>) {
        let started = Date()
        defer {
            let took = Date().timeIntervalSince(started)
            lock.withLock { yieldAt = Date() + max(took, 2) }
        }
        do {
            let roots = availableRoots(part)
            // Fast start compares folder dates; it never skips a folder entirely. A scoped sync (the watcher, a file
            // operation, an edit inside DigUp) has no snapshot to trust, so it reconciles its paths normally and then
            // records their new dates.
            var snapshot: [String: Double] = [:]
            if !part.code, changedPaths == nil, !recheck {
                let known = (try? part.store.directoryMtimes(under: Array(stable))) ?? [:]
                // A fast root with no rows (a folder re-added after its rows were pruned) has no snapshot worth
                // trusting: read it once and build the rows and dates together.
                let withRows = stable.filter { (try? part.store.hasFiles(under: $0)) == true }
                for (path, mtime) in known
                    where withRows.contains(where: { path == $0 || FolderSelection.isInside(path, $0) }) {
                    snapshot[path] = mtime
                }
            }
            emit(["event": "scanning", "checked": 0, "code": part.code])
            let summary = try part.indexer.sync(roots, changedPaths: changedPaths, fastRoots: part.code ? [] : stable,
                                                directoryMtimes: snapshot) { progress in
                var event: [String: Any] = ["event": "scanning", "checked": progress.checked, "code": part.code]
                if let root = progress.root { event["root"] = root }
                emit(event)
            }
            // A moved photo keeps its faces and names; a deleted one loses them. A file the index merely left out is
            // still on the disk and keeps them.
            if !part.code, let faces {
                faces.follow(moved: summary.movedPaths.map { ($0.from, $0.to, nil, nil) },
                             removed: summary.removedPaths.filter { !FileManager.default.fileExists(atPath: $0) })
            }
            if !part.code { writeManifest() }
            if summary.queued.count <= newFilesLimit { newFiles.formUnion(summary.queued) }
            // What this sync queued is what the person is waiting for (a folder just added, the first launch): those
            // files read at full speed even while they are at the computer. It outlives the small `newFiles` batch.
            if !part.code { fresh.formUnion(summary.queued) }
            emitCounts("sync", [
                "code": part.code,
                "new": newFiles.count,   // about to be indexed, whatever the power source
                "added": summary.added, "changed": summary.changed, "moved": summary.moved,
                "removed": summary.removed, "unchanged": summary.unchanged,
                "ms": Int(Date().timeIntervalSince(started) * 1000),
                "started": started.timeIntervalSince1970,   // the app checks its sync request came before this
                "left_out": summary.crawl.leftOut,          // chosen folder → reason → files, for the Folders tab
                "empty_roots": summary.emptyRoots,          // there, empty, rows kept: “moved?” or “files deleted”
            ])
        } catch {
            emit(["event": "error", "message": "sync failed: \(error)", "code": part.code])
        }
    }

    /// Embeds a part's pending files (`only` some). False when indexing has to stop (the worker died, or the index was
    /// built with other settings).
    private func run(_ part: Part, only ids: Set<Int64>?, fresh: Set<Int64> = []) -> Bool {
        let started = Date()
        let isNew = ids != nil
        // Cumulative over the pass: what earlier runs did, plus everything pending now (what a sync just added too).
        var soFar = pass[part.code] ?? (done: 0, total: 0)
        soFar.total = max(soFar.total, soFar.done + ((try? part.store.pendingCount()) ?? 0))
        var doneThisRun = 0
        defer { pass[part.code] = (done: soFar.done + doneThisRun, total: soFar.total) }
        do {
            let states = try part.indexer.run(only: ids, fresh: fresh, shouldStop: { [self] in
                lock.withLock {
                    stopRequested || (!isNew && !backfillAllowed) || rereadRequested != nil
                        || Date() >= yieldAt && (syncRequested || part.code && codeSyncRequested)
                }
            }, onEvent: { event in
                doneThisRun = event.done
                soFar.total = max(soFar.total, soFar.done + event.total)
                emit(["event": "file", "new": isNew, "done": soFar.done + event.done, "total": soFar.total,
                      "path": event.path, "kind": event.kind.rawValue, "state": event.state, "seconds": event.seconds,
                      "note": event.note ?? "", "code": part.code])
            })
            if !states.isEmpty {
                emit(["event": "summary", "new": isNew, "states": states, "code": part.code,
                      "ms": Int(Date().timeIntervalSince(started) * 1000)])
            }
            return true
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true, "code": part.code])
            return false
        }
    }

    /// The rest of long files (`Indexer.finishLongFiles`), yielding as the backfill does. False when indexing has to
    /// stop.
    private func finishLongFiles() -> Bool {
        let started = Date()
        do {
            let states = try main.indexer.finishLongFiles(shouldStop: { [self] in
                lock.withLock {
                    stopRequested || !backfillAllowed
                        || !RestPacing.mayStart(idle: Idle.seconds(), after: idleWait)
                        || Date() >= yieldAt && (syncRequested || codeSyncRequested && code != nil)
                }
            }, onStep: { step in
                emit(["event": "rest", "done": step.done, "total": step.total, "files": step.files, "path": step.path,
                      "kind": step.kind.rawValue, "state": step.state, "seconds": step.seconds, "note": step.note ?? ""])
                // A third of the speed: it still finishes, and someone who comes back mid-step doesn't wait for the
                // fans to calm down. Only when the idle gate is on (a script's own pass stays as fast as it was).
                let pause = RestPacing.pause(after: step.seconds, enabled: idleWait > 0)
                if pause > 0 { Thread.sleep(forTimeInterval: pause) }
            })
            if !states.isEmpty {
                emit(["event": "summary", "rest": true, "states": states,
                      "ms": Int(Date().timeIntervalSince(started) * 1000)])
            }
            return true
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true])
            return false
        }
    }

    /// Finds the faces of photos indexed before faces were turned on. Resumable (each photo's scan row is its place);
    /// stops between batches when the person comes back, a sync arrives, or the helper is asked to stop.
    private func faceBackfill(_ faces: FaceStep) {
        let files = (try? main.store.files(under: main.roots.map(\.path))) ?? []
        faces.backfill(files, minSide: main.indexer.minImageSide, shouldStop: { [self] in
            lock.withLock {
                stopRequested || !backfillAllowed
                    || Date() >= yieldAt && (syncRequested || codeSyncRequested && code != nil)
            }
        }, progress: { done, total in
            emit(["event": "faces", "state": "scanning", "done": done, "total": total])
        }, grouped: { groups in
            emit(["event": "faces", "state": "grouped", "groups": groups])
        })
        faces.close()   // the face program's memory goes back while grouping runs
        if faces.needsRegroup,
           let groups = faces.regroup(shouldStop: { [self] in lock.withLock { stopRequested } }) {
            emit(["event": "faces", "state": "grouped", "groups": groups])
        }
    }

    /// Waits for the person to leave the computer, or for something to do. True: the loop goes on (idle now, a sync,
    /// or nothing left to read); false: stop. Unlike `waitForWork`, this doesn't end when `linger` passes: a book's
    /// last pages can wait an afternoon, and the helper holds the index while it waits.
    private func waitUntilIdle() -> Bool {
        while true {
            if lock.withLock({ stopRequested }) { return false }
            if lock.withLock({ syncRequested || codeSyncRequested && code != nil }) { return true }
            if (try? main.store.unfinishedCount().files) ?? 0 == 0 { return true }
            if RestPacing.mayStart(idle: Idle.seconds(), after: idleWait) { return true }
            _ = wake.wait(timeout: .now() + 5)
        }
    }

    /// Waits up to `linger` seconds for something to do. False: time's up, or told to stop.
    ///
    /// Checks for queued work before waiting as well as after each `wake`: a backfill that stopped between batches
    /// still has pending files and the long-file pass still has unfinished ones, so the loop must go straight back
    /// around instead of lingering out and exiting with work left over.
    private func waitForWork() -> Bool {
        let deadline = DispatchTime.now() + linger
        while true {
            let (sync, codeSync, stop, backfill, reread) = lock.withLock {
                (syncRequested, codeSyncRequested, stopRequested, backfillAllowed, rereadRequested != nil)
            }
            if stop { return false }
            // A re-read has to be applied at the top of the loop even when nothing else is queued.
            if sync || codeSync && code != nil || reread { return true }
            if backfill, parts.contains(where: { (try? $0.store.pendingCount()) ?? 0 > 0 })
                || (try? main.store.unfinishedCount().files) ?? 0 > 0 {
                return true
            }
            if wake.wait(timeout: deadline) != .success { return false }
        }
    }

    private func readCommands() {
        while let line = readLine() {
            lock.withLock {
                let command = line.trimmingCharacters(in: .whitespaces)
                if command == "sync" {
                    syncRequested = true
                    changedPaths = nil
                } else if command.hasPrefix("sync code "), let data = command.dropFirst(10).data(using: .utf8),
                          let paths = try? JSONSerialization.jsonObject(with: data) as? [String] {
                    let wasRequested = codeSyncRequested
                    codeSyncRequested = true
                    if !wasRequested { codeChangedPaths = Set(paths) }
                    else if let current = codeChangedPaths { codeChangedPaths = current.union(paths) }
                } else if command.hasPrefix("sync "), let data = command.dropFirst(5).data(using: .utf8),
                          let paths = try? JSONSerialization.jsonObject(with: data) as? [String] {
                    let wasRequested = syncRequested
                    syncRequested = true
                    if !wasRequested { changedPaths = Set(paths) }
                    else if let current = changedPaths { changedPaths = current.union(paths) }
                } else if command.hasPrefix("reread "), let data = command.dropFirst(7).data(using: .utf8),
                          let paths = try? JSONSerialization.jsonObject(with: data) as? [String] {
                    // The same folders are read again: their rows are queued here (in the loop, where the store is
                    // ours), then a scoped sync of each.
                    rereadRequested = (rereadRequested ?? []) + paths
                } else if command == "sync code" {
                    codeSyncRequested = true
                    codeChangedPaths = nil
                } else {
                    switch command {
                    case "stop": stopRequested = true
                    case "backfill on": backfillAllowed = true
                    case "backfill off": backfillAllowed = false
                    case "speed full": speed.set(true)
                    case "speed auto": speed.set(false)
                    default: break
                    }
                }
            }
            wake.signal()
        }
        lock.withLock { stopRequested = true }   // the app went away
        wake.signal()
    }

    /// An event with both indexes' counts: the main one's as they are, the code index's prefixed "code_".
    private func emitCounts(_ event: String, _ extra: [String: Any] = [:]) {
        var fields = extra
        fields["event"] = event
        for part in parts {
            guard let counts = try? part.store.counts() else { continue }
            let prefix = part.code ? "code_" : ""
            var files = 0, searchable = 0, pending = 0
            for states in counts.byKindAndState.values {
                for (state, count) in states {
                    files += count
                    if state == "done" || state == "partial" { searchable += count }
                    if state == "pending" { pending += count }
                }
            }
            fields[prefix + "files"] = files
            fields[prefix + "searchable"] = searchable
            fields[prefix + "pending"] = pending
            fields[prefix + "vectors"] = counts.vectors
            if !part.code { fields["unfinished"] = counts.unfinished }   // long files with pages or chunks left to read
        }
        emit(fields)
    }
}

/// One model for both indexes, started when the first file needs it and closed when the helper is done. The indexers
/// get it as an `Embedder` whose `close` leaves it be, since the other may be using it.
final class SharedEmbedder: @unchecked Sendable {
    private let make: () throws -> any Embedder
    private var model: (any Embedder)?

    init(_ make: @escaping () throws -> any Embedder) {
        self.make = make
    }

    var isRunning: Bool { model != nil }

    func embedder() throws -> any Embedder {
        if model == nil { model = try make() }
        return Kept(model!)
    }

    func close() {
        model?.close()
        model = nil
    }

    private final class Kept: Embedder {
        let model: any Embedder
        init(_ model: any Embedder) { self.model = model }
        var info: WorkerInfo { model.info }
        func embedTexts(_ texts: [String]) throws -> [[Float]] { try model.embedTexts(texts) }
        func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
            try model.embedImages(paths, budget: budget)
        }
        func embedAudio(_ paths: [String]) throws -> [Embedding] { try model.embedAudio(paths) }
        func close() {}
    }
}

/// One JSON object per line on stdout, written straight to the file descriptor (print() would buffer in a pipe).
/// The app may be gone by now (it quit while this helper lingered): a closed pipe is an error to ignore here, not the
/// exception that `write(_:)` raises, which used to crash the helper on its way out.
func emit(_ fields: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
    try? FileHandle.standardOutput.write(contentsOf: data + [0x0A])
}
