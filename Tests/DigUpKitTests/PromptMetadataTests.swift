import Foundation
import Testing
@testable import DigUpKit

/// The fixtures under `.build/` (local, not committed): Image Sorter was the oracle for the prompt set, and the tag set
/// was checked against the files themselves. Missing folders skip the suite, so a clean checkout still builds.
@Suite final class PromptMetadataTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func manifest(_ path: String) throws -> [[String: Any]]? {
        let url = Self.root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["files"] as? [[String: Any]]
    }

    @Test func promptFixturesMatchImageSorter() throws {
        guard let files = try manifest(".build/prompt-fixtures/manifest.json") else { return }
        #expect(files.count >= 12)
        for item in files {
            let name = item["file"] as? String ?? ""
            let exif = EXIF.read(Self.root.appendingPathComponent(".build/prompt-fixtures/images/\(name)"))
            let expected = item["positive"] as? String ?? ""
            if expected.isEmpty {
                #expect(exif?.generation == nil, "\(name): a control must not produce a prompt")
                continue
            }
            let generation = exif?.generation
            #expect(generation != nil, "\(name): no prompt")
            #expect(generation?.positive == expected, "\(name): positive prompt differs")
            #expect((generation?.negative ?? "") == (item["negative"] as? String ?? ""),
                    "\(name): negative prompt differs")
        }
    }

    @Test func tagFixturesMatchTheirManifest() throws {
        guard let files = try manifest(".build/tag-fixtures/manifest.json") else { return }
        #expect(files.count >= 20)
        for item in files {
            let name = item["file"] as? String ?? ""
            let kind = item["kind"] as? String ?? "real"
            let folder = kind == "real" ? "real" : "synthetic"
            let url = Self.root.appendingPathComponent(".build/tag-fixtures/\(folder)/\(name)")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let expected = Set((item["tags"] as? [String] ?? []).map { $0.lowercased() })
            let got = Set((EXIF.read(url)?.tags ?? []).map { $0.lowercased() })
            #expect(got == expected, "\(name): tags \(got) != \(expected)")
        }
    }
}


