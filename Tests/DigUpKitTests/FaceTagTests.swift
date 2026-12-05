import Foundation
import Testing
@testable import DigUpKit

/// The bridge from a confirmed person to a `People/…` tag: naming, renaming and deleting a person keeps the index's
/// tags in step, and a manual tag on the same photo is never overwritten (docs/faces-plan.md, Decision 5).
@Suite final class FaceTagTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUp-FaceTag-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    func unit() -> [Float] {
        var value = [Float](repeating: 0, count: 128)
        value[0] = 1
        return value
    }

    @Test func onlyPicturesAFacePassWillReadAreCounted() throws {
        let index = try IndexStore(directory: folder)
        func add(_ name: String, _ kind: FileKind, done: Bool = true) throws -> Int64 {
            let id = try index.insert(Candidate(path: "/face/\(name)", kind: kind, size: 10, mtime: 1, inode: 1, device: 1))
            if done { try index.finish(id, state: "done") }
            return id
        }
        _ = try add("a.jpg", .image)
        _ = try add("pending.jpg", .image, done: false)
        let off = try add("faces-off.jpg", .image)
        try index.setFacesPicture(off, false)
        _ = try add("screen.png", .screenshot)
        #expect(try index.facePictureCount(under: ["/face"]) == 1)
    }

    @Test func anUnconfirmedMatchWaitsInTheSuggestedQueueAndCarriesNoTag() throws {
        let index = try IndexStore(directory: folder)
        var confirmed: [Int64] = []
        for number in 1...5 {
            confirmed.append(try index.insert(Candidate(path: "/face/s\(number).jpg", kind: .image, size: 10,
                                                        mtime: Double(number), inode: UInt64(number), device: 1)))
        }
        let scan = try FaceStore(directory: folder, role: .index)
        for number in 1...5 {
            try scan.recordScan(path: "/face/s\(number).jpg", size: 10, mtime: Int64(number), signature: "test",
                                detections: [Detection(box: FaceBox(x: 0, y: 0, w: 100, h: 100),
                                                       confidence: 0.9, sharpness: 10, embedding: unit())])
        }
        let faces = try FaceStore(directory: folder, role: .search)
        // A core needs support (coreSupport = 3): four matching confirmations, then the fifth face is a suggestion.
        let enrolled = try (1...4).flatMap { try faces.faceRecords(path: "/face/s\($0).jpg").map(\.id) }
        let person = try faces.enrol(faces: enrolled, as: "Helena")
        _ = try scan.matchFaces()
        let queue = try faces.suggestions()
        #expect(queue.count == 1)
        #expect(queue.first?.person.id == person)
        #expect(queue.first?.photos.map(\.path) == ["/face/s5.jpg"])
        // A suggestion is the model's, not the person's: the tag covers the four confirmed photos only.
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Helena")) == Set(confirmed.prefix(4)))
    }

    @Test func aLabelWhoseFaceIsGoneWaitsInTheReviewListAndCanBeCleared() throws {
        let scan = try FaceStore(directory: folder, role: .index)
        let faces = try FaceStore(directory: folder, role: .search)
        try scan.recordScan(path: "/face/moved.jpg", size: 10, mtime: 1, signature: "one",
                            detections: [Detection(box: FaceBox(x: 0, y: 0, w: 100, h: 100),
                                                   confidence: 0.9, sharpness: 10, embedding: unit())])
        let person = try faces.enrol(faces: try faces.allFaces().map(\.id), as: "Helena")
        // A new face model reads the photo again: the old face row goes, the label finds no match, and it waits.
        var other = [Float](repeating: 0, count: 128)
        other[64] = 1
        try scan.recordScan(path: "/face/moved.jpg", size: 10, mtime: 1, signature: "two",
                            detections: [Detection(box: FaceBox(x: 10, y: 10, w: 90, h: 90),
                                                   confidence: 0.9, sharpness: 10, embedding: other)])
        let review = try faces.reviewList()
        #expect(review.count == 1)
        #expect(review.first?.personID == person)
        try faces.forget(labels: review.map(\.id))
        #expect(try faces.reviewList().isEmpty)
    }

    @Test func aPersonsAliasesAreTagSynonyms() throws {
        let index = try IndexStore(directory: folder)
        let photo = try index.insert(Candidate(path: "/face/alias.jpg", kind: .image, size: 10, mtime: 1, inode: 3, device: 1))
        let scan = try FaceStore(directory: folder, role: .index)
        try scan.recordScan(path: "/face/alias.jpg", size: 10, mtime: 1, signature: "test",
                            detections: [Detection(box: FaceBox(x: 0, y: 0, w: 100, h: 100),
                                                   confidence: 0.9, sharpness: 10, embedding: unit())])
        let faces = try FaceStore(directory: folder, role: .search)
        let person = try faces.enrol(faces: try faces.allFaces().map(\.id), as: "Mary Ann")
        try faces.setAliases(person: person, ["Mary", "M. Ann"])
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Mary")) == [photo])
        #expect(Set(try index.taggedIDs("M. Ann")) == [photo])
        // An alias that is a real tag of its own is not redirected: the exact key wins.
        try index.addTags(["Mary"], toFile: photo)
        #expect(try index.tags(ofFile: photo).map(\.name).contains("Mary"))
        // Removing the alias removes the synonym; the person's tag and its rename history stay.
        try faces.setAliases(person: person, ["Mary Ann"])
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(try index.taggedIDs("M. Ann").isEmpty)
        #expect(Set(try index.taggedIDs("Mary Ann")) == [photo])
    }

    @Test func aNamedPersonBecomesATagAndFollowsRenameAndDelete() throws {
        let index = try IndexStore(directory: folder)
        let first = try index.insert(Candidate(path: "/face/a.jpg", kind: .image, size: 10, mtime: 1, inode: 1, device: 1))
        let second = try index.insert(Candidate(path: "/face/b.jpg", kind: .image, size: 10, mtime: 2, inode: 2, device: 1))

        let scan = try FaceStore(directory: folder, role: .index)
        for (path, mtime) in [("/face/a.jpg", Int64(1)), ("/face/b.jpg", Int64(2))] {
            try scan.recordScan(path: path, size: 10, mtime: mtime, signature: "test",
                                detections: [Detection(box: FaceBox(x: 0, y: 0, w: 100, h: 100),
                                                       confidence: 0.9, sharpness: 10, embedding: unit())])
        }
        let faces = try FaceStore(directory: folder, role: .search)
        let faceIDs = try faces.allFaces().map(\.id)
        // Before a name, both are single faces the window offers one by one.
        #expect(Set(try faces.ungroupedFaces(limit: 10).map(\.id)) == Set(faceIDs))
        let person = try faces.enrol(faces: faceIDs, as: "Helena")
        #expect(try faces.ungroupedFaces(limit: 10).isEmpty)

        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Helena")) == Set([first, second]))
        #expect(try index.tags(ofFile: first).map(\.source) == ["face:\(person)"])
        let album = try faces.album(of: person, includeSuggested: false)
        #expect(album.allSatisfy { $0.source != .auto && $0.faceID != nil })

        try faces.rename(person: person, to: "Helena S")
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(try index.taggedIDs("Helena").isEmpty)
        #expect(Set(try index.taggedIDs("People/Helena S")) == Set([first, second]))

        // A tag-manager rename of a person's tag is kept as the person's own, not replaced by the auto name.
        try faces.setTagName(person: person, "Family/Helena")
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Family/Helena")) == Set([first, second]))
        #expect(try index.taggedIDs("People/Helena S").isEmpty)
        // Turning it off leaves the person and the faces; the tag goes.
        try faces.setTagName(person: person, "")
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(try index.tags(ofFile: first).isEmpty)
        // And the person page can turn the auto tag back on.
        try faces.setTagName(person: person, nil)
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Helena S")) == Set([first, second]))

        // Removing the tag from one photo is "not this person" for that photo only.
        try faces.reject(person: person, onPath: "/face/a.jpg")
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(Set(try index.taggedIDs("Helena S")) == Set([second]))

        try faces.dissolve(person: person)
        try FaceTags.sync(person: person, faces: faces, index: index)
        #expect(try index.tags(ofFile: first).isEmpty)
        #expect(try index.tagCounts().isEmpty)
    }
}
