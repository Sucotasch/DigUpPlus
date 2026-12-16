import Foundation

/// A file as the index knows it.
public struct FileRecord: Sendable {
    public let id: Int64
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let mtime: Double
    public let inode: UInt64
    public let device: UInt64
    public let state: String
    /// Why it was skipped or failed, or how far a long file has been read.
    public let detail: String?
    /// A recording read by its tags alone (`Candidate.tagsOnly`): the way it's read, kept so a restart reads it the
    /// same and a rule change can tell what changed.
    public let tagsOnly: Bool
    /// Text on the picture (`Candidate.ocrPictures`), kept for the same reason.
    public let ocrPictures: PictureText
    /// A picture's look is indexed (`Candidate.looksPictures`): its image vector, and its place in Images/Screenshots.
    public let looksPictures: Bool
    /// A document is indexed as a document (`Candidate.looksDocuments`): false for a PDF kept only for scan text.
    public let asDocument: Bool
    /// Read the words on a PDF's scanned pages (`Candidate.ocrScans`).
    public let ocrScans: Bool
    /// Find faces in this picture (`Candidate.facesPictures`): the face backfill and grouping leave it out otherwise.
    public let facesPictures: Bool
    /// A video's reading (`Candidate.videoKeyframes`/`videoMaxFrames`/`videoSound`): only keyframes, frame limit,
    /// soundtrack. Kept on the row so a rule change re-reads exactly the videos whose reading changed.
    public let videoKeyframes: Bool
    public let videoMaxFrames: Int
    public let videoSound: Bool
    /// A video's compact look-alike fingerprint (16 sampled Phash256 frames), nil until computed.
    public let videoFingerprint: VideoFingerprint?
}

/// The on-disk index: one SQLite file with files, their segments (with fp16 vectors), and an FTS5 table.
///
/// Vectors live in the same database as everything else, so a crash can never leave them out of step with the
/// rows that describe them. At this scale (~20k vectors, ~30 MB) brute-force search over an in-memory copy is a
/// few milliseconds; no vector database needed.
public final class IndexStore {
    public let directory: URL
    public let db: Database
    static let schemaVersion: Int64 = 22
    /// The grid thumbnail recipe; a change makes every stored thumbnail stale and a new one is made on demand.
    public static let thumbnailRecipe = "jpeg-512/1"
    /// The long side of a stored grid thumbnail (and the largest request answered from it without the original).
    public static let thumbnailPixels = 512

    public struct Thumbnail: Sendable {
        public var width: Int
        public var height: Int
        public var recipe: String
        public var bytes: Data
        public init(width: Int, height: Int, recipe: String, bytes: Data) {
            self.width = width
            self.height = height
            self.recipe = recipe
            self.bytes = bytes
        }
    }

    /// Keyword search's tokenizer. Marks (M*) count as letters, so Bengali vowel signs and Arabic harakat stay inside
    /// their words: by default SQLite splits on them ("কলকাতায়" became "কলক", "ত", "য").
    static let tokenizer = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'"
    /// Keyword search's table: words are matched in `body`, normalized (`SearchText`); `original` keeps the text as it's
    /// written when normalizing changed it (Arabic with hamza or harakat, Bengali with joiners), for showing it.
    static let ftsColumns = "name, body, original UNINDEXED, tokenize = \"\(tokenizer)\""

    /// When set, `pending`, `pendingCount` and `counts` see only files under these folders: the app's helper sets the
    /// folders that are connected right now, so files on an unplugged drive neither fail nor count as waiting.
    public var scope: [String]? {
        didSet { scopeReady = false }
    }
    /// Subfolders left out inside the scope's roots: the rows a crawl before the folder was skipped left there are not
    /// in its counts or waiting either, and the searcher's hit filter uses the same list.
    public var scopeSkipped: [String] = [] {
        didSet { scopeReady = false }
    }
    private var scopeReady = false
    /// The ranges live in a temporary table: one chosen folder is two ranges, and SQLite refuses an expression of about
    /// a thousand terms ("Expression tree is too large", upstream #166), so a few hundred folders stopped every query.
    /// Joining the small table lets each range scan the UNIQUE path index instead.
    private static let scopeJoinSQL = " JOIN digup_scope ON files.path >= digup_scope.lo AND files.path < digup_scope.hi"

    /// The `JOIN` that narrows a query on `files` to the scope's ranges (empty without a scope).
    private func scopeJoin() throws -> String {
        guard let scope else { return "" }
        if scopeReady { return Self.scopeJoinSQL }
        try db.execute("CREATE TEMP TABLE IF NOT EXISTS digup_scope(lo TEXT NOT NULL, hi TEXT NOT NULL)")
        try db.run("DELETE FROM digup_scope")
        let ranges = Self.scopeRanges(roots: scope, skipped: scopeSkipped)
        try db.transaction {
            for range in ranges {
                try db.run("INSERT INTO digup_scope(lo, hi) VALUES(?, ?)", [.text(range.from), .text(range.to)])
            }
        }
        scopeReady = true
        return Self.scopeJoinSQL
    }

    /// Ranges that overlap or touch, as one: a nested chosen folder and the two spellings of one folder would otherwise
    /// match a path twice through the join.
    static func mergedRanges(_ ranges: [(from: String, to: String)]) -> [(from: String, to: String)] {
        var out: [(from: String, to: String)] = []
        for range in ranges.sorted(by: { $0.from < $1.from }) {
            if let last = out.last, range.from <= last.to {
                out[out.count - 1].to = max(last.to, range.to)
            } else {
                out.append(range)
            }
        }
        return out
    }

    /// The scope's ranges: each chosen root with the skipped folders inside it cut out, then all roots merged. A
    /// folder chosen inside a skipped one (an explicit choice under an excluded ancestor) keeps its own range, so the
    /// skip of the ancestor does not cut the branch that was chosen back in.
    static func scopeRanges(roots: [String], skipped: [String]) -> [(from: String, to: String)] {
        var out: [(from: String, to: String)] = []
        for root in roots {
            let cut = skipped.filter { FolderSelection.isInside($0, root) }.flatMap(Self.pathRanges(under:))
            let ranges = cut.isEmpty ? Self.pathRanges(under: root)
                                     : Self.subtracting(cut, from: Self.pathRanges(under: root))
            out.append(contentsOf: ranges)
        }
        return mergedRanges(out)
    }

    /// The scope's ranges with the skipped folders' ranges cut out: a file under a skipped subfolder is outside the
    /// scope even when a crawl before the skip left its row.
    static func subtracting(_ cut: [(from: String, to: String)], from ranges: [(from: String, to: String)])
        -> [(from: String, to: String)] {
        var out = mergedRanges(ranges)
        for hole in mergedRanges(cut) {
            var left: [(from: String, to: String)] = []
            for range in out {
                if hole.to <= range.from || hole.from >= range.to { left.append(range); continue }
                if range.from < hole.from { left.append((range.from, hole.from)) }
                if hole.to < range.to { left.append((hole.to, range.to)) }
            }
            out = left
        }
        return out
    }

    /// The ranges of the UNIQUE path index that hold the files under `folder`. Paths are stored as a walk reports them,
    /// which isn't always how the folder is spelled here: `standardizedFileURL` says /var where the walk says
    /// /private/var, and decomposes a name with accents or Hangul that the disk keeps precomposed ("Café", Google
    /// Drive's "내 드라이브"). Swift's `==` takes those for the same folder; SQLite compares bytes. So: a range for the
    /// folder as given, and one for its real path when that's spelled differently.
    static func pathRanges(under folder: String) -> [(from: String, to: String)] {
        var spellings = [folder, FolderSelection.capitalisedDrive(folder)]
        let real = FolderSelection.realPath(folder)
        if !real.utf8.elementsEqual(folder.utf8) { spellings.append(real) }
        var seen = Set<String>()
        return spellings.filter { seen.insert($0).inserted }.map { path in
            let prefix = path.hasSuffix("/") ? path : path + "/"
            return (prefix, prefix + "\u{10FFFF}")
        }
    }

    /// The main index's file in the index folder.
    public static let mainFile = "index.sqlite"
    /// The code index (`IndexOptions.code`) is a file of its own beside it: code search never moves the rest (its
    /// meaning scale, its keyword results, the vectors search keeps in memory), and turning it off deletes one file.
    public static let codeFile = "code.sqlite"

    public let file: URL

    public init(directory: URL, file name: String = IndexStore.mainFile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        file = directory.appendingPathComponent(name)
        db = try Database(path: file.path)
        try migrate()
    }

