import Foundation

/// One page of a search, best first, with what the app needs to ask for the next one.
///
/// `total` and `strong` describe the whole ranked list, not this page: a page that starts past the strong boundary
/// must not re-anchor "strong" to its own first hit.
/// What a search is for, when it isn't a kind: the window's Images and OCR results are modes of pictures (the look and
/// the words), and Documents excludes PDFs a folder keeps only for their scans' text.
public enum SearchSection: String, Sendable {
    case none, images, ocr, documents
}

public struct SearchPage: Sendable {
    public let hits: [SearchHit]
    public let total: Int          // files in the full ranking, after kinds and the meaning gates
    public let strong: Int         // of those, score >= 0.5 × the top score
    public let topScore: Double
    public let offset: Int         // where the page starts in the ranking
    public let consumed: Int       // ranked files this page covered (for the next offset)
    /// The whole ranking counted by kind: strong results for the chips, and every result for callers that need the
    /// full tail without materializing it. Both are independent of this page's offset and limit.
    public let kindCounts: [FileKind: Int]
    public let kindTotals: [FileKind: Int]
    /// The chips' numbers by filter ("all", "documents", "images", "ocr", "video", "audio"): how many files each
    /// filter's list holds for this query, over the whole ranking and the same whatever filter the request asked for.
    public let sectionTotals: [String: Int]
    /// The window's cosine layers over the whole image ranking, when `tierThresholds` were given: "visible" (at or
    /// above the first cutoff), "weak" (the middle fold) and "hidden" (below the second). Nil for a request that names
    /// no cutoffs. Counted over every allowed picture, including the hidden tail a cosine floor leaves out of the list.
    public let tierCounts: [String: Int]?
    /// The cutoffs those layers were cut on: the given ones, or lowered under the query's own top picture. The list
    /// and its counts must use the same pair.
    public let tierCutoffs: [Double]?
}

public struct SearchHit: Sendable {
    public let path: String
    public let kind: FileKind
    public let score: Double          // fused rank score, for ordering only
    public let z: Double?             // how far the best segment stands out for this query (`Searcher.meaning`)
    public let cosine: Double?
    public let keywordRank: Int?      // 1-based rank among keyword matches
    public let segment: SegmentKind
    /// The segment the hit points at (its text is `Searcher.text(ofSegment:)`).
    public let segmentID: Int64
    public let loc: Double?           // PDF page, or seconds into audio/video
    public let locEnd: Double?
    public let excerpt: String?
    /// The file's modification date (seconds since 1970), and what indexing learned about it: "width", "height",
    /// "taken", "pages", "duration"… (see `Indexer`).
    public let modified: Double
    public let size: Int64
    public let info: [String: String]
    /// Code: the line to open at, in the stretch (`loc`…`locEnd`): where the name looked up is defined, or the first
    /// line with the query's words. Nil: the stretch's first line.
    public var focus: Double? = nil
    /// The tag a tag-only result or a tag-filtered page was found by: the side pane says why it is here.
    public var tag: String? = nil
}

/// Hybrid search: meaning (EmbeddingGemma's vectors) + words (FTS5).
///
/// Meaning is the model's cosine similarity, put on one scale per query (`meaning`): every vector is scored anyway, so
/// the distribution comes for free, and only segments that stand out (`zGate`) count as meaning matches. That also
/// gives an honest "nothing found". Words rescue what a vector can't hold exactly: codes, IDs and names.
public final class Searcher {
    let store: IndexStore
    private var matrix: VectorStorage?   // rows × 768 float16, row-major
    private var rowFile: [Int64] = []
    private var rowSegment: [Int64] = []
    private var rowModality: [Modality] = []
    /// False for the vectors the later pass adds (`Indexer.finishLongFiles`): scored, but they don't set the scale.
    private var rowSetsScale: [Bool] = []
    private var fileKind: [Int64: FileKind] = [:]
    /// A file's path, for the agent scope (`IndexStore.scope`): search results and counts stay under it.
    private var filePath: [Int64: String] = [:]
    /// A picture's look is indexed (`files.looks`): false for the ones a folder keeps only for their words.
    private var fileLooks: [Int64: Bool] = [:]
    /// A PDF is a document (`files.as_document`): false for one kept only for its scans' text.
    private var fileAsDocument: [Int64: Bool] = [:]
    /// Files with OCR text (a picture's `.ocr`, or a scanned PDF page's): the OCR results.
    private var fileHasOCR = Set<Int64>()
    public private(set) var vectorSource: String?
    /// False after `releaseVectors()` (or `loadVectors: false`): keyword search still works, and the next search with
    /// a query vector loads them again.
    public private(set) var vectorsLoaded = false

    public var vectorCount: Int { rowFile.count }

    /// Whether the index holds any vector at all, without holding them: `vectorCount` is what's in memory. The MCP
    /// server opens its searcher this way, so a caller can decide whether a meaning search is worth the load.
    public private(set) var hasVectors = false

    /// This is the code index's searcher (`IndexStore.codeFile`): names are looked up as names (`CodeLookup`).
    public var isCode: Bool { store.file.lastPathComponent == IndexStore.codeFile }

    /// With `loadVectors: false` only keyword search is ready; vectors load on the first meaning search. The app
    /// uses that to stay small while idle: 20k vectors are ~30 MB.
    public init(store: IndexStore, loadVectors: Bool = true) throws {
        self.store = store
        if loadVectors { try reload() } else { try reloadFiles() }
    }

    /// Reads the files and all vectors again (after indexing added some).
    public func reload() throws {
        releaseVectors()
        try reloadFiles()
        var rows = 0
        try store.db.query("SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL") { rows = Int($0.int(0)) }
        guard let matrix = VectorStorage(rows: rows) else {
            vectorsLoaded = true   // nothing to load
            return
        }
        let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
        let steps = IndexOptions()
        try store.db.query("""
            SELECT s.id, s.file, s.modality, s.vec, s.kind, s.loc, f.kind, CAST(json_extract(f.info, '$.pages') AS INTEGER)
            FROM segments s JOIN files f ON f.id = s.file WHERE s.vec IS NOT NULL ORDER BY s.id
            """) { row in
            guard rowFile.count < rows,
                  row.copyBlob(3, to: matrix.halves + rowFile.count * Vectors.dimension, bytes: rowBytes)
            else { return }
            rowSegment.append(row.int(0))
            rowFile.append(row.int(1))
            rowModality.append(Modality(rawValue: row.text(2) ?? "") ?? .none)
            // Past the first step of a long PDF (its pages) or document (its chunks).
            let (kind, place) = (row.text(4), row.isNull(5) ? 0 : Int(row.double(5)))
            let later = row.text(6) == "pdf"
                ? kind != SegmentKind.chunk.rawValue && Int(row.int(7)) > steps.bigPDFPages && place > steps.pdfStep
                : kind == SegmentKind.chunk.rawValue && place > steps.docStep
            rowSetsScale.append(!later)
        }
        self.matrix = matrix
        vectorsLoaded = true
    }

