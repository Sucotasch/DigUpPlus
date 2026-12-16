import DigUpKit
import Foundation

/// `digup search-service`: the app's searcher as a process, for shells that can't link DigUpKit (the Windows and Linux
/// shell). It keeps the index open and the query encoder warm, so a search while typing costs what it costs
/// in the Mac app (tens of milliseconds), not a process start.
///
/// Protocol: one JSON request per line on stdin, one JSON response per line on stdout, carrying the request's `id`.
///   {"op":"search","q":…,"code":bool,"kinds":[…],"limit":n,"offset":n,"meaning":bool,"prefix_last":bool,
///     "like":path (search by example: that file's vector is the query, ranked by cosine, itself excluded),
///     "tag_expression":[{"name":"People/Helena","op":"and|or|not"},…] (the tag expression, evaluated left to right:
///     the first `not` starts from every scoped file, a leading `or` is `and`; merged before the `q`'s `tag:` words and
///     the legacy `tag`/`tags`; an unknown op or empty name is an error),
///     "by_cosine":bool,"cosine_floor":n,"cosine_ceiling":n,"tier_cutoffs":[visible, weak],
///     "totals":"all" (count `kind_totals` over the whole query, not the filtered page: the window's chips and its
///     page come from one request)}
///       `q`: a quoted span (straight or typographic double quotes) is an exact phrase — its words in that order and
///       adjacent; several spans must all match, loose words as usual, and the meaning vector reads them without the
///       quote marks (`SearchText.quoted`).
///       → {"hits":[…], "strong":n, "total":n, "strong_total":n, "offset":n, "consumed":n, "next_offset":n,
///          "generation":n, "meaning":bool, "kind_counts":{kind:n}, "kind_totals":{kind:n},
///          "section_totals":{filter:n}, "tier_counts":{…}, "tier_cutoffs":[visible, weak],
///          "ms":{"embed":…,"search":…}}
///         `by_cosine` + the band and cutoffs are the window's image layers (the Images filter): the ranking is the
///         best segment's cosine, the band keeps the hidden tail out (a search of its own fetches it), and
///         `tier_counts` counts the whole picture ranking as visible / weak / hidden; `tier_cutoffs` are the ones those
///         layers were cut on (the given pair, or lowered under the query's own top picture), and the list uses them.
///         `section_totals` is what the window's filter chips show — files per filter over the whole query, the same
///         whatever filter this request asked for (`all`, `documents`, `images`, `ocr`, `video`, `audio`).
///         `meaning` false: keyword-only (while typing, or while the encoder isn't ready); `strong`: the strong results
///         in this page (`Searcher.strongCount`, against the whole query's top); `total`/`strong_total`: the whole
///         ranking; `kind_counts`/`kind_totals`: the whole ranking counted by kind (strong and all) — the window's
///         chips must not count the first page; `next_offset` moves by `consumed` ranked files, not by `hits.count`
///         (the shell filters some out); `generation` changes when the index is reloaded. Each hit has the fields of
///         `digup search --json` plus segment_id, modified, size and info.
///   {"op":"embed_ahead","q":…,"code":bool}   → {"ok":true}: embeds and caches the text (the panel sends what's typed so
///                                               far on every keystroke, so the pause's vector is usually ready)
///   {"op":"text","segment":id,"code":bool}    → {"text":…}: the part of a file a hit points at, for the preview
///   {"op":"text","path":…,"loc":part}         → {"text":…}: a document's passage by its number (the preview's pages)
///   {"op":"text","path":…,"ocr":true[,"loc":n]} → {"text":…}: the words OCR read on a picture (or on a scanned
///                                               page `loc`, from 1), for the preview's recognized text
///   {"op":"render","path":…,"kind":"pdf|video|image","loc":n,"pixels":n,"full":bool,"data":bool} → {"image":path,
///                                               "data":base64?}: a JPEG for a preview or a thumbnail (a PDF's page
///                                               `loc`, a video's frame at `loc` seconds, or a picture a web view can't
///                                               show, such as HEIC), made beside the requests (typing never waits on
///                                               one). Up to 512 px it is kept in <index>/previews until the next start;
///                                               above that it comes back as `data` only and no file is left. `full`
///                                               keeps a video frame at the file's own size (saving it), and ignores
///                                               `pixels`; `data` adds a kept JPEG's bytes inline (a copy to the
///                                               clipboard)
///   {"op":"frames","path":…,"mode":"sequence|sheet","start":s,"count":n,"step":"second|evenly","pixels":n,"out":…}
///                                             → {"files":[…],"times":[s…],"frames":n,"ms":n}: stills for a person, on
///                                               their own lane (a second request while one runs is refused): a
///                                               sequence of `0001.jpg…` into `out`, or one contact sheet there.
///                                               "second" stops after the count; "evenly" spans the clip (reads it
///                                               all). Formats the web view can't play are fine — ffmpeg reads.
///   {"op":"visual_groups","paths":[…],"difference":6,"video_difference":22,"duration_tolerance":0.05,
///     "pictures":true,"videos":true,"scan_videos":false,"tag_expression":[…]}
///     → {"groups":[[{path, kind, segment, info, …}, …], …],"computed":n,"pending":n,"video_pending":n,
///     "video_working":bool,"video_failed":n}: the window's look-alike groups (Pictures use Phash256; `difference` is
///     a percentage of the 256 bits. A few missing picture fingerprints are computed per call and kept; a tag
///     expression keeps only members it selects (the cache stays the whole collection's groups and is filtered per
///     request). Videos use stored video fingerprints when `video_difference`/`duration_tolerance` match; `scan_videos`
///     starts the background scan for videos lacking a fingerprint, and `video_pending`/`video_working` report its
///     progress. `pictures`/`videos` limit which kinds are grouped (default true).
///   {"op":"video_fingerprints","scan":true} → {"total":n,"fingerprinted":n,"pending":n,"working":bool,
///     "failed":n}: counts the connected collection's videos and, with `scan`, computes missing video duplicate
///     fingerprints in the background (drained on the next call, so no second SQLite writer is opened).
///   {"op":"reload"}                           → {"ok":true,"vectors":n,"code_vectors":n}: after indexing changed the index
///   {"op":"picture_changed","path":…,"size":n,"mtime":n,"before":{"width":n,"height":n},
///     "after":{"width":n,"height":n},"rotate":n,"flip":"horizontal|vertical"}
///                                              → {"ok":true,"indexed":bool,"faces":n}: a turn, flip or resize of the same
///                                               picture: its row keeps its vectors, words, tags and faces, and the
///                                               faces move by the known geometry (nothing is detected again)
///   {"op":"file_op","kind":"move|delete","items":[{"from":…,"to":…,"inode":"…","device":"…","size":n,"mtime":n}],
///     "reload":bool}                          → {"results":[…],"ok":bool}: the index follows files a shell moved
///                                               or deleted. A move to a folder the crawl reaches re-paths the row (no
///                                               re-embedding); out of them, and a delete, removes it. 64-bit file ids
///                                               come as strings: JSON numbers lose bits above 2^53. `reload` (default
///                                               true) reloads the vectors after the change; a batch of thousands sends
///                                               it false and one `reload` when it's done.
///   {"op":"summaries","code":bool}            → {"roots":[{"path","missing","unreadable","files","indexed","pending",
///                                               "failed","skipped","unfinished","kinds":{kind: n}}]}: what's indexed
///                                               under each chosen folder (each code folder, with `code`)
///   {"op":"folders","roots":[…],"skipped":[…],"types":[…],"code_roots":[…],"code_skipped":[…],"zgate":n} → {"ok":true}: each
///                                               optional; no code folders closes the code index; `zgate` is how far a
///                                               meaning match must stand out from now on (2.0 otherwise)
///   {"op":"prewarm"}                          → {"ok":true}: starts the encoder and loads the vectors in the background
///                                               (the panel opening) and answers at once; a search meanwhile is answered with
///                                               words (`"warming":true`), and {"event":"vectors","state":"ready"} says when
///                                               meaning is back
///   {"op":"status"}                           → {"encoder":"stopped|starting|ready|unavailable","vectors":n,"files":n,
///                                               "searchable":n,"pending":n,"unfinished":n,…}
///   {"op":"quit"}                             → {"ok":true}, then exit
/// The encoder exits after `--encoder-idle` seconds without a query and the vectors are released (as in the app);
/// keyword search keeps working and the next query brings both back. After twice that time the process itself exits
/// (its memory back to the system; a shell starts it again on the next request).
final class SearchService: @unchecked Sendable {   // its state is guarded by `lock`
    private let directory: URL
    private var store: IndexStore
    private var searcher: Searcher
    private var codeStore: IndexStore?
    private var codeSearcher: Searcher?
    /// The face store, opened only when `faces.sqlite` exists: a file move must follow the faces, but must not create
    /// the file for someone who never turned faces on.
    private var faceStore: FaceStore?
    /// People already turned into `People/…` tags once in this process; the first faces question does the rest.
    private var faceTagsSynced = false
    private var roots: [String], skipped: [String], types: Set<String>, codeRoots: [String], codeSkipped: [String]
    /// How far a meaning match must stand out (`Searcher.zGate`), as Settings → Search has it: a request may still
    /// override it, which is what the window's and the panel's own requests do when they try a looser gate.
    private var zGate = 2.0
    private let idleSeconds: Double
    private let log: URL

    private var encoder: (any Embedder)?
    private var encoderState = "stopped"
    private var encoderLoading = false
    /// A background load of the vectors (`prewarm`): a cold disk takes seconds to minutes over 240 MB, and a search
    /// must answer with words meanwhile instead of waiting behind it.
    private var vectorsLoading = false
    private var vectorCache: [String: [Float]] = [:]
    private var lastQuery = Date()
    private var warnedAboutSource = false
    /// Bumped whenever the index is opened again; a page from before a reload must not be mixed with later ones.
    private var generation = 0
    private let lock = NSLock()
    private let output = NSLock()
    /// Renders for previews: two at a time, beside the request loop, each made once per file version.
    private let previews: URL
    /// Grid thumbnails made this session, by file version: a repeated search (or a scroll back) is answered without
    /// reading the database or the original, even while an indexer holds the write lock. Capped: ~1,500 x 30 KB.
    private var thumbnailCache: [String: IndexStore.Thumbnail] = [:]
    private var thumbnailOrder: [String] = []
    private var segmentThumbnailCache: [String: IndexStore.Thumbnail] = [:]
    private var segmentThumbnailOrder: [String] = []
    private static let thumbnailCacheLimit = 1000
    /// Grid thumbnails run on their own connection and thread: rendering a page of pictures must not hold up a search
    /// (the old per-cell render ran beside the request loop for the same reason). One thread, so the store it opens
    /// stays single-threaded like every `IndexStore`.
    private let thumbnailQueue = DispatchQueue(label: "digup.thumbnails", qos: .userInitiated)
    private var laneStore: IndexStore?
    /// The stored 512 px copy, read (and filled) on the per-cell render threads so a later view reads the index, not
    /// the collection disk. One connection, serialized by `previewStoreLock` (two renders at a time).
    private let previewStoreLock = NSLock()
    private var previewStore: IndexStore?
    /// The whole collection's groups for one difference, kept until the index or the chosen folders change: every
    /// search asks for the same groups, and regrouping 4,208 pictures per query would be wasted work.
    private struct GroupCache {
        let difference: Double
        let videoDifference: Double
        let durationTolerance: Double
        let pictures: Bool
        let videos: Bool
        let generation: Int
        let pending: Int
        let groups: [[[String: Any]]]
    }
    private var groupCache: GroupCache?
    /// Video duplicate fingerprints: sixteen-seek extraction runs on its own serial queue, and results are written on
    /// the request loop (one IndexStore thread). `failed` keeps unreadable videos from being retried forever here.
    private struct VideoFingerprintResult: Sendable {
        let id: Int64
        let path: String
        let fingerprint: VideoFingerprint?
    }
    private let videoFingerprintQueue = DispatchQueue(label: "digup.video-fingerprints", qos: .utility)
    private let videoFingerprintLock = NSLock()
    private var videoFingerprintPending: [VideoFingerprintResult] = []
    private var videoFingerprintFailed = Set<Int64>()
    private var videoFingerprintWorking = false
    private var rendered: [String: String] = [:]
    /// The source picture's own size for a rendered key: a page or a frame has none.
    private var renderedSize: [String: (width: Int, height: Int)] = [:]
    /// The keys in the order they were last asked for: the folder is capped, oldest first (see `previewLimit`).
    private var renderedOrder: [String] = []
    private let renderLock = NSLock()
    private let renderSlots = DispatchSemaphore(value: 2)
    /// One extraction (`frames`) at a time: the same disk and the same ffmpeg serve previews, and two runs would only
    /// fight each other.
    private let extractionLock = NSLock()
    private var extracting = false
    /// The most previews kept on disk. Only copies at or below the grid's 512 px live here (~40 KB each, so ~20 MB):
    /// a bigger preview goes back inline and is never written. A 5,000-page book flipped through at the wheel must not
    /// leave half a gigabyte behind until the helper restarts. An evicted picture is rendered again when asked for.
    private static let previewLimit = 512

