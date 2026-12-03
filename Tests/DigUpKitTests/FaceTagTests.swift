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
