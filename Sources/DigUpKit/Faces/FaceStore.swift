// DOWNSTREAM-FORK (2026-11-17): person recognition (docs/person-recognition.md §6). `faces.sqlite` beside the index, like
// `code.sqlite`: no effect on the main index's schema, and one file to delete for "Delete all face data".
import Foundation

public final class FaceStore {
    /// The index service and the search service both open this file. Each table has one owning process (§6):
    /// the index service owns `scan`, `face`, `content`, `grp` and `auto` labels; the search service owns `person`,
    /// `rejection`, `op_log` and every other label. Writes to a table the role does not own throw.
    public enum Role: String, Sendable { case index, search }

    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    public static let file = "faces.sqlite"
    public static let schemaVersion: Int64 = 3

    public let db: Database
    public let role: Role
    public let directory: URL

    public init(directory: URL, role: Role) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        self.role = role
        db = try Database(path: directory.appendingPathComponent(Self.file).path)
        try migrate()
        try dropGroupsFromAnotherRecipe()
    }

    /// A grouping recipe change (2026-12-04: centroid instead of Chinese Whispers) leaves groups nobody should name.
    /// They go, and so do stored thresholds that lack the new margin, so the next regroup uses today's defaults. No
    /// UI has ever changed one of these values, so nothing a person chose is lost.
    private func dropGroupsFromAnotherRecipe() throws {
        guard role == .index, try meta("cluster_recipe") != FaceClustering.recipe else { return }
        try db.transaction {
            try db.run("DELETE FROM grp_face")
            try db.run("DELETE FROM grp")
            try db.run("DELETE FROM meta WHERE key = 'thresholds'")
        }
    }

    func requireOwner(_ owner: Role, _ what: String) throws {
        guard role == owner else { throw Failure(message: "\(what) is written by the \(owner.rawValue) service, not the \(role.rawValue) service") }
    }

    private func migrate() throws {
        var version: Int64 = 0
        try db.query("PRAGMA user_version") { version = $0.int(0) }
        guard version <= Self.schemaVersion else { throw Failure(message: "this faces file was made by a newer DigUp (schema \(version))") }
        guard version < Self.schemaVersion else { return }
        try db.execute("PRAGMA busy_timeout = 60000")
        defer { try? db.execute("PRAGMA busy_timeout = 5000") }
        try db.transaction {
            try db.query("PRAGMA user_version") { version = $0.int(0) }
            if version == 1 {
                // The tag a person writes: NULL follows the name, "" turns the tag off, a value is the person's own.
                try db.execute("ALTER TABLE person ADD COLUMN tag_name TEXT; PRAGMA user_version = 2;")
                return
            }
            if version == 2 {
                // A face taken out of a group by hand must not return to it on the next grouping.
                try db.execute("""
                    CREATE TABLE IF NOT EXISTS group_skip (group_id INTEGER NOT NULL, face_id INTEGER NOT NULL,
                                                           PRIMARY KEY (group_id, face_id));
                    PRAGMA user_version = 3;
                    """)
                return
            }
            guard version == 0 else { return }
            try db.execute("""
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE scan (
                    path TEXT PRIMARY KEY, size INTEGER NOT NULL, mtime INTEGER NOT NULL, signature TEXT NOT NULL,
                    status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, date INTEGER NOT NULL);
                CREATE TABLE face (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL,
                    taken INTEGER, content_key TEXT,
                    x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL, landmarks TEXT,
                    confidence REAL NOT NULL, sharpness REAL NOT NULL, scale REAL NOT NULL, orientation INTEGER NOT NULL,
                    embedding BLOB NOT NULL);
                CREATE INDEX face_path ON face(path);
                CREATE TABLE content (key TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (key, path));
                CREATE INDEX content_path ON content(path);
                CREATE TABLE grp (id INTEGER PRIMARY KEY, run INTEGER NOT NULL);
                CREATE TABLE grp_face (group_id INTEGER NOT NULL, face_id INTEGER NOT NULL, PRIMARY KEY (group_id, face_id));
                -- A face the person took out of a group: the group's id carries across regroupings, and this row keeps
                -- the face out of it for good (the face itself stays available everywhere else).
                CREATE TABLE group_skip (group_id INTEGER NOT NULL, face_id INTEGER NOT NULL, PRIMARY KEY (group_id, face_id));
                CREATE TABLE person (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, aliases TEXT NOT NULL DEFAULT '',
                    private INTEGER NOT NULL DEFAULT 0, tag_name TEXT);
                CREATE TABLE label (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL,
                    x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL, embedding BLOB NOT NULL,
                    face_id INTEGER, person_id INTEGER, source TEXT NOT NULL, confidence REAL NOT NULL DEFAULT 1, date INTEGER NOT NULL);
                CREATE UNIQUE INDEX label_face ON label(face_id) WHERE face_id IS NOT NULL;
                CREATE INDEX label_person ON label(person_id);
                CREATE INDEX label_path ON label(path);
                CREATE TABLE rejection (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL,
                    x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL, embedding BLOB NOT NULL,
                    person_id INTEGER NOT NULL, date INTEGER NOT NULL);
                CREATE INDEX rejection_path ON rejection(path);
                CREATE TABLE op_log (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, operation TEXT NOT NULL, detail TEXT NOT NULL,
                    undo TEXT NOT NULL, date INTEGER NOT NULL);
                PRAGMA user_version = \(Self.schemaVersion);
                """)
            try db.run("INSERT INTO meta(key, value) VALUES ('schema', ?)", [.text("\(Self.schemaVersion)")])
            // A file made now starts with today's grouping recipe: the first index open must not take a threshold the
            // person just chose for "groups made by another recipe".
            try setMeta("cluster_recipe", FaceClustering.recipe)
        }
    }

    // MARK: meta, thresholds, model

    func meta(_ key: String) throws -> String? {
        var value: String?
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    func setMeta(_ key: String, _ value: String) throws {
        try db.run("INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                   [.text(key), .text(value)])
    }

    /// The thresholds in force. The defaults are written the first time so the file holds the one source of truth.
    public func thresholds() throws -> FaceThresholds {
        if let text = try meta("thresholds"), let value = try? JSONDecoder().decode(FaceThresholds.self, from: Data(text.utf8)) {
            return value
        }
        let defaults = FaceThresholds.defaults
        if role == .search { try setThresholds(defaults) }
        return defaults
    }

    /// Changing a soft threshold changes which faces are usable and rescans nothing (§17 rows 6 and 23).
    public func setThresholds(_ value: FaceThresholds) throws {
        try requireOwner(.search, "the thresholds")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try setMeta("thresholds", String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    /// The grouping strictness the person chose (Settings → Faces), as a cosine and the runner-up margin. Clamped to
    /// a range the models can tell apart; matching and the other thresholds stay as they are.
    public func setClustering(_ clustering: Double, margin: Double? = nil) throws {
        try requireOwner(.search, "the thresholds")
        var value = try thresholds()
        value.clustering = min(max(clustering, 0.30), 0.90)
        if let margin { value.clusteringMargin = min(max(margin, 0.0), 0.20) }
        try setThresholds(value)
    }

    /// The detector, alignment and embedder in use. A scan made with another signature is made again (row 7); a threshold change does not.
    public func modelSignature() throws -> String? { try meta("model") }
    public func setModelSignature(_ signature: String) throws {
        try requireOwner(.index, "the model signature")
        try setMeta("model", signature)
    }

    public func isUsable(_ face: FaceRecord, _ t: FaceThresholds) -> Bool {
        face.confidence >= t.usableConfidence && face.box.pixels >= t.usablePixels && face.sharpness >= t.usableSharpness
    }

    // MARK: scanning (index service)

    public enum ScanStatus: String, Sendable { case faces, empty = "none", failed }

    public func needsScan(path: String, size: Int64, mtime: Int64, signature: String) throws -> Bool {
        let limit = try thresholds().maxAttempts
        var row: (Int64, Int64, String, String, Int64)?
        try db.query("SELECT size, mtime, signature, status, attempts FROM scan WHERE path = ?", [.text(path)]) {
            row = ($0.int(0), $0.int(1), $0.text(2) ?? "", $0.text(3) ?? "", $0.int(4))
        }
        guard let row else { return true }
        if row.0 != size || row.1 != mtime || row.2 != signature { return true }
        return row.3 == ScanStatus.failed.rawValue && row.4 < Int64(limit)
    }

    /// Stores what the face worker found in one picture. Detections below the hard floor are not stored; everything above it is,
    /// with its measurements. A file with none above the floor is `none`, never "everything was filtered out". The file's old face
    /// rows go, and labels on them re-attach to a matching new face or wait in the review list (§7).
    @discardableResult
    public func recordScan(path: String, size: Int64, mtime: Int64, taken: Int64? = nil, contentKey: String? = nil,
                           signature: String, detections: [Detection], now: Date = Date()) throws -> Int {
        try requireOwner(.index, "scan results")
        let t = try thresholds()
        let kept = detections.filter { $0.confidence >= t.floorConfidence && $0.box.pixels >= t.floorPixels && !$0.embedding.isEmpty }
        try db.transaction {
            try dropFaces(of: path)
            for d in kept {
                try db.run("""
                    INSERT INTO face(path, size, mtime, taken, content_key, x, y, w, h, landmarks, confidence, sharpness, scale, orientation, embedding)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.text(path), .int(size), .int(mtime), taken.map { .int($0) } ?? .null, .optional(contentKey),
                          .double(d.box.x), .double(d.box.y), .double(d.box.w), .double(d.box.h),
                          .optional(d.landmarks.map { $0.map { String($0) }.joined(separator: ",") }),
                          .double(d.confidence), .double(d.sharpness), .double(d.scale), .int(Int64(d.orientation)),
                          .blob(blob(normalised(d.embedding)))])
            }
            try db.run("DELETE FROM content WHERE path = ?", [.text(path)])
            if let contentKey { try db.run("INSERT OR IGNORE INTO content(key, path) VALUES (?, ?)", [.text(contentKey), .text(path)]) }
            try putScan(path: path, size: size, mtime: mtime, signature: signature, status: kept.isEmpty ? .empty : .faces, attempts: 0, now: now)
            try reattachLabels(path: path, thresholds: t)
        }
        return kept.count
    }

    /// A face step that crashed or timed out. The file stays done in the main index; only this row says so.
    public func recordFailure(path: String, size: Int64, mtime: Int64, signature: String, now: Date = Date()) throws {
        try requireOwner(.index, "scan results")
        var attempts: Int64 = 0
        try db.query("SELECT attempts FROM scan WHERE path = ?", [.text(path)]) { attempts = $0.int(0) }
        try putScan(path: path, size: size, mtime: mtime, signature: signature, status: .failed, attempts: attempts + 1, now: now)
    }

    public func scanStatus(of path: String) throws -> (status: ScanStatus, attempts: Int)? {
        var result: (ScanStatus, Int)?
        try db.query("SELECT status, attempts FROM scan WHERE path = ?", [.text(path)]) {
            result = (ScanStatus(rawValue: $0.text(0) ?? "") ?? .failed, Int($0.int(1)))
        }
        return result
    }

    private func putScan(path: String, size: Int64, mtime: Int64, signature: String, status: ScanStatus, attempts: Int64, now: Date) throws {
        try db.run("""
            INSERT INTO scan(path, size, mtime, signature, status, attempts, date) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET size = excluded.size, mtime = excluded.mtime, signature = excluded.signature,
                status = excluded.status, attempts = excluded.attempts, date = excluded.date
            """, [.text(path), .int(size), .int(mtime), .text(signature), .text(status.rawValue), .int(attempts), .int(Int64(now.timeIntervalSince1970))])
    }

    /// Removes a path's face rows. Labels keep their anchor (path, box, embedding copy) and lose only the link.
    private func dropFaces(of path: String) throws {
        try db.run("UPDATE label SET face_id = NULL WHERE path = ?", [.text(path)])
        try db.run("DELETE FROM grp_face WHERE face_id IN (SELECT id FROM face WHERE path = ?)", [.text(path)])
        try db.run("DELETE FROM face WHERE path = ?", [.text(path)])
    }

    /// A label with no face row takes the new face in its picture that matches its stored embedding above the matching threshold
    /// and wins by the margin over the other faces there (siblings look alike). Otherwise it stays, unlinked, in the review list.
    /// Only the anchor columns change here, so the index service may do this to a label the search service owns.
    private func reattachLabels(path: String, thresholds t: FaceThresholds) throws {
        var orphans: [(id: Int64, embedding: [Float])] = []
        try db.query("SELECT id, embedding FROM label WHERE path = ? AND face_id IS NULL", [.text(path)]) {
            orphans.append(($0.int(0), floats($0.blob(1) ?? Data())))
        }
        guard !orphans.isEmpty else { return }
        let faces = try faceRecords(path: path)
        var taken = Set<Int64>()
        var options: [(label: Int64, face: FaceRecord, score: Double)] = []
        for orphan in orphans {
            let scores = faces.map { (face: $0, score: Double(dot(orphan.embedding, $0.embedding))) }.sorted { $0.score > $1.score }
            guard let best = scores.first, best.score >= t.matching else { continue }
            if scores.count > 1, best.score - scores[1].score < t.margin { continue }
            options.append((orphan.id, best.face, best.score))
        }
        // Strongest match first, so two labels in one picture do not fight over a face by row order.
        for option in options.sorted(by: { $0.score != $1.score ? $0.score > $1.score : $0.label < $1.label }) where !taken.contains(option.face.id) {
            taken.insert(option.face.id)
            let f = option.face
            try db.run("UPDATE label SET face_id = ?, x = ?, y = ?, w = ?, h = ?, embedding = ? WHERE id = ?",
                       [.int(f.id), .double(f.box.x), .double(f.box.y), .double(f.box.w), .double(f.box.h), .blob(blob(f.embedding)), .int(option.label)])
        }
    }

    /// Labels whose face could not be found again after a change: never deleted silently, listed for review.
    public func reviewList() throws -> [FaceLabel] {
        try labels(where: "face_id IS NULL AND source != 'ignored'")
    }

    // MARK: reading

    static func record(_ s: Statement) -> FaceRecord {
        FaceRecord(id: s.int(0), path: s.text(1) ?? "", size: s.int(2), mtime: s.int(3),
                   taken: s.isNull(4) ? nil : s.int(4), contentKey: s.text(5),
                   box: FaceBox(x: s.double(6), y: s.double(7), w: s.double(8), h: s.double(9)),
                   landmarks: s.text(10).map { $0.split(separator: ",").compactMap { Double($0) } },
                   confidence: s.double(11), sharpness: s.double(12), embedding: floats(s.blob(13) ?? Data()))
    }

    static let faceColumns = "id, path, size, mtime, taken, content_key, x, y, w, h, landmarks, confidence, sharpness, embedding"

    public func faceRecords(path: String) throws -> [FaceRecord] {
        var out: [FaceRecord] = []
        try db.query("SELECT \(Self.faceColumns) FROM face WHERE path = ? ORDER BY id", [.text(path)]) { out.append(Self.record($0)) }
        return out
    }

    public func faceRecords(ids: [Int64]) throws -> [FaceRecord] {
        guard !ids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var byID: [Int64: FaceRecord] = [:]
        try db.query("SELECT \(Self.faceColumns) FROM face WHERE id IN (\(marks))", ids.map { .int($0) }) {
            let record = Self.record($0)
            byID[record.id] = record
        }
        return ids.compactMap { byID[$0] }
    }

    public func allFaces() throws -> [FaceRecord] {
        var out: [FaceRecord] = []
        try db.query("SELECT \(Self.faceColumns) FROM face ORDER BY id") { out.append(Self.record($0)) }
        return out
    }

    public func faceCount() throws -> Int {
        var n = 0
        try db.query("SELECT COUNT(*) FROM face") { n = Int($0.int(0)) }
        return n
    }

    func labels(where clause: String, _ values: [SQLValue] = []) throws -> [FaceLabel] {
        var out: [FaceLabel] = []
        try db.query("SELECT id, path, x, y, w, h, face_id, person_id, source, confidence FROM label WHERE \(clause) ORDER BY id", values) {
            out.append(FaceLabel(id: $0.int(0), path: $0.text(1) ?? "", box: FaceBox(x: $0.double(2), y: $0.double(3), w: $0.double(4), h: $0.double(5)),
                                 faceID: $0.isNull(6) ? nil : $0.int(6), personID: $0.isNull(7) ? nil : $0.int(7),
                                 source: LabelSource(rawValue: $0.text(8) ?? "") ?? .auto, confidence: $0.double(9)))
        }
        return out
    }

    public func label(forFace id: Int64) throws -> FaceLabel? { try labels(where: "face_id = ?", [.int(id)]).first }

    // MARK: folders and deletion

    public struct Removal: Equatable, Sendable { public var faces = 0, scans = 0, labels = 0, rejections = 0 }

    /// Removing a folder in Settings deletes its faces, scan rows, labels and rejections, with their embedding copies (privacy, §11).
    /// A person left with no faces keeps their name and an empty album. This is the one case where labels are deleted by the program,
    /// and it is the user's explicit action, so either service may do it.
    @discardableResult
    public func removeFolder(_ folder: String) throws -> Removal {
        let separator = folder.contains("\\") ? "\\" : "/"
        let prefix = folder.hasSuffix(separator) ? folder : folder + separator
        let range: [SQLValue] = [.text(prefix), .text(prefix + "\u{10FFFF}")]
        var removal = Removal()
        try db.transaction {
            func count(_ table: String) throws -> Int {
                var n = 0
                try db.query("SELECT COUNT(*) FROM \(table) WHERE path >= ? AND path < ?", range) { n = Int($0.int(0)) }
                return n
            }
            removal = Removal(faces: try count("face"), scans: try count("scan"), labels: try count("label"), rejections: try count("rejection"))
            try db.run("DELETE FROM grp_face WHERE face_id IN (SELECT id FROM face WHERE path >= ? AND path < ?)", range)
            for table in ["face", "scan", "label", "rejection", "content"] {
                try db.run("DELETE FROM \(table) WHERE path >= ? AND path < ?", range)
            }
            try db.run("DELETE FROM grp WHERE id NOT IN (SELECT group_id FROM grp_face)")
            // Undo must not bring a removed folder's labels back, so the log (which holds copies of rows) goes too.
            try db.run("DELETE FROM op_log")
        }
        return removal
    }

    /// DOWNSTREAM-FORK (2026-11-18, review): what the index does at start for folders taken out of Settings: faces, scan rows, labels and
    /// rejections of every photo that is not under one of `roots` go, with their embeddings (privacy, §11). Same path rules as `IndexStore.prune`.
    @discardableResult
    public func prune(keepingUnder roots: [String]) throws -> Removal {
        let prefixes = roots.flatMap { IndexStore.pathRanges(under: $0).map(\.from) }
        var gone: [String] = []
        for path in try recordedPaths() where !prefixes.contains(where: { path.hasPrefix($0) }) { gone.append(path) }
        var removal = Removal()
        guard !gone.isEmpty else { return removal }
        try db.transaction {
            for path in gone { try deleteRows(at: path, into: &removal) }
            try dropEmptyGroups()
            try db.run("DELETE FROM op_log")   // as removeFolder: undo must not bring removed labels back
        }
        return removal
    }

    /// A chosen folder moved: every face table's paths under `from` move to `to`. The index's own `repoint` runs the
    /// same mapping; this keeps faces, labels, rejections, scan rows and the content map with their photos. A file whose
    /// size or date changed at the new place gets its scan row marked for a re-read, so a name does not sit on stale
    /// boxes; a matched file keeps its vectors and names untouched.
    @discardableResult
    public func repoint(from: String, to: String) throws -> Int {
        let fromFolder = FolderSelection.crawlPath(from)
        let toFolder = FolderSelection.crawlPath(to)
        guard fromFolder != toFolder, !FolderSelection.isInside(toFolder, fromFolder),
              !FolderSelection.isInside(fromFolder, toFolder) else {
            throw Failure(message: "that's the same folder, or one is inside the other")
        }
        guard FileManager.default.fileExists(atPath: toFolder) else {
            throw Failure(message: "there's no folder at \(to)")
        }
        let ranges = IndexStore.pathRanges(under: fromFolder)
        let toPrefix = toFolder.hasSuffix("/") ? toFolder : toFolder + "/"
        let paths = try recordedPaths().compactMap { path -> (from: String, to: String, size: Int64?, mtime: Int64?, changed: Bool)? in
            guard let prefix = ranges.map(\.from).filter({ path.hasPrefix($0) }).max(by: { $0.count < $1.count })
            else { return nil }
            let newPath = toPrefix + String(path.dropFirst(prefix.count))
            let info = FileSystem.info(of: newPath)
            var old: (Int64, Int64)?
            try db.query("SELECT size, mtime FROM scan WHERE path = ?", [.text(path)]) {
                old = ($0.int(0), $0.int(1))
            }
            let changed = info.map { info in
                old.map { info.size != $0.0 || abs(info.mtime - Double($0.1)) > 0.001 } ?? false
            } ?? false
            return (path, newPath, info?.size, info.map { Int64($0.mtime) }, changed)
        }
        guard !paths.isEmpty else { return 0 }
        try follow(moved: paths.map { ($0.from, $0.to, $0.size, $0.mtime) }, removed: [])
        for path in paths where path.changed {
            // `follow` rewrote the scan's size/date; marking it failed after that keeps the face worker from trusting
            // the old measurements on a changed picture.
            try db.run("UPDATE scan SET status = ?, attempts = 0 WHERE path = ?",
                       [.text(ScanStatus.failed.rawValue), .text(path.to)])
        }
        return paths.count
    }

    /// or was renamed (the index follows it by inode) keeps its faces, labels and rejections under the new path; a photo that was deleted loses
    /// them, embedding copies included (privacy, §11). `removed` is what the sync dropped; the caller passes only the files that are really gone.
    /// Undo is cleared only when a label or rejection went, since the log holds copies of those rows.
    @discardableResult
    public func follow(moved: [(from: String, to: String, size: Int64?, mtime: Int64?)], removed: [String]) throws -> Removal {
        var removal = Removal()
        guard !moved.isEmpty || !removed.isEmpty else { return removal }
        try db.transaction {
            for move in moved where move.from != move.to {
                // Anything already recorded under the new path is stale: the index did not know that path before.
                var stale = Removal()
                try deleteRows(at: move.to, into: &stale)
                for table in ["face", "scan", "label", "rejection", "content"] {
                    try db.run("UPDATE \(table) SET path = ? WHERE path = ?", [.text(move.to), .text(move.from)])
                }
                // A conversion writes a new file with a new size/date; without these the face worker would see a
                // changed picture and read it again, detaching the labels the move just kept.
                try db.run("UPDATE face SET size = coalesce(?, size), mtime = coalesce(?, mtime) WHERE path = ?",
                           [move.size.map { .int($0) } ?? .null, move.mtime.map { .int($0) } ?? .null, .text(move.to)])
                try db.run("UPDATE scan SET size = coalesce(?, size), mtime = coalesce(?, mtime) WHERE path = ?",
                           [move.size.map { .int($0) } ?? .null, move.mtime.map { .int($0) } ?? .null, .text(move.to)])
            }
            for path in removed { try deleteRows(at: path, into: &removal) }
            try dropEmptyGroups()
            if removal.labels + removal.rejections > 0 { try db.run("DELETE FROM op_log") }
        }
        return removal
    }

    /// A rotate, flip or resize keeps the picture's identity: the face rows, their groups and the labels stay, moved to
    /// where the same face is on the new pixels. Nothing is detected or embedded again, so a confirmed name never goes
    /// back to review and cannot land on another person on a group photo. `before`/`after` are the displayed pixel sizes;
    /// boxes are in the prepared picture's coordinates (long side at most 1024), as the detector stored them.
    ///
    /// The search service calls this while the index helper is stopped, the same single-writer window `follow` uses, so
    /// the usual table ownership is not asked here.
    @discardableResult
    public func transformed(path: String, size: Int64, mtime: Int64,
                            before: (width: Int, height: Int), after: (width: Int, height: Int),
                            rotate: Int, flip: String?) throws -> Int {
        let old = Self.prepared(before.width, before.height)
        let new = Self.prepared(after.width, after.height)
        let degrees = ((rotate % 360) + 360) % 360
        var moved = 0
        try db.transaction {
            var faces: [(id: Int64, box: FaceBox, landmarks: String?)] = []
            try db.query("SELECT id, x, y, w, h, landmarks FROM face WHERE path = ?", [.text(path)]) {
                faces.append(($0.int(0), FaceBox(x: $0.double(1), y: $0.double(2), w: $0.double(3), h: $0.double(4)),
                              $0.text(5)))
            }
            for face in faces {
                let (turned, frame) = Self.turned(face.box, in: old, degrees: degrees, flip: flip)
                let placed = Self.scaled(turned, from: frame, to: new)
                let landmarks = face.landmarks.flatMap {
                    Self.turnedLandmarks($0, in: old, degrees: degrees, flip: flip, from: frame, to: new)
                }
                try db.run("""
                    UPDATE face SET x = ?, y = ?, w = ?, h = ?, landmarks = ?, size = ?, mtime = ?, scale = ?,
                        orientation = 1 WHERE id = ?
                    """, [.double(placed.x), .double(placed.y), .double(placed.w), .double(placed.h),
                          .optional(landmarks), .int(size), .int(mtime), .double(Self.preparedScale(after)), .int(face.id)])
                moved += 1
            }
            // Labels and rejections are anchors too: a name waiting for review, or an earlier "not this person", must
            // point at the same place after the frame turned.
            for table in ["label", "rejection"] {
                var anchors: [(id: Int64, box: FaceBox)] = []
                try db.query("SELECT id, x, y, w, h FROM \(table) WHERE path = ?", [.text(path)]) {
                    anchors.append(($0.int(0), FaceBox(x: $0.double(1), y: $0.double(2), w: $0.double(3), h: $0.double(4))))
                }
                for anchor in anchors {
                    let (turned, frame) = Self.turned(anchor.box, in: old, degrees: degrees, flip: flip)
                    let placed = Self.scaled(turned, from: frame, to: new)
                    try db.run("UPDATE \(table) SET x = ?, y = ?, w = ?, h = ? WHERE id = ?",
                               [.double(placed.x), .double(placed.y), .double(placed.w), .double(placed.h), .int(anchor.id)])
                }
            }
            // The picture is read by the face worker only while this row names another size or date.
            try db.run("UPDATE scan SET size = ?, mtime = ? WHERE path = ?", [.int(size), .int(mtime), .text(path)])
        }
        return moved
    }

    /// The prepared picture `ImageExtractor.prepare` makes: the long side is at most 1024, and a smaller picture is
    /// never enlarged.
    private static func prepared(_ width: Int, _ height: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > 1024 else { return (max(1, width), max(1, height)) }
        let scale = 1024.0 / Double(longest)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    private static func preparedScale(_ size: (width: Int, height: Int)) -> Double {
        let longest = max(size.width, size.height)
        return longest > 1024 ? 1024.0 / Double(longest) : 1
    }

    /// A box after a clockwise turn and a flip, in the frame those two leave (`frame`).
    private static func turned(_ box: FaceBox, in size: (width: Int, height: Int), degrees: Int, flip: String?)
        -> (FaceBox, (width: Int, height: Int)) {
        let w = Double(size.width), h = Double(size.height)
        var box = box
        var frame = size
        switch degrees {
        case 90:
            box = FaceBox(x: h - (box.y + box.h), y: box.x, w: box.h, h: box.w)
            frame = (width: size.height, height: size.width)
        case 180:
            box = FaceBox(x: w - (box.x + box.w), y: h - (box.y + box.h), w: box.w, h: box.h)
        case 270:
            box = FaceBox(x: box.y, y: w - (box.x + box.w), w: box.h, h: box.w)
            frame = (width: size.height, height: size.width)
        default:
            break
        }
        switch flip {
        case "horizontal":
            box = FaceBox(x: Double(frame.width) - (box.x + box.w), y: box.y, w: box.w, h: box.h)
        case "vertical":
            box = FaceBox(x: box.x, y: Double(frame.height) - (box.y + box.h), w: box.w, h: box.h)
        default:
            break
        }
        return (box, frame)
    }

    /// From the turned frame to the new prepared picture: a resize is a scale, and a picture over 1024 px is prepared
    /// at 1024 on its long side, so a resize above that cap changes nothing.
    private static func scaled(_ box: FaceBox, from frame: (width: Int, height: Int), to size: (width: Int, height: Int)) -> FaceBox {
        let sx = Double(size.width) / Double(max(1, frame.width))
        let sy = Double(size.height) / Double(max(1, frame.height))
        let w = Double(size.width), h = Double(size.height)
        var placed = FaceBox(x: box.x * sx, y: box.y * sy, w: box.w * sx, h: box.h * sy)
        placed.w = min(max(0, placed.w), w)
        placed.h = min(max(0, placed.h), h)
        placed.x = min(max(0, placed.x), w - placed.w)
        placed.y = min(max(0, placed.y), h - placed.h)
        return placed
    }

    /// YuNet's landmarks as "x,y,..." in prepared pixels, turned and scaled like the box.
    private static func turnedLandmarks(_ text: String, in size: (width: Int, height: Int), degrees: Int, flip: String?,
                                        from frame: (width: Int, height: Int), to new: (width: Int, height: Int)) -> String? {
        let values = text.split(separator: ",").compactMap { Double($0) }
        guard values.count >= 2, values.count % 2 == 0 else { return nil }
        let w = Double(size.width), h = Double(size.height)
        let sx = Double(new.width) / Double(max(1, frame.width))
        let sy = Double(new.height) / Double(max(1, frame.height))
        var out: [String] = []
        for pair in stride(from: 0, to: values.count, by: 2) {
            var x = values[pair], y = values[pair + 1]
            switch degrees {
            case 90: (x, y) = (h - y, x)
            case 180: (x, y) = (w - x, h - y)
            case 270: (x, y) = (y, w - x)
            default: break
            }
            switch flip {
            case "horizontal": x = Double(frame.width) - x
            case "vertical": y = Double(frame.height) - y
            default: break
            }
            out.append(String(x * sx))
            out.append(String(y * sy))
        }
        return out.joined(separator: ",")
    }

    /// DOWNSTREAM-FORK (2026-11-19): at start, forgets the photos that were deleted while nothing was watching: before this existed, or while
    /// faces were off. A path counts only if its chosen folder is there to be looked in (an unplugged drive is not a deletion) and the file is not.
    @discardableResult
    public func pruneGone(under roots: [String]) throws -> Removal {
        let prefixes = roots.filter { FileManager.default.fileExists(atPath: $0) }
            .flatMap { IndexStore.pathRanges(under: $0).map(\.from) }
        guard !prefixes.isEmpty else { return Removal() }
        let gone = try recordedPaths().filter { path in
            prefixes.contains(where: { path.hasPrefix($0) }) && !FileManager.default.fileExists(atPath: path)
        }
        return try follow(moved: [], removed: gone)
    }

    /// Every path any face table mentions.
    private func recordedPaths() throws -> [String] {
        var paths = Set<String>()
        for table in ["face", "scan", "label", "rejection", "content"] {
            try db.query("SELECT DISTINCT path FROM \(table)") { paths.insert($0.text(0) ?? "") }
        }
        return Array(paths)
    }

    /// One photo's rows in every table, counted and deleted. Inside a transaction of the caller's.
    private func deleteRows(at path: String, into removal: inout Removal) throws {
        let at: [SQLValue] = [.text(path)]
        func count(_ table: String) throws -> Int {
            var n = 0
            try db.query("SELECT COUNT(*) FROM \(table) WHERE path = ?", at) { n = Int($0.int(0)) }
            return n
        }
        removal.faces += try count("face"); removal.scans += try count("scan")
        removal.labels += try count("label"); removal.rejections += try count("rejection")
        try db.run("DELETE FROM grp_face WHERE face_id IN (SELECT id FROM face WHERE path = ?)", at)
        for table in ["face", "scan", "label", "rejection", "content"] { try db.run("DELETE FROM \(table) WHERE path = ?", at) }
    }

    private func dropEmptyGroups() throws {
        try db.run("DELETE FROM grp WHERE id NOT IN (SELECT group_id FROM grp_face)")
    }

    /// "Delete all face data": the faces file goes (the cached crops are the caller's, in the previews folder). Not undoable.
    public static func deleteAllData(in directory: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let url = directory.appendingPathComponent(file + suffix)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