    /// Frees the vectors' memory; keyword search keeps working.
    public func releaseVectors() {
        matrix = nil
        rowFile = []
        rowSegment = []
        rowModality = []
        rowSetsScale = []
        vectorsLoaded = false
    }

    private func reloadFiles() throws {
        fileKind.removeAll(keepingCapacity: true)
        filePath.removeAll(keepingCapacity: true)
        fileLooks.removeAll(keepingCapacity: true)
        fileAsDocument.removeAll(keepingCapacity: true)
        try store.db.query("SELECT id, path, kind, looks, as_document FROM files") { row in
            let id = row.int(0)
            if store.scope != nil { filePath[id] = row.text(1) ?? "" }
            fileKind[id] = FileKind(rawValue: row.text(2) ?? "")
            fileLooks[id] = row.int(3) != 0
            fileAsDocument[id] = row.int(4) != 0
        }
        fileHasOCR.removeAll(keepingCapacity: true)
        // The OCR results: a picture's `.ocr` text, or a scanned PDF page's. A page_image carrying text is a scan's
        // only in the 0.1.16 betas, which stored the reading there (`.ocr` came after); a page the reader rendered for
        // its few words of real text (a cover, a plate) also carries them there, and those are no OCR. The row's
        // `ocr_scans` separates the two: only a folder that asked for its scans' text has it.
        // UNION, not OR: with the partial indexes (schema 11) each branch is a small index scan; an OR made SQLite
        // scan every segment (455-462 ms on 127k segments, measured 2026-11-28).
        try store.db.query("""
            SELECT file FROM segments WHERE kind = 'ocr'
            UNION
            SELECT file FROM segments WHERE kind = 'page_image'
                AND file IN (SELECT id FROM files WHERE ocr_scans = 1)
            """) { row in
            fileHasOCR.insert(row.int(0))
        }
        vectorSource = try store.meta("vector_source")
        // Existence, not a count: the scan ends at the first vector row, so knowing whether a meaning search is
        // possible costs no memory and almost no time.
        hasVectors = false
        try store.db.query("SELECT 1 FROM segments WHERE vec IS NOT NULL LIMIT 1") { _ in hasVectors = true }
    }

    /// How much finding the query's words counts against meaning (`search`). Code's words count for less: they're
    /// everywhere in code ("app", "running", "location"), and a stretch that shares a few of them beat the one that
    /// does what the query says (2026-10-09, the real-code eval of 27 queries over DigUp, Sparkle and llama.cpp: 18 → 20
    /// found first, the top 5 unchanged; the synthetic code eval 40 → 41 of 41; 1.5 changed nothing, 0.5 lost the top 5).
    public static let wordWeight = 2.0
    public static let codeWordWeight = 1.0

    public func search(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil,
                       section: SearchSection = .none, limit: Int = 20,
                       zGate: Double = 2.0, wordWeight: Double? = nil, prefixLast: Bool = false,
                       tag: String? = nil, tags: [String] = []) throws -> [SearchHit] {
        try page(text, queryVector: queryVector, kinds: kinds, section: section, limit: limit, offset: 0, zGate: zGate,
                 wordWeight: wordWeight, prefixLast: prefixLast, tag: tag, tags: tags).hits
    }

    /// A tag-only page: every file carrying the tag, newest first, with no query and no model. `section_totals` describe
    /// the whole tagged set, so the window's chips don't change with the filter that is showing.
    public func tagged(_ tag: String, kinds: Set<FileKind>? = nil, section: SearchSection = .none,
                       limit: Int = 20, offset: Int = 0) throws -> SearchPage {
        try tagged([tag], kinds: kinds, section: section, limit: limit, offset: offset)
    }

    /// A tag-only page for several tags: the files carrying all of them, newest first, with no query and no model.
    public func tagged(_ tags: [String], kinds: Set<FileKind>? = nil, section: SearchSection = .none,
                       limit: Int = 20, offset: Int = 0) throws -> SearchPage {
        try tagged(tags.map { TagTerm(name: $0, op: .and) }, kinds: kinds, section: section, limit: limit,
                   offset: offset)
    }

    /// The files a tag expression selects over the whole scoped collection (the first `not` starts from everything in
    /// scope; a leading `or` means the same as `and`). Names resolve through the store's aliases and mutes, so a tag
    /// deleted from outside resolves to nothing and leaves its term in place.
    public func tagSet(_ terms: [TagTerm]) throws -> Set<Int64> {
        guard !terms.isEmpty else { return [] }
        let scope = store.scope
        let skipped = store.scopeSkipped
        let filePath = self.filePath
        let universe = Set(fileKind.keys.filter { file in
            guard let scope, let path = filePath[file] else { return true }
            return FolderSelection.isSearched(path, folders: scope, skipped: skipped)
        })
        var resolved: [String: Set<Int64>] = [:]
        return try TagExpression.evaluate(terms, resolve: { name in
            if let known = resolved[name] { return known }
            let set = Set(try store.taggedIDs(name))
            resolved[name] = set
            return set
        }, universe: universe)
    }

