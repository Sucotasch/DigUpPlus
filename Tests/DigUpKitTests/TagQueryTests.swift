import Foundation
import Testing
@testable import DigUpKit

/// `tag:` words as hard constraints, the face-tag source, and the pool the engine standardises inside.
@Suite final class TagQueryTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUp-TagQuery-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ store: IndexStore, _ name: String, inode: UInt64 = 1) throws -> Int64 {
        try store.insert(Candidate(path: "/tagquery/\(name)", kind: .image, size: 10, mtime: 1,
                                   inode: inode, device: 1))
    }

    @Test func tagWordsBecomeConstraintsAndTheRestIsTheQuery() {
        let parsed = SearchText.tagConstraint("tag:Helena wedding tag:People/Sam")
        #expect(parsed.tags == ["Helena", "People/Sam"])
        #expect(parsed.text == "wedding")
        #expect(SearchText.tagConstraint("tag:Helena").text.isEmpty)
        #expect(SearchText.tagConstraint("tag:").text == "tag:")
    }

    @Test func aFaceTagFollowsItsPersonAndLeavesAManualOne() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "helena.jpg")
        try store.setFaceTags(person: 7, tag: "People/Helena", files: [photo])
        #expect(try store.taggedIDs("Helena") == [photo])          // the short form finds People/Helena
        #expect(try store.tags(ofFile: photo).map(\.source) == ["face:7"])

        // A manual tag on the same photo takes the row over; the person going must not remove it.
        try store.addTags(["People/Helena"], toFile: photo, source: "user")
        try store.clearFaceTags(person: 7)
        #expect(try store.tags(ofFile: photo).map(\.source) == ["user"])
        #expect(try store.taggedIDs("Helena") == [photo])

        // Replacing the person's photos drops the ones that left.
        let other = try file(store, "other.jpg", inode: 2)
        try store.setFaceTags(person: 8, tag: "People/Sam", files: [other])
        try store.setFaceTags(person: 8, tag: "People/Sam", files: [photo])
        #expect(Set(try store.taggedIDs("Sam")) == Set([photo]))
    }

    @Test func oneHierarchySpellingIsUsedEverywhere() throws {
        #expect(IndexStore.tagName("People|Jane")?.name == "People/Jane")
        #expect(IndexStore.tagName("People|Jane")?.key == "people/jane")
        #expect(SearchText.tagConstraint("tag:People|Jane").tags == ["People|Jane"])
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "jane.jpg")
        try store.replaceEmbeddedTags(["People|Jane"], forFile: photo)
        #expect(try store.tags(ofFile: photo).map(\.name) == ["People/Jane"])
        #expect(try store.taggedIDs("People|Jane") == [photo])
        #expect(try store.taggedIDs("Jane") == [photo])
    }

    @Test func aStoredLightroomPathMergesWithTheSlashTag() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "jane.jpg")
        try store.addTags(["People/Jane"], toFile: photo)
        try store.db.run("INSERT INTO tags(name, key) VALUES('People|Jane', 'people|jane')")
        var legacy: Int64 = 0
        try store.db.query("SELECT id FROM tags WHERE key = 'people|jane'") { legacy = $0.int(0) }
        try store.db.run("INSERT INTO file_tags(file, tag, source) VALUES(?, ?, 'embedded')",
                         [.int(photo), .int(legacy)])
        try store.db.execute("PRAGMA user_version = 13")
        let reopened = try IndexStore(directory: folder)
        #expect(try reopened.tags(ofFile: photo).map(\.name) == ["People/Jane"])
        #expect(try reopened.taggedIDs("Jane") == [photo])
    }

    @Test func aMigrationKeepsAnAliasWhoseTargetNeededNormalising() throws {
        let store = try IndexStore(directory: folder)
        try store.db.run("INSERT INTO tag_aliases(old_key, new_key) VALUES(?, ?)",
                         [.text("mary"), .text("People|Jane")])
        try store.db.execute("PRAGMA user_version = 13")
        let reopened = try IndexStore(directory: folder)
        var target: String?
        try reopened.db.query("SELECT new_key FROM tag_aliases WHERE old_key = 'mary'") { target = $0.text(0) }
        #expect(target == "people/jane")
    }

    @Test func tagSynonymsResolveAShortNameAndSurviveTheSnapshots() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "synonym.jpg")
        try store.addTags(["People/Mary Ann"], toFile: photo)
        try store.setFaceSynonyms(person: 7, aliases: ["Mary"], tag: "People/Mary Ann")
        #expect(Set(try store.taggedIDs("Mary")) == [photo])
        let before = try store.snapshotTags(names: ["People/Mary Ann"])
        try store.setFaceSynonyms(person: 7, aliases: [], tag: "People/Mary Ann")
        #expect(try store.taggedIDs("Mary").isEmpty)
        let after = try store.snapshotTags(names: ["People/Mary Ann"])
        try store.logTagEdit(operation: "test", detail: "", before: before, after: after, persons: "{}")
        let undone = try store.undoTagEdit()
        #expect(undone != nil)
        try store.restoreTags(undone!.tags)
        #expect(Set(try store.taggedIDs("Mary")) == [photo])
        // A person's rows go with the person; a hand rename's alias is left alone.
        try store.db.run("INSERT INTO tag_aliases(old_key, new_key, source) VALUES('old', 'sea', '')", [])
        try store.clearFaceTags(person: 7)
        #expect(try store.taggedIDs("Mary").isEmpty)
        var aliases: [String] = []
        try store.db.query("SELECT old_key FROM tag_aliases ORDER BY old_key") { aliases.append($0.text(0) ?? "") }
        #expect(aliases == ["old"])
    }

    @Test func aPersonAliasDoesNotRewriteAHandRename() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "hand-rename.jpg")
        try store.addTags(["People/Mary Ann"], toFile: photo)
        try store.db.run("INSERT INTO tag_aliases(old_key, new_key, source) VALUES('mary', 'sea', '')", [])
        try store.setFaceSynonyms(person: 7, aliases: ["Mary"], tag: "People/Mary Ann")
        var target: String?
        try store.db.query("SELECT new_key FROM tag_aliases WHERE old_key = 'mary'") { target = $0.text(0) }
        #expect(target == "sea")
    }

    @Test func promptSuggestionsStayDismissedUntilTheTagIsAdded() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "prompt.jpg")
        try store.mutePromptTerm(file: photo, term: "Beach")
        #expect(try store.promptMutedTerms(file: photo) == ["beach"])
        try store.addTags(["Beach"], toFile: photo)
        #expect(try store.promptMutedTerms(file: photo).isEmpty)
    }

    @Test func theManagerSnapshotRestoresATagRename() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "snapshot.jpg")
        try store.addTags(["Beach"], toFile: photo)
        try store.mutePromptTerm(file: photo, term: "Sunset")
        let before = try store.snapshotTags(names: ["Beach", "Sea"])
        try store.renameTag("Beach", to: "Sea")
        let after = try store.snapshotTags(names: ["Beach", "Sea"])
        #expect(try store.tags(ofFile: photo).map(\.name) == ["Sea"])
        try store.logTagEdit(operation: "rename", detail: "Beach to Sea", before: before, after: after, persons: "{}")
        let undone = try store.undoTagEdit()
        #expect(undone != nil)
        try store.restoreTags(undone!.tags)
        #expect(try store.tags(ofFile: photo).map(\.name) == ["Beach"])
        #expect(try store.promptMutedTerms(file: photo) == ["sunset"])
    }

    @Test func aTagAddedAfterTheSnapshotSurvivesTheUndo() throws {
        let store = try IndexStore(directory: folder)
        let first = try file(store, "first.jpg")
        let second = try file(store, "second.jpg")
        try store.addTags(["Beach"], toFile: first)
        let before = try store.snapshotTags(names: ["Beach", "Sea"])
        try store.renameTag("Beach", to: "Sea")
        try store.addTags(["Holiday"], toFile: second)
        let after = try store.snapshotTags(names: ["Beach", "Sea"])
        try store.logTagEdit(operation: "rename", detail: "Beach to Sea", before: before, after: after, persons: "{}")
        let undone = try store.undoTagEdit()
        #expect(undone != nil)
        try store.restoreTags(undone!.tags)
        #expect(try store.tags(ofFile: first).map(\.name) == ["Beach"])
        #expect(try store.tags(ofFile: second).map(\.name) == ["Holiday"])
    }

    @Test func aTagChangedAfterTheEditIsAConflictNotAnUndo() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "conflict.jpg")
        let other = try file(store, "other.jpg")
        try store.addTags(["Beach"], toFile: photo)
        let before = try store.snapshotTags(names: ["Beach", "Sea"])
        try store.renameTag("Beach", to: "Sea")
        let after = try store.snapshotTags(names: ["Beach", "Sea"])
        try store.addTags(["Sea"], toFile: other)
        try store.logTagEdit(operation: "rename", detail: "Beach to Sea", before: before, after: after, persons: "{}")
        let undone = try store.undoTagEdit()
        #expect(undone != nil)
        #expect(throws: (any Error).self) { try store.restoreTags(undone!.tags) }
        #expect(try store.tags(ofFile: photo).map(\.name) == ["Sea"])
    }

    @Test func theLastManagerEditIsLoggedAndDropped() throws {
        let store = try IndexStore(directory: folder)
        let snapshot = try store.snapshotTags(names: ["Beach"])
        try store.logTagEdit(operation: "rename", detail: "Beach to Sea", before: snapshot, after: snapshot,
                            persons: "{}")
        let undone = try store.undoTagEdit()
        #expect(undone?.detail == "Beach to Sea")
        #expect(try store.undoTagEdit() != nil)
        try store.dropTagEdit(id: undone!.id)
        #expect(try store.undoTagEdit() == nil)
    }

    @Test func aRemovedImportedTagStaysRemovedAndAddingItBackLiftsTheMute() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "beach.jpg")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        #expect(try store.tags(ofFile: photo).map(\.source) == ["embedded"])
        try store.removeTags(["Beach"], fromFile: photo, source: "embedded")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        #expect(try store.tags(ofFile: photo).isEmpty)
        try store.addTags(["Beach"], toFile: photo)
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        #expect(try store.tags(ofFile: photo).map(\.source) == ["user"])
    }

    @Test func anImportedTagRenameFollowsTheNextScanAndTheOldSearch() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "beach.jpg")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        try store.renameTag("Beach", to: "Sea")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        #expect(try store.tags(ofFile: photo).map(\.name) == ["Sea"])
        #expect(try store.taggedIDs("Beach") == [photo])   // the alias answers the old name
        #expect(try store.taggedIDs("Sea") == [photo])
    }

    @Test func deletingAnImportedTagHidesItFromTheNextScan() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "beach.jpg")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        try store.deleteTag("Beach")
        try store.replaceEmbeddedTags(["Beach"], forFile: photo)
        #expect(try store.tags(ofFile: photo).isEmpty)
        #expect(try store.tagCounts().isEmpty)
    }

    @Test func deletingFaceDataRemovesEveryFaceTagButLeavesAManualOne() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "helena.jpg")
        try store.setFaceTags(person: 7, tag: "People/Helena", files: [photo])
        try store.addTags(["Holiday"], toFile: photo)
        #expect(try store.clearFaceTags() == 1)
        #expect(try store.tags(ofFile: photo).map(\.name) == ["Holiday"])
        #expect(try store.taggedIDs("Helena").isEmpty)
    }

    @Test func aTagPoolStandardisesInsideItself() {
        let scores: [Float] = [0.9, 0.8, 0.1, 0.0]
        let modality: [Modality] = [.text, .text, .text, .text]
        let all = Searcher.meaning(scores, modality)
        let pool = Searcher.meaning(scores, modality, include: [true, true, false, false])
        // Globally 0.8 is above the mean; among the two tagged files it is below theirs. That is the pool.
        #expect(all[1] > 0)
        #expect(pool[1] < 0)
    }
}
