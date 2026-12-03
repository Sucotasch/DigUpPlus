import Foundation
import Testing
@testable import DigUpKit

/// The sidecar writer: the tags round-trip through the same XMP reader, and the media file is never written.
@Suite final class XMPSidecarTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUp-XMP-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    @Test func tagsAndPathsRoundTripThroughTheReader() throws {
        let xml = XMPSidecar.xml(tags: ["People/Helena", "Beach & Sun"])
        let fields = XMPReader.parse(xml)
        #expect(fields?.subjects == ["People/Helena", "Beach & Sun"])
        #expect(fields?.hierarchical == ["People|Helena"])
    }

    @Test func writingASidecarLeavesTheMediaAlone() throws {
        let media = folder.appendingPathComponent("photo.jpg")
        try Data("not really a jpeg".utf8).write(to: media)
        let before = try FileManager.default.attributesOfItem(atPath: media.path)[.modificationDate] as? Date
        let sidecar = try XMPSidecar.write(tags: ["People/Helena"], for: media.path)
        let after = try FileManager.default.attributesOfItem(atPath: media.path)[.modificationDate] as? Date
        #expect(before == after)
        #expect(sidecar.lastPathComponent == "photo.jpg.xmp")
        #expect(try String(contentsOf: sidecar, encoding: .utf8).contains("People|Helena"))
    }

    @Test func aSidecarTagReachesTheIndexReader() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = repo.appendingPathComponent("Tests/LlamaRuntimeTests/Reference/photo.jpg")
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("photo.jpg"))
        let copy = folder.appendingPathComponent("photo.jpg")
        try XMPSidecar.write(tags: ["People/Helena"], for: copy.path)
        let exif = EXIF.read(copy)
        #expect(exif?.tags.contains("People/Helena") == true)
    }
}
