import Foundation
import Testing
@testable import DigUpKit

/// Schema 12's tags: the store's exact links, the case-insensitive key, merge/rename/delete, survival of a reindex, and
/// the engine's tag filter and tag-only page.
@Suite final class TagsTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTagTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func file(_ store: IndexStore, _ name: String, _ kind: FileKind = .image,
                      inode: UInt64 = 1, mtime: Double = 1) throws -> Int64 {
        try store.insert(Candidate(path: "/tags/\(name)", kind: kind, size: 10, mtime: mtime, inode: inode,
                                   device: 1))
    }

    @Test func tagsAreExactCaseInsensitiveAndSurviveReindex() throws {
        let store = try IndexStore(directory: folder)
        var version: Int64 = 0
        try store.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == 20)
        let first = try file(store, "a.jpg", inode: 1)
        let second = try file(store, "b.jpg", inode: 2)
        try store.addTags(["Game", "game", "White Space"], toFile: first)
        try store.addTags(["game"], toFile: second)

        let firstNames = try store.tags(ofFile: first).map(\.name).sorted()
        #expect(firstNames == ["Game", "White Space"])
        let gameCount = try store.tagCounts().first { $0.name == "Game" }?.count
        #expect(gameCount == 2)

        // A file's own metadata never overwrites a person's tag, and a person's tag takes over the same name.
        try store.replaceEmbeddedTags(["Game", "From File"], forFile: second)
        let secondTags = try store.tags(ofFile: second)
        #expect(Set(secondTags.map(\.name)) == ["Game", "From File"])
        #expect(secondTags.first { $0.name == "Game" }?.source == "user")
        #expect(secondTags.first { $0.name == "From File" }?.source == "embedded")

        // Cyrillic uses the same key path; it is not ASCII-only.
        let cyrillic = "\u{0422}\u{0435}\u{0441}\u{0442}"        // Тест
        let cyrillicLower = "\u{0442}\u{0435}\u{0441}\u{0442}"   // тест
        try store.addTags([cyrillic], toFile: first)
        try store.addTags([cyrillicLower], toFile: second)
        let cyrillicCount = try store.tagCounts().first { $0.name.lowercased() == cyrillicLower }?.count
        #expect(cyrillicCount == 2)

        // A reindex keeps the file rows, so it keeps the tags too.
        try store.resetAll()
        let firstAfter = Set(try store.tags(ofFile: first).map(\.name))
        let secondAfter = try store.tags(ofFile: second)
        #expect(firstAfter == ["Game", "White Space", cyrillic])
        #expect(secondAfter.count == 3)
    }

    @Test func renameMergesAndDeleteCascades() throws {
        let store = try IndexStore(directory: folder)
        let first = try file(store, "a.jpg", inode: 1)
        let second = try file(store, "b.jpg", inode: 2)
        try store.addTags(["Old"], toFile: first)
        try store.addTags(["Old"], toFile: second)
        try store.addTags(["New"], toFile: second)

        try store.renameTag("Old", to: "New")
        #expect(try store.tags(ofFile: first).map(\.name) == ["New"])
        #expect(try store.tags(ofFile: second).map(\.name) == ["New"])
        let counts = try store.tagCounts()
        #expect(counts.map(\.name) == ["New"])
        #expect(counts.map(\.count) == [2])
        #expect(counts.first?.sources == ["user": 2])

        try store.deleteTag("New")
        #expect(try store.tags(ofFile: first).isEmpty)
        #expect(try store.tagCounts().isEmpty)

        try store.addTags(["Keep"], toFile: first)
        try store.delete(first)
        #expect(try store.tagCounts().isEmpty)   // the link went with the file
    }

    @Test func tagOnlyAndTagFilteredPages() throws {
        let store = try IndexStore(directory: folder)
        let alphaA = try file(store, "alpha-a.jpg", inode: 1, mtime: 3)
        let alphaB = try file(store, "alpha-b.jpg", inode: 2, mtime: 2)
        let beta = try file(store, "beta.jpg", inode: 3, mtime: 1)
        try store.addTags(["alpha"], toFile: alphaA)
        try store.addTags(["alpha"], toFile: alphaB)
        try store.addTags(["beta"], toFile: beta)
        for (id, text) in [(alphaA, "shared word"), (alphaB, "shared word"), (beta, "shared word")] {
            try store.addSegment(file: id, kind: .chunk, modality: .text, text: text)
        }
        let searcher = try Searcher(store: store, loadVectors: false)

        let all = try searcher.tagged("alpha", limit: 10)
        #expect(all.total == 2)
        #expect(all.hits.map(\.path) == ["/tags/alpha-a.jpg", "/tags/alpha-b.jpg"])   // newest first
        #expect(all.hits.allSatisfy { $0.tag == "alpha" })
        #expect(all.sectionTotals["images"] == 2)

        let filtered = try searcher.page("word", queryVector: nil, limit: 10, tag: "alpha")
        #expect(filtered.total == 2)
        #expect(filtered.sectionTotals["all"] == 2)
        #expect(Set(filtered.hits.map(\.path)) == ["/tags/alpha-a.jpg", "/tags/alpha-b.jpg"])
        #expect(filtered.hits.allSatisfy { $0.tag == "alpha" })

        let none = try searcher.tagged("missing", limit: 10)
        #expect(none.total == 0)
    }

    @Test func tagFilterAppliesToTheWholeSectionCounts() throws {
        let store = try IndexStore(directory: folder)
        let image = try file(store, "tagged.jpg", .image, inode: 1)
        let document = try file(store, "tagged.txt", .doc, inode: 2)
        try store.addTags(["only"], toFile: image)
        try store.addTags(["only"], toFile: document)
        try store.addSegment(file: image, kind: .chunk, modality: .text, text: "onlyword")
        try store.addSegment(file: document, kind: .chunk, modality: .text, text: "onlyword")
        let searcher = try Searcher(store: store, loadVectors: false)
        let page = try searcher.page("onlyword", queryVector: nil, limit: 10, tag: "only")
        #expect(page.sectionTotals["all"] == 2)
        #expect(page.sectionTotals["images"] == 1)
        #expect(page.sectionTotals["documents"] == 1)
    }

    @Test func gridThumbnailsAreStoredAndDropWithTheFile() throws {
        let store = try IndexStore(directory: folder)
        let id = try file(store, "thumb.jpg")
        let bytes = Data([1, 2, 3, 4])
        try store.setThumbnail(file: id, width: 512, height: 400, recipe: IndexStore.thumbnailRecipe, bytes: bytes)
        #expect(try store.thumbnail(file: id)?.width == 512)
        #expect(try store.thumbnails(files: [id])[id]?.bytes == bytes)
        try store.setSegmentThumbnail(file: id, loc: 3, width: 512, height: 288,
                                      recipe: IndexStore.thumbnailRecipe, bytes: bytes)
        #expect(try store.segmentThumbnail(file: id, loc: 3)?.height == 288)

        // A changed picture's old thumbnail is stale until the next indexing pass writes a new one.
        try store.touch("/tags/thumb.jpg", size: 11, mtime: 2, inode: 1, device: 1, width: 10, height: 10)
        #expect(try store.thumbnail(file: id) == nil)
        #expect(try store.segmentThumbnail(file: id, loc: 3) == nil)

        try store.setThumbnail(file: id, width: 512, height: 400, recipe: IndexStore.thumbnailRecipe, bytes: bytes)
        try store.delete(id)
        #expect(try store.thumbnail(file: id) == nil)
    }
}
