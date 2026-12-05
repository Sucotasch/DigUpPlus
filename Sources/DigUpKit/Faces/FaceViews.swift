// DOWNSTREAM-FORK (2026-11-18): what the People window and `digup faces` show (docs/person-recognition.md §10): groups waiting for a name
// with a few sample faces, people with a sample face, counts. Read-only queries; the corrections are in FacePeople.swift.
import Foundation

/// A face as a picture needs it: where it is, in the coordinates of the picture the face program read (the photo at most 1024 px on its
/// longer side, as `ImageExtractor.prepare` makes it).
public struct FaceCrop: Equatable, Sendable {
    public var id: Int64
    public var path: String
    public var box: FaceBox
    public var confidence: Double
    /// The photo as the face scan saw it (0 when unknown): a move or delete from the Groups tab refuses a replacement.
    public var size: Int64 = 0
    public var mtime: Int64 = 0
}

public struct FaceCounts: Equatable, Sendable {
    public var faces = 0, photosWithFaces = 0, scanned = 0, failed = 0, groups = 0, people = 0, namedFaces = 0, ungroupedFaces = 0
    /// Matcher suggestions nobody confirmed: the Suggested tab's badge.
    public var suggested = 0
}

extension FaceStore {
    private static func crop(_ row: Statement) -> FaceCrop {
        FaceCrop(id: row.int(0), path: row.text(1) ?? "", box: FaceBox(x: row.double(2), y: row.double(3), w: row.double(4), h: row.double(5)),
                 confidence: row.double(6), size: row.int(7), mtime: row.int(8))
    }

    public func crops(ids: [Int64]) throws -> [FaceCrop] {
        guard !ids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var byID: [Int64: FaceCrop] = [:]
        try db.query("SELECT id, path, x, y, w, h, confidence, size, mtime FROM face WHERE id IN (\(marks))",
                     ids.map { .int($0) }) { byID[$0.int(0)] = Self.crop($0) }
        // The caller's order is the order it shows; IN (...) does not promise one.
        return ids.compactMap { byID[$0] }
    }

    /// Faces a person confirmed (a user label or a named group): a suggestion does not make a group named.
    public func confirmedFaceIDs() throws -> Set<Int64> {
        var out = Set<Int64>()
        try db.query("SELECT face_id FROM label WHERE face_id IS NOT NULL AND source IN ('user', 'group')") {
            out.insert($0.int(0))
        }
        return out
    }

    /// Faces with a label of any kind that names a person (suggestions included).
    public func labelledFaceIDs() throws -> Set<Int64> {
        var out = Set<Int64>()
        try db.query("SELECT face_id FROM label WHERE face_id IS NOT NULL AND person_id IS NOT NULL") { out.insert($0.int(0)) }
        return out
    }

    /// Faces the person has been given, the best first: `user` labels, then group labels, then suggestions; larger and surer faces first.
    public func sampleFaces(ofPerson person: Int64, limit: Int) throws -> [FaceCrop] {
        var out: [FaceCrop] = []
        try db.query("""
            SELECT f.id, f.path, f.x, f.y, f.w, f.h, f.confidence, f.size, f.mtime
            FROM label l JOIN face f ON f.id = l.face_id
            WHERE l.person_id = ? ORDER BY CASE l.source WHEN 'user' THEN 0 WHEN 'group' THEN 1 ELSE 2 END, MIN(f.w, f.h) * f.confidence DESC, f.id
            LIMIT ?
            """, [.int(person), .int(Int64(limit))]) { out.append(Self.crop($0)) }
        return out
    }

    /// The faces the grouper would never consider (too small, too blurry, or not confident enough): the window shows
    /// them apart from Single faces, because hiding them would remove the user's chance to name or ignore them.
    private func singleQuality(_ usable: Bool?) throws -> (String, [SQLValue]) {
        guard let usable else { return ("", []) }
        let t = try thresholds()
        let values: [SQLValue] = [.double(t.usableConfidence), .double(t.usablePixels), .double(t.usableSharpness)]
        return usable
            ? (" AND f.confidence >= ? AND MIN(f.w, f.h) >= ? AND f.sharpness >= ?", values)
            : (" AND (f.confidence < ? OR MIN(f.w, f.h) < ? OR f.sharpness < ?)", values)
    }