    /// Bytes on disk: the database and its write-ahead log.
    public static func size(of file: URL) -> Int64 {
        [file.path, file.path + "-wal"].reduce(0) { total, path in
            total + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0)
        }
    }

    /// Schema changes ship as one migration each, and the layout below was designed to need as few as possible
    /// (every forced migration is paid for by every user).
    private func migrate() throws {
        var version: Int64 = 0
        try db.query("PRAGMA user_version") { version = $0.int(0) }
        guard version <= Self.schemaVersion else {
            throw Database.Failure(message: "this index was made by a newer DigUp (schema \(version))")
        }
        guard version < Self.schemaVersion else {
            try checkPhashRecipe()
            try checkVideoFingerprintRecipe()
            return
        }
        // The app and its helper can open the index at the same moment: one migrates while the other waits for it (up
        // to a minute, not the usual 5 s), then sees it done.
        try db.execute("PRAGMA busy_timeout = 60000")
        defer { try? db.execute("PRAGMA busy_timeout = 5000") }
        try db.transaction {
            try db.query("PRAGMA user_version") { version = $0.int(0) }
            if version == 0 { try create() }
            // Earlier migrations call `requeue`, which clears video_fp; make sure the column exists before they run.
            if version >= 1, version < Self.schemaVersion { try migrateVideoFingerprints() }
            if version == 1 { try migrateKeywordSearch() }
            if (1...2).contains(version) { try migrateScreenshotText() }
            if (1...3).contains(version) { try migrateVectorNames() }
            if (1...4).contains(version) { try migrateLongFiles() }
            if (1...5).contains(version) { try migrateTagsOnly() }
            if (1...6).contains(version) { try migratePhash() }
            if (1...7).contains(version) { try migrateOCRFields() }
            if (1...8).contains(version) { try migratePictureLook() }
            if (1...9).contains(version) { try migrateDocumentResult() }
            if (1...10).contains(version) { try migrateSearchIndexes() }
            if (1...11).contains(version) { try migrateTags() }
            if (1...12).contains(version) { try migrateTagRules() }
            if (1...13).contains(version) { try migrateTagHierarchy() }
            if (1...14).contains(version) { try migrateTagLog() }
            if (1...15).contains(version) { try migrateFacesPictures() }
            if (1...16).contains(version) { try migrateTagAliasSource() }
            if (1...17).contains(version) { try migrateDirMtimes() }
            if (1...18).contains(version) { try migrateThumbnails() }
            if (1...19).contains(version) { try migrateSegmentThumbnails() }
            if (1...20).contains(version) { try migrateVideoReading() }
            if (1...21).contains(version) { try migrateVideoFingerprints() }
        }
        try checkPhashRecipe()
        try checkVideoFingerprintRecipe()
    }

    private func create() throws {
        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                inode INTEGER NOT NULL,
                device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending',   -- pending | done | partial | skipped | failed | deferred
                detail TEXT,                              -- why skipped/failed, or how far a long file has been read
                info TEXT,                                -- JSON: pixels, pages, duration, date taken; read_to/read_end
                indexed_at REAL,
                tags_only INTEGER NOT NULL DEFAULT 0,     -- a recording read by its tags alone
                ocr_pictures TEXT NOT NULL DEFAULT 'screenshots',  -- text on pictures: off, screenshots or all
                ocr_scans INTEGER NOT NULL DEFAULT 0,     -- words on a PDF's scanned pages
                looks INTEGER NOT NULL DEFAULT 1,         -- a picture's image vector (0: its words only)
                as_document INTEGER NOT NULL DEFAULT 1,   -- a PDF shown as a document (0: its scanned pages' text only)
                faces_pictures INTEGER NOT NULL DEFAULT 1, -- find faces in this picture (0: the folder says no)
                video_keyframes INTEGER NOT NULL DEFAULT 0, -- sample only keyframes (0: full decode)
                video_max_frames INTEGER NOT NULL DEFAULT 1200, -- frames kept per video at most
                video_sound INTEGER NOT NULL DEFAULT 1,   -- read the video's soundtrack (0: skip)
                phash BLOB,                               -- Phash256 of a picture: Find similar's groups
                video_fp BLOB                             -- VideoFingerprint: 16 frame hashes and duration
            );
            CREATE INDEX files_inode ON files(device, inode);
            CREATE INDEX files_state ON files(state, kind);
            CREATE TABLE segments(
                id INTEGER PRIMARY KEY,
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,       -- SegmentKind
                modality TEXT NOT NULL,   -- Modality of the vector ('none' when there is no vector)
                loc REAL,                 -- PDF page number, or start second for audio/video
                loc_end REAL,
                excerpt TEXT,
                vec BLOB                  -- 768 × float16, L2-normalized
            );
            CREATE INDEX segments_file ON segments(file);
            -- The OCR set (Searcher.reloadFiles) by kind: an OR over the whole table took 455-462 ms on 127k segments
            -- (2026-11-28), while these partial indexes answer it in 0.05 ms.
            CREATE INDEX segments_ocr_file ON segments(file) WHERE kind = 'ocr';
            CREATE INDEX segments_page_file ON segments(file) WHERE kind = 'page_image';
            CREATE INDEX files_ocr_scans ON files(ocr_scans) WHERE ocr_scans = 1;
            CREATE TABLE tags(
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL,
                key TEXT NOT NULL UNIQUE
            );
            CREATE TABLE file_tags(
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                tag INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                source TEXT NOT NULL DEFAULT 'user',
                PRIMARY KEY(file, tag)
            );
            CREATE INDEX file_tags_tag ON file_tags(tag);
            -- What the person did to an imported or derived tag, so the next scan or person sync honours it:
            -- an alias maps an imported key to its renamed tag, a mute hides it (file 0 = every file).
            CREATE TABLE tag_aliases(
                old_key TEXT PRIMARY KEY,
                new_key TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT ''    -- '' a rename by the person, 'face:<id>' a person's alias
            );
            CREATE TABLE tag_mutes(
                key TEXT NOT NULL,
                file INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(key, file)
            );
            -- The last manager edits: a full snapshot of the tag tables and the people's tag names, so rename/delete
            -- can be undone across both databases (the SearchService applies the people).
            CREATE TABLE tag_log(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                operation TEXT NOT NULL,
                detail TEXT NOT NULL,
                tags TEXT NOT NULL,
                persons TEXT NOT NULL,
                date INTEGER NOT NULL
            );
            -- Prompt terms the person said no to, per file; adding the tag clears it.
            CREATE TABLE prompt_mutes(
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                term TEXT NOT NULL,
                PRIMARY KEY(file, term)
            );
            -- A read-only collection's fast start: each folder's own modification date, so an unchanged folder's files
            -- are not looked at. Not a file cache: only directories, and only for fast-start roots.
            CREATE TABLE dir_mtimes(
                path TEXT PRIMARY KEY,
                mtime REAL NOT NULL
            );
            -- The grid's 512 px previews, kept with the index: a page of results reads these small pictures instead of
            -- the originals. `recipe` changes when the size or format does.
            CREATE TABLE thumbnails(
                file INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                recipe TEXT NOT NULL,
                bytes BLOB NOT NULL
            );
            -- A video frame's or PDF page's small picture, for the grid hit that points at that moment/page.
            CREATE TABLE segment_thumbnails(
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                loc REAL NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                recipe TEXT NOT NULL,
                bytes BLOB NOT NULL,
                PRIMARY KEY(file, loc)
            );
            CREATE VIRTUAL TABLE fts USING fts5(\(Self.ftsColumns));
            INSERT INTO meta(key, value) VALUES('phash_recipe', '\(Phash256.recipe)');
            INSERT INTO meta(key, value) VALUES('video_fp_recipe', '\(VideoFingerprint.recipe)');
            PRAGMA user_version = \(Self.schemaVersion);
            """)
    }

    /// Schema 1 → 2: keyword search with whole Bengali and Arabic words (`tokenizer`) over normalized text
    /// (`SearchText`). The words are rebuilt from what's stored, without reading any file. PDFs whose text layer came
    /// out garbled (`PageTextProblem`) are queued again, to be read as pictures or by OCR.
    private func migrateKeywordSearch() throws {
        try db.execute("CREATE VIRTUAL TABLE fts_new USING fts5(\(Self.ftsColumns))")
        // Row by row: an index can hold tens of megabytes of text, and the app may be the one migrating.
        try db.query("SELECT rowid, name, body FROM fts") { row in
            let body = row.text(2) ?? ""
            try db.run("INSERT INTO fts_new(rowid, name, body, original) VALUES(?, ?, ?, ?)",
                       [.int(row.int(0)), .text(SearchText.normalized(row.text(1) ?? ""))] + Self.keywordText(body))
        }
        var garbled = Set<Int64>()
        try db.query("""
            SELECT s.file, fts.body FROM fts JOIN segments s ON s.id = fts.rowid JOIN files f ON f.id = s.file
            WHERE f.kind = 'pdf' AND s.kind IN ('page', 'page_image')
            """) { row in
            if PageTextProblem.check(row.text(1) ?? "") != nil { garbled.insert(row.int(0)) }
        }
        try db.execute("DROP TABLE fts; ALTER TABLE fts_new RENAME TO fts; PRAGMA user_version = 2;")
        for file in garbled { try requeue(file) }
    }

    /// Schema 2 → 3: a screenshot's OCR text is for keyword search only, and its meaning comes from the picture. The
    /// text vectors made screenshots outrank better matches in the evals; they go, nothing is read again.
    private func migrateScreenshotText() throws {
        try db.execute("UPDATE segments SET vec = NULL, modality = 'none' WHERE kind = 'ocr'; PRAGMA user_version = 3;")
    }

    /// Schema 3 → 4: indexes name their vectors by a vector version, not by the llama.cpp build that made them, so a
    /// llama.cpp update that leaves the vectors alone keeps the index (`LlamaEmbedder.vectorVersion`). Every index so
    /// far comes from b11461, which made version 1. Nothing is embedded again.
    private func migrateVectorNames() throws {
        try db.execute("""
            UPDATE meta SET value = replace(value, ' llama.cpp-b11461-metal ', ' llama.cpp-vectors1 ')
            WHERE key IN ('fingerprint', 'vector_source');
            PRAGMA user_version = 4;
            """)
    }

    /// Schema 4 → 5: long files are finished after the first pass (`Indexer.finishLongFiles`), from where they stopped,
    /// which until now was always page 30 of a PDF over 50 pages (already `partial`) and chunk 40 of a document (`done`,
    /// with 40 chunks). Those documents become `partial`; how many chunks they have is guessed from their length until
    /// the later pass counts them. And text that's mostly digits loses its vectors (`SearchText.hasWords`), as it
    /// would if it were indexed now. Nothing is read or embedded here.
    private func migrateLongFiles() throws {
        var digits: [Int64] = []
        try db.query("""
            SELECT s.id, coalesce(fts.original, fts.body) FROM segments s JOIN fts ON fts.rowid = s.id
            WHERE s.kind IN ('page', 'chunk') AND s.vec IS NOT NULL
            """) { row in
            if !SearchText.hasWords(row.text(1) ?? "") { digits.append(row.int(0)) }
        }
        for id in digits { try db.run("UPDATE segments SET vec = NULL, modality = 'none' WHERE id = ?", [.int(id)]) }
        let limits = IndexOptions()
        try db.execute("""
            UPDATE files SET detail = 'read to page 30', info = json_set(info, '$.read_to', '30', '$.read_end',
                CAST(MIN(CAST(json_extract(info, '$.pages') AS INTEGER), \(limits.maxPages)) AS TEXT))
            WHERE kind = 'pdf' AND state = 'partial' AND info IS NOT NULL;
            UPDATE files SET state = 'partial', detail = 'read to chunk 40', info = json_set(info, '$.read_to', '40',
                '$.read_end', CAST(MIN(MAX(41, (CAST(json_extract(info, '$.chars') AS INTEGER) + 1599) / 1600),
                                       \(limits.maxChunks)) AS TEXT))
            WHERE kind = 'doc' AND state = 'done' AND json_extract(info, '$.chunks') = '40';
            PRAGMA user_version = 5;
            """)
    }

    /// Schema 5 → 6: a recording's way of being read is kept with its row (`tags_only`), so the indexer knows after a
    /// restart and a rule change can re-read exactly what changed. Rows that were already read by their tags (`info`
    /// says so, what 0.1.6 wrote) start as such; nothing is read again for them. A test index can be a current schema
    /// with an older version stamped on it, so the column is added only when it isn't there.
    private func migrateTagsOnly() throws {
        var hasColumn = false
        try db.query("PRAGMA table_info(files)") { row in
            if row.text(1) == "tags_only" { hasColumn = true }
        }
        try db.transaction {
            if !hasColumn {
                try db.run("ALTER TABLE files ADD COLUMN tags_only INTEGER NOT NULL DEFAULT 0")
            }
            try db.run("UPDATE files SET tags_only = 1 WHERE json_extract(info, '$.tags') = '1'")
            try db.execute("PRAGMA user_version = 6")
        }
    }

    /// Schema 6 → 7: a picture's look-alike fingerprint, for Find similar's groups. Pictures indexed from now on get
    /// one as they are read; older rows are filled by `digup phash`, and a picture without one simply doesn't group
    /// (nothing is read or re-embedded here).
    private func migratePhash() throws {
        var hasColumn = false
        try db.query("PRAGMA table_info(files)") { row in
            if row.text(1) == "phash" { hasColumn = true }
        }
        try db.transaction {
            if !hasColumn { try db.execute("ALTER TABLE files ADD COLUMN phash BLOB") }
            try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES('phash_recipe', ?)",
                       [.text(Phash256.recipe)])
            // An index that was schema 6 was written before WIC decoded anything here, so its pictures can't hold the
            // vectors of torn copies (readAgainOnce) and needn't be read again.
            try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES('pictures_repacked', '1')")
            try db.execute("PRAGMA user_version = 7")
        }
    }

    /// Schema 7 → 8: whether a folder reads the words on its pictures (`ocr_pictures`: off, screenshots, all) and on
    /// its PDFs' scanned pages (`ocr_scans`). The default is `off`: 0.1.15 read no words at all, so that is what its rows
    /// meant, and a rule that changes either bit requeues exactly the files it changes (`Indexer.sync`). Writing
    /// `'screenshots'` here instead would have every picture of every rule-less folder re-read once for nothing.
    private func migrateOCRFields() throws {
        var columns = Set<String>()
        try db.query("PRAGMA table_info(files)") { row in
            if let name = row.text(1) { columns.insert(name) }
        }
        try db.transaction {
            if !columns.contains("ocr_pictures") {
                try db.execute("ALTER TABLE files ADD COLUMN ocr_pictures TEXT NOT NULL DEFAULT 'off'")
            }
            if !columns.contains("ocr_scans") {
                try db.execute("ALTER TABLE files ADD COLUMN ocr_scans INTEGER NOT NULL DEFAULT 0")
            }
            try db.execute("PRAGMA user_version = 8")
        }
    }

    /// Schema 8 → 9: whether a picture's look is indexed at all (`looks`), so a folder can keep the words on a
    /// screenshot without its image vector and without showing it among the pictures. A row made before this looked at
    /// its pictures.
    private func migratePictureLook() throws {
        var hasColumn = false
        try db.query("PRAGMA table_info(files)") { if $0.text(1) == "looks" { hasColumn = true } }
        try db.transaction {
            if !hasColumn { try db.execute("ALTER TABLE files ADD COLUMN looks INTEGER NOT NULL DEFAULT 1") }
            try db.execute("PRAGMA user_version = 9")
        }
    }

    /// Schema 9 → 10: whether a PDF is shown as a document (`as_document`), or kept only for its scanned pages' text.
    /// A row made before this was a document.
    private func migrateDocumentResult() throws {
        var hasColumn = false
        try db.query("PRAGMA table_info(files)") { if $0.text(1) == "as_document" { hasColumn = true } }
        try db.transaction {
            if !hasColumn { try db.execute("ALTER TABLE files ADD COLUMN as_document INTEGER NOT NULL DEFAULT 1") }
            try db.execute("PRAGMA user_version = 10")
        }
    }

    /// Schema 10 → 11: the OCR set was found by scanning every segment (455–462 ms on 127 443 segments, measured
    /// 2026-11-28, on every `Searcher` load). Partial indexes for the two kinds plus the `files` flag, and the UNION in
    /// `Searcher.reloadFiles`, answer it in 0.05 ms; no file is read again and nothing else changes.
    private func migrateSearchIndexes() throws {
        try db.transaction {
            try db.execute("""
                CREATE INDEX IF NOT EXISTS segments_ocr_file ON segments(file) WHERE kind = 'ocr';
                CREATE INDEX IF NOT EXISTS segments_page_file ON segments(file) WHERE kind = 'page_image';
                CREATE INDEX IF NOT EXISTS files_ocr_scans ON files(ocr_scans) WHERE ocr_scans = 1;
                PRAGMA user_version = 11;
                """)
        }
    }

    /// Schema 11 → 12: tags. The index is still derived data, but a person's own tags are not: they live in their own
    /// tables, survive `resetAll` (a `--reindex` keeps the rows), and are removed only with the files they belong to.
    private func migrateTags() throws {
        try db.transaction {
            try db.execute("""
                CREATE TABLE IF NOT EXISTS tags(
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    key TEXT NOT NULL UNIQUE
                );
                CREATE TABLE IF NOT EXISTS file_tags(
                    file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                    tag INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                    source TEXT NOT NULL DEFAULT 'user',
                    PRIMARY KEY(file, tag)
                );
                CREATE INDEX IF NOT EXISTS file_tags_tag ON file_tags(tag);
                PRAGMA user_version = 12;
                """)
        }
    }

    /// Schema 12 → 13: a rename or a delete of an imported or face-derived tag is a decision, not a guess. An alias
    /// maps the file's own key to the renamed tag, a mute hides it (for one file, or for all), so the next scan or
    /// person sync honours what the person did instead of bringing the old tag back.
    private func migrateTagRules() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS tag_aliases(
                old_key TEXT PRIMARY KEY,
                new_key TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS tag_mutes(
                key TEXT NOT NULL,
                file INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(key, file)
            );
            PRAGMA user_version = 13;
            """)
    }

    /// Schema 13 → 14: one hierarchy spelling. A stored `People|Jane` (an old Lightroom import) becomes
    /// `People/Jane`; if that tag already exists the file rows are unioned and the old id goes. Aliases and mutes
    /// follow their keys. `IndexStore.tagName` normalizes new reads, so this only converts what is already stored.
    private func migrateTagHierarchy() throws {
        var legacy: [(id: Int64, name: String)] = []
        try db.query("SELECT id, name FROM tags WHERE key LIKE '%|%'") { legacy.append(($0.int(0), $0.text(1) ?? "")) }
        for tag in legacy {
            guard let (newName, newKey) = Self.tagName(tag.name) else { continue }
            if let existing = try tagIDIfExists(key: newKey), existing != tag.id {
                try db.run("""
                    INSERT OR IGNORE INTO file_tags(file, tag, source)
                    SELECT file, ?, source FROM file_tags WHERE tag = ?
                    """, [.int(existing), .int(tag.id)])
                try db.run("DELETE FROM file_tags WHERE tag = ?", [.int(tag.id)])
                try db.run("DELETE FROM tags WHERE id = ?", [.int(tag.id)])
            } else {
                try db.run("UPDATE tags SET name = ?, key = ? WHERE id = ?",
                           [.text(newName), .text(newKey), .int(tag.id)])
            }
        }
        var aliases: [(old: String, new: String)] = []
        try db.query("SELECT old_key, new_key FROM tag_aliases WHERE old_key LIKE '%|%' OR new_key LIKE '%|%'") {
            aliases.append(($0.text(0) ?? "", $0.text(1) ?? ""))
        }
        for alias in aliases {
            let oldKey = Self.tagName(alias.old)?.key ?? alias.old
            let newKey = Self.tagName(alias.new)?.key ?? alias.new
            guard oldKey != alias.old || newKey != alias.new else { continue }
            if oldKey == alias.old {
                // Only the target changed: deleting the row here would take the rename with it.
                try db.run("UPDATE tag_aliases SET new_key = ? WHERE old_key = ?", [.text(newKey), .text(alias.old)])
            } else {
                try db.run("INSERT OR IGNORE INTO tag_aliases(old_key, new_key) VALUES(?, ?)",
                           [.text(oldKey), .text(newKey)])
                try db.run("DELETE FROM tag_aliases WHERE old_key = ?", [.text(alias.old)])
            }
        }
        var mutes: [(key: String, file: Int64)] = []
        try db.query("SELECT key, file FROM tag_mutes WHERE key LIKE '%|%'") { mutes.append(($0.text(0) ?? "", $0.int(1))) }
        for mute in mutes {
            let key = Self.tagName(mute.key)?.key ?? mute.key
            guard key != mute.key else { continue }
            try db.run("INSERT OR IGNORE INTO tag_mutes(key, file) VALUES(?, ?)", [.text(key), .int(mute.file)])
            try db.run("DELETE FROM tag_mutes WHERE key = ? AND file = ?", [.text(mute.key), .int(mute.file)])
        }
        try db.execute("PRAGMA user_version = 14")
    }

    /// Schema 14 → 15: the tag manager's Undo. A manager rename or delete is destructive (a merge moves rows, a
    /// delete takes a tag from every file), and it also changes a person's own tag name. One log row keeps the whole
    /// tag tables and the people's tag names before the edit, so both databases can be put back together.
    private func migrateTagLog() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS tag_log(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                operation TEXT NOT NULL,
                detail TEXT NOT NULL,
                tags TEXT NOT NULL,
                persons TEXT NOT NULL,
                date INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS prompt_mutes(
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                term TEXT NOT NULL,
                PRIMARY KEY(file, term)
            );
            PRAGMA user_version = 15;
            """)
    }

    /// Schema 15 → 16: a folder can say no to faces. Every row starts at yes, which is what the backfill did before
    /// the bit existed; a saved rule is applied by the next sync, which changes only the column.
    private func migrateFacesPictures() throws {
        var has = false
        try db.query("PRAGMA table_info(files)") { has = has || $0.text(1) == "faces_pictures" }
        if !has {
            try db.execute("ALTER TABLE files ADD COLUMN faces_pictures INTEGER NOT NULL DEFAULT 1")
        }
        try db.execute("PRAGMA user_version = 16")
    }

    /// Schema 16 → 17: a person's aliases are tag synonyms (`tag:Mary` reaches `People/Mary Ann`). The row says where
    /// it came from, so removing an alias can't delete a rename the person made by hand.
    private func migrateTagAliasSource() throws {
        var has = false
        try db.query("PRAGMA table_info(tag_aliases)") { has = has || $0.text(1) == "source" }
        if !has {
            try db.execute("ALTER TABLE tag_aliases ADD COLUMN source TEXT NOT NULL DEFAULT ''")
        }
        try db.execute("PRAGMA user_version = 17")
    }

    /// Schema 17 → 18: fast start's directory dates. Empty until a fast-start folder is synced; a missing row means
    /// "no snapshot yet", so the first pass reads the folder normally.
    private func migrateDirMtimes() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS dir_mtimes(
                path TEXT PRIMARY KEY,
                mtime REAL NOT NULL
            );
            PRAGMA user_version = 18;
            """)
    }

    /// Schema 18 → 19: the grid thumbnails live with the index (one small picture per file), so a scroll reads
    /// them instead of the originals.
    private func migrateThumbnails() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS thumbnails(
                file INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                recipe TEXT NOT NULL,
                bytes BLOB NOT NULL
            );
            PRAGMA user_version = 19;
            """)
    }

    /// Schema 19 → 20: the grid thumbnails of video frames and PDF pages, keyed by the hit's `loc`.
    private func migrateSegmentThumbnails() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS segment_thumbnails(
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                loc REAL NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                recipe TEXT NOT NULL,
                bytes BLOB NOT NULL,
                PRIMARY KEY(file, loc)
            );
            PRAGMA user_version = 20;
            """)
    }

    /// Schema 20 → 21: a folder's video rule (keyframes only, frame limit, soundtrack). The defaults keep every
    /// existing video reading exactly as before.
    private func migrateVideoReading() throws {
        var columns = Set<String>()
        try db.query("PRAGMA table_info(files)") { columns.insert($0.text(1) ?? "") }
        if !columns.contains("video_keyframes") {
            try db.execute("ALTER TABLE files ADD COLUMN video_keyframes INTEGER NOT NULL DEFAULT 0")
        }
        if !columns.contains("video_max_frames") {
            try db.execute("ALTER TABLE files ADD COLUMN video_max_frames INTEGER NOT NULL DEFAULT 1200")
        }
        if !columns.contains("video_sound") {
            try db.execute("ALTER TABLE files ADD COLUMN video_sound INTEGER NOT NULL DEFAULT 1")
        }
        try db.execute("PRAGMA user_version = 21")
    }

    /// Schema 21 → 22: a compact look-alike fingerprint for videos (16 sampled frame hashes and duration), computed
    /// on demand by `digup video-phash` or the Duplicate videos window; existing rows stay nil until scanned.
    private func migrateVideoFingerprints() throws {
        var has = false
        try db.query("PRAGMA table_info(files)") { has = has || $0.text(1) == "video_fp" }
        if !has { try db.execute("ALTER TABLE files ADD COLUMN video_fp BLOB") }
        try db.run("INSERT OR IGNORE INTO meta(key, value) VALUES('video_fp_recipe', ?)", [.text(VideoFingerprint.recipe)])
        try db.execute("PRAGMA user_version = 22")
    }

    /// A changed video fingerprint recipe drops stored video fingerprints (they are recomputed on demand); videos and
    /// their vectors stay.
    private func checkVideoFingerprintRecipe() throws {
        guard try meta("video_fp_recipe") != VideoFingerprint.recipe else { return }
        try db.transaction {
            try db.execute("UPDATE files SET video_fp = NULL")
            try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES('video_fp_recipe', ?)",
                       [.text(VideoFingerprint.recipe)])
        }
    }

    /// The fingerprint recipe changed: every stored hash was made the old way, and two recipes together would group
    /// nothing. They go, to be computed again; the pictures and their vectors are untouched.
    private func checkPhashRecipe() throws {
        guard try meta("phash_recipe") != Phash256.recipe else { return }
        try db.transaction {
            try db.execute("UPDATE files SET phash = NULL")
            try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES('phash_recipe', ?)",
                       [.text(Phash256.recipe)])
        }
    }

    // MARK: Meta

    public func meta(_ key: String) throws -> String? {
        var value: String?
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       [.text(key), .text(value)])
        } else {
            try db.run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    // MARK: Files

    static let fileColumns = "id, path, kind, size, mtime, inode, device, state, detail, tags_only, ocr_pictures, ocr_scans, looks, as_document, faces_pictures, video_keyframes, video_max_frames, video_sound, video_fp"

    static func record(_ row: Statement) -> FileRecord {
        FileRecord(id: row.int(0), path: row.text(1) ?? "", kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                   size: row.int(3), mtime: row.double(4), inode: UInt64(bitPattern: row.int(5)),
                   device: UInt64(bitPattern: row.int(6)), state: row.text(7) ?? "pending", detail: row.text(8),
                   tagsOnly: row.int(9) != 0, ocrPictures: PictureText(rawValue: row.text(10) ?? "") ?? .screenshots,
                   looksPictures: row.int(12) != 0, asDocument: row.int(13) != 0, ocrScans: row.int(11) != 0,
                   facesPictures: row.int(14) != 0, videoKeyframes: row.int(15) != 0,
                   videoMaxFrames: max(1, Int(row.int(16))), videoSound: row.int(17) != 0,
                   videoFingerprint: row.blob(18).flatMap(VideoFingerprint.init(data:)))
    }

    /// The pictures a face pass would read under these roots: images, done, and allowed by their folder's Faces bit.
    /// A count for the People window, not the rows themselves (a big library would build thousands of records on every
    /// progress event).
    public func facePictureCount(under roots: [String]) throws -> Int {
        var clauses: [String] = []
        var values: [SQLValue] = []
        for root in roots where !roots.contains(where: { FolderSelection.isInside(root, $0) }) {
            for range in Self.pathRanges(under: root) {
                clauses.append("(path >= ? AND path < ?)")
                values.append(.text(range.from))
                values.append(.text(range.to))
            }
        }
        guard !clauses.isEmpty else { return 0 }
        var count = 0
        try db.query("SELECT COUNT(*) FROM files WHERE kind = 'image' AND state = 'done' AND faces_pictures = 1"
                     + " AND (\(clauses.joined(separator: " OR ")))", values) { count = Int($0.int(0)) }
        return count
    }

    /// Whether any row is under this folder: a read-only collection with nothing indexed yet is read once, then left
    /// alone by the fast-start launch.
    public func hasFiles(under root: String) throws -> Bool {
        for range in Self.pathRanges(under: root) {
            var found = false
            try db.query("SELECT 1 FROM files WHERE path >= ? AND path < ? LIMIT 1",
                         [.text(range.from), .text(range.to)]) { _ in found = true }
            if found { return true }
        }
        return false
    }

    /// The directory dates a fast-start check compares: only the folders under these roots.
    public func directoryMtimes(under roots: [String]) throws -> [String: Double] {
        var out: [String: Double] = [:]
        for root in roots where !roots.contains(where: { FolderSelection.isInside(root, $0) }) {
            for range in Self.pathRanges(under: root) {
                try db.query("SELECT path, mtime FROM dir_mtimes WHERE path >= ? AND path < ?",
                             [.text(range.from), .text(range.to)]) { out[$0.text(0) ?? ""] = $0.double(1) }
            }
        }
        return out
    }

    /// Records the dates of the folders a sync just walked. Untouched folders keep their older row: the next start
    /// must still check them.
    public func setDirectoryMtimes(_ values: [String: Double]) throws {
        guard !values.isEmpty else { return }
        try db.transaction {
            for (path, mtime) in values {
                try db.run("""
                    INSERT INTO dir_mtimes(path, mtime) VALUES(?, ?)
                    ON CONFLICT(path) DO UPDATE SET mtime = excluded.mtime
                    """, [.text(path), .double(mtime)])
            }
        }
    }

    /// A full sync replaces the snapshot under its roots: a folder that is gone must not keep a date that would make
    /// the next start trust a missing tree.
    public func replaceDirectoryMtimes(under roots: [String], with values: [String: Double]) throws {
        try db.transaction {
            for root in roots where !roots.contains(where: { FolderSelection.isInside(root, $0) }) {
                for range in Self.pathRanges(under: root) {
                    try db.run("DELETE FROM dir_mtimes WHERE path >= ? AND path < ?",
                               [.text(range.from), .text(range.to)])
                }
            }
            for (path, mtime) in values {
                try db.run("INSERT OR REPLACE INTO dir_mtimes(path, mtime) VALUES(?, ?)",
                           [.text(path), .double(mtime)])
            }
        }
    }

    /// Every file under one of `roots`.
    public func files(under roots: [String]) throws -> [FileRecord] {
        var out: [FileRecord] = []
        var seen = Set<Int64>()   // each file once, also where two spellings of a folder meet
        // A folder inside another one listed is already covered.
        for root in roots where !roots.contains(where: { FolderSelection.isInside(root, $0) }) {
            for range in Self.pathRanges(under: root) {
                try db.query("SELECT \(Self.fileColumns) FROM files WHERE path >= ? AND path < ?",
                             [.text(range.from), .text(range.to)]) { row in
                    let record = Self.record(row)
                    if seen.insert(record.id).inserted { out.append(record) }
                }
            }
        }
        return out
    }

    /// The file at a path, as the index has it. A search returns paths from here, so they match exactly; a file moved or
    /// deleted since then isn't found.
    public func file(at path: String) throws -> FileRecord? {
        var found: FileRecord?
        try db.query("SELECT \(Self.fileColumns) FROM files WHERE path = ?", [.text(path)]) { found = Self.record($0) }
        return found
    }

    /// The file with this id, if the index still has it.
    public func file(_ id: Int64) throws -> FileRecord? {
        var found: FileRecord?
        try db.query("SELECT \(Self.fileColumns) FROM files WHERE id = ?", [.int(id)]) { found = Self.record($0) }
        return found
    }

    // MARK: Grid thumbnails

    /// The stored grid thumbnail, if one was made with the current recipe.
    public func thumbnail(file id: Int64) throws -> Thumbnail? {
        var found: Thumbnail?
        try db.query("SELECT width, height, recipe, bytes FROM thumbnails WHERE file = ?", [.int(id)]) {
            found = Thumbnail(width: Int($0.int(0)), height: Int($0.int(1)), recipe: $0.text(2) ?? "",
                              bytes: $0.blob(3) ?? Data())
        }
        return found
    }

    /// Several thumbnails in one query for a page of results.
    public func thumbnails(files ids: [Int64]) throws -> [Int64: Thumbnail] {
        guard !ids.isEmpty else { return [:] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var out: [Int64: Thumbnail] = [:]
        try db.query("SELECT file, width, height, recipe, bytes FROM thumbnails WHERE file IN (\(marks))",
                     ids.map { .int($0) }) {
            out[$0.int(0)] = Thumbnail(width: Int($0.int(1)), height: Int($0.int(2)), recipe: $0.text(3) ?? "",
                                       bytes: $0.blob(4) ?? Data())
        }
        return out
    }

    public func setThumbnail(file id: Int64, width: Int, height: Int, recipe: String, bytes: Data) throws {
        try db.run("""
            INSERT INTO thumbnails(file, width, height, recipe, bytes) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(file) DO UPDATE SET width = excluded.width, height = excluded.height,
                recipe = excluded.recipe, bytes = excluded.bytes
            """, [.int(id), .int(Int64(width)), .int(Int64(height)), .text(recipe), .blob(bytes)])
    }

    public func deleteThumbnail(file id: Int64) throws {
        try db.run("DELETE FROM thumbnails WHERE file = ?", [.int(id)])
    }

    /// The stored grid thumbnail of one video frame or PDF page of this file.
    public func segmentThumbnail(file id: Int64, loc: Double) throws -> Thumbnail? {
        var found: Thumbnail?
        try db.query("SELECT width, height, recipe, bytes FROM segment_thumbnails WHERE file = ? AND loc = ?",
                     [.int(id), .double(loc)]) {
            found = Thumbnail(width: Int($0.int(0)), height: Int($0.int(1)), recipe: $0.text(2) ?? "",
                              bytes: $0.blob(3) ?? Data())
        }
        return found
    }

    public func setSegmentThumbnail(file id: Int64, loc: Double, width: Int, height: Int, recipe: String,
                                    bytes: Data) throws {
        try db.run("""
            INSERT INTO segment_thumbnails(file, loc, width, height, recipe, bytes) VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(file, loc) DO UPDATE SET width = excluded.width, height = excluded.height,
                recipe = excluded.recipe, bytes = excluded.bytes
            """, [.int(id), .double(loc), .int(Int64(width)), .int(Int64(height)), .text(recipe), .blob(bytes)])
    }

    public func deleteSegmentThumbnails(file id: Int64) throws {
        try db.run("DELETE FROM segment_thumbnails WHERE file = ?", [.int(id)])
    }

    // MARK: Tags

    /// A tag on one file, with where it came from: `user`, or the file's own metadata (`embedded`).
    public struct FileTag: Sendable, Equatable {
        public let name: String
        public let source: String
    }

    /// One tag and how many files carry it, by source (`user`, `embedded`, `face:<id>`), so the manager can say
    /// where a tag comes from without blocking what the person does to it.
    public struct TagCount: Sendable, Equatable {
        public let name: String
        public let count: Int
        public var sources: [String: Int]
        public init(name: String, count: Int, sources: [String: Int] = [:]) {
            (self.name, self.count, self.sources) = (name, count, sources)
        }
    }

    /// A tag's display name and its case-insensitive key. Whitespace is collapsed and control characters go; a name
    /// longer than 200 characters is not a tag. Nil for an empty result.
    public static func tagName(_ raw: String) -> (name: String, key: String)? {
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        // One hierarchy spelling: Lightroom's `A|B` becomes `A/B`, so an imported person and a face's
        // `People/Name` are the same tag. `|` is not a literal in a path vocabulary.
        let slashed = collapsed.replacingOccurrences(of: "|", with: "/")
        let name = slashed.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }.map(String.init).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200 else { return nil }
        return (name, name.lowercased())
    }

    /// Creates the tag if it is new and returns its id.
    private func tagID(name: String, key: String) throws -> Int64 {
        try db.run("INSERT OR IGNORE INTO tags(name, key) VALUES(?, ?)", [.text(name), .text(key)])
        var id: Int64 = 0
        try db.query("SELECT id FROM tags WHERE key = ?", [.text(key)]) { id = $0.int(0) }
        return id
    }

    /// Where an imported key goes now: through the person's renames. A cycle is treated as unusable rather than
    /// followed forever.
    private func effectiveTagKey(_ key: String) throws -> String? {
        var current = key
        var seen = Set<String>()
        for _ in 0..<8 {
            guard seen.insert(current).inserted else { return nil }
            var next: String?
            try db.query("SELECT new_key FROM tag_aliases WHERE old_key = ?", [.text(current)]) {
                next = $0.text(0)
            }
            guard let next else { return current }
            current = next
        }
        return nil
    }

    private func isTagMuted(_ key: String, file: Int64) throws -> Bool {
        var muted = false
        try db.query("SELECT 1 FROM tag_mutes WHERE key = ? AND (file = 0 OR file = ?) LIMIT 1",
                     [.text(key), .int(file)]) { _ in muted = true }
        return muted
    }

    private func setTagMute(_ key: String, file: Int64) throws {
        try db.run("INSERT OR IGNORE INTO tag_mutes(key, file) VALUES(?, ?)", [.text(key), .int(file)])
    }

    private func clearTagMute(_ key: String, file: Int64) throws {
        try db.run("DELETE FROM tag_mutes WHERE key = ? AND file = ?", [.text(key), .int(file)])
    }

    /// A confirmed face puts its tag back even if an earlier per-file removal hid it.
    public func clearFileTagMute(_ name: String, file id: Int64) throws {
        guard let (_, key) = Self.tagName(name) else { return }
        try clearTagMute(key, file: id)
    }

    /// Prompt terms this file's person said no to; adding the tag clears its term.
    public func promptMutedTerms(file id: Int64) throws -> Set<String> {
        var out = Set<String>()
        try db.query("SELECT term FROM prompt_mutes WHERE file = ?", [.int(id)]) { out.insert($0.text(0) ?? "") }
        return out
    }

    public func mutePromptTerm(file id: Int64, term: String) throws {
        guard let key = Self.tagName(term)?.key else { return }
        try db.run("INSERT OR IGNORE INTO prompt_mutes(file, term) VALUES(?, ?)", [.int(id), .text(key)])
    }

    public func clearPromptTerm(file id: Int64, term: String) throws {
        guard let key = Self.tagName(term)?.key else { return }
        try db.run("DELETE FROM prompt_mutes WHERE file = ? AND term = ?", [.int(id), .text(key)])
    }

    /// The tags on a file, embedded ones included.
    public func tags(ofFile id: Int64) throws -> [FileTag] {
        var out: [FileTag] = []
        try db.query("""
            SELECT t.name, ft.source FROM file_tags ft JOIN tags t ON t.id = ft.tag
            WHERE ft.file = ? ORDER BY t.key
            """, [.int(id)]) { out.append(FileTag(name: $0.text(0) ?? "", source: $0.text(1) ?? "user")) }
        return out
    }

    public func tags(ofFileAt path: String) throws -> [FileTag] {
        guard let file = try file(at: path) else { return [] }
        return try tags(ofFile: file.id)
    }

    /// Every tag with the number of files that carry it, most used first. The scope (`--root` in the MCP server, a
    /// connected drive in the app) applies: a tag used only outside it isn't offered.
    public func tagCounts() throws -> [TagCount] {
        let join = try scopeJoin()
        var byTag: [Int64: (name: String, count: Int, sources: [String: Int])] = [:]
        try db.query("""
            SELECT t.id, t.name, ft.source, COUNT(*) FROM tags t JOIN file_tags ft ON ft.tag = t.id
            JOIN files ON files.id = ft.file\(join)
            GROUP BY t.id, ft.source
            """) {
            let id = $0.int(0), source = $0.text(2) ?? "user", count = Int($0.int(3))
            var entry = byTag[id] ?? ($0.text(1) ?? "", 0, [:])
            entry.count += count
            entry.sources[source, default: 0] += count
            byTag[id] = entry
        }
        return byTag.values.map { TagCount(name: $0.name, count: $0.count, sources: $0.sources) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    /// The key a typed tag stands for: its exact key, or the only tag ending in `/name` (so `tag:Helena` finds
    /// `People/Helena`). An exact key always wins; two people with the same short name resolve to neither.
    private func resolvedTagKey(_ name: String) throws -> String? {
        guard let (_, key) = Self.tagName(name) else { return nil }
        var exact = false
        var suffix: [String] = []
        try db.query("SELECT key FROM tags") {
            let candidate = $0.text(0) ?? ""
            if candidate == key { exact = true }
            else if candidate.hasSuffix("/" + key) { suffix.append(candidate) }
        }
        if exact { return key }
        if suffix.count == 1 { return suffix[0] }
        // A search for a tag's old name after a rename: the alias is still the person's tag.
        return try effectiveTagKey(key)
    }

    /// The files carrying a tag, newest first: the tag-only list and the engine's tag filter both start here.
    public func taggedIDs(_ name: String) throws -> [Int64] {
        guard let key = try resolvedTagKey(name) else { return [] }
        var out: [Int64] = []
        try db.query("""
            SELECT f.id FROM files f JOIN file_tags ft ON ft.file = f.id JOIN tags t ON t.id = ft.tag
            WHERE t.key = ? ORDER BY f.mtime DESC, f.path
            """, [.text(key)]) { out.append($0.int(0)) }
        return out
    }

    /// The files carrying every one of these tags, in the first tag's order (several `tag:` words are AND).
    public func taggedIDs(_ names: [String]) throws -> [Int64] {
        guard let first = names.first else { return [] }
        var ids = try taggedIDs(first)
        for name in names.dropFirst() {
            let other = Set(try taggedIDs(name))
            ids = ids.filter { other.contains($0) }
        }
        return ids
    }

    /// Adds tags to a file. A user tag over an embedded one takes it over (`source` becomes `user`), so the person can
    /// later remove what they added; embedded tags never overwrite a user tag.
    public func addTags(_ names: [String], toFile id: Int64, source: String = "user") throws {
        try db.transaction {
            for raw in names {
                guard let (name, key) = Self.tagName(raw) else { continue }
                // Adding it back is a new decision: the earlier per-file removal no longer hides it, and a prompt
                // term the person had dismissed is no longer a suggestion either.
                try clearTagMute(key, file: id)
                try db.run("DELETE FROM prompt_mutes WHERE file = ? AND term = ?", [.int(id), .text(key)])
                let tag = try tagID(name: name, key: key)
                if source == "user" {
                    try db.run("""
                        INSERT INTO file_tags(file, tag, source) VALUES(?, ?, 'user')
                        ON CONFLICT(file, tag) DO UPDATE SET source = 'user'
                        """, [.int(id), .int(tag)])
                } else {
                    try db.run("INSERT OR IGNORE INTO file_tags(file, tag, source) VALUES(?, ?, ?)",
                               [.int(id), .int(tag), .text(source)])
                }
            }
        }
    }

    /// Removes one source's tags from a file: a person's own by default, or a face's `face:<id>` rows. The removal is
    /// remembered as a per-file mute, so the same tag is not imported back from the file's metadata or a face.
    public func removeTags(_ names: [String], fromFile id: Int64, source: String = "user") throws {
        try db.transaction {
            for raw in names {
                guard let key = try resolvedTagKey(raw) else { continue }
                try db.run("""
                    DELETE FROM file_tags WHERE file = ? AND source = ?
                    AND tag = (SELECT id FROM tags WHERE key = ?)
                    """, [.int(id), .text(source), .text(key)])
                try setTagMute(key, file: id)
            }
        }
    }

    /// Makes `tag` the face-derived tag of `person`: the rows with this person's source are replaced by these files,
    /// and a tag left with no files at all goes. A manual `user` row on the same file/tag is never touched.
    public func setFaceTags(person: Int64, tag: String, files: [Int64]) throws {
        let source = "face:\(person)"
        try db.transaction {
            try db.run("DELETE FROM file_tags WHERE source = ?", [.text(source)])
            if !files.isEmpty, let (name, key) = Self.tagName(tag) {
                let tagID = try tagID(name: name, key: key)
                for file in files where try !isTagMuted(key, file: file) {
                    try db.run("INSERT OR IGNORE INTO file_tags(file, tag, source) VALUES(?, ?, ?)",
                               [.int(file), .int(tagID), .text(source)])
                }
            }
            try db.run("DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tag FROM file_tags)")
        }
    }

    /// A person's aliases as tag synonyms: `tag:Mary` reaches `People/Mary Ann` through the alias table, the same way a
    /// renamed tag's old name does. Only this person's rows are replaced, so a hand rename is left alone; a real tag
    /// with an alias's name still wins, because `resolvedTagKey` checks the exact key first.
    public func setFaceSynonyms(person: Int64, aliases: [String], tag: String) throws {
        let source = "face:\(person)"
        try db.transaction {
            try db.run("DELETE FROM tag_aliases WHERE source = ?", [.text(source)])
            guard let key = Self.tagName(tag)?.key else { return }
            for alias in aliases {
                guard let aliasKey = Self.tagName(alias)?.key, aliasKey != key else { continue }
                // Only this person's own row may change: a hand rename (`source = ''`) and another person's alias
                // keep their target, so naming someone never rewrites a rename the person made themselves.
                try db.run("""
                    INSERT INTO tag_aliases(old_key, new_key, source) VALUES(?, ?, ?)
                    ON CONFLICT(old_key) DO UPDATE SET new_key = excluded.new_key, source = excluded.source
                    WHERE tag_aliases.source = excluded.source
                    """, [.text(aliasKey), .text(key), .text(source)])
            }
        }
    }

    /// Forgets every face-derived tag: "Delete face data" must not leave the people's names behind as tags.
    @discardableResult
    public func clearFaceTags() throws -> Int {
        var removed = 0
        try db.transaction {
            try db.query("SELECT COUNT(*) FROM file_tags WHERE source LIKE 'face:%'") { removed = Int($0.int(0)) }
            try db.run("DELETE FROM file_tags WHERE source LIKE 'face:%'")
            try db.run("DELETE FROM tag_aliases WHERE source LIKE 'face:%'")
            try db.run("DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tag FROM file_tags)")
        }
        return removed
    }

    /// Forgets a person's face-derived tags (the person was deleted or dissolved) and their tag synonyms.
    public func clearFaceTags(person: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM file_tags WHERE source = ?", [.text("face:\(person)")])
            try db.run("DELETE FROM tag_aliases WHERE source = ?", [.text("face:\(person)")])
            try db.run("DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tag FROM file_tags)")
        }
    }

    /// Replaces what the file's metadata says, leaving the person's tags alone. The indexer calls this on every read:
    /// an external editor's change shows up, and a user's own tag is never rewritten.
    public func replaceEmbeddedTags(_ names: [String], forFile id: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM file_tags WHERE file = ? AND source = 'embedded'", [.int(id)])
            for raw in names {
                guard let (name, key) = Self.tagName(raw) else { continue }
                // The person's rename (alias) and removal (mute) win over what the file still says.
                guard let effective = try effectiveTagKey(key), try !isTagMuted(effective, file: id) else { continue }
                let tag = try tagID(name: name, key: effective)
                try db.run("INSERT OR IGNORE INTO file_tags(file, tag, source) VALUES(?, ?, 'embedded')",
                           [.int(id), .int(tag)])
            }
        }
    }

    /// Renames a tag everywhere. If the new name already exists, its files are merged into it.
    public func renameTag(_ old: String, to new: String) throws {
        guard let (_, oldKey) = Self.tagName(old), let (newName, newKey) = Self.tagName(new) else { return }
        guard let oldID = try tagIDIfExists(key: oldKey) else { return }
        if oldKey == newKey {
            try db.run("UPDATE tags SET name = ? WHERE id = ?", [.text(newName), .int(oldID)])
            return
        }
        let newID = try tagID(name: newName, key: newKey)
        try db.transaction {
            try db.run("""
                INSERT OR IGNORE INTO file_tags(file, tag, source)
                SELECT file, ?, source FROM file_tags WHERE tag = ?
                """, [.int(newID), .int(oldID)])
            try db.run("DELETE FROM file_tags WHERE tag = ?", [.int(oldID)])
            try db.run("DELETE FROM tags WHERE id = ?", [.int(oldID)])
            try db.run("UPDATE tags SET name = ? WHERE id = ?", [.text(newName), .int(newID)])
            // The next scan imports the old key into the new tag; a later rename of one's target follows.
            try db.run("INSERT INTO tag_aliases(old_key, new_key) VALUES(?, ?) ON CONFLICT(old_key) DO UPDATE SET new_key = excluded.new_key",
                       [.text(oldKey), .text(newKey)])
            try db.run("UPDATE tag_aliases SET new_key = ? WHERE new_key = ?", [.text(newKey), .text(oldKey)])
            // A tag hidden under the old name stays hidden under the new one.
            try db.run("UPDATE OR IGNORE tag_mutes SET key = ? WHERE key = ?", [.text(newKey), .text(oldKey)])
            try db.run("DELETE FROM tag_mutes WHERE key = ?", [.text(oldKey)])
        }
    }

    /// The rows of the tags a manager edit touches - the tag itself, its files, aliases and mutes - as one JSON
    /// snapshot, keyed by the tag's key rather than its id (a deleted id can be handed to another tag). Undo restores
    /// only these rows, so tags added since the edit, and their files, stay.
    public func snapshotTags(names: [String]) throws -> String {
        let keys = Array(Set(names.compactMap { Self.tagName($0)?.key })).sorted()
        return try tagSnapshot(keys: keys)
    }

    private func tagSnapshot(keys: [String]) throws -> String {
        guard !keys.isEmpty else {
            return String(decoding: try JSONSerialization.data(withJSONObject: ["keys": [String]()],
                                                                options: [.sortedKeys]), as: UTF8.self)
        }
        let marks = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let arguments = keys.map { SQLValue.text($0) }
        var tags: [[String: Any]] = [], fileTags: [[String: Any]] = [], aliases: [[String: Any]] = [], mutes: [[String: Any]] = []
        try db.query("SELECT name, key FROM tags WHERE key IN (\(marks)) ORDER BY key", arguments) {
            tags.append(["name": $0.text(0) ?? "", "key": $0.text(1) ?? ""])
        }
        try db.query("SELECT ft.file, t.key, ft.source FROM file_tags ft JOIN tags t ON t.id = ft.tag"
                     + " WHERE t.key IN (\(marks)) ORDER BY t.key, ft.file, ft.source", arguments) {
            fileTags.append(["file": $0.int(0), "key": $0.text(1) ?? "", "source": $0.text(2) ?? "user"])
        }
        try db.query("SELECT old_key, new_key, source FROM tag_aliases"
                     + " WHERE old_key IN (\(marks)) OR new_key IN (\(marks)) ORDER BY old_key, new_key, source",
                     arguments + arguments) {
            aliases.append(["old": $0.text(0) ?? "", "new": $0.text(1) ?? "", "source": $0.text(2) ?? ""])
        }
        try db.query("SELECT key, file FROM tag_mutes WHERE key IN (\(marks)) ORDER BY key, file", arguments) {
            mutes.append(["key": $0.text(0) ?? "", "file": $0.int(1)])
        }
        let object: [String: Any] = ["keys": keys, "tags": tags, "file_tags": fileTags, "aliases": aliases, "mutes": mutes]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Records the touched tags before and after a manager edit; the last 20 are kept.
    public func logTagEdit(operation: String, detail: String, before: String, after: String,
                           persons: String) throws {
        let beforeObject: Any = (try? JSONSerialization.jsonObject(with: Data(before.utf8))) ?? [String: Any]()
        let afterObject: Any = (try? JSONSerialization.jsonObject(with: Data(after.utf8))) ?? [String: Any]()
        let object: [String: Any] = ["before": beforeObject, "after": afterObject]
        let tags = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        try db.run("INSERT INTO tag_log(operation, detail, tags, persons, date) VALUES(?, ?, ?, ?, ?)",
                   [.text(operation), .text(detail), .text(tags), .text(persons), .int(Int64(Date().timeIntervalSince1970))])
        try db.run("DELETE FROM tag_log WHERE id NOT IN (SELECT id FROM tag_log ORDER BY id DESC LIMIT 20)")
    }

    /// The newest manager edit and its snapshots; it stays in the log until the undo has actually been applied, so a
    /// conflict can be retried after looking at it instead of losing the only way back.
    public func undoTagEdit() throws -> (id: Int64, detail: String, tags: String, persons: String)? {
        var id: Int64 = 0, detail = "", tags = "", persons = ""
        try db.query("SELECT id, detail, tags, persons FROM tag_log ORDER BY id DESC LIMIT 1") {
            (id, detail, tags, persons) = ($0.int(0), $0.text(1) ?? "", $0.text(2) ?? "", $0.text(3) ?? "")
        }
        guard id > 0 else { return nil }
        return (id, detail, tags, persons)
    }

    public func dropTagEdit(id: Int64) throws {
        try db.run("DELETE FROM tag_log WHERE id = ?", [.int(id)])
    }

    /// Puts the edited tags back from the logged before/after snapshots, but only when they are still exactly as the
    /// edit left them: a tag renamed, re-created or given another file since then is a conflict to show, never a merge
    /// that could throw the newer tags away. A file deleted since the snapshot is skipped.
    public func restoreTags(_ json: String) throws {
        guard let logged = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let object = logged["before"] as? [String: Any],
              let after = logged["after"] as? [String: Any],
              let keys = object["keys"] as? [String] else {
            throw Database.Failure(message: "the tag undo snapshot is not readable")
        }
        guard !keys.isEmpty else { return }
        let expected = String(decoding: try JSONSerialization.data(withJSONObject: after, options: [.sortedKeys]),
                              as: UTF8.self)
        guard try tagSnapshot(keys: keys) == expected else {
            throw Database.Failure(message: "this tag changed after that edit, so nothing was undone")
        }
        let tags = object["tags"] as? [[String: Any]] ?? []
        let fileTags = object["file_tags"] as? [[String: Any]] ?? []
        let aliases = object["aliases"] as? [[String: Any]] ?? []
        let mutes = object["mutes"] as? [[String: Any]] ?? []
        let marks = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let arguments = keys.map { SQLValue.text($0) }
        try db.transaction {
            try db.run("DELETE FROM file_tags WHERE tag IN (SELECT id FROM tags WHERE key IN (\(marks)))", arguments)
            try db.run("DELETE FROM tags WHERE key IN (\(marks))", arguments)
            try db.run("DELETE FROM tag_aliases WHERE old_key IN (\(marks)) OR new_key IN (\(marks))",
                       arguments + arguments)
            try db.run("DELETE FROM tag_mutes WHERE key IN (\(marks))", arguments)
            for tag in tags {
                try db.run("INSERT OR IGNORE INTO tags(name, key) VALUES(?, ?)",
                           [.text(tag["name"] as? String ?? ""), .text(tag["key"] as? String ?? "")])
            }
            for row in fileTags {
                let file = (row["file"] as? NSNumber)?.int64Value ?? 0
                guard let tag = try tagIDIfExists(key: row["key"] as? String ?? "") else { continue }
                var exists = false
                try db.query("SELECT 1 FROM files WHERE id = ?", [.int(file)]) { _ in exists = true }
                guard exists else { continue }
                try db.run("INSERT OR IGNORE INTO file_tags(file, tag, source) VALUES(?, ?, ?)",
                           [.int(file), .int(tag), .text(row["source"] as? String ?? "user")])
            }
            for alias in aliases {
                try db.run("INSERT OR IGNORE INTO tag_aliases(old_key, new_key, source) VALUES(?, ?, ?)",
                           [.text(alias["old"] as? String ?? ""), .text(alias["new"] as? String ?? ""),
                            .text(alias["source"] as? String ?? "")])
            }
            for mute in mutes {
                try db.run("INSERT OR IGNORE INTO tag_mutes(key, file) VALUES(?, ?)",
                           [.text(mute["key"] as? String ?? ""),
                            .int((mute["file"] as? NSNumber)?.int64Value ?? 0)])
            }
        }
    }

    /// Deletes a tag and its links. A global mute keeps the file's own metadata (and a person's sync) from bringing
    /// it back; the person can re-add it by hand, which clears the per-file mute only.
    public func deleteTag(_ name: String) throws {
        guard let (_, key) = Self.tagName(name) else { return }
        try db.transaction {
            try db.run("INSERT OR IGNORE INTO tag_mutes(key, file) VALUES(?, 0)", [.text(key)])
            try db.run("DELETE FROM tags WHERE key = ?", [.text(key)])
        }
    }

    private func tagIDIfExists(key: String) throws -> Int64? {
        var id: Int64?
        try db.query("SELECT id FROM tags WHERE key = ?", [.text(key)]) { id = $0.int(0) }
        return id
    }

    /// The fingerprints of these pictures, by path: what Find similar's groups are made from. A path without one (a
    /// picture indexed before schema 7, or a format with no reader) is left out.
    public func phashes(for paths: [String]) throws -> [String: Phash256] {
        var hashes: [String: Phash256] = [:]
        var start = 0
        while start < paths.count {
            let chunk = Array(paths[start..<min(paths.count, start + 400)])
            start += chunk.count
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try db.query("SELECT path, phash FROM files WHERE path IN (\(marks))", chunk.map { .text($0) }) { row in
                guard let data = row.blob(1), let hash = Phash256(data: data) else { return }
                hashes[row.text(0) ?? ""] = hash
            }
        }
        return hashes
    }

    /// Keeps a picture's fingerprint; nothing else about the file changes.
    public func setPhash(_ hash: Phash256, file: Int64) throws {
        try db.run("UPDATE files SET phash = ? WHERE id = ?", [.blob(hash.data), .int(file)])
    }

    /// Every video row in the index, in path order (the Duplicate videos window filters by the connected folders).
    public func videoFiles() throws -> [FileRecord] {
        var files: [FileRecord] = []
        try db.query("SELECT \(Self.fileColumns) FROM files WHERE kind = 'video' ORDER BY path") { files.append(Self.record($0)) }
        return files
    }

    /// The video fingerprints of these paths, by path: rows without one (or with another recipe's bytes) are left out.
    public func videoFingerprints(for paths: [String]) throws -> [String: VideoFingerprint] {
        var found: [String: VideoFingerprint] = [:]
        var start = 0
        while start < paths.count {
            let chunk = Array(paths[start..<min(paths.count, start + 400)])
            start += chunk.count
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try db.query("SELECT path, video_fp FROM files WHERE path IN (\(marks))", chunk.map { .text($0) }) { row in
                guard let data = row.blob(1), let fingerprint = VideoFingerprint(data: data) else { return }
                found[row.text(0) ?? ""] = fingerprint
            }
        }
        return found
    }

    public func setVideoFingerprint(_ fingerprint: VideoFingerprint, file: Int64) throws {
        try db.run("UPDATE files SET video_fp = ? WHERE id = ?", [.blob(fingerprint.data), .int(file)])
    }

    /// Videos still without a fingerprint, newest first, for `digup video-phash` and the Duplicate videos scan.
    public func filesMissingVideoFingerprint(limit: Int) throws -> [(id: Int64, path: String)] {
        var files: [(id: Int64, path: String)] = []
        try db.query("SELECT id, path FROM files WHERE kind = 'video' AND video_fp IS NULL ORDER BY mtime DESC LIMIT ?",
                     [.int(Int64(limit))]) { row in
            files.append((row.int(0), row.text(1) ?? ""))
        }
        return files
    }

    /// Every picture in the index (Images and Screenshots), for the global look-alike groups: a group has to know
    /// its members even when the query did not rank them.
    public func pictureFiles() throws -> [(id: Int64, path: String)] {
        var files: [(id: Int64, path: String)] = []
        try db.query("SELECT id, path FROM files WHERE looks = 1 AND kind IN ('image', 'screenshot') ORDER BY path") {
            files.append(($0.int(0), $0.text(1) ?? ""))
        }
        return files
    }

    /// Pictures still without a fingerprint, newest first, for `digup phash`.
    public func filesMissingPhash(limit: Int) throws -> [(id: Int64, path: String)] {
        var files: [(id: Int64, path: String)] = []
        try db.query("SELECT id, path FROM files WHERE phash IS NULL AND looks = 1 AND kind IN ('image', 'screenshot') "
                     + "ORDER BY mtime DESC LIMIT ?", [.int(Int64(limit))]) { row in
            files.append((row.int(0), row.text(1) ?? ""))
        }
        return files
    }

    /// Pictures still without a stored grid thumbnail of the current recipe, newest first, for `digup thumbs`.
    public func filesMissingThumbnail(limit: Int) throws -> [(id: Int64, path: String)] {
        var files: [(id: Int64, path: String)] = []
        try db.query("""
            SELECT id, path FROM files WHERE looks = 1 AND kind IN ('image', 'screenshot')
            AND NOT EXISTS (SELECT 1 FROM thumbnails t WHERE t.file = files.id AND t.recipe = ?)
            ORDER BY mtime DESC LIMIT ?
            """, [.text(IndexStore.thumbnailRecipe), .int(Int64(limit))]) { row in
            files.append((row.int(0), row.text(1) ?? ""))
        }
        return files
    }

    /// Adds a file (pending) and returns its id.
    @discardableResult
    public func insert(_ file: Candidate) throws -> Int64 {
        try db.transaction {   // the row and its name entry together
            try db.run("""
                INSERT INTO files(path, kind, size, mtime, inode, device, tags_only, ocr_pictures, ocr_scans, looks, as_document, faces_pictures, video_keyframes, video_max_frames, video_sound)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                       [.text(file.path), .text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                        .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device)),
                        .int(file.tagsOnly ? 1 : 0), .text(file.ocrPictures.rawValue), .int(file.ocrScans ? 1 : 0),
                        .int(file.looksPictures ? 1 : 0), .int(file.looksDocuments ? 1 : 0),
                        .int(file.facesPictures ? 1 : 0), .int(file.videoKeyframes ? 1 : 0),
                        .int(Int64(file.videoMaxFrames)), .int(file.videoSound ? 1 : 0)])
            let id = db.lastInsertID
            try addNameRow(file: id, path: file.path)
            return id
        }
    }

    /// Whether a picture's words are stored (an `.ocr` segment): a folder that stops reading them needs a re-read only
    /// when there is something to remove.
    public func hasPictureText(_ id: Int64) throws -> Bool {
        var found = false
        try db.query("SELECT 1 FROM segments WHERE file = ? AND kind = 'ocr' LIMIT 1", [.int(id)]) { _ in found = true }
        return found
    }

    /// The text choice a row records when it changed without a re-read (the old and new values read the same): the
    /// column keeps saying what was actually read.
    public func setPictureText(_ id: Int64, _ text: PictureText) throws {
        try db.run("UPDATE files SET ocr_pictures = ? WHERE id = ?", [.text(text.rawValue), .int(id)])
    }

    /// A folder's faces bit changed without a re-read: the row says what the folder asked, and the face backfill reads
    /// it from there. Nothing already scanned is deleted; the person's own face data stays until they remove it.
    public func setFacesPicture(_ id: Int64, _ faces: Bool) throws {
        try db.run("UPDATE files SET faces_pictures = ? WHERE id = ?", [.int(faces ? 1 : 0), .int(id)])
    }

    /// The file changed on disk: drop what was extracted from it and queue it again.
    public func requeue(_ id: Int64, as file: Candidate) throws {
        try db.transaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("""
                UPDATE files SET kind = ?, size = ?, mtime = ?, inode = ?, device = ?, tags_only = ?,
                    ocr_pictures = ?, ocr_scans = ?, looks = ?, as_document = ?, faces_pictures = ?,
                    video_keyframes = ?, video_max_frames = ?, video_sound = ?, video_fp = NULL,
                    state = 'pending', detail = NULL, info = NULL, indexed_at = NULL WHERE id = ?
                """, [.text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                      .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device)),
                      .int(file.tagsOnly ? 1 : 0), .text(file.ocrPictures.rawValue), .int(file.ocrScans ? 1 : 0),
                      .int(file.looksPictures ? 1 : 0), .int(file.looksDocuments ? 1 : 0),
                      .int(file.facesPictures ? 1 : 0), .int(file.videoKeyframes ? 1 : 0),
                      .int(Int64(file.videoMaxFrames)), .int(file.videoSound ? 1 : 0), .int(id)])
        }
    }

    /// Extract and embed the file again, as it is (after a better way to read it arrived).
    func requeue(_ id: Int64) throws {
        try db.transaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL, video_fp = NULL WHERE id = ?",
                       [.int(id)])
        }
    }

    /// Recordings read by tags whose rows carry only the old `"tags": 1` marker (0.1.6 kept no fields): they are read
    /// again once, so the window and the panel can show title, artist and album. Returns how many.
    @discardableResult
    public func requeueTagsWithoutFields() throws -> Int {
        var ids: [Int64] = []
        try db.query("""
            SELECT id FROM files WHERE tags_only = 1 AND json_extract(info, '$.tags') = '1'
                AND json_extract(info, '$.title') IS NULL AND json_extract(info, '$.artist') IS NULL
                AND json_extract(info, '$.album') IS NULL
            """) { ids.append($0.int(0)) }
        for id in ids { try requeue(id) }
        return ids.count
    }

    /// Every row under these folders is read again (its segments dropped, the row pending): Settings → Folders →
    /// Re-read, where a person asks for a folder to be read from scratch. Returns how many.
    @discardableResult
    public func requeue(under roots: [String]) throws -> Int {
        let files = try files(under: roots)
        for file in files { try requeue(file.id) }
        return files.count
    }

    /// What re-pointing a folder looks like: the rows under it, and what is at the new place for each — the same file
    /// (size and time, so its vectors stay), a changed one, or nothing.
    public struct RepointCounts: Sendable {
        public var rows = 0, matched = 0, changed = 0, missing = 0
    }

    /// What `repoint(from:to:)` would do, changing nothing.
    public func repointPreview(from: String, to: String) throws -> RepointCounts {
        try repointRows(from: from, to: to, apply: false)
    }

    /// A folder moved: the rows under `from` take their paths at `to` (and the file's own identity there), their name
    /// rows are rewritten, and their vectors stay for the files that didn't change. A file that is gone at the new
    /// place keeps its row until the next sync removes it. Settings → Folders asks first, with `repointPreview`'s
    /// counts. Refuses a target that holds indexed rows already, and folders that overlap.
    @discardableResult
    public func repoint(from: String, to: String) throws -> RepointCounts {
        try repointRows(from: from, to: to, apply: true)
    }

    private func repointRows(from: String, to: String, apply: Bool) throws -> RepointCounts {
        let fromFolder = FolderSelection.crawlPath(from)
        let toFolder = FolderSelection.crawlPath(to)
        guard fromFolder != toFolder, !FolderSelection.isInside(toFolder, fromFolder),
              !FolderSelection.isInside(fromFolder, toFolder) else {
            throw Database.Failure(message: "that's the same folder, or one is inside the other")
        }
        guard FileManager.default.fileExists(atPath: toFolder) else {
            throw Database.Failure(message: "there's no folder at \(to)")
        }
        guard try files(under: [toFolder]).isEmpty else {
            throw Database.Failure(message: "that folder is already searched: stop searching it first, then re-pick")
        }
        let rows = try files(under: [fromFolder])
        let fromPrefix = fromFolder.hasSuffix("/") ? fromFolder : fromFolder + "/"
        let toPrefix = toFolder.hasSuffix("/") ? toFolder : toFolder + "/"
        var counts = RepointCounts(rows: rows.count)
        try db.transaction {
            for row in rows {
                let newPath = toPrefix + String(row.path.dropFirst(fromPrefix.count))
                guard let info = FileSystem.info(of: newPath), info.isRegular else {
                    counts.missing += 1
                    if apply { try move(row.id, to: newPath) }
                    continue
                }
                if info.size == row.size && abs(info.mtime - row.mtime) <= 0.001 {
                    counts.matched += 1
                } else {
                    counts.changed += 1
                }
                if apply {
                    try move(row.id, to: newPath, inode: info.inode, device: info.device, size: info.size,
                             mtime: info.mtime)
                }
            }
        }
        return counts
    }

    /// Removes every row under these folders while the folders stay searched: Settings → Folders → “files deleted”.
    /// Returns how many rows left.
    @discardableResult
    public func delete(under roots: [String]) throws -> Int {
        let rows = try files(under: roots)
        try batch { for row in rows { try delete(row.id) } }
        return rows.count
    }

    /// Same inode, size and date at a new path: a move or rename. Nothing is re-embedded (screenshot tools move
    /// screenshots into project folders all the time). Where the new place gives the file another identity — another
    /// volume has its own device and inode — those and its size and date go with the path, so the next sync knows the
    /// row is this file and doesn't read it again.
    public func move(_ id: Int64, to path: String, inode: UInt64? = nil, device: UInt64? = nil, size: Int64? = nil,
                     mtime: Double? = nil) throws {
        try db.transaction {   // the path and its name entry together
            try db.run("""
                UPDATE files SET path = ?, inode = coalesce(?, inode), device = coalesce(?, device),
                    size = coalesce(?, size), mtime = coalesce(?, mtime) WHERE id = ?
                """, [.text(path), inode.map { .int(Int64(bitPattern: $0)) } ?? .null,
                      device.map { .int(Int64(bitPattern: $0)) } ?? .null, size.map { .int($0) } ?? .null,
                      mtime.map { .double($0) } ?? .null, .int(id)])
            try db.run("""
                UPDATE fts SET name = ?, body = ? WHERE rowid IN (SELECT id FROM segments WHERE file = ? AND kind = 'name')
                """, [.text(SearchText.normalized(Self.nameText(path))), .text(SearchText.normalized(Self.folderText(path))),
                      .int(id)])
        }
    }

    /// A picture changed without becoming a new one (turned, flipped, resized): the row keeps its vectors, words,
    /// fingerprint and tags, and only its size, date and pixel size follow. Without this the next sync would read the
    /// file again and recompute everything, including the look-alike hash a turn changed.
    @discardableResult
    public func touch(_ path: String, size: Int64, mtime: Double, inode: UInt64?, device: UInt64?,
                      width: Int, height: Int) throws -> Bool {
        var id: Int64?
        try db.query("SELECT id FROM files WHERE path = ?", [.text(path)]) { id = $0.int(0) }
        guard let id else { return false }
        // A replace writes a new file, so its identity follows too: the next rename-by-inode stays a move, not a
        // deleted row and a new one (which would lose the tags and the faces).
        try db.run("""
            UPDATE files SET size = ?, mtime = ?, inode = coalesce(?, inode), device = coalesce(?, device),
                info = json_set(coalesce(info, '{}'), '$.width', ?, '$.height', ?)
            WHERE id = ?
            """, [.int(size), .double(mtime), inode.map { .int(Int64(bitPattern: $0)) } ?? .null,
                  device.map { .int(Int64(bitPattern: $0)) } ?? .null,
                  .text("\(width)"), .text("\(height)"), .int(id)])
        // The picture's pixels changed: its grid thumbnail is stale until the next indexing pass makes a new one.
        try db.run("DELETE FROM thumbnails WHERE file = ?", [.int(id)])
        try db.run("DELETE FROM segment_thumbnails WHERE file = ?", [.int(id)])
        return true
    }

    /// Several changes as one commit: the work inside keeps its own savepoints (`move`, `delete`), so one that fails
    /// undoes only itself. For a batch of thousands, one fsync instead of one per file.
    public func batch<T>(_ body: () throws -> T) throws -> T { try db.transaction(body) }

    /// Removes a file, its keyword text and its segments (a savepoint where `prune` or a sync is already writing).
    public func delete(_ id: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ?)", [.int(id)])
            try db.run("DELETE FROM thumbnails WHERE file = ?", [.int(id)])
            try db.run("DELETE FROM segment_thumbnails WHERE file = ?", [.int(id)])
            try db.run("DELETE FROM files WHERE id = ?", [.int(id)])
        }
    }

    /// Removes every file that isn't under one of `roots` (folders taken out of the app). Returns how many went.
    @discardableResult
    public func prune(keepingUnder roots: [String]) throws -> Int {
        let prefixes = roots.flatMap { Self.pathRanges(under: $0).map(\.from) }   // a folder under /var: /private/var too
        var gone: [Int64] = []
        try db.query("SELECT id, path FROM files") { row in
            let path = row.text(1) ?? ""
            if !prefixes.contains(where: { path.hasPrefix($0) }) { gone.append(row.int(0)) }
        }
        guard !gone.isEmpty else { return 0 }
        try db.transaction {
            for id in gone { try delete(id) }
        }
        return gone.count
    }

    /// Queues every file again and forgets the fingerprint (after the model or settings changed).
    public func resetAll() throws {
        try db.transaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE kind != 'name')")
            try db.run("DELETE FROM segments WHERE kind != 'name'")
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL")
            try setMeta("fingerprint", nil)
        }
    }

    /// Files waiting to be embedded, in indexing order; `only` narrows it to some files (just-added ones). A stopped
    /// file comes back once its `retry_after` has passed, after everything else: a file the watchdog had to stop on is
    /// worth another try, but not ahead of work nobody has failed to read.
    public func pending(limit: Int?, only ids: Set<Int64>? = nil) throws -> [FileRecord] {
        var out: [FileRecord] = []
        if let ids, ids.isEmpty { return out }
        let join = try scopeJoin()
        let filter = ids.map { " AND id IN (\($0.map(String.init).joined(separator: ",")))" } ?? ""
        try db.query("""
            SELECT \(Self.fileColumns) FROM files\(join)
            WHERE (state = 'pending'
                   OR (state = 'deferred' AND CAST(json_extract(info, '$.retry_after') AS REAL) <= ?))\(filter)
            ORDER BY (state = 'deferred'), \(FileKind.indexingOrderSQL), mtime DESC LIMIT ?
            """, [.double(Date().timeIntervalSince1970), .int(Int64(limit ?? -1))]) { out.append(Self.record($0)) }
        return out
    }

    public func pendingCount() throws -> Int {
        let join = try scopeJoin()
        var count = 0
        try db.query("SELECT COUNT(*) FROM files\(join) WHERE state = 'pending'") { count += Int($0.int(0)) }
        try db.query("""
            SELECT COUNT(*) FROM files\(join) WHERE state = 'deferred'
                AND CAST(json_extract(info, '$.retry_after') AS REAL) <= ?
            """, [.double(Date().timeIntervalSince1970)]) { count += Int($0.int(0)) }
        return count
    }

    /// Long files with pages or chunks still to read after their first step, in indexing order (`pending`'s).
    public func unfinished() throws -> [FileRecord] {
        var out: [FileRecord] = []
        let join = try scopeJoin()
        try db.query("""
            SELECT \(Self.fileColumns) FROM files\(join) WHERE state = 'partial'
            ORDER BY \(FileKind.indexingOrderSQL), mtime DESC
            """) { out.append(Self.record($0)) }
        return out
    }

    /// How many long files are unfinished, and how many of their pages and chunks are left to read.
    public func unfinishedCount() throws -> (files: Int, left: Int) {
        var count = (files: 0, left: 0)
        let join = try scopeJoin()
        try db.query("""
            SELECT COUNT(*), SUM(MAX(0, CAST(json_extract(info, '$.read_end') AS INTEGER)
                                      - CAST(json_extract(info, '$.read_to') AS INTEGER)))
            FROM files\(join) WHERE state = 'partial'
            """) { count = (Int($0.int(0)), Int($0.int(1))) }
        return count
    }

    /// What indexing learned about a file (`finish`'s `info`).
    public func info(of id: Int64) throws -> [String: String] {
        var info: [String: String] = [:]
        try db.query("SELECT info FROM files WHERE id = ?", [.int(id)]) { row in
            if let json = row.text(0)?.data(using: .utf8) {
                info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
            }
        }
        return info
    }

    /// The last page or chunk stored for a file (where a long file's reading got to, when its info doesn't say).
    func lastPlace(of id: Int64) throws -> Int? {
        var last: Int?
        try db.query("SELECT MAX(loc) FROM segments WHERE file = ? AND kind IN ('page', 'page_image', 'chunk')",
                     [.int(id)]) { last = $0.isNull(0) ? nil : Int($0.double(0)) }
        return last
    }

    public func finish(_ id: Int64, state: String, detail: String? = nil, info: [String: String] = [:]) throws {
        let json = info.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) }
        try db.run("UPDATE files SET state = ?, detail = ?, info = ?, indexed_at = ? WHERE id = ?",
                   [.text(state), .optional(detail), .optional(json), .double(Date().timeIntervalSince1970), .int(id)])
    }

    /// Files read once more because DigUp reads them better now, each kind once per index (no schema change of its own,
    /// so an older DigUp still opens the index): pictures that couldn't be read at all, like SVGs, which AppKit draws now
    /// ("pictures_drawn"), and pictures embedded by 0.1.12's Windows decoder, which read WIC's four-byte row padding
    /// as packed pixels and so vectorized a torn copy ("pictures_repacked"). Only where this machine does any of it.
    /// (The betas' "screenshots_ocr" pass is gone: with the words off by default it read text nobody asked for, and a
    /// folder that asks for them is requeued by its rule. Old indexes keep the `meta` key; nothing reads it.)
    /// Returns how many files.
    @discardableResult
    public func readAgainOnce() throws -> Int {
        var files = Set<Int64>(), flags: [String] = []
        if ImageExtractor.drawsVectorPictures, try meta("pictures_drawn") == nil {
            try db.query("SELECT id FROM files WHERE kind = 'image' AND state = 'skipped' AND detail = ?",
                         [.text(ExtractError.tooSmall(0, 0).description)]) { files.insert($0.int(0)) }
            flags.append("pictures_drawn")
        }
        #if canImport(CWIC)
        if try meta("pictures_repacked") == nil {
            try db.query("SELECT id FROM files WHERE kind IN ('image', 'screenshot') AND state IN ('done', 'partial')")
            { files.insert($0.int(0)) }
            flags.append("pictures_repacked")
        }
        #endif
        // Stopped files used to be `failed`, and nothing read them again. A stop is `deferred` now and comes back by
        // itself; only what an older version left failed gets one free retry.
        if try meta("stopped_retried") == nil {
            try db.query("SELECT id FROM files WHERE state = 'failed'") { files.insert($0.int(0)) }
            flags.append("stopped_retried")
        }
        guard !flags.isEmpty else { return 0 }
        try db.transaction {
            for file in files { try requeue(file) }
            for flag in flags { try setMeta(flag, "1") }
        }
        return files.count
    }

    /// A file the indexing helper had to stop on (reading it ran away): it is tried again later, an hour from now and a
    /// day after each further stop, and it comes after everything waiting. Not `failed`: a runaway read is usually the
    /// reader's problem (or a bad patch of file), not a file that can never be read. A long file that was being finished
    /// keeps what was read of it. False when no file has that path.
    @discardableResult
    public func markStopped(_ path: String, why: String) throws -> Bool {
        var found: (id: Int64, state: String)?
        try db.query("SELECT id, state FROM files WHERE path = ?", [.text(path)]) { found = ($0.int(0), $0.text(1) ?? "") }
        guard let found else { return false }
        if found.state == "partial" {
            try finish(found.id, state: "done", detail: "The rest couldn't be read: it \(why)")
        } else {
            let wait = found.state == "deferred" ? 24 * 60 * 60.0 : 60 * 60.0
            try finish(found.id, state: "deferred", detail: "It \(why), so it will be tried again",
                       info: ["retry_after": String(Int(Date().timeIntervalSince1970 + wait))])
        }
        return true
    }

    // MARK: Segments

    /// Adds a segment; `text` goes into keyword search (normalized, see `SearchText`), `vector` into meaning search.
    public func addSegment(file: Int64, kind: SegmentKind, modality: Modality, loc: Double? = nil, locEnd: Double? = nil,
                           excerpt: String? = nil, text: String? = nil, vector: [Float]? = nil) throws {
        try db.transaction {   // the segment and its keyword text together
            try db.run("INSERT INTO segments(file, kind, modality, loc, loc_end, excerpt, vec) VALUES(?, ?, ?, ?, ?, ?, ?)",
                       [.int(file), .text(kind.rawValue), .text(vector == nil ? Modality.none.rawValue : modality.rawValue),
                        .optional(loc), .optional(locEnd), .optional(excerpt),
                        vector.map { .blob(Vectors.half($0)) } ?? .null])
            if let text, !text.isEmpty {
                try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(?, '', ?, ?)",
                           [.int(db.lastInsertID)] + Self.keywordText(text))
            }
        }
    }

    /// `body` and `original` for keyword search: the normalized text, and the text as written if that differs.
    static func keywordText(_ text: String) -> [SQLValue] {
        let normalized = SearchText.normalized(text)
        return [.text(normalized), normalized == text ? .null : .text(text)]
    }

    private func addNameRow(file: Int64, path: String) throws {
        try db.run("INSERT INTO segments(file, kind, modality) VALUES(?, 'name', 'none')", [.int(file)])
        try db.run("INSERT INTO fts(rowid, name, body) VALUES(?, ?, ?)",
                   [.int(db.lastInsertID), .text(SearchText.normalized(Self.nameText(path))),
                    .text(SearchText.normalized(Self.folderText(path)))])
    }

    private func deleteSegments(of file: Int64, keepingName: Bool) throws {
        let filter = keepingName ? "AND kind != 'name'" : ""
        try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ? \(filter))", [.int(file)])
        try db.run("DELETE FROM segments WHERE file = ? \(filter)", [.int(file)])
    }

    /// "Screenshot 2026-10-01 at 9.41.07 PM.png" → searchable words.
    static func nameText(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// The folders a file sits in, relative to the home folder ("Downloads Invoices"), as low-weight keywords.
    static func folderText(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folder = (path as NSString).deletingLastPathComponent
        if folder.hasPrefix(home) { folder = String(folder.dropFirst(home.count)) }
        return folder.split(separator: "/").joined(separator: " ")
    }

    // MARK: Stats

    public struct Counts: Sendable {
        public var byKindAndState: [String: [String: Int]] = [:]
        public var vectors = 0
        public var segments = 0
        /// Long files still being read (`unfinishedCount`), and their pages and chunks left.
        public var unfinished = 0
        public var left = 0
    }

    public func counts() throws -> Counts {
        var counts = Counts()
        let join = try scopeJoin()
        try db.query("SELECT kind, state, COUNT(*) FROM files\(join) WHERE 1 GROUP BY kind, state") {
            counts.byKindAndState[$0.text(0) ?? "?", default: [:]][$0.text(1) ?? "?"] = Int($0.int(2))
        }
        (counts.unfinished, counts.left) = try unfinishedCount()
        let inScope = scope == nil ? "" : " AND file IN (SELECT id FROM files\(join))"
        try db.query("SELECT COUNT(*), COUNT(vec) FROM segments WHERE kind != 'name'\(inScope)") {
            counts.segments = Int($0.int(0))
            counts.vectors = Int($0.int(1))
        }
        return counts
    }
}