    /// The paths of a set of file ids, for filtering cached groups by a tag expression.
    public func paths(of ids: Set<Int64>) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        if !filePath.isEmpty { return Set(ids.compactMap { filePath[$0] }) }
        var out = Set<String>()
        try store.db.query("SELECT id, path FROM files") { row in
            if ids.contains(row.int(0)) { out.insert(row.text(1) ?? "") }
        }
        return out
    }

    /// An expression's files, newest first, with no query and no model. `section_totals` and `kind_totals` describe
    /// the whole expression result, independent of the filter showing.
    public func tagged(_ terms: [TagTerm], kinds: Set<FileKind>? = nil, section: SearchSection = .none,
                       limit: Int = 20, offset: Int = 0) throws -> SearchPage {
        let ids = try tagSet(terms)
        let fileKind = self.fileKind
        let fileLooks = self.fileLooks
        let fileAsDocument = self.fileAsDocument
        let fileHasOCR = self.fileHasOCR
        let sectionTotalsFor = { (wanted: SearchSection, file: Int64) -> Bool in
            guard let kind = fileKind[file] else { return false }
            switch wanted {
            case .images: return (kind == .image || kind == .screenshot) && (fileLooks[file] ?? true)
            case .ocr: return fileHasOCR.contains(file)
            case .documents: return (kind == .pdf || kind == .doc) && (fileAsDocument[file] ?? true)
            case .none: return kinds == nil || kinds!.contains(kind)
            }
        }
        var kindTotals: [FileKind: Int] = [:]
        var sectionTotals: [String: Int] = ["all": ids.count, "documents": 0, "images": 0, "ocr": 0,
                                            "video": 0, "audio": 0]
        for file in ids {
            guard let kind = fileKind[file] else { continue }
            kindTotals[kind, default: 0] += 1
            switch kind {
            case .pdf, .doc: if fileAsDocument[file] ?? true { sectionTotals["documents", default: 0] += 1 }
            case .image, .screenshot: if fileLooks[file] ?? true { sectionTotals["images", default: 0] += 1 }
            case .video: sectionTotals["video", default: 0] += 1
            case .audio: sectionTotals["audio", default: 0] += 1
            case .code: break
            }
        }
        sectionTotals["ocr"] = ids.filter { fileHasOCR.contains($0) }.count
        let filtered = ids.filter { sectionTotalsFor(section, $0) }
        let total = filtered.count
        let start = min(max(0, offset), total)
        let count = min(max(0, limit), total - start)
        let hitTag = terms.count == 1 && terms[0].op == .and ? terms[0].name : nil
        var hits: [SearchHit] = []
        // The order is SQL's (mtime DESC, path): a Set has none, and the temp table also keeps the id list out of
        // an `IN (...)` with thousands of terms. The service answers one request at a time, so one temp table serves.
        try store.db.execute("CREATE TEMP TABLE IF NOT EXISTS digup_expr_ids(id INTEGER PRIMARY KEY)")
        defer { try? store.db.run("DELETE FROM digup_expr_ids") }
        try store.db.run("DELETE FROM digup_expr_ids")
        if count > 0 {
            let sorted = Array(filtered)
            var index = 0
            while index < sorted.count {
                let chunk = sorted[index ..< min(index + 500, sorted.count)]
                try store.db.execute("INSERT INTO digup_expr_ids(id) VALUES "
                                     + chunk.map { "(\($0))" }.joined(separator: ","))
                index += 500
            }
            try store.db.query("""
                SELECT f.path, f.kind, f.mtime, f.size, f.info FROM files f
                JOIN digup_expr_ids e ON e.id = f.id
                ORDER BY f.mtime DESC, f.path LIMIT ? OFFSET ?
                """, [.int(Int64(count)), .int(Int64(start))]) { row in
                var info: [String: String] = [:]
                if let json = row.text(4)?.data(using: .utf8) {
                    info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
                }
                hits.append(SearchHit(path: row.text(0) ?? "",
                                      kind: FileKind(rawValue: row.text(1) ?? "") ?? .doc,
                                      score: 0, z: nil, cosine: nil, keywordRank: nil, segment: .name,
                                      segmentID: 0, loc: nil, locEnd: nil, excerpt: nil, modified: row.double(2),
                                      size: row.int(3), info: info, focus: nil, tag: hitTag))
            }
        }
        return SearchPage(hits: hits, total: total, strong: total, topScore: 0, offset: start,
                          consumed: count, kindCounts: kindTotals, kindTotals: kindTotals,
                          sectionTotals: sectionTotals, tierCounts: nil, tierCutoffs: nil)
    }

    /// `search`, but for the page starting at `offset`, with the size of the whole ranking.
    /// `cosineFloor`/`cosineCeiling` and `byCosine` are the window's image layers (the Images filter): keep the
    /// best segment's cosine within the given band, and rank by cosine itself, so every page boundary falls between
    /// the layers. `tierThresholds` (visible, weak) asks for the layer counts of the whole image ranking in the
    /// returned `tierCounts`. Ordinary searches pass none of them and keep the score order and the z gate.
    public func page(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil, section: SearchSection = .none,
                     limit: Int = 20, offset: Int = 0, zGate: Double = 2.0, wordWeight: Double? = nil,
                     prefixLast: Bool = false, cosineFloor: Double? = nil, cosineCeiling: Double? = nil,
                     byCosine: Bool = false, tierThresholds: [Double] = [], totalsAll: Bool = false,
                     excluding: Int64? = nil, tag: String? = nil, tags: [String] = [],
                     tagTerms: [TagTerm] = []) throws -> SearchPage {

        let wordWeight = wordWeight ?? (isCode ? Self.codeWordWeight : Self.wordWeight)
        if queryVector != nil, !vectorsLoaded { try reload() }
        let fileKind = self.fileKind
        let filePath = self.filePath
        let fileLooks = self.fileLooks
        let fileAsDocument = self.fileAsDocument
        let fileHasOCR = self.fileHasOCR
        // The connected folders (`IndexStore.scope`): an agent's `--root` search must not see a path outside them,
        // even when the index itself holds more.
        let scope = store.scope
        let inScope = { (file: Int64) -> Bool in
            guard let scope, let path = filePath[file] else { return true }
            return FolderSelection.isSearched(path, folders: scope, skipped: self.store.scopeSkipped)
        }
        let mergedTerms = tagTerms + (tag.map { [TagTerm(name: $0, op: .and)] } ?? [])
            + tags.map { TagTerm(name: $0, op: .and) }
        let tagged = mergedTerms.isEmpty ? nil : try self.tagSet(mergedTerms)
        let tagOK = { (file: Int64) -> Bool in tagged?.contains(file) ?? true }
        let singleTag = mergedTerms.count == 1 && mergedTerms[0].op == .and ? mergedTerms[0].name : nil
        let allowed = { (file: Int64) -> Bool in
            guard inScope(file), tagOK(file), let kind = fileKind[file] else { return false }
            switch section {
            case .images:
                // The look: a picture with an image vector, whatever the folder also did with its words.
                return (kind == .image || kind == .screenshot) && (fileLooks[file] ?? true)
            case .ocr:
                // The words: any picture text or scanned PDF page.
                return fileHasOCR.contains(file)
            case .documents:
                // A PDF kept only for its scans' text has no document result.
                return (kind == .pdf || kind == .doc) && (fileAsDocument[file] ?? true)
            case .none:
                return kinds == nil || kinds!.contains(kind)
            }
        }

        // Meaning: score every vector on this query's scale (`meaning`), keep each file's best segment.
        var best: [Int64: (z: Double, cosine: Double, row: Int)] = [:]
        if let query = queryVector, query.count == Vectors.dimension, !rowFile.isEmpty {
            let scores = score(query)
            // A tag (or a person's photos) is a pool: the mean and deviation that turn a cosine into z come from
            // inside it, so its own standouts are not crowded out by the whole library.
            let rowInPool: [Bool]? = tagged.map { pool in rowFile.map { pool.contains($0) } }
            let meaning = Self.meaning(scores, rowModality, setsScale: rowSetsScale, include: rowInPool)
            for row in 0..<scores.count {
                let z = meaning[row]
                if z > (best[rowFile[row]]?.z ?? -.infinity) { best[rowFile[row]] = (z, Double(scores[row]), row) }
            }
        }

        // The picture layers: the best segment's cosine, cut at absolute numbers (the query-normalized z can't promise
        // them), and lowered under the query's own top picture when fewer than `tierMinVisible` are visible. Decided
        // here, once, for every request that names the cutoffs, so the Images list, its chip and the All view's chip
        // read the same numbers.
        let isPicture = { (file: Int64) -> Bool in
            (fileKind[file] == .image || fileKind[file] == .screenshot) && (fileLooks[file] ?? true)
        }
        var layerCutoffs: (visible: Double, weak: Double)?
        var tierCounts: [String: Int]?
        if tierThresholds.count >= 2 {
            func layers(_ cut: (visible: Double, weak: Double)) -> [String: Int] {
                var counts = ["visible": 0, "weak": 0, "hidden": 0]
                for (file, semantic) in best where inScope(file) && tagOK(file) && isPicture(file) {
                    if semantic.cosine >= cut.visible { counts["visible", default: 0] += 1 }
                    else if semantic.cosine >= cut.weak { counts["weak", default: 0] += 1 }
                    else { counts["hidden", default: 0] += 1 }
                }
                return counts
            }
            var cut = (visible: tierThresholds[0], weak: tierThresholds[1])
            var counts = layers(cut)
            let top = best.filter { inScope($0.key) && tagOK($0.key) && isPicture($0.key) }.map(\.value.cosine).max()
            if counts["visible"] ?? 0 < Self.tierMinVisible, let top {
                cut = (visible: max(0, top - Self.tierFall),
                       weak: max(0, top - Self.tierFall - (tierThresholds[0] - tierThresholds[1])))
                counts = layers(cut)
            }
            layerCutoffs = cut
            tierCounts = counts
        }

        // Words: FTS5 with Porter stemming over file names, folder names, OCR, page and document text. A name from code
        // ("quantize_row_q8_0_ref") is matched as one phrase, as it's written.
        let terms = Self.terms(text)   // the query as typed, for code lookups
        // A quoted span is one phrase: its words in that order and adjacent (punctuation and line breaks don't count,
        // the tokenizer's job). Several spans must all be there, and so must at least one loose word; the loose words
        // keep their OR among themselves — what quoting means, and what a search without quotes does today. The
        // phrase's own words are not loose words: it is one term, not two that may be anywhere in the file.
        let quoted = SearchText.quoted(text)
        let phrases = quoted.phrases
        let looseTerms = Self.terms(quoted.loose)
        let identifier = isCode ? CodeLookup.identifier(text) : nil
        var words: [(file: Int64, segment: Int64, snippet: String?)] = []
        var coverage: [Int64: Double] = [:]   // share of the query's phrases and words found anywhere in the file
        var groups: [[String]] = identifier.map { [[CodeLookup.phrase($0)]] }
            ?? phrases.map { ["\"" + $0.joined(separator: " ") + "\""] }
        // A word that's in no file as typed matches as the start of longer words, as the last word does while it's
        // being typed: "grok" finds "Grok4" and "Grokipedia" (stemming only covers endings, as in "grokking").
        // Otherwise a file the panel showed while you typed dropped out once you stopped. A word that is in the index
        // as typed stays whole, so "cat" doesn't bring in "category"; so does a word of two letters, the start of too
        // many words to stand for one. A phrase is exact by definition: no prefix there.
        if identifier == nil, !looseTerms.isEmpty {
            var termPatterns = Self.patterns(looseTerms, prefixLast: prefixLast)
            for index in looseTerms.indices where looseTerms[index].count >= 3 && !termPatterns[index].hasSuffix("*") {
                if try !isIndexed(termPatterns[index]) { termPatterns[index] += "*" }
            }
            groups.append(termPatterns)
        }
        let patterns = groups.flatMap { $0 }
        if !patterns.isEmpty {
            let match = groups.map { $0.count == 1 ? $0[0] : "(" + $0.joined(separator: " OR ") + ")" }
                .joined(separator: " AND ")
            var seen = Set<Int64>()
            try store.db.query("""
                SELECT s.file, s.id, snippet(fts, 1, '«', '»', '…', 12), fts.original FROM fts
                JOIN segments s ON s.id = fts.rowid
                WHERE fts MATCH ? ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000
                """, [.text(match)]) { row in
                let file = row.int(0)
                guard words.count < 100, seen.insert(file).inserted else { return }
                // Text that normalizing changed is quoted as it's written (with its hamza, harakat, joiners).
                let marks = looseTerms + phrases.map { $0.joined(separator: " ") }
                let snippet = row.text(3).flatMap { SearchText.snippet($0, terms: marks) } ?? row.text(2)
                words.append((file, row.int(1), snippet))
            }
            if !words.isEmpty {
                let files = words.map { String($0.file) }.joined(separator: ",")
                for pattern in patterns {
                    try store.db.query("""
                        SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid
                        WHERE fts MATCH ? AND s.file IN (\(files))
                        """, [.text(pattern)]) { coverage[$0.int(0), default: 0] += 1 / Double(patterns.count) }
                }
            }
        }

        // A file qualifies by standing out in meaning, or by containing at least half of the query's words.
        // Score: meaning z + a bonus that grows with word coverage, + 1 for the kind the query asks for.
        // One common word can't beat a strong meaning match; all the words of an exact lookup usually do.
        // (This beat reciprocal-rank fusion on both evals, 2026-10-07: R@1 0.88 vs 0.73 synthetic, 0.86 vs 0.82 real.)
        let lookup = Self.isLookup(looseTerms + phrases.flatMap { $0 }) || identifier != nil
        let (meaningWeight, wordsWeight) = lookup ? (0.5, wordWeight * 2) : (1, wordWeight)
        let hinted = Self.kindHints(text)
        // The image layers: a floor and a ceiling keep the layers in separate searches (the hidden tail is fetched on
        // its own); a file the meaning path leaves out can still come in by its words. The floor of a layered request
        // is the weak cutoff decided above, so the list and its counts can't disagree.
        let byCosineLayers = byCosine
        func withinCosine(_ file: Int64) -> Bool {
            guard byCosineLayers, let cosine = best[file]?.cosine else { return false }
            if let floor = layerCutoffs?.weak ?? cosineFloor, cosine < floor { return false }
            if let cosineCeiling, cosine >= cosineCeiling { return false }
            return true
        }
        // The by-cosine path (the Images layers) keeps its own band logic. Ordinary searches admit by the z gate —
        // unless the file's modality is too small to standardize (see smallCorpusVectors), where the absolute floor
        // takes over and a clearly matching file isn't lost to arithmetic.
        var scaleCounts: [Modality: Int] = [:]
        for row in rowModality.indices where rowSetsScale[row] {
            scaleCounts[rowModality[row], default: 0] += 1
        }
        // A tag or person pool smaller than a distribution cannot give a meaningful z: a couple of photos have no
        // spread to standardise. There the tag is the filter: its photos with a vector are admitted and ranked by
        // cosine, so a three-photo person still answers a scene query.
        let poolRows = tagged.map { pool in rowFile.reduce(0) { $0 + (pool.contains($1) ? 1 : 0) } } ?? 0
        let poolSmall = tagged != nil && poolRows < Self.smallCorpusVectors
        // The one admission behind the chips: what an ordinary search admits (a meaning match, or enough words) - not
        // what this request's own list admits (the Images filter admits by cosine), so a click can't rewrite the
        // numbers. The OCR filter lists words alone: its page never takes a meaning match, though the vector may still
        // be there for the counts.
        let gated = Set(best.filter {
            $0.key != excluding && tagOK($0.key)
                && ($0.value.z >= zGate
                    || (scaleCounts[rowModality[$0.value.row], default: 0] < Self.smallCorpusVectors
                        && $0.value.cosine >= Self.smallCorpusFloor)
                    || (poolSmall && $0.value.cosine > 0))
        }.keys)
        var admitted = gated
        for (file, share) in coverage where share >= 0.5 && tagOK(file) { admitted.insert(file) }
        var candidates: Set<Int64> = byCosine
            ? Set(best.keys.filter { withinCosine($0) && $0 != excluding && tagOK($0) })
            : (section == .ocr ? [] : gated)
        for (file, share) in coverage where share >= 0.5 && tagOK(file) { candidates.insert(file) }
        var scored: [Int64: Double] = [:]
        for file in candidates {
            let semantic = poolSmall ? max(best[file]?.cosine ?? 0, 0) : max(best[file]?.z ?? 0, 0)
            var score = meaningWeight * semantic + wordsWeight * pow(coverage[file] ?? 0, 1.5)
            if let kind = fileKind[file], hinted.contains(kind) { score += 1 }
            scored[file] = score
        }

        let wordRank = Dictionary(words.enumerated().map { ($0.element.file, ($0.offset + 1, $0.element)) },
                                  uniquingKeysWith: { first, _ in first })
        // Rank once, then page it. The whole order is needed for total/strong anyway, and keeping one order makes
        // page boundaries stable between requests. The cosine layers rank by that cosine (a file that only matched
        // by words — no vector — stays at the top), so a page boundary always falls between the layers.
        let ranked = byCosine
            ? scored.sorted {
                let left = best[$0.key]?.cosine ?? 1, right = best[$1.key]?.cosine ?? 1
                return left == right ? $0.key < $1.key : left > right
            }
            : scored.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
        // The page shows what the filter allows; `ranked` keeps everything the query matched, which is what the window's
        // chips count when it asks for the whole-query totals (`totalsAll`) — one request then answers both, and the
        // filter's own `total`/`strong`/paging stay what they were.
        let ordered = ranked.filter { allowed($0.key) }
        // A tag's chips count the tag's files, not the whole library's: a click must not rewrite the pool's numbers.
        let poolTotals = totalsAll && tagged == nil
        let total = ordered.count
        let topScore = ordered.map(\.value).max() ?? 0
        // `strong` stays the score-based fold of the ordinary search; the cosine layers don't use it.
        let strong = topScore > 0 ? ordered.filter { $0.value >= topScore * 0.5 }.count : total
        // Count the full ranking once here, while its kinds are at hand: a paged UI must not mistake the kinds on its
        // first page for the kinds of the whole query.
        var kindCounts: [FileKind: Int] = [:]
        var kindTotals: [FileKind: Int] = [:]
        let strongKeys = byCosine ? Set(ordered.filter { topScore > 0 && $0.value >= topScore * 0.5 }.map(\.key)) : []
        // The pictures' chips count pictures a folder looks at; a words-only picture has no place there.
        let chipKind = { (file: Int64) -> FileKind? in
            guard let kind = fileKind[file] else { return nil }
            if kind == .image || kind == .screenshot, fileLooks[file] == false { return nil }
            return kind
        }
        for (index, entry) in ordered.enumerated() {
            guard let kind = chipKind(entry.key) else { continue }
            if !poolTotals { kindTotals[kind, default: 0] += 1 }
            if byCosine ? strongKeys.contains(entry.key) : index < strong { kindCounts[kind, default: 0] += 1 }
        }
        if poolTotals {
            // The whole query's counts for the window's chips, from the same scoring: one request serves the page and
            // the chip numbers alike.
            for entry in ranked where inScope(entry.key) { if let kind = chipKind(entry.key) { kindTotals[kind, default: 0] += 1 } }
        }
        // The chips' numbers: how many files each filter's list holds for this query, over the one admission above and
        // the same whatever filter the request asked for — a click must not rewrite them. Images is the two upper
        // cosine layers (what its list shows before the hidden fold); OCR is the words search's own set, which is what
        // that filter runs; the rest are the ranking's kinds, with the bits that keep a file out of those sections.
        var sectionTotals: [String: Int] = ["all": admitted.filter(inScope).count, "documents": 0, "images": 0, "ocr": 0,
                                            "video": 0, "audio": 0]
        for file in admitted where inScope(file) {
            switch fileKind[file] {
            case .pdf?, .doc?: if fileAsDocument[file] ?? true { sectionTotals["documents", default: 0] += 1 }
            case .image?, .screenshot?: if fileLooks[file] ?? true { sectionTotals["images", default: 0] += 1 }
            case .video?: sectionTotals["video", default: 0] += 1
            case .audio?: sectionTotals["audio", default: 0] += 1
            case .code?, nil: break
            }
        }
        if let counts = tierCounts {
            // A picture that matched by its words alone has no cosine: its list shows it at once, so it counts as
            // visible rather than nowhere.
            let wordsOnly = admitted.filter { inScope($0) && isPicture($0) && best[$0] == nil }.count
            tierCounts = counts.merging(["visible": (counts["visible"] ?? 0) + wordsOnly]) { $1 }
            sectionTotals["images"] = (tierCounts?["visible"] ?? 0) + (tierCounts?["weak"] ?? 0)
        }
        sectionTotals["ocr"] = coverage.reduce(0) {
            $0 + ($1.value >= 0.5 && tagOK($1.key) && fileHasOCR.contains($1.key) && inScope($1.key) ? 1 : 0)
        }
        let start = min(max(0, offset), total)
        let count = min(max(0, limit), total - start)
        let slice = ordered[start ..< start + count]
        var hits: [SearchHit] = []
        for (position, (file, score)) in slice.enumerated() {
            let rank = start + position      // the ranking's rank, not the page's: code's first 10 stay the first 10
            let semantic = best[file]
            let keyword = wordRank[file]
            // Point at the best meaning segment if it stands out; else at the segment the words matched.
            let useMeaning = semantic.map { $0.z >= zGate || keyword == nil } ?? false
            guard var segmentID = useMeaning ? semantic.map({ rowSegment[$0.row] }) : keyword?.1.segment else { continue }
            var focus: Double?
            if isCode {
                // Where a name is defined is looked for in the first 10 results only: a name used all over a big repo
                // (ggml_tensor) is in hundreds of stretches of every file that has it (2026-10-09, llama.cpp and two
                // more repos: 560 → 100 ms a search; the others take 10–50 ms).
                (segmentID, focus) = try codePlace(file: file, segment: segmentID,
                                                   identifier: rank < 10 ? identifier : nil, query: text, terms: terms,
                                                   wordsHere: keyword?.1.segment == segmentID || identifier != nil)
            }
            var path = "", kind = FileKind.doc, modified = 0.0, size: Int64 = 0, info: [String: String] = [:]
            try store.db.query("SELECT path, kind, mtime, size, info FROM files WHERE id = ?", [.int(file)]) {
                path = $0.text(0) ?? ""
                kind = FileKind(rawValue: $0.text(1) ?? "") ?? .doc
                modified = $0.double(2)
                size = $0.int(3)
                if let json = $0.text(4)?.data(using: .utf8) {
                    info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
                }
            }
            var segment = SegmentKind.name, loc: Double?, locEnd: Double?, storedExcerpt: String?
            try store.db.query("SELECT kind, loc, loc_end, excerpt FROM segments WHERE id = ?", [.int(segmentID)]) {
                segment = SegmentKind(rawValue: $0.text(0) ?? "") ?? .name
                loc = $0.isNull(1) ? nil : $0.double(1)
                locEnd = $0.isNull(2) ? nil : $0.double(2)
                storedExcerpt = $0.text(3)
            }
            // Quote the matched words only when they come from the segment we point at, so a PDF hit on page 5
            // never shows page 2's words. A segment with no place and no text of its own (a screenshot's image
            // vector) can borrow them from its file's OCR text, which describes the same picture.
            var snippet = keyword.flatMap { $0.1.segment == segmentID ? $0.1.snippet : nil }
                .flatMap { $0.contains("«") ? excerpt($0, limit: 400) : nil }
            if snippet == nil, storedExcerpt == nil, loc == nil, let match = keyword?.1,
               let text = match.snippet, text.contains("«") {
                var matchedKind: String?
                try store.db.query("SELECT kind FROM segments WHERE id = ?", [.int(match.segment)]) {
                    matchedKind = $0.text(0)
                }
                if matchedKind != SegmentKind.name.rawValue { snippet = excerpt(text, limit: 400) }
            }
            hits.append(SearchHit(path: path, kind: kind, score: score, z: semantic?.z, cosine: semantic?.cosine,
                                  keywordRank: keyword?.0, segment: segment, segmentID: segmentID, loc: loc,
                                  locEnd: locEnd,
                                  excerpt: snippet ?? storedExcerpt, modified: modified, size: size, info: info,
                                  focus: focus, tag: singleTag))
        }
        return SearchPage(hits: hits, total: total, strong: strong, topScore: topScore, offset: start,
                          consumed: count, kindCounts: kindCounts, kindTotals: kindTotals, sectionTotals: sectionTotals,
                          tierCounts: tierCounts,
                          tierCutoffs: layerCutoffs.map { [$0.visible, $0.weak] })
    }

    /// Code: the stretch to point at, and the line in it to open at. A name looked up points at the stretch that
    /// defines it, when one does (not the ones that call it). Otherwise the line is the first with the query's words,
    /// when they matched in this stretch; a match by meaning alone opens at the stretch's first line.
    private func codePlace(file: Int64, segment: Int64, identifier: [String]?, query: String, terms: [String],
                           wordsHere: Bool) throws -> (Int64, Double?) {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "()", with: "")
        if let identifier {
            var best: (segment: Int64, line: Int, strength: Int)?
            try store.db.query("""
                SELECT s.id, s.loc, coalesce(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
                WHERE fts MATCH ? AND s.file = ? ORDER BY s.loc LIMIT 300
                """, [.text(CodeLookup.phrase(identifier)), .int(file)]) { row in
                guard best?.strength ?? 0 < 2, let text = row.text(2),
                      let found = CodeLookup.definition(of: name, in: text, first: Int(row.double(1))) else { return }
                if found.strength > (best?.strength ?? 0) { best = (row.int(0), found.line, found.strength) }
            }
            if let best { return (best.segment, Double(best.line)) }
        }
        guard wordsHere || identifier != nil, let text = try text(ofSegment: segment) else { return (segment, nil) }
        var first = 1
        try store.db.query("SELECT loc FROM segments WHERE id = ?", [.int(segment)]) { first = Int($0.double(0)) }
        let words = identifier == nil ? terms : [name.lowercased()]
        return (segment, CodeLookup.firstLine(with: words, in: text, first: first).map(Double.init))
    }

    /// Codes and IDs ("K7Q2LM", "TRX50") and long numbers ("4815162342": an order, a phone number) mean nothing to an
    /// embedding but everything to keyword search: a query made of them weighs words double and meaning half. Numbers
    /// count since 2026-10-09, when text of digits lost its vectors (`SearchText.hasWords`): a number in a data dump fell
    /// below unrelated meaning matches.
    static func isLookup(_ terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy {
            $0.contains(where: \.isNumber) && ($0.contains(where: \.isLetter) || $0.count >= 4)
        }
    }

    /// How many of `hits` (best first) are strong: scoring at least `ratio` × the top hit. The rest pass the gates but
    /// trail far behind, and the app folds them under "weaker matches". On both evals (2026-10-07), 0.5 cut the list
    /// from 26.2 to 5.7 results per query and never folded an expected answer.
    public static func strongCount(_ hits: [SearchHit], ratio: Double = 0.5) -> Int {
        guard let top = hits.first?.score, top > 0 else { return hits.count }
        return hits.prefix { $0.score >= top * ratio }.count
    }

    /// The stored vector of a file's first row, for search by example ("Find similar"): the file's own embedding is
    /// the query. nil when the file has no vectors in memory.
    public func vector(forFile file: Int64) -> [Float]? {
        if !vectorsLoaded { try? reload() }   // a like-search can be the first query a fresh helper serves
        guard let matrix, vectorsLoaded, let row = rowFile.firstIndex(of: file) else { return nil }
        var out = [Float](repeating: 0, count: Vectors.dimension)
        out.withUnsafeMutableBufferPointer { buffer in
            Vectors.floats(fromHalf: matrix.halves + row * Vectors.dimension, count: Vectors.dimension,
                           to: buffer.baseAddress!)
        }
        return out
    }

    /// Cosine similarity of `query` with every stored vector (all are L2-normalized): a matrix-vector product, done a
    /// block of rows at a time, each block turned into float32 first.
    private func score(_ query: [Float]) -> [Float] {        let rows = rowFile.count
        var scores = [Float](repeating: 0, count: rows)
        guard let matrix, rows > 0 else { return scores }
        query.withUnsafeBufferPointer { query in
            scores.withUnsafeMutableBufferPointer { scores in
                var row = 0
                while row < rows {
                    let count = min(VectorStorage.blockRows, rows - row)
                    Vectors.floats(fromHalf: matrix.halves + row * Vectors.dimension, count: count * Vectors.dimension,
                                   to: matrix.block)
                    // (count × 768) · (768 × 1)
                    Vectors.scores(of: matrix.block, count: count, query: query.baseAddress!,
                                   into: scores.baseAddress! + row)
                    row += count
                }
            }
        }
        return scores
    }

    /// This query's meaning scores: each vector's cosine similarity minus the average of its modality (text, image and
    /// audio vectors can sit at slightly different levels for the same query), in standard deviations of all of them
    /// together. Within a modality that's the model's own order. Scaling each modality by its own deviation instead
    /// inflated the narrow ones and buried PDF pages under pictures (2026-10-08, on the three evals: 91 → 94 of 105
    /// queries with the right answer first).
    ///
    /// The z gate needs a corpus to stand out from, and a tiny one can't: with n scale-setting vectors the top z
    /// tops out near √(n−1) under the population deviation, so under 8 vectors a relevant match can't reach the
    /// default 2.0 at all (issue 151 on upstream: three files, cosine 0.73, z 1.41 → []; measured here: n ≤ 5 passes
    /// 0 of 3 relevant queries, n = 8 passes 3 of 3). A group that small admits by an absolute cosine floor instead —
    /// the same 0.600 the image layers call a weak match — and unrelated queries stay out (measured tops 0.48–0.55
    /// on such corpora, adjacent-domain 0.59).
    static let smallCorpusVectors = 8
    static let smallCorpusFloor = 0.600

    /// The Images filter's layer counts come down under the query's own top picture when fewer than `tierMinVisible`
    /// are visible, by `tierFall` (the window's rule, moved here so the count and the list are one decision: measured
    /// 2026-10-22 on Asian and Anime pictures, 0.648 where "not quite" begins, 0.600 where their irrelevant images end).
    static let tierMinVisible = 30
    static let tierFall = 0.05

    /// The scale (the averages and the deviation) comes from the vectors in `setsScale` (all by default): `search` leaves
    /// out the later pages of long files, which are scored on it but don't move it. A book's hundreds of pages pulled the
    /// text average down for every query, and documents rose over screenshots everywhere (2026-10-09, the testbed's long
    /// files finished: real eval 24 → 22 of 26 first; 24 with the scale kept).
    static func meaning(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil,
                        include: [Bool]? = nil) -> [Double] {
        let means = modalityMeans(scores, modality, setsScale: setsScale, include: include)
        let centered = zip(scores, modality).map { Double($0) - means[$1, default: 0] }
        var count = 0.0, sum = 0.0
        for row in centered.indices where (setsScale?[row] ?? true) && (include?[row] ?? true) {
            count += 1
            sum += centered[row]
        }
        let mean = sum / max(count, 1)
        var squares = 0.0
        for row in centered.indices where (setsScale?[row] ?? true) && (include?[row] ?? true) {
            squares += (centered[row] - mean) * (centered[row] - mean)
        }
        let deviation = max((squares / max(count, 1)).squareRoot(), 0.02)
        return centered.map { ($0 - mean) / deviation }
    }

    /// The average score of each modality for this query. Small groups (< 20 vectors) take the average of all.
    static func modalityMeans(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil,
                              include: [Bool]? = nil) -> [Modality: Double] {        var sum: [Modality: Double] = [:], count: [Modality: Int] = [:]
        for row in scores.indices where (setsScale?[row] ?? true) && (include?[row] ?? true) {
            sum[modality[row], default: 0] += Double(scores[row])
            count[modality[row], default: 0] += 1
        }
        let all = sum.values.reduce(0, +) / Double(max(count.values.reduce(0, +), 1))
        var out: [Modality: Double] = [:]
        for modality in Modality.allCases {
            if let n = count[modality], n >= 20 {
                out[modality] = sum[modality]! / Double(n)
            } else {
                out[modality] = all
            }
        }
        return out
    }

    /// The text of a page, a document's passage or a screenshot's OCR, as it's written: the preview shows the part of a
    /// document that matched.
    public func text(ofSegment id: Int64) throws -> String? {
        var text: String?
        try store.db.query("SELECT coalesce(original, body) FROM fts WHERE rowid = ?", [.int(id)]) { text = $0.text(0) }
        return text
    }

    /// The text of a file's passage `part` (chunks are numbered from 1): what the preview shows when the wheel turns
    /// through a book, where no search result points at the passage asked for.
    public func text(ofFile path: String, part: Int) throws -> String? {
        var id: Int64?
        try store.db.query("""
            SELECT s.id FROM segments s JOIN files f ON f.id = s.file
            WHERE f.path = ? AND s.kind = 'chunk' AND s.loc = ?
            """, [.text(path), .double(Double(part))]) { id = $0.int(0) }
        return try id.flatMap { try text(ofSegment: $0) }
    }

    /// The words OCR read on a file: a picture's text, or a scanned page's (`part`, from 1, when the file has several).
    /// The preview shows them beside the picture, and nothing comes back for a file whose folder didn't ask for them.
    public func ocrText(ofFile path: String, part: Int? = nil) throws -> String? {
        var id: Int64?
        if let part {
            try store.db.query("""
                SELECT s.id FROM segments s JOIN files f ON f.id = s.file
                WHERE f.path = ? AND s.kind = 'ocr' AND s.loc = ?
                """, [.text(path), .double(Double(part))]) { id = $0.int(0) }
        } else {
            try store.db.query("""
                SELECT s.id FROM segments s JOIN files f ON f.id = s.file
                WHERE f.path = ? AND s.kind = 'ocr' ORDER BY s.loc LIMIT 1
                """, [.text(path)]) { id = $0.int(0) }
        }
        return try id.flatMap { try text(ofSegment: $0) }
    }

    /// (The Windows and Linux app's previews keep the same list in shell/ui/results.js.)
    static let stopwords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me", "that", "this",
        "these", "those", "from", "about", "where", "what", "which", "who", "when", "is", "was", "are", "were", "be",
        "it", "its", "some", "any", "find", "show", "file", "files", "photo", "photos", "picture", "image", "images",
        "screenshot", "screenshots", "video", "videos", "pdf", "document", "documents", "recording",
        // Bengali and Arabic (normalized, as `terms` sees them)
        "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে",
        "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ",
        "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما",
        "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند",
    ]

    /// The content words of a query, normalized as keyword search keeps its text (`SearchText`). Kind words
    /// ("screenshot", "video") and stopwords are dropped: they describe what to look for, not what's in it. Words of
    /// two letters or more count; a Bengali letter with its vowel sign ("মা") is two.
    public static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return SearchText.normalized(text).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.unicodeScalars.count >= 2 && !stopwords.contains($0) && seen.insert($0).inserted }
    }

    /// FTS5 patterns for the query's words: quoted, and as prefixes for the last word while it's being typed and for
    /// words of languages that attach endings (`SearchText.inflects`). `search` makes a word that's in no file a
    /// prefix too.
    static func patterns(_ terms: [String], prefixLast: Bool) -> [String] {
        terms.enumerated().map { index, term in
            let prefix = (prefixLast && index == terms.count - 1) || SearchText.inflects(term)
            return "\"\(term)\"" + (prefix ? "*" : "")
        }
    }

    /// Whether keyword search finds `pattern` in any file.
    private func isIndexed(_ pattern: String) throws -> Bool {
        var found = false
        try store.db.query("SELECT 1 FROM fts WHERE fts MATCH ? LIMIT 1", [.text(pattern)]) { _ in found = true }
        return found
    }

    /// The query's words as an FTS5 OR-query.
    public static func ftsQuery(_ text: String, prefixLast: Bool = false) -> String? {
        let words = terms(text)
        guard !words.isEmpty else { return nil }
        return patterns(words, prefixLast: prefixLast).joined(separator: " OR ")
    }

    static let kindWords: [String: FileKind] = [
        "screenshot": .screenshot, "screenshots": .screenshot, "photo": .image, "photos": .image, "picture": .image,
        "pictures": .image, "image": .image, "images": .image, "pdf": .pdf, "pdfs": .pdf, "paper": .pdf,
        "papers": .pdf, "document": .doc, "documents": .doc, "note": .doc, "notes": .doc, "video": .video,
        "videos": .video, "clip": .video, "movie": .video, "audio": .audio, "song": .audio, "podcast": .audio,
        "voice": .audio, "sound": .audio,
        "স্ক্রিনশট": .screenshot, "ছবি": .image, "পিডিএফ": .pdf, "নোট": .doc, "ভিডিও": .video, "অডিও": .audio,
        "গান": .audio, "রেকর্ডিং": .audio,
        "لقطة": .screenshot, "صورة": .image, "صور": .image, "مستند": .doc, "ملاحظات": .doc, "فيديو": .video,
        "مقطع": .video, "صوت": .audio, "تسجيل": .audio, "اغنية": .audio,
    ]

    /// Kinds the query asks for ("…in a video", "screenshot of…", "ভিডিওতে"): a soft boost, not a filter. Bengali
    /// attaches case endings, so a Bengali kind word also counts at the start of a longer word.
    static func kindHints(_ text: String) -> Set<FileKind> {
        Set(SearchText.normalized(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .compactMap { word in
                kindWords[word] ?? kindWords.first { key, _ in
                    SearchText.inflects(key) && key.unicodeScalars.count >= 3 && word.hasPrefix(key)
                }?.value
            })
    }
}