    /// Single faces nobody named and no group holds: a family with one photo of someone can still name them.
    /// `offset` pages them; there can be thousands on a big library. `usable` splits the grouper's pool from the
    /// faces it cannot cluster; nil keeps both, which the CLI does.
    public func ungroupedFaces(limit: Int, offset: Int = 0, usable: Bool? = nil) throws -> [FaceCrop] {
        var out: [FaceCrop] = []
        let (filter, quality) = try singleQuality(usable)
        try db.query("""
            SELECT f.id, f.path, f.x, f.y, f.w, f.h, f.confidence, f.size, f.mtime FROM face f
            LEFT JOIN grp_face g ON g.face_id = f.id
            LEFT JOIN label l ON l.face_id = f.id
            WHERE g.face_id IS NULL AND (l.id IS NULL OR (l.source = 'auto' AND l.person_id IS NULL))\(filter)
            ORDER BY MIN(f.w, f.h) * f.confidence DESC, f.id LIMIT ? OFFSET ?
            """, quality + [.int(Int64(limit)), .int(Int64(max(0, offset)))]) { out.append(Self.crop($0)) }
        return out
    }

    /// How many single faces there are, for the card's "N shown of M".
    public func ungroupedCount(usable: Bool? = nil) throws -> Int {
        var count = 0
        let (filter, quality) = try singleQuality(usable)
        try db.query("""
            SELECT COUNT(*) FROM face f
            LEFT JOIN grp_face g ON g.face_id = f.id
            LEFT JOIN label l ON l.face_id = f.id
            WHERE g.face_id IS NULL AND (l.id IS NULL OR (l.source = 'auto' AND l.person_id IS NULL))\(filter)
            """, quality) { count = Int($0.int(0)) }
        return count
    }

    /// Groups still waiting for a name, the biggest first, each with its unnamed faces, the clearest first. A face
    /// already confirmed (a person, a group named earlier) is not offered again, but does not hide the rest of its
    /// group: naming or assigning one face leaves the others to name.
    public func unnamedGroups(sample: Int) throws -> [(group: Group, samples: [FaceCrop])] {
        let named = try confirmedFaceIDs()
        let t = try thresholds()
        var out: [(Group, [FaceCrop])] = []
        for group in try groups() {
            let remaining = group.faceIDs.filter { !named.contains($0) }
            guard remaining.count >= t.groupFaces else { continue }
            let marks = Array(repeating: "?", count: remaining.count).joined(separator: ",")
            var photos = 0
            try db.query("SELECT COUNT(DISTINCT COALESCE(content_key, path)) FROM face WHERE id IN (\(marks))",
                         remaining.map { .int($0) }) { photos = Int($0.int(0)) }
            guard photos >= t.groupPhotos else { continue }
            let faces = try crops(ids: remaining).sorted { (min($0.box.w, $0.box.h) * $0.confidence) > (min($1.box.w, $1.box.h) * $1.confidence) }
            // Samples from different photos first, so the picture shows the variety and not one burst.
            var seen = Set<String>(), picked: [FaceCrop] = []
            for face in faces where seen.insert(face.path).inserted && picked.count < sample { picked.append(face) }
            var shown = group
            shown.faceIDs = remaining
            shown.photos = photos
            out.append((shown, picked))
        }
        return out.sorted { ($0.0.faceIDs.count, -$0.0.id) > ($1.0.faceIDs.count, -$1.0.id) }.map { (group: $0.0, samples: $0.1) }
    }

    public func counts() throws -> FaceCounts {
        var c = FaceCounts()
        func one(_ sql: String) throws -> Int { var n = 0; try db.query(sql) { n = Int($0.int(0)) }; return n }
        c.faces = try one("SELECT COUNT(*) FROM face")
        c.photosWithFaces = try one("SELECT COUNT(DISTINCT path) FROM face")
        c.scanned = try one("SELECT COUNT(*) FROM scan WHERE status IN ('faces', 'none')")
        c.failed = try one("SELECT COUNT(*) FROM scan WHERE status = 'failed'")
        c.people = try one("SELECT COUNT(*) FROM person")
        c.namedFaces = try one("SELECT COUNT(*) FROM label WHERE face_id IS NOT NULL AND person_id IS NOT NULL")
        c.suggested = try one("SELECT COUNT(*) FROM label WHERE face_id IS NOT NULL AND person_id IS NOT NULL AND source = 'auto'")
        let named = try labelledFaceIDs()
        let groups = try self.groups()
        c.groups = groups.filter { !$0.faceIDs.contains(where: named.contains) }.count
        c.ungroupedFaces = c.faces - c.namedFaces
        return c
    }
}

extension SearchHit {
    /// A photo as a result with no words behind it: a search for people alone lists their photos (docs/person-recognition.md §8).
    public init(photo path: String, modified: Double, size: Int64) {
        self.init(path: path, kind: .image, score: 0, z: nil, cosine: nil, keywordRank: nil, segment: .image, segmentID: 0, loc: nil,
                  locEnd: nil, excerpt: nil, modified: modified, size: size, info: [:])
    }
}