    init(index: URL, roots: [String], skipped: [String], types: Set<String>, codeRoots: [String],
         codeSkipped: [String], idleSeconds: Double) throws {
        directory = index
        store = try IndexStore(directory: index, file: IndexStore.mainFile)
        self.roots = roots
        self.skipped = skipped
        self.types = types
        self.codeRoots = codeRoots
        self.codeSkipped = codeSkipped
        self.idleSeconds = idleSeconds
        // Only the connected folders are searched: a missing root is "not connected", and its rows must not take
        // ranking places or chip counts. `Searcher` reads the scope when it loads the files, so this goes before it.
        store.scope = roots.filter { path in
            let url = URL(fileURLWithPath: path)
            return Arguments.isFolder(url) && Arguments.isReadable(url)
        }
        store.scopeSkipped = skipped
        searcher = try Searcher(store: store, loadVectors: false)
        log = index.appendingPathComponent("worker-query.log")
        previews = index.appendingPathComponent("previews")
        try? FileManager.default.removeItem(at: previews)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try openCode()
    }

    /// The chosen folders that are there and readable now: a disconnected root is not part of the active collection,
    /// and its rows must not be ranked, counted or grouped.
    private func connectedRoots() -> [String] {
        connected(roots)
    }

    /// Which of these folders are there and readable right now (a missing one is not connected, not an empty one).
    private func connected(_ paths: [String]) -> [String] {
        paths.filter { path in
            let url = URL(fileURLWithPath: path)
            return Arguments.isFolder(url) && Arguments.isReadable(url)
        }
    }

    /// The code index is open while there are code folders: without any, a shell can delete it (Windows won't delete an
    /// open file).
    private func openCode() throws {
        guard !codeRoots.isEmpty else { return }
        let store = try IndexStore(directory: directory, file: IndexStore.codeFile)
        // The code folders follow the same rule as the collection: a folder that isn't there now and an excluded
        // subfolder are not ranked or counted, even when the index still holds their rows.
        store.scope = connected(codeRoots)
        store.scopeSkipped = codeSkipped
        let searcher = try Searcher(store: store, loadVectors: false)
        codeStore = store
        codeSearcher = searcher
    }

    func serve() -> Int32 {
        Thread.detachNewThread { [self] in idleWatch() }
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id: Any = request["id"] ?? NSNull()
            var reply: [String: Any]
            do {
                guard let op = request["op"] as? String else { throw CLIError("no op") }
                if op == "quit" {
                    write(["id": id, "ok": true])
                    lock.withLock { stopEncoder() }
                    return 0
                }
                if op == "render" {
                    // A person paging through pictures is still working: keep the helper (and its previews) alive.
                    lastQuery = Date()
                    renderSlots.wait()
                    let request = UncheckedSendable(request)
                    Thread.detachNewThread { [self] in
                        defer { renderSlots.signal() }
                        var reply: [String: Any]
                        do { reply = try render(request.value) } catch {
                            problem("render: \(request.value["path"] ?? "?") — \(error)")
                            reply = ["ok": false, "error": String("\(error)".prefix(500))]
                        }
                        reply["id"] = request.value["id"] ?? NSNull()
                        write(reply)
                    }
                    continue
                }
                if op == "thumbs" || op == "segment_thumbs" {
                    // A page of pictures, on its own thread and its own database connection: decoding sixty originals
                    // on the request loop made a search typed meanwhile wait minutes behind them.
                    lastQuery = Date()
                    let request = UncheckedSendable(request)
                    thumbnailQueue.async { [self] in
                        var reply: [String: Any]
                        do {
                            let store = try thumbnailsLaneStore()
                            if op == "thumbs" {
                                reply = try thumbnails(paths: request.value["paths"] as? [String] ?? [], in: store)
                            } else {
                                reply = try segmentThumbnails(segments: request.value["segments"] as? [[String: Any]] ?? [],
                                                              in: store)
                            }
                        } catch {
                            reply = ["ok": false, "error": String("\(error)".prefix(500))]
                        }
                        reply["id"] = request.value["id"] ?? NSNull()
                        write(reply)
                    }
                    continue
                }
                if op == "frames" {
                    // Stills can take minutes on a long clip: its own lane, or every search and preview would queue behind
                    // it. One at a time - two extractions would fight for the same disk and the same ffmpeg.
                    let claimed = extractionLock.withLock { () -> Bool in
                        if extracting { return false }
                        extracting = true
                        return true
                    }
                    guard claimed else {
                        var busy: [String: Any] = ["ok": false, "error": "an extraction is already running"]
                        busy["id"] = id
                        write(busy)
                        continue
                    }
                    let request = UncheckedSendable(request)
                    Thread.detachNewThread { [self] in
                        var reply: [String: Any]
                        do { reply = try extractFrames(request.value) } catch {
                            reply = ["ok": false, "error": String("\(error)".prefix(500))]
                        }
                        extractionLock.withLock { extracting = false }
                        reply["id"] = request.value["id"] ?? NSNull()
                        write(reply)
                    }
                    continue
                }
                // The People window's questions: reading groups and names, and the user's confirmations.
                if op.hasPrefix("faces_") {
                    // Settings → Faces: the grouping strictness. Reading it before any scan does not create a face
                    // database; setting it does, because that is the person's explicit choice.
                    if op == "faces_thresholds" || op == "faces_set_thresholds" {
                        let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent(FaceStore.file).path)
                        if !exists, op == "faces_thresholds" {
                            let t = FaceThresholds.defaults
                            reply = ["clustering": t.clustering, "margin": t.clusteringMargin]
                        } else {
                            if faceStore == nil { faceStore = try FaceStore(directory: directory, role: .search) }
                            if op == "faces_set_thresholds" {
                                let clustering = (request["clustering"] as? NSNumber)?.doubleValue
                                let margin = (request["margin"] as? NSNumber)?.doubleValue
                                guard let clustering else { throw CLIError("setting the grouping needs clustering") }
                                try faceStore!.setClustering(clustering, margin: margin)
                            }
                            let t = try faceStore!.thresholds()
                            reply = ["clustering": t.clustering, "margin": t.clusteringMargin]
                        }
                    } else if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(FaceStore.file).path) {
                        switch op {
                        case "faces_status":
                            reply = ["faces": 0, "photos": 0, "scanned": 0, "failed": 0, "groups": 0,
                                     "people": 0, "named_faces": 0, "unnamed_faces": 0]
                        case "faces_groups": reply = ["total": 0, "groups": [Any]()]
                        case "faces_ungrouped": reply = ["faces": [Any]()]
                        case "faces_people": reply = ["people": [Any]()]
                        default: throw CLIError("faces are not on yet")
                        }
                    } else {
                        if faceStore == nil { faceStore = try FaceStore(directory: directory, role: .search) }
                        if !faceTagsSynced {
                            syncAllPersonTags()
                            faceTagsSynced = true
                        }
                        reply = try lock.withLock { try faceOp(op, request, store: faceStore!) }
                        if op == "faces_status", let scanned = (reply["scanned"] as? NSNumber)?.intValue {
                            // Only pictures a face pass will read: a folder with Faces off is not a permanent backlog.
                            let images = (try? store.facePictureCount(under: roots)) ?? 0
                            reply["total"] = images
                            reply["pending"] = max(0, images - scanned)
                        }
                        // A confirmed person is a `People/…` tag; the change is mirrored after the face store accepted it.
                        switch op {
                        case "faces_confirm":
                            let person = (request["person"] as? NSNumber)?.int64Value
                            if let person {
                                // Confirming a face puts the person's tag back even if it was removed from this photo
                                // by hand (the per-file mute), as the People window promises.
                                if let face = (request["face"] as? NSNumber)?.int64Value,
                                   let faceStore, let info = try? faceStore.people().first(where: { $0.id == person }),
                                   let tag = FaceTags.name(of: info),
                                   let record = try? faceStore.faceRecords(ids: [face]).first,
                                   let file = try? store.file(at: record.path) {
                                    try? store.clearFileTagMute(tag, file: file.id)
                                }
                                syncPersonTag(person)
                            }
                        case "faces_name", "faces_not_person", "faces_dissolve":
                            let person = (reply["person"] as? NSNumber)?.int64Value
                                ?? (request["person"] as? NSNumber)?.int64Value
                            if let person { syncPersonTag(person) }
                        case "faces_rename", "faces_tag", "faces_aliases", "faces_assign":
                            if let person = (request["person"] as? NSNumber)?.int64Value { syncPersonTag(person) }
                        case "faces_merge":
                            if let from = (request["from"] as? NSNumber)?.int64Value { syncPersonTag(from) }
                            if let into = (request["into"] as? NSNumber)?.int64Value { syncPersonTag(into) }
                        case "faces_split":
                            if let old = (request["person"] as? NSNumber)?.int64Value { syncPersonTag(old) }
                            if let new = (reply["person"] as? NSNumber)?.int64Value { syncPersonTag(new) }
                        case "faces_ignore", "faces_ignore_group", "faces_restore", "faces_undo",
                             "faces_review_forget":
                            syncAllPersonTags()
                        default: break
                        }
                    }
                } else {
                    reply = try lock.withLock { try handle(op, request) }
                }
            } catch {
                reply = ["ok": false, "error": String("\(error)".prefix(500))]
            }
            reply["id"] = id
            write(reply)
        }
        lock.withLock { stopEncoder() }
        return 0
    }

    /// Mirrors one person into `People/<name>`: the files in their album carry the tag with source `face:<id>`, so a
    /// rename or merge replaces it and a manual `user` row on the same file survives.
    private func syncPersonTag(_ person: Int64) {
        guard let faceStore else { return }
        try? FaceTags.sync(person: person, faces: faceStore, index: store)
    }

    /// The first faces question brings tags to people named before this version; later changes are mirrored per op.
    private func syncAllPersonTags() {
        guard let faceStore else { return }
        try? FaceTags.syncAll(faces: faceStore, index: store)
    }

    /// The people whose tag is this one: a tag-manager rename or delete is their tag's name, not a separate label.
    private func retagPersons(from old: String, to new: String) -> [Int64] {
        guard let faceStore, let people = try? faceStore.people(), let oldKey = IndexStore.tagName(old)?.key else {
            return []
        }
        var ids: [Int64] = []
        for person in people {
            guard let current = FaceTags.name(of: person), IndexStore.tagName(current)?.key == oldKey else { continue }
            try? faceStore.setTagName(person: person.id, new, journal: false)
            ids.append(person.id)
        }
        return ids
    }

    /// The people whose tag is this one, before a manager edit changes it.
    private func personIDsTagged(_ name: String) -> [Int64] {
        guard let faceStore, let people = try? faceStore.people(), let key = IndexStore.tagName(name)?.key else {
            return []
        }
        return people.filter {
            FaceTags.name(of: $0).flatMap { IndexStore.tagName($0)?.key } == key
        }.map(\.id)
    }

    /// A person's own tag name (nil: their default `People/<name>`), by person id, as a JSON-ready dictionary.
    private func personTags(_ ids: [Int64]) -> [String: Any] {
        guard let faceStore, let people = try? faceStore.people() else { return [:] }
        let wanted = Set(ids)
        var out: [String: Any] = [:]
        for person in people where wanted.contains(person.id) { out[String(person.id)] = person.tagName ?? NSNull() }
        return out
    }

    private func personUndoJSON(ids: [Int64], before: [String: Any], after: [String: Any]) -> String {
        let object: [String: Any] = ["ids": ids, "before": before, "after": after]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// The person a tag name belongs to, when it is one: a per-file removal of that tag is a correction to the person.
    private func personTagged(_ name: String) -> Int64? {
        guard let faceStore, let key = IndexStore.tagName(name)?.key, let people = try? faceStore.people() else {
            return nil
        }
        return people.first { FaceTags.name(of: $0).flatMap { IndexStore.tagName($0)?.key } == key }?.id
    }

    /// The face store, if faces have ever been used here; nil otherwise (and no `faces.sqlite` is created).
    private func openedFaceStore() -> FaceStore? {
        if faceStore == nil {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(FaceStore.file).path) else { return nil }
            faceStore = try? FaceStore(directory: directory, role: .search)
        }
        return faceStore
    }

    private func handle(_ op: String, _ request: [String: Any]) throws -> [String: Any] {
        switch op {
        case "search":
            // `tag:Name` words are a hard constraint, not part of the meaning: they are taken out before the
            // encoder sees the query, and the tag expression (chips, `tag:` words, legacy `tag`/`tags`) restricts the
            // page to its pool. Code search ignores tags entirely.
            let explicit = try tagExpressionTerms(request)
            let parsed = SearchText.tagTerms(request["q"] as? String ?? "")
            let text = parsed.text
            let code = request["code"] as? Bool ?? false
            let legacy = legacyTagTerms(request)
            let terms = code ? [] : explicit + parsed.terms + legacy
            let kinds = (request["kinds"] as? [String]).map { Set($0.compactMap(FileKind.init(rawValue:))) }
            let limit = request["limit"] as? Int ?? 40
            let offset = request["offset"] as? Int ?? 0
            let wantMeaning = request["meaning"] as? Bool ?? true
            let prefixLast = request["prefix_last"] as? Bool ?? false
            // Dev knobs and the window's image layers; ordinary requests use the gate Settings → Search sets.
            let zGate = (request["zgate"] as? NSNumber)?.doubleValue ?? self.zGate
            let byCosine = request["by_cosine"] as? Bool ?? false
            let section = SearchSection(rawValue: request["section"] as? String ?? "") ?? .none
            let cosineFloor = (request["cosine_floor"] as? NSNumber)?.doubleValue
            let cosineCeiling = (request["cosine_ceiling"] as? NSNumber)?.doubleValue
            let tierThresholds = (request["tier_cutoffs"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let started = Date()
            var vector: [Float]?
            var warning: String?
            var warming = false
            // Search by example ("Find similar"): the reference file's own vector is the query, ranked by cosine.
            // The reference is in its own results, first (cosine 1.0): it is what the person asked about, and it is
            // the picture its look-alikes fold under. The vectors are already in memory: nothing re-embeds.
            var likeFile: Int64?
            if let path = request["like"] as? String, !path.isEmpty {
                // Loud on failure: a silent fallback here would run a keyword search over the field's
                // "similar: <name>" text and pass junk off as visual matches.
                guard let record = try? store.file(at: path), record.id > 0 else {
                    throw CLIError("the reference isn't in the index any more: \(path)")
                }
                likeFile = record.id
                guard let reference = searcher.vector(forFile: record.id) else {
                    throw CLIError("the reference's vectors aren't in the index: \(path)")
                }
                vector = reference
            } else if wantMeaning, !text.isEmpty {
                // The vectors are still loading (`prewarm` on a cold start): words now, and the window searches again
                // when they're in, rather than holding every request behind the load.
                if !code && !searcher.vectorsLoaded {
                    warming = true
                    startLoadingVectors()
                } else {
                    vector = self.vector(for: text, code: code)
                    // The model itself may still be loading beside the request loop: words now, and the encoder's
                    // "ready" event searches again (the vectors' one when both were cold).
                    if vector == nil, encoderLoading { warming = true }
                    // Vectors from another model or runtime must never meet: keyword-only then, and say so once.
                    if vector != nil, let indexed = (code ? codeSearcher : searcher)?.vectorSource,
                       let source = encoder?.info.vectorSource, indexed != source {
                        vector = nil
                        if !warnedAboutSource {
                            warning = "meaning search is off: the index was built with \(indexed), the encoder is \(source)"
                            warnedAboutSource = true
                        }
                    }
                }
            }
            let embedded = Date()
            let page: SearchPage
            if code {
                guard let codeSearcher else {
                    return ["hits": [], "strong": 0, "total": 0, "strong_total": 0, "offset": 0, "consumed": 0,
                            "next_offset": 0, "generation": generation, "meaning": false,
                            "kind_counts": [:], "kind_totals": [:], "section_totals": [:]]
                }
                page = try codeSearcher.page(text, queryVector: vector, limit: limit, offset: offset,
                                             zGate: zGate, prefixLast: prefixLast)
            } else if text.isEmpty, !terms.isEmpty, likeFile == nil {
                // A tag click or `tag:Name` alone is a filter, not a query: no encoder, no vectors, newest first.
                page = try searcher.tagged(terms, kinds: kinds, section: section, limit: limit, offset: offset)
            } else {
                page = try searcher.page(likeFile != nil ? "" : text, queryVector: vector, kinds: kinds,
                                         section: section, limit: limit, offset: offset, zGate: zGate,
                                         prefixLast: prefixLast, cosineFloor: cosineFloor,
                                         cosineCeiling: cosineCeiling,
                                         byCosine: byCosine || likeFile != nil, tierThresholds: tierThresholds,
                                         totalsAll: request["totals"] as? String == "all", tagTerms: terms)
            }
            let hits = page.hits.filter {
                if code {
                    return FolderSelection.isSearched($0.path, folders: codeRoots, skipped: codeSkipped)
                        && FileManager.default.fileExists(atPath: $0.path)
                }
                return FolderSelection.isSearched($0.path, folders: roots, skipped: skipped)
                    && !types.contains(($0.path as NSString).pathExtension.lowercased())
                    && FileManager.default.fileExists(atPath: $0.path)
            }
            var kindCounts: [String: Int] = [:]
            var kindTotals: [String: Int] = [:]
            for (kind, count) in page.kindCounts { kindCounts[kind.rawValue] = count }
            for (kind, count) in page.kindTotals { kindTotals[kind.rawValue] = count }
            var reply: [String: Any] = [
                "hits": hits.map(hitFields), "strong": strongCount(hits, top: page.topScore), "total": page.total,
                "strong_total": page.strong, "offset": page.offset, "consumed": page.consumed,
                "next_offset": min(page.offset + page.consumed, page.total), "generation": generation,
                "meaning": vector != nil && likeFile == nil, "kind_counts": kindCounts, "kind_totals": kindTotals,
                "ms": ["embed": Int(embedded.timeIntervalSince(started) * 1000),
                       "search": Int(Date().timeIntervalSince(embedded) * 1000)],
            ]
            if let tierCounts = page.tierCounts { reply["tier_counts"] = tierCounts }
            if let cutoffs = page.tierCutoffs { reply["tier_cutoffs"] = cutoffs }
            reply["section_totals"] = page.sectionTotals
            if let warning { reply["warning"] = warning }
            if warming { reply["warming"] = true }
            return reply
        case "embed_ahead":
            _ = vector(for: request["q"] as? String ?? "", code: request["code"] as? Bool ?? false)
            return ["ok": true]
        case "text":
            let code = request["code"] as? Bool ?? false
            // The words OCR read on a picture (or a scanned page): the preview's recognized text.
            if request["ocr"] as? Bool == true, let path = request["path"] as? String {
                guard !code else { throw CLIError("the recognized text is for the main index") }
                let part = (request["loc"] as? NSNumber)?.intValue
                return ["text": try searcher.ocrText(ofFile: path, part: part) ?? NSNull()]
            }
            // A book's passage by its number, for turning pages where no search result points at it.
            if let path = request["path"] as? String, let part = (request["loc"] as? NSNumber)?.intValue {
                guard !code else { throw CLIError("a passage by number is for the main index") }
                return ["text": try searcher.text(ofFile: path, part: part) ?? NSNull()]
            }
            guard let segment = (request["segment"] as? NSNumber)?.int64Value else { throw CLIError("which segment?") }
            return ["text": try (code ? codeSearcher : searcher)?.text(ofSegment: segment) ?? NSNull()]
        case "reload":
            try reload()
            return ["ok": true, "vectors": searcher.vectorCount, "code_vectors": codeSearcher?.vectorCount ?? 0]
        case "picture_changed":
            // A turn, flip or resize: the same picture, so its row and faces keep their words, vectors, tags, names and
            // groups. The index is told the new size/date/pixels instead of reading the file again; faces move by the
            // known geometry instead of being detected again.
            guard let path = request["path"] as? String, !path.isEmpty else { throw CLIError("which picture changed?") }
            guard let after = request["after"] as? [String: Any],
                  let width = (after["width"] as? NSNumber)?.intValue,
                  let height = (after["height"] as? NSNumber)?.intValue, width > 0, height > 0 else {
                throw CLIError("picture_changed needs the picture's new width and height")
            }
            let before = request["before"] as? [String: Any]
            let beforeWidth = (before?["width"] as? NSNumber)?.intValue ?? width
            let beforeHeight = (before?["height"] as? NSNumber)?.intValue ?? height
            let size = (request["size"] as? NSNumber)?.int64Value ?? 0
            let mtime = (request["mtime"] as? NSNumber)?.doubleValue ?? 0
            let rotate = (request["rotate"] as? NSNumber)?.intValue ?? 0
            let flip = request["flip"] as? String
            let touched = try store.touch(path, size: size, mtime: mtime, inode: u64(request["inode"]),
                                          device: u64(request["device"]), width: width, height: height)
            let faces = try openedFaceStore()?.transformed(
                path: path, size: size, mtime: Int64(mtime), before: (width: beforeWidth, height: beforeHeight),
                after: (width: width, height: height), rotate: rotate, flip: flip) ?? 0
            return ["ok": true, "indexed": touched, "faces": faces]
        case "file_op":
            guard request["code"] as? Bool != true else { throw CLIError("file operations are for the main index") }
            let kind = request["kind"] as? String ?? ""
            guard kind == "move" || kind == "delete" || kind == "tags" else {
                throw CLIError("unknown file_op kind \(kind)")
            }
            if kind == "tags" {
                let action = request["action"] as? String ?? "edit"
                if action == "undo" {
                    guard let undone = try store.undoTagEdit() else {
                        return ["ok": true, "kind": "tags", "undone": NSNull()]
                    }
                    let people = (try? JSONSerialization.jsonObject(with: Data(undone.persons.utf8))) as? [String: Any]
                    let ids = (people?["ids"] as? [NSNumber])?.map(\.int64Value) ?? []
                    let before = people?["before"] as? [String: Any] ?? [:]
                    let after = people?["after"] as? [String: Any] ?? [:]
                    if let faceStore = openedFaceStore() {
                        let current = personTags(ids)
                        guard (current as NSDictionary).isEqual(after as NSDictionary) else {
                            throw CLIError("a person's tag changed after that edit, so nothing was undone")
                        }
                        // Compared before the tag rows change: a conflict must leave everything as it was.
                        try store.restoreTags(undone.tags)
                        for (id, tag) in before {
                            guard let person = Int64(id) else { continue }
                            try faceStore.setTagName(person: person, tag as? String, journal: false)
                        }
                    } else {
                        try store.restoreTags(undone.tags)
                    }
                    try store.dropTagEdit(id: undone.id)
                    return ["ok": true, "kind": "tags", "undone": undone.detail]
                }
                if action == "mute_suggestion" {
                    var results: [[String: Any]] = []
                    for item in request["items"] as? [[String: Any]] ?? [] {
                        let path = item["path"] as? String ?? ""
                        guard let row = try store.file(at: path), let term = item["term"] as? String else { continue }
                        try store.mutePromptTerm(file: row.id, term: term)
                        results.append(["path": path, "ok": true])
                    }
                    return ["ok": true, "kind": "tags", "results": results]
                }
                if action == "rename" {
                    guard let from = request["from"] as? String, let to = request["to"] as? String else {
                        throw CLIError("a rename needs from and to")
                    }
                    let keys = [from, to]
                    let beforeTags = try store.snapshotTags(names: keys)
                    let ids = personIDsTagged(from)
                    let beforePeople = personTags(ids)
                    let persons = retagPersons(from: from, to: to)
                    try store.renameTag(from, to: to)
                    try store.logTagEdit(operation: "rename", detail: "\(from) → \(to)",
                                         before: beforeTags, after: try store.snapshotTags(names: keys),
                                         persons: personUndoJSON(ids: ids, before: beforePeople, after: personTags(ids)))
                    for person in persons { syncPersonTag(person) }
                    return ["ok": true, "kind": "tags", "results": [["from": from, "to": to, "ok": true]]]
                }
                if action == "delete" {
                    guard let name = request["name"] as? String else { throw CLIError("a delete needs a name") }
                    // Deleting a person's tag turns their tag off; the faces and the name stay. Deleting an imported
                    // tag mutes it, so the next scan does not bring it back.
                    let beforeTags = try store.snapshotTags(names: [name])
                    let ids = personIDsTagged(name)
                    let beforePeople = personTags(ids)
                    let persons = retagPersons(from: name, to: "")
                    try store.deleteTag(name)
                    try store.logTagEdit(operation: "delete", detail: name,
                                         before: beforeTags, after: try store.snapshotTags(names: [name]),
                                         persons: personUndoJSON(ids: ids, before: beforePeople, after: personTags(ids)))
                    for person in persons { syncPersonTag(person) }
                    return ["ok": true, "kind": "tags", "results": [["name": name, "ok": true]]]
                }
                var results: [[String: Any]] = []
                var faceRejects: [(person: Int64, path: String)] = []
                for item in request["items"] as? [[String: Any]] ?? [] {
                    let path = item["path"] as? String ?? ""
                    guard let row = try store.file(at: path) else {
                        results.append(["path": path, "ok": true, "index": "missing"])
                        continue
                    }
                    if let add = item["add"] as? [String] { try store.addTags(add, toFile: row.id) }
                    if let remove = item["remove"] as? [String] {
                        let existing = try store.tags(ofFile: row.id)
                        for name in remove {
                            let source = existing.first {
                                IndexStore.tagName($0.name)?.key == IndexStore.tagName(name)?.key
                            }?.source
                            if let source, source.hasPrefix("face:"), let person = Int64(source.dropFirst(5)),
                               openedFaceStore() != nil {
                                // The tag is the person's: removing it from a photo means "not this person", which
                                // the face store remembers and the person's album follows.
                                faceRejects.append((person, path))
                            } else {
                                if let person = personTagged(name) { faceRejects.append((person, path)) }
                                try store.removeTags([name], fromFile: row.id, source: source ?? "user")
                            }
                        }
                    }
                    results.append(["path": path, "ok": true])
                }
                for reject in faceRejects {
                    guard let faceStore = openedFaceStore() else { continue }
                    try faceStore.reject(person: reject.person, onPath: reject.path)
                    syncPersonTag(reject.person)
                }
                return ["ok": true, "kind": "tags", "results": results]
            }
            var changed = false
            var results: [[String: Any]] = []
            // The face store is kept by path: a moved photo's faces move with it, a deleted one's go. Collected here
            // and applied once after the index batch, in the face store's own transaction.
            var faceMoved: [(from: String, to: String, size: Int64?, mtime: Int64?)] = []
            var faceRemoved: [String] = []
            // A destination folder is judged once per request, not once per file: a batch lands in a handful of them.
            var walkedFolders: [String: Bool] = [:]
            // One commit for the whole batch (thousands of moves are thousands of fsyncs otherwise). Each file still
            // runs in its own savepoint inside it: one that's gone or busy undoes only itself and doesn't stop the others.
            try store.batch {
            for item in request["items"] as? [[String: Any]] ?? [] {
                let from = item["from"] as? String ?? ""
                do {
                    // The row the search showed; a file changed or deleted since then has none. Its face rows can
                    // still be there (an older sync left them): they follow the file just the same.
                    guard let row = try store.file(at: from) else {
                        if kind == "delete" {
                            faceRemoved.append(from)
                        } else if let to = item["to"] as? String, !to.isEmpty,
                                  isCrawled(to, folders: &walkedFolders) {
                            faceMoved.append((from: from, to: to, size: (item["size"] as? NSNumber)?.int64Value,
                                              mtime: (item["mtime"] as? NSNumber).map { Int64($0.doubleValue) }))
                        } else {
                            faceRemoved.append(from)
                        }
                        results.append(["from": from, "ok": true, "index": "missing"])
                        continue
                    }
                    if kind == "delete" {
                        try store.delete(row.id)
                        faceRemoved.append(from)
                        changed = true
                        results.append(["from": from, "ok": true, "index": "removed"])
                        continue
                    }
                    guard let to = item["to"] as? String, !to.isEmpty else {
                        throw CLIError("a move needs a destination")
                    }
                    if isCrawled(to, folders: &walkedFolders) {
                        // A row left at the destination by a file that's gone would keep the path taken.
                        if let stale = try store.file(at: to), stale.id != row.id { try store.delete(stale.id) }
                        try store.move(row.id, to: to, inode: u64(item["inode"]), device: u64(item["device"]),
                                       size: (item["size"] as? NSNumber)?.int64Value,
                                       mtime: (item["mtime"] as? NSNumber)?.doubleValue)
                        faceMoved.append((from: from, to: to, size: (item["size"] as? NSNumber)?.int64Value,
                                          mtime: (item["mtime"] as? NSNumber).map { Int64($0.doubleValue) }))
                        changed = true
                        results.append(["from": from, "to": to, "ok": true, "index": "moved"])
                    } else {
                        // Outside the folders the crawl walks: the file isn't searchable there.
                        try store.delete(row.id)
                        faceRemoved.append(from)
                        changed = true
                        results.append(["from": from, "to": to, "ok": true, "index": "removed"])
                    }
                } catch {
                    results.append(["from": from, "ok": false, "error": String("\(error)".prefix(300))])
                }
            }
            }
            // The index rows have moved or gone; the face rows follow. A failure here costs the faces, never the files,
            // and the next scan/prune settles it.
            if !faceMoved.isEmpty || !faceRemoved.isEmpty {
                _ = try? openedFaceStore()?.follow(moved: faceMoved, removed: faceRemoved)
            }
            // `ok` is for the request as a whole: the shell turns `ok: false` into one error for every file in it, which
            // would hide the files that did follow. Each file's own answer is in `results`.
            var reply: [String: Any] = ["results": results, "ok": true,
                                        "failed": results.filter { ($0["ok"] as? Bool) == false }.count]
            // The vectors in memory still say the old paths; without them loaded there's nothing to fix. A batch
            // reloads once at its end (`reload: false`).
            let reloadVectors = request["reload"] as? Bool ?? true
            if changed, reloadVectors, searcher.vectorsLoaded {
                do { try reload() } catch {
                    reply["ok"] = false
                    reply["error"] = "the index changed, but the search couldn't reload it: \(error)"
                }
            }
            return reply
        case "summaries":
            let code = request["code"] as? Bool ?? false
            return ["roots": (code ? codeRoots : roots).map { summary(of: $0, in: code ? codeStore : store) },
                    "generation": generation]
        case "tags":
            guard let path = request["path"] as? String, !path.isEmpty else { throw CLIError("which file?") }
            let tags = try store.tags(ofFileAt: path)
            var info: [String: String] = [:]
            try store.db.query("SELECT info FROM files WHERE path = ?", [.text(path)]) {
                if let json = $0.text(0)?.data(using: .utf8) {
                    info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
                }
            }
            var ai: [String: String] = [:]
            for key in ["ai_source", "ai_positive", "ai_negative", "ai_params"] {
                if let value = info[key] { ai[String(key.dropFirst(3))] = value }
            }
            let file = try store.file(at: path)
            let muted = file.map { (try? store.promptMutedTerms(file: $0.id)) ?? [] } ?? []
            let suggested = suggestedTags(info["ai_positive"]).filter {
                !muted.contains(IndexStore.tagName($0)?.key ?? $0.lowercased())
            }
            return ["tags": tags.map { ["name": $0.name, "source": $0.source] },
                    "suggested": suggested, "ai": ai]
        case "tag_counts":
            return ["tags": try store.tagCounts().map {
                ["name": $0.name, "count": $0.count, "sources": $0.sources] as [String: Any]
            }]
        case "folders":
            if let value = request["roots"] as? [String] { roots = value.map { Arguments.folderURL($0).path } }
            if let value = request["skipped"] as? [String] { skipped = value.map { Arguments.folderURL($0).path } }
            if let value = request["types"] as? [String] { types = IndexOptions.extensions(value.joined(separator: ",")) }
            if let value = request["code_roots"] as? [String] { codeRoots = value.map { Arguments.folderURL($0).path } }
            if let value = request["code_skipped"] as? [String] { codeSkipped = value.map { Arguments.folderURL($0).path } }
            groupCache = nil   // which pictures are connected, and therefore in the groups, may have changed
            let scope = connectedRoots()
            // A skipped subfolder inside a connected root (or one let back in): counting and the hit filter follow at
            // once, with no reload — only the path list is cached, not the skip decision.
            store.scopeSkipped = skipped
            if store.scope != scope {
                // A root was added/removed or came back: the searcher's file paths and the SQL scope follow.
                store.scope = scope
                try reload()
            }
            // Settings → Search: the gate the panel's and the window's ordinary requests use from now on.
            if let value = request["zgate"] as? NSNumber { zGate = value.doubleValue }
            if codeRoots.isEmpty {
                codeSearcher = nil
                codeStore = nil
            } else if codeSearcher == nil {
                try openCode()
            }
            return ["ok": true]
        case "prewarm":
            lastQuery = Date()
            startEncoderInBackground()
            startLoadingVectors()
            return ["ok": true, "encoder": encoderState, "vectors": searcher.vectorsLoaded ? searcher.vectorCount : 0]
        case "visual_groups":
            // The window's look-alike line (Find similar, the Images/Video chips, and All files). With `all`, the
            // groups are the whole connected collection's, so a result that contains one member can show the whole
            // available group; the window puts the best-ranked member on screen as the head. `pictures`/`videos`
            // (default true) pick which kinds take part: pictures use Phash256 and `difference`, videos use
            // `video_fingerprint` (sampled frame pHash + duration guard) and `video_difference`/`duration_tolerance`.
            // Missing video fingerprints are computed in the background only when `scan_videos` asks; the window
            // polls while it runs.
            let difference = request["difference"] as? Double ?? 6
            let videoDifference = (request["video_difference"] as? NSNumber)?.doubleValue
                ?? VideoFingerprint.defaultMaximumDifference
            let durationTolerance = (request["duration_tolerance"] as? NSNumber)?.doubleValue
                ?? VideoFingerprint.defaultDurationTolerance
            let pictures = request["pictures"] as? Bool ?? true
            let videos = request["videos"] as? Bool ?? true
            let scanVideos = request["scan_videos"] as? Bool == true
            let wholeCollection = request["all"] as? Bool == true
            drainVideoFingerprintResults(into: store)
            let filterTerms = try tagExpressionTerms(request) + legacyTagTerms(request)
            let allowed = filterTerms.isEmpty ? nil
                : try searcher.paths(of: try searcher.tagSet(filterTerms))
            if wholeCollection, let cached = groupCache, cached.difference == difference,
               cached.videoDifference == videoDifference, cached.durationTolerance == durationTolerance,
               cached.pictures == pictures, cached.videos == videos,
               cached.generation == generation, cached.pending == 0 {
                return ["groups": filterGroups(cached.groups, to: allowed), "computed": 0, "pending": 0,
                        "video_pending": 0, "video_working": false, "video_failed": 0]
            }
            let paths: [String]
            if !pictures {
                paths = []
            } else if wholeCollection {
                // Only the connected folders: a missing root is not part of the active collection. Existence is not
                // checked here (11k `fileExists` calls on the HDD took seconds); a file deleted since indexing shows
                // its kind's icon if its group is opened, and the result page's own filter still drops it.
                paths = try store.pictureFiles().filter {
                    FolderSelection.isSearched($0.path, folders: roots, skipped: skipped)
                }.map(\.path)
            } else {
                paths = (request["paths"] as? [String] ?? []).filter { allowed?.contains($0) ?? true }
            }
            var hashes = try store.phashes(for: paths)
            // Missing picture fingerprints: a fixed number a call, on a few threads (about a second), kept for next time.
            var wanted: [(id: Int64, path: String)] = []
            for path in paths where hashes[path] == nil {
                guard let file = try store.file(at: path), file.kind == .image || file.kind == .screenshot
                else { continue }
                wanted.append((file.id, path))
            }
            let budget = Array(wanted.prefix(48))
            let computedHashes = PhashBulk.compute(budget.map(\.path), threads: 4)
            for (id, path) in budget {
                guard let fingerprint = computedHashes[path] else { continue }
                try? store.setPhash(fingerprint, file: id)
                hashes[path] = fingerprint
            }
            let computed = computedHashes.count
            // `pending`: pictures that still have no fingerprint and that this call made progress on (a picture no
            // reader can open would otherwise look pending for ever); the window's "Group the rest" stays while there
            // are some.
            let pending = computed > 0 ? paths.filter { hashes[$0] == nil }.count : 0
            let grouped = LookalikeGroups.group(paths: paths, hashes: hashes, difference: difference)

            // Videos: only indexed rows with a stored video fingerprint can be grouped now; missing ones wait for the
            // background scan (`scan_videos`), so a search request never blocks on sixteen seeks per video.
            let videoFiles: [FileRecord]
            if !videos {
                videoFiles = []
            } else if wholeCollection {
                videoFiles = try store.videoFiles().filter {
                    FolderSelection.isSearched($0.path, folders: roots, skipped: skipped)
                }
            } else {
                videoFiles = (request["paths"] as? [String] ?? []).compactMap { path in
                    guard let file = try? store.file(at: path), file.kind == .video,
                          allowed?.contains(path) ?? true else { return nil }
                    return file
                }
            }
            var videoHashes: [String: VideoFingerprint] = [:]
            for file in videoFiles { if let fingerprint = file.videoFingerprint { videoHashes[file.path] = fingerprint } }
            videoFingerprintLock.lock()
            let failedIds = videoFingerprintFailed
            let wasWorking = videoFingerprintWorking
            videoFingerprintLock.unlock()
            let missingVideos = videoFiles.filter {
                videoHashes[$0.path] == nil && !failedIds.contains($0.id)
            }
            if scanVideos, !missingVideos.isEmpty, !wasWorking {
                startVideoFingerprints(missingVideos.map { (id: $0.id, path: $0.path) })
            }
            let videoGroups = VideoDuplicates.groups(paths: videoFiles.map(\.path), fingerprints: videoHashes,
                                                      maximumDifference: videoDifference,
                                                      durationTolerance: durationTolerance)
            videoFingerprintLock.lock()
            let videoWorking = videoFingerprintWorking
            let failed = videoFiles.filter { failedIds.contains($0.id) }.count
            videoFingerprintLock.unlock()
            let videoPending = missingVideos.count
            guard wholeCollection else {
                let allGroups: [[String]] = grouped + videoGroups.map(\.paths)
                return ["groups": allGroups, "computed": computed, "pending": pending,
                        "video_pending": videoPending, "video_working": videoWorking, "video_failed": failed]
            }
            // The whole group's rows, not only the paths: a member the query did not rank is still part of the group
            // it opens, and the window needs its kind, size, date and picture facts. Videos carry their own kind and
            // a frame segment so the normal cells, preview and file operations treat them as videos.
            var hits: [String: [String: Any]] = [:]
            for group in grouped {
                for path in group where hits[path] == nil {
                    guard let file = try? store.file(at: path) else { continue }
                    var hit: [String: Any] = ["path": path, "kind": file.kind.rawValue, "segment": "image",
                                              "modified": file.mtime, "size": file.size]
                    if let info = try? store.info(of: file.id) { hit["info"] = info }
                    hits[path] = hit
                }
            }
            let videoByPath = Dictionary(uniqueKeysWithValues: videoFiles.map { ($0.path, $0) })
            for group in videoGroups {
                for path in group.paths where hits[path] == nil {
                    guard let file = videoByPath[path] else { continue }
                    var hit: [String: Any] = ["path": path, "kind": "video", "segment": "frame",
                                              "modified": file.mtime, "size": file.size]
                    if let info = try? store.info(of: file.id) { hit["info"] = info }
                    hits[path] = hit
                }
            }
            let hitGroups = grouped.map { $0.compactMap { hits[$0] } }
                + videoGroups.map { group in group.paths.compactMap { hits[$0] } }
            if pending == 0, videoPending == 0, !videoWorking {
                groupCache = GroupCache(difference: difference, videoDifference: videoDifference,
                                        durationTolerance: durationTolerance, pictures: pictures, videos: videos,
                                        generation: generation, pending: 0, groups: hitGroups)
            } else {
                groupCache = nil
            }
            return ["groups": filterGroups(hitGroups, to: allowed), "computed": computed, "pending": pending,
                    "video_pending": videoPending, "video_working": videoWorking, "video_failed": failed]
        case "video_fingerprints":
            drainVideoFingerprintResults(into: store)
            let scan = request["scan"] as? Bool == true
            let videos = try store.videoFiles().filter {
                FolderSelection.isSearched($0.path, folders: roots, skipped: skipped)
            }
            let present = Set(videos.compactMap { $0.videoFingerprint == nil ? nil : $0.path })
            videoFingerprintLock.lock()
            let failedIds = videoFingerprintFailed
            let wasWorking = videoFingerprintWorking
            videoFingerprintLock.unlock()
            let missing = videos.filter { $0.videoFingerprint == nil && !failedIds.contains($0.id) }
            if scan, !missing.isEmpty, !wasWorking {
                startVideoFingerprints(missing.map { (id: $0.id, path: $0.path) })
            }
            videoFingerprintLock.lock()
            let working = videoFingerprintWorking
            videoFingerprintLock.unlock()
            return ["total": videos.count, "fingerprinted": present.count, "pending": missing.count,
                    "working": working, "failed": videos.filter { failedIds.contains($0.id) }.count]
        case "status":
            var reply: [String: Any] = ["encoder": encoderState, "vectors": searcher.vectorsLoaded ? searcher.vectorCount : 0,
                                        "code_vectors": codeSearcher?.vectorsLoaded == true ? codeSearcher!.vectorCount : 0,
                                        "index": store.file.path]
            // What's in the index, as the index helper counts it: a shell knows it before any indexing runs.
            if let counts = try? store.counts() {
                var files = 0, searchable = 0, pending = 0
                for states in counts.byKindAndState.values {
                    for (state, count) in states {
                        files += count
                        if state == "done" || state == "partial" { searchable += count }
                        if state == "pending" { pending += count }
                    }
                }
                reply.merge(["files": files, "searchable": searchable, "pending": pending, "unfinished": counts.unfinished]) { $1 }
            }
            reply["generation"] = generation
            return reply
        default:
            throw CLIError("unknown op \(op)")
        }
    }

    /// Writes fingerprints finished on the video queue into the database. The path check guards against rows replaced
    /// or removed while the background pass was reading them.
    private func drainVideoFingerprintResults(into store: IndexStore) {
        videoFingerprintLock.lock()
        let results = videoFingerprintPending
        videoFingerprintPending.removeAll()
        videoFingerprintLock.unlock()
        for result in results {
            if let fingerprint = result.fingerprint {
                if let row = try? store.file(result.id), row.path == result.path {
                    try? store.setVideoFingerprint(fingerprint, file: result.id)
                    groupCache = nil   // the video's duplicate group changed
                }
            } else {
                videoFingerprintLock.lock()
                videoFingerprintFailed.insert(result.id)
                videoFingerprintLock.unlock()
            }
        }
    }

    /// Runs the sixteen-seek video fingerprint extraction off the request loop. Results are drained and stored on the
    /// next `visual_groups` request, so no second SQLite writer is opened.
    private func startVideoFingerprints(_ jobs: [(id: Int64, path: String)]) {
        videoFingerprintLock.lock()
        if videoFingerprintWorking {
            videoFingerprintLock.unlock()
            return
        }
        videoFingerprintWorking = true
        videoFingerprintLock.unlock()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-video-fingerprints-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        videoFingerprintQueue.async { [self] in
            defer { try? FileManager.default.removeItem(at: scratch) }
            for job in jobs {
                let fingerprint = try? VideoFingerprint.make(of: URL(fileURLWithPath: job.path), scratch: scratch)
                videoFingerprintLock.lock()
                videoFingerprintPending.append(VideoFingerprintResult(id: job.id, path: job.path,
                                                                      fingerprint: fingerprint))
                videoFingerprintLock.unlock()
            }
            videoFingerprintLock.lock()
            videoFingerprintWorking = false
            videoFingerprintLock.unlock()
        }
    }

    /// The request's `tag_expression` (the window's chips): a list of {name, op}. Unknown operators and empty names
    /// are refused loudly rather than dropped; a missing op is `and`.
    private func tagExpressionTerms(_ request: [String: Any]) throws -> [TagTerm] {
        guard let raw = request["tag_expression"] else { return [] }
        guard let list = raw as? [[String: Any]] else { throw CLIError("tag_expression must be a list") }
        var terms: [TagTerm] = []
        for item in list {
            guard let name = item["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIError("tag_expression term needs a name")
            }
            let rawOp = item["op"] as? String ?? "and"
            guard let op = TagOp(rawValue: rawOp) else { throw CLIError("unknown tag op \(rawOp)") }
            terms.append(TagTerm(name: name, op: op))
        }
        return terms
    }

    /// The old `tag`/`tags` request fields, merged after the query's own terms as `and`.
    private func legacyTagTerms(_ request: [String: Any]) -> [TagTerm] {
        var terms: [TagTerm] = []
        if let tag = request["tag"] as? String, !tag.isEmpty { terms.append(TagTerm(name: tag, op: .and)) }
        for name in request["tags"] as? [String] ?? [] where !name.isEmpty {
            terms.append(TagTerm(name: name, op: .and))
        }
        return terms
    }

    /// Keeps only members a tag expression allows; a group left with one member is no group.
    private func filterGroups(_ groups: [[[String: Any]]], to allowed: Set<String>?) -> [[[String: Any]]] {
        guard let allowed else { return groups }
        return groups.compactMap { group in
            let kept = group.filter { item in
                guard let path = item["path"] as? String else { return false }
                return allowed.contains(path)
            }
            return kept.count > 1 ? kept : nil
        }
    }

    /// Strong results in one page, measured against the whole query's top score: a later page must not make its own
    /// first hit the yardstick.
    private func strongCount(_ hits: [SearchHit], top: Double) -> Int {
        guard top > 0 else { return hits.count }
        return hits.prefix { $0.score >= top * 0.5 }.count
    }

    /// Opens the index again, with the vectors if they were loaded: after indexing or a `file_op` changed it.
    private func reload() throws {
        let hadVectors = searcher.vectorsLoaded
        let hadCodeVectors = codeSearcher?.vectorsLoaded ?? false
        // Open both before replacing either, and bump the generation only once the new index is really in use:
        // a failed reload must leave the old one (and its generation) untouched.
        let newSearcher = try Searcher(store: store, loadVectors: false)
        var newCodeSearcher: Searcher?
        if let codeStore {
            newCodeSearcher = try Searcher(store: codeStore, loadVectors: hadCodeVectors)
        } else {
            try openCode()
            newCodeSearcher = codeSearcher
        }
        searcher = newSearcher
        codeSearcher = newCodeSearcher
        generation += 1
        // The vectors follow in the background like `prewarm`'s (a search meanwhile is answered with words): reading
        // 240 MB under this lock is what used to freeze the window at every index change. A load already in flight
        // sees the new generation, drops its set and asks once more.
        if hadVectors, !vectorsLoading { startLoadingVectors() }
    }

    /// Whether the crawl of one of the chosen folders reaches a moved file's new folder. `Rules.isWalked`, not just
    /// "inside a chosen folder": hidden, `.noindex`, skipped and developer folders aren't walked, and a row left there
    /// would go at the next sync (#144). A dot-prefixed file is hidden to the walk as well. Windows paths compare
    /// without case, as its disks do.
    private func isCrawled(_ path: String, folders: inout [String: Bool]) -> Bool {
        // The walk skips hidden files by name (and on Windows, by attribute); the folder rules only cover the folders.
        guard !(path as NSString).lastPathComponent.hasPrefix(".") else { return false }
        let folder = FolderSelection.parent(path)
        if let known = folders[folder] { return known }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let target = FolderSelection.realPath(folder)
        let walked = roots.contains { root in
            let realRoot = FolderSelection.realPath(root)
            #if os(Windows)
            return Rules.isWalked(target.lowercased(), root: realRoot.lowercased(), home: home.lowercased(),
                                  excluded: skipped.map { $0.lowercased() })
            #else
            return Rules.isWalked(target, root: realRoot, home: home, excluded: skipped)
            #endif
        }
        folders[folder] = walked
        return walked
    }

    /// A 64-bit file id as the shell sends it: a string, since JSON numbers lose bits above 2^53.
    private func u64(_ value: Any?) -> UInt64? {
        if let text = value as? String { return UInt64(text) }
        return (value as? NSNumber)?.uint64Value
    }

    private func write(_ fields: [String: Any]) {
        output.withLock { emit(fields) }
    }

    /// What's indexed under one folder, as the Mac app's `Engine.rootSummaries` counts it: its files by state and kind.
    private func summary(of root: String, in store: IndexStore?) -> [String: Any] {
        let folder = URL(fileURLWithPath: root)
        let missing = !Arguments.isFolder(folder)
        var fields: [String: Any] = ["path": root, "missing": missing, "unreadable": !missing && !Arguments.isReadable(folder)]
        var states = ["indexed": 0, "pending": 0, "failed": 0, "skipped": 0, "unfinished": 0, "deferred": 0]
        var kinds: [String: Int] = [:]
        var skippedReasons: [String: Int] = [:]   // why files were skipped once read ("no text", "silent or shorter than 2 s")
        let files = (try? store?.files(under: [root])) ?? []
        for file in files {
            kinds[file.kind.rawValue, default: 0] += 1
            switch file.state {
            case "done": states["indexed", default: 0] += 1
            case "partial":
                states["indexed", default: 0] += 1
                states["unfinished", default: 0] += 1
            case "pending": states["pending", default: 0] += 1
            case "failed": states["failed", default: 0] += 1
            case "deferred": states["deferred", default: 0] += 1
            default:
                states["skipped", default: 0] += 1
                skippedReasons[file.detail ?? "not read", default: 0] += 1
            }
        }
        fields.merge(states) { $1 }
        fields["files"] = files.count
        fields["kinds"] = kinds
        fields["skipped_reasons"] = skippedReasons
        return fields
    }

    // MARK: Previews

    /// Stills a person asked for: a sequence of JPEGs into `out`, or one contact sheet there. ffmpeg does the reading,
    /// so a format the web view can't play is no obstacle. The Mac app keeps its own path; this helper's op is the
    /// portable one.
    private func extractFrames(_ request: [String: Any]) throws -> [String: Any] {
        #if canImport(AVFoundation)
        throw CLIError("frame extraction isn't available on this system yet")
        #else
        guard let path = request["path"] as? String, !path.isEmpty else { throw CLIError("which file?") }
        guard let out = request["out"] as? String, !out.isEmpty else { throw CLIError("where should the frames go?") }
        let sheet = request["mode"] as? String == "sheet"
        let url = URL(fileURLWithPath: path)
        let count = min(max(request["count"] as? Int ?? 12, 1), sheet ? 24 : 120)
        let start = max(0, (request["start"] as? NSNumber)?.doubleValue ?? 0)
        let pixels = max(0, request["pixels"] as? Int ?? 0)
        let spread = (request["step"] as? String) == "evenly"
        let folder = URL(fileURLWithPath: out)
        let started = Date()
        var reply: [String: Any] = ["ok": true]
        if sheet {
            let file = folder.appendingPathComponent("sheet.jpg")
            let frames = try VideoExtractor.sheet(of: url, start: start, count: count, spread: spread,
                                                  pixels: pixels > 0 ? pixels : 480, columns: 4,
                                                  to: file, scratch: folder.appendingPathComponent("frames"))
            reply["files"] = [file.path]
            reply["frames"] = frames
        } else {
            let frames = try VideoExtractor.stills(of: url, start: start, count: count, spread: spread,
                                                   pixels: pixels, to: folder)
            reply["files"] = frames.map(\.url.path)
            reply["times"] = frames.map(\.at)
        }
        reply["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        return reply
        #endif
    }

    /// The lane's own connection: `thumbs` runs off the request loop, and an `IndexStore` is used from one thread only.
    private func thumbnailsLaneStore() throws -> IndexStore {
        if let laneStore { return laneStore }
        let store = try IndexStore(directory: directory, file: IndexStore.mainFile)
        laneStore = store
        return store
    }

    /// A batch of grid thumbnails for the paths on one page. Answers from this session's cache first, then the stored
    /// row (schema 19), and only then renders the original at 512 px — kept, so a later search does not read it again.
    private func thumbnails(paths: [String], in store: IndexStore) throws -> [String: Any] {
        var files: [(path: String, file: FileRecord)] = []
        for path in paths.prefix(120) {
            guard let file = try store.file(at: path), file.kind == .image || file.kind == .screenshot else { continue }
            files.append((path, file))
        }
        var rest: [(path: String, file: FileRecord)] = []
        var missing: [(path: String, file: FileRecord, key: String)] = []
        var out: [String: Any] = [:]
        for entry in files {
            let key = "\(entry.file.id)|\(entry.file.mtime)|\(entry.path)"
            if let thumb = thumbnailCache[key], thumb.recipe == IndexStore.thumbnailRecipe {
                out[entry.path] = thumbFields(thumb)
            } else {
                rest.append(entry)
            }
        }
        let stored = try store.thumbnails(files: rest.map(\.file.id))
        for entry in rest {
            let key = "\(entry.file.id)|\(entry.file.mtime)|\(entry.path)"
            if let thumb = stored[entry.file.id], thumb.recipe == IndexStore.thumbnailRecipe {
                rememberThumbnail(key, thumb)
                out[entry.path] = thumbFields(thumb)
            } else {
                missing.append((entry.path, entry.file, key))
            }
        }
        // The slow part (decoding originals) runs on a few threads; the database stays on this one.
        let made = renderThumbnails(missing.map(\.path))
        for (index, entry) in missing.enumerated() {
            guard let thumb = made[index] else { continue }
            do {
                try store.setThumbnail(file: entry.file.id, width: thumb.width, height: thumb.height,
                                       recipe: thumb.recipe, bytes: thumb.bytes)
            } catch {
                // A locked or full index must not make every later search render the same picture again: the session
                // cache below still answers it, and the line in search.log says why it was not kept.
                problem("thumbnail: \(error)")
            }
            rememberThumbnail(entry.key, thumb)
            out[entry.path] = thumbFields(thumb)
        }
        return ["thumbs": out]
    }

    /// The missing originals as 512 px JPEGs, four at a time: one decode after another left a page waiting minutes on
    /// a slow disk, while the old per-cell render ran two in parallel.
    private func renderThumbnails(_ paths: [String]) -> [IndexStore.Thumbnail?] {
        guard !paths.isEmpty else { return [] }
        final class Box: @unchecked Sendable {
            var made: [IndexStore.Thumbnail?]
            let lock = NSLock()
            init(_ count: Int) { made = Array(repeating: nil, count: count) }
            func put(_ thumb: IndexStore.Thumbnail?, at index: Int) {
                lock.lock(); made[index] = thumb; lock.unlock()
            }
        }
        let box = Box(paths.count)
        let folder = previews
        let workers = max(1, min(paths.count, 4))
        let size = max(1, paths.count / workers)
        DispatchQueue.concurrentPerform(iterations: (paths.count + size - 1) / size) { chunk in
            for index in (chunk * size)..<min(paths.count, (chunk + 1) * size) {
                guard let made = try? PreviewImages.make(.image, of: paths[index], at: nil, pixels: 512, in: folder)
                else { continue }
                defer { try? FileManager.default.removeItem(atPath: made.path) }
                guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: made.path)) else { continue }
                box.put(IndexStore.Thumbnail(width: made.width, height: made.height,
                                             recipe: IndexStore.thumbnailRecipe, bytes: bytes), at: index)
            }
        }
        return box.made
    }

    private func thumbFields(_ thumb: IndexStore.Thumbnail) -> [String: Any] {
        ["width": thumb.width, "height": thumb.height, "data": thumb.bytes.base64EncodedString()]
    }

    private func rememberThumbnail(_ key: String, _ thumb: IndexStore.Thumbnail) {
        thumbnailCache[key] = thumb
        thumbnailOrder.removeAll { $0 == key }
        thumbnailOrder.append(key)
        while thumbnailOrder.count > Self.thumbnailCacheLimit {
            thumbnailCache.removeValue(forKey: thumbnailOrder.removeFirst())
        }
    }

    /// A failure worth knowing later, in the shell's search log (the `prewarm:` lines go there the same way).
    private func problem(_ text: String) {
        FileHandle.standardError.write(Data("\(text)\n".utf8))
    }

    /// Video frames and PDF pages: stored by `(file, loc)`; a missing one is rendered at 512 px once and kept.
    private func segmentThumbnails(segments: [[String: Any]], in store: IndexStore) throws -> [String: Any] {
        typealias Job = (path: String, kind: PreviewImages.Kind, loc: Double, file: FileRecord, key: String)
        var found: [(path: String, loc: Double, thumb: IndexStore.Thumbnail)] = []
        var missing: [Job] = []
        for item in segments.prefix(60) {
            guard let path = item["path"] as? String,
                  let loc = (item["loc"] as? NSNumber)?.doubleValue,
                  let file = try store.file(at: path),
                  file.kind == .video || file.kind == .pdf else { continue }
            let key = "\(file.id)|\(file.mtime)|\(path)|\(loc)"
            let kind: PreviewImages.Kind = file.kind == .video ? .video : .pdf
            var thumb = segmentThumbnailCache[key]
            if thumb?.recipe != IndexStore.thumbnailRecipe { thumb = try store.segmentThumbnail(file: file.id, loc: loc) }
            if let thumb, thumb.recipe == IndexStore.thumbnailRecipe {
                rememberSegment(key, thumb)
                found.append((path, loc, thumb))
            } else {
                missing.append((path, kind, loc, file, key))
            }
        }
        // Frames and pages are disk-bound: two at a time, as the per-cell render used to be, not one after another.
        let made = renderSegments(missing.map { ($0.path, $0.kind, $0.loc) })
        for (index, job) in missing.enumerated() {
            guard let thumb = made[index] else { continue }
            do {
                try store.setSegmentThumbnail(file: job.file.id, loc: job.loc, width: thumb.width,
                                              height: thumb.height, recipe: thumb.recipe, bytes: thumb.bytes)
            } catch {
                problem("segment thumbnail: \(error)")
            }
            rememberSegment(job.key, thumb)
            found.append((job.path, job.loc, thumb))
        }
        return ["segments": found.map {
            ["path": $0.path, "loc": $0.loc, "width": $0.thumb.width, "height": $0.thumb.height,
             "data": $0.thumb.bytes.base64EncodedString()]
        }]
    }

    private func renderSegments(_ jobs: [(path: String, kind: PreviewImages.Kind, loc: Double)])
        -> [IndexStore.Thumbnail?] {
        guard !jobs.isEmpty else { return [] }
        final class Box: @unchecked Sendable {
            var made: [IndexStore.Thumbnail?]
            let lock = NSLock()
            init(_ count: Int) { made = Array(repeating: nil, count: count) }
            func put(_ thumb: IndexStore.Thumbnail?, at index: Int) {
                lock.lock(); made[index] = thumb; lock.unlock()
            }
        }
        let box = Box(jobs.count)
        let folder = previews
        let size = max(1, jobs.count / min(jobs.count, 2))
        DispatchQueue.concurrentPerform(iterations: (jobs.count + size - 1) / size) { chunk in
            for index in (chunk * size)..<min(jobs.count, (chunk + 1) * size) {
                let job = jobs[index]
                guard let made = try? PreviewImages.make(job.kind, of: job.path, at: job.loc, pixels: 512, in: folder)
                else { continue }
                defer { try? FileManager.default.removeItem(atPath: made.path) }
                guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: made.path)) else { continue }
                box.put(IndexStore.Thumbnail(width: made.width, height: made.height,
                                             recipe: IndexStore.thumbnailRecipe, bytes: bytes), at: index)
            }
        }
        return box.made
    }

    private func rememberSegment(_ key: String, _ thumb: IndexStore.Thumbnail) {
        segmentThumbnailCache[key] = thumb
        segmentThumbnailOrder.removeAll { $0 == key }
        segmentThumbnailOrder.append(key)
        while segmentThumbnailOrder.count > Self.thumbnailCacheLimit {
            segmentThumbnailCache.removeValue(forKey: segmentThumbnailOrder.removeFirst())
        }
    }

    private func render(_ request: [String: Any]) throws -> [String: Any] {
        guard let path = request["path"] as? String else { throw CLIError("which file?") }
        let kind = request["kind"] as? String ?? "image"
        let loc = (request["loc"] as? NSNumber)?.doubleValue
        // `full` asks for the picture at its own size (saving a video frame): no preview cap.
        let full = request["full"] as? Bool == true
        let pixels = full ? 0 : min(max(request["pixels"] as? Int ?? 1024, 32), 2048)
        let pictureKind = PreviewImages.Kind(rawValue: kind) ?? .image
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let key = "\(path)|\(modified)|\(kind)|\(loc ?? -1)|\(pixels)"
        // A preview above the grid's stored size is not kept: it is rendered to a scratch file, handed back inline
        // and deleted, so a browse through a book leaves nothing on the disk (a page at 2048 px is ~0.3–1 MB, and the
        // session folder used to hold up to 512 of them). `full` (Save frame) still writes its file for the shell to
        // copy. The page holds the few data URLs it needs; `rendered()` caps them.
        if pixels > 0, pixels > IndexStore.thumbnailPixels {
            let scratch = FileManager.default.temporaryDirectory
            let made = try PreviewImages.make(pictureKind, of: path, at: loc, pixels: pixels, in: scratch)
            defer { try? FileManager.default.removeItem(atPath: made.path) }
            guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: made.path)) else {
                throw CLIError("the preview couldn't be read back")
            }
            var reply: [String: Any] = ["data": bytes.base64EncodedString()]
            if made.width > 0, made.height > 0 {
                reply["width"] = made.width
                reply["height"] = made.height
            }
            return reply
        }
        if let done = renderLock.withLock({ rendered[key] }), FileManager.default.fileExists(atPath: done) {
            // Asked for again: the newest key is the last to go when the folder is capped.
            renderLock.withLock {
                if let at = renderedOrder.firstIndex(of: key) {
                    renderedOrder.remove(at: at)
                    renderedOrder.append(key)
                }
            }
            var reply: [String: Any] = ["image": done]
            if let size = renderLock.withLock({ renderedSize[key] }), size.width > 0, size.height > 0 {
                reply["width"] = size.width
                reply["height"] = size.height
            }
            if request["data"] as? Bool == true, let bytes = try? Data(contentsOf: URL(fileURLWithPath: done)) {
                reply["data"] = bytes.base64EncodedString()
            }
            return reply
        }
        // The grid, the panel and the side pane at normal size: a stored 512 px copy answers without reading the
        // original, so a later search or scroll does not touch the collection disk at all.
        if pixels > 0, pixels <= IndexStore.thumbnailPixels, let stored = storedPreview(path: path, kind: pictureKind, loc: loc) {
            let out = previews.appendingPathComponent(UUID().uuidString + ".jpg")
            if (try? stored.bytes.write(to: out)) != nil {
                let image = out.path
                let inline = request["data"] as? Bool == true
                var reply: [String: Any] = ["image": image]
                if stored.width > 0, stored.height > 0 {
                    reply["width"] = stored.width
                    reply["height"] = stored.height
                }
                if inline, let bytes = try? Data(contentsOf: URL(fileURLWithPath: image)) {
                    reply["data"] = bytes.base64EncodedString()
                }
                renderLock.withLock {
                    rendered[key] = image
                    if stored.width > 0, stored.height > 0 { renderedSize[key] = (stored.width, stored.height) }
                    else { renderedSize.removeValue(forKey: key) }
                    renderedOrder.removeAll { $0 == key }
                    renderedOrder.append(key)
                    while renderedOrder.count > Self.previewLimit, let oldest = renderedOrder.first {
                        renderedOrder.removeFirst()
                        if let path = rendered.removeValue(forKey: oldest) {
                            renderedSize.removeValue(forKey: oldest)
                            try? FileManager.default.removeItem(atPath: path)
                        }
                    }
                }
                return reply
            }
        }
        // A missing stored copy: render the 512 px one once and keep it, so the next view reads only the index.
        let target = (pixels > 0 && pixels <= IndexStore.thumbnailPixels) ? IndexStore.thumbnailPixels : pixels
        let made = try PreviewImages.make(pictureKind, of: path, at: loc, pixels: target, in: previews)
        let image = made.path
        if target == IndexStore.thumbnailPixels, let bytes = try? Data(contentsOf: URL(fileURLWithPath: image)) {
            savePreview(path: path, kind: pictureKind, loc: loc, width: made.width, height: made.height, bytes: bytes)
        }
        // `data` hands the same JPEG back inline (base64): the web view can't fetch the asset URL (another origin)
        // nor export a canvas it drew it into, and a copy to the clipboard needs the bytes themselves.
        let inline = request["data"] as? Bool == true
        var reply: [String: Any] = ["image": image]
        if made.width > 0, made.height > 0 {
            reply["width"] = made.width
            reply["height"] = made.height
        }
        if inline, let bytes = try? Data(contentsOf: URL(fileURLWithPath: image)) {
            reply["data"] = bytes.base64EncodedString()
        }
        renderLock.withLock {
            rendered[key] = image
            if made.width > 0, made.height > 0 { renderedSize[key] = (made.width, made.height) }
            else { renderedSize.removeValue(forKey: key) }
            renderedOrder.removeAll { $0 == key }
            renderedOrder.append(key)
            while renderedOrder.count > Self.previewLimit, let oldest = renderedOrder.first {
                renderedOrder.removeFirst()
                if let path = rendered.removeValue(forKey: oldest) {
                    renderedSize.removeValue(forKey: oldest)
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
        return reply
    }

    /// The stored 512 px copy of a picture or of one video frame/PDF page, if the index has it.
    private func storedPreview(path: String, kind: PreviewImages.Kind, loc: Double?) -> IndexStore.Thumbnail? {
        previewStoreLock.lock()
        defer { previewStoreLock.unlock() }
        do {
            if previewStore == nil { previewStore = try IndexStore(directory: directory, file: IndexStore.mainFile) }
            guard let store = previewStore, let file = try store.file(at: path) else { return nil }
            let thumb: IndexStore.Thumbnail?
            if kind == .image {
                guard file.kind == .image || file.kind == .screenshot else { return nil }
                thumb = try store.thumbnail(file: file.id)
            } else {
                guard file.kind == .video || file.kind == .pdf else { return nil }
                thumb = try store.segmentThumbnail(file: file.id, loc: loc ?? 1)
            }
            guard let thumb, thumb.recipe == IndexStore.thumbnailRecipe else { return nil }
            return thumb
        } catch {
            problem("preview store: \(error)")
            return nil
        }
    }

    /// Keeps a picture rendered at grid size, so a later view reads the index instead of the collection disk.
    private func savePreview(path: String, kind: PreviewImages.Kind, loc: Double?, width: Int, height: Int,
                             bytes: Data) {
        previewStoreLock.lock()
        defer { previewStoreLock.unlock() }
        do {
            if previewStore == nil { previewStore = try IndexStore(directory: directory, file: IndexStore.mainFile) }
            guard let store = previewStore, let file = try store.file(at: path) else { return }
            if kind == .image {
                try store.setThumbnail(file: file.id, width: width, height: height,
                                       recipe: IndexStore.thumbnailRecipe, bytes: bytes)
            } else {
                try store.setSegmentThumbnail(file: file.id, loc: loc ?? 1, width: width, height: height,
                                              recipe: IndexStore.thumbnailRecipe, bytes: bytes)
            }
        } catch {
            problem("preview save: \(error)")
        }
    }

    // MARK: The query encoder

    /// The query's vector (cached), or nil when the encoder can't run: keyword results still work.
    private func vector(for text: String, code: Bool) -> [Float]? {
        lastQuery = Date()
        let key = (code ? "code\u{0}" : "") + text
        if let cached = vectorCache[key] { return cached }
        guard let encoder = runningEncoder() else { return nil }
        do {
            let values = try encoder.embedTexts([code ? Prompts.codeQuery(text) : Prompts.query(text)]).first ?? []
            if vectorCache.count > 256 { vectorCache.removeAll() }
            vectorCache[key] = values
            return values
        } catch {
            FileHandle.standardError.write(Data("encoder: \(error)\n".utf8))
            stopEncoder()   // the next query starts a new one
            return nil
        }
    }

    private func runningEncoder() -> (any Embedder)? {
        if let encoder { return encoder }
        guard encoderState != "unavailable", !encoderLoading else { return nil }
        encoderState = "starting"
        do {
            let started = Date()
            let worker = try makeEmbedder(textOnly: true, log: log, qos: .userInitiated)
            encoder = worker
            encoderState = "ready"
            write(["event": "encoder", "state": "ready", "seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100,
                  "source": worker.info.vectorSource])
            return worker
        } catch {
            encoderState = "unavailable"
            write(["event": "encoder", "state": "unavailable", "error": String("\(error)".prefix(300))])
            return nil
        }
    }

    /// Starts the encoder beside the request loop (`prewarm`): loading the model now costs 1.3 s warm and far more on a
    /// cold disk, and a keyword search mustn't wait for it. A meaning search meanwhile answers with words
    /// (`runningEncoder` returns nil while `encoderLoading`).
    private func startEncoderInBackground() {
        guard encoder == nil, encoderState != "unavailable", !encoderLoading else { return }
        encoderState = "starting"
        encoderLoading = true
        Thread.detachNewThread { [self] in
            let started = Date()
            do {
                let worker = try makeEmbedder(textOnly: true, log: log, qos: .userInitiated)
                let seconds = (Date().timeIntervalSince(started) * 100).rounded() / 100
                lock.withLock {
                    encoder = worker
                    encoderState = "ready"
                    encoderLoading = false
                    write(["event": "encoder", "state": "ready", "seconds": seconds,
                           "source": worker.info.vectorSource])
                }
                note("encoder ready in \(seconds) s")
            } catch {
                lock.withLock {
                    encoderState = "unavailable"
                    encoderLoading = false
                    write(["event": "encoder", "state": "unavailable", "error": String("\(error)".prefix(300))])
                }
            }
        }
    }

    /// Loads the vectors beside the request loop, on its own connection to the same index: the panel opening (`prewarm`)
    /// used to hold the whole service behind 240 MB of vectors, which on a cold disk is minutes of an empty window.
    /// The loaded searcher replaces the old one under the lock, and only if the index wasn't opened again meanwhile.
    private func startLoadingVectors() {
        guard !searcher.vectorsLoaded, !vectorsLoading else { return }
        vectorsLoading = true
        let generation = self.generation
        let directory = self.directory
        Thread.detachNewThread { [self] in
            let started = Date()
            do {
                let store = try IndexStore(directory: directory, file: IndexStore.mainFile)
                let loaded = try Searcher(store: store, loadVectors: true)
                let seconds = (Date().timeIntervalSince(started) * 100).rounded() / 100
                var again = false
                lock.withLock {
                    if generation == self.generation {
                        vectorsLoading = false
                        searcher = loaded
                        write(["event": "vectors", "state": "ready", "seconds": seconds,
                               "vectors": loaded.vectorCount])
                    } else if searcher.vectorsLoaded {
                        // The index changed and something else already brought newer vectors in: this set is older.
                        vectorsLoading = false
                    } else {
                        // The index changed while these loaded: the set describes the old one; ask once more, with
                        // the flag still set so no request starts a second load in between.
                        again = true
                    }
                }
                note("vectors \(loaded.vectorCount) in \(seconds) s")
                if again {
                    lock.withLock {
                        vectorsLoading = false
                        startLoadingVectors()
                    }
                }
            } catch {
                lock.withLock { vectorsLoading = false }
                note("vectors failed: \(error)")
                write(["event": "vectors", "state": "failed", "error": String("\(error)".prefix(300))])
            }
        }
    }

    /// Why a load took as long as it did, in the shell's search log: a cold disk is minutes, and the next report of a
    /// slow start needs the number, not a guess.
    private func note(_ text: String) {
        FileHandle.standardError.write(Data("prewarm: \(text)\n".utf8))
    }

    private func stopEncoder() {
        encoder?.close()
        encoder = nil
        vectorCache.removeAll()
        if encoderState != "unavailable" { encoderState = "stopped" }
    }

    /// After `idleSeconds` without a query the model and the vectors go (their memory back to the system); after twice
    /// that, the process goes too: what a Swift process keeps after freeing its big buffers is still tens of MB, and a
    /// shell restarts it on the next request (the first search then pays the start).
    private func idleWatch() {
        while true {
            Thread.sleep(forTimeInterval: 1)
            lock.withLock {
                let idle = Date().timeIntervalSince(lastQuery)
                if idle > 2 * idleSeconds {
                    write(["event": "exit", "reason": "idle"])
                    // Not exit(): on Linux it waits for stdin's lock, which the main thread holds in readLine, for ever.
                    // Events go straight to the file descriptor, so there's nothing to flush.
                    _exit(0)
                }
                guard encoder != nil || searcher.vectorsLoaded, idle > idleSeconds else { return }
                stopEncoder()
                searcher.releaseVectors()
                codeSearcher?.releaseVectors()
                write(["event": "encoder", "state": "stopped", "reason": "idle"])
            }
        }
    }
}

/// A value handed to another thread that only that thread uses from then on.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// A hit as JSON: what `digup search --json` prints, plus what a shell's preview needs.
func hitFields(_ hit: SearchHit) -> [String: Any] {
    var row: [String: Any] = ["path": hit.path, "kind": hit.kind.rawValue, "segment": hit.segment.rawValue,
                              "segment_id": hit.segmentID, "score": hit.score, "modified": hit.modified,
                              "size": hit.size, "info": hit.info]
    if let tag = hit.tag { row["tag"] = tag }
    if let z = hit.z { row["z"] = z }
    if let cosine = hit.cosine { row["cosine"] = cosine }
    if let rank = hit.keywordRank { row["keyword_rank"] = rank }
    if let loc = hit.loc { row["loc"] = loc }
    if let end = hit.locEnd { row["loc_end"] = end }
    if let focus = hit.focus { row["focus"] = focus }
    if let excerpt = hit.excerpt { row["excerpt"] = excerpt }
    return row
}

func searchService(_ args: Arguments) throws -> Int32 {
    let service = try SearchService(
        index: args.indexFolder,
        roots: args.positional.map { Arguments.folderURL($0).path },
        skipped: (args.lists["--exclude"] ?? []).map { Arguments.folderURL($0).path },
        types: IndexOptions.extensions((args.lists["--exclude-ext"] ?? []).joined(separator: ",")),
        codeRoots: (args.lists["--code-root"] ?? []).map { Arguments.folderURL($0).path },
        codeSkipped: (args.lists["--code-exclude"] ?? []).map { Arguments.folderURL($0).path },
        idleSeconds: args.values["--encoder-idle"].flatMap(Double.init) ?? 300)
    emit(["event": "ready", "index": args.indexFolder.path])
    return service.serve()
}
func suggestedTags(_ prompt: String?) -> [String] {
    guard let prompt, !prompt.isEmpty else { return [] }
    let quality: Set<String> = ["masterpiece", "best quality", "highres", "absurdres", "high quality",
                                "worst quality", "low quality", "lowres", "very awa", "newest", "amazing quality",
                                "perfect quality", "ultra detailed", "highly detailed", "detailed"]
    var seen = Set<String>(), out: [String] = []
    for raw in prompt.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<") && text.contains(":") { continue }          // lora, embedding, hypernet
        while text.hasPrefix("(") || text.hasPrefix("[") { text.removeFirst() }
        while text.hasSuffix(")") || text.hasSuffix("]") { text.removeLast() }
        if let colon = text.lastIndex(of: ":"), let value = Double(text[text.index(after: colon)...]) {
            text = String(text[..<colon])
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ()[]")).trimmingCharacters(in: .whitespaces)
        guard text.count >= 2, text.count <= 80, !quality.contains(text.lowercased()) else { continue }
        guard seen.insert(text.lowercased()).inserted else { continue }
        out.append(text)
        if out.count == 12 { break }
    }
    return out
}
