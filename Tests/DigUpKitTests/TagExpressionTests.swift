import Foundation
import Testing
@testable import DigUpKit

/// The tag expression algebra (operators left to right) and the `tag:` text form with signs.
@Suite final class TagExpressionTests {
    @Test func evaluationIsStrictlyLeftToRight() {
        let sets: [String: Set<Int64>] = ["a": [1, 2, 3], "b": [3, 4], "c": [2, 4], "d": [2]]
        let universe: Set<Int64> = [1, 2, 3, 4, 5]
        let run = { (terms: [TagTerm]) in
            TagExpression.evaluate(terms, resolve: { sets[$0] ?? [] }, universe: universe)
        }
        #expect(run([]) == [])
        #expect(run([TagTerm(name: "a")]) == [1, 2, 3])
        #expect(run([TagTerm(name: "a"), TagTerm(name: "b", op: .or)]) == [1, 2, 3, 4])
        #expect(run([TagTerm(name: "a"), TagTerm(name: "b", op: .not)]) == [1, 2])
        #expect(run([TagTerm(name: "a", op: .not)]) == [4, 5])
        #expect(run([TagTerm(name: "a", op: .not), TagTerm(name: "b", op: .not)]) == [5])
        // A leading `or` has nothing to add to: it is the first term, the same as `and`.
        #expect(run([TagTerm(name: "a", op: .or), TagTerm(name: "b", op: .not)]) == [1, 2])
        // (((a ∪ b) ∩ c) \ d): left to right, no precedence.
        #expect(run([TagTerm(name: "a"), TagTerm(name: "b", op: .or), TagTerm(name: "c"),
                     TagTerm(name: "d", op: .not)]) == [4])
        // Duplicates are allowed on purpose.
        #expect(run([TagTerm(name: "a"), TagTerm(name: "a", op: .not)]) == [])
        #expect(run([TagTerm(name: "a"), TagTerm(name: "a", op: .or)]) == [1, 2, 3])
        // A missing tag resolves to nothing, not an error.
        #expect(run([TagTerm(name: "a"), TagTerm(name: "missing")]) == [])
        #expect(run([TagTerm(name: "missing", op: .not)]) == universe)
    }

    @Test func tagWordsCarryTheirSignIntoTheExpression() {
        let parsed = SearchText.tagTerms("wedding -tag:red +tag:car tag:People/Helena tag: tag:- tag:-red -red")
        #expect(parsed.terms == [
            TagTerm(name: "red", op: .not),
            TagTerm(name: "car", op: .or),
            TagTerm(name: "People/Helena", op: .and),
            TagTerm(name: "-red", op: .and),
        ])
        #expect(parsed.text == "wedding tag: tag:- -red")
        #expect(SearchText.tagTerms("+tag:").terms.isEmpty)
        #expect(SearchText.tagTerms("-tag:").terms.isEmpty)
        #expect(SearchText.tagTerms("tag:alpha").terms == [TagTerm(name: "alpha", op: .and)])
        #expect(SearchText.tagConstraint("tag:Helena wedding tag:People/Sam").tags == ["Helena", "People/Sam"])
        #expect(SearchText.tagConstraint("tag:Helena wedding tag:People/Sam").text == "wedding")
    }
}

/// Expressions through the store and searcher: ordering, counts, `hit.tag`, and the meaning query's pool.
@Suite final class TagTermSearchTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUp-TagTerms-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func file(_ store: IndexStore, _ name: String, _ kind: FileKind = .image,
                      inode: UInt64, mtime: Double) throws -> Int64 {
        try store.insert(Candidate(path: "/terms/\(name)", kind: kind, size: 10, mtime: mtime,
                                   inode: inode, device: 1))
    }

    @Test func expressionPagesResolveOrderCountAndTheTagLabel() throws {
        let store = try IndexStore(directory: folder)
        let alpha = try file(store, "alpha.jpg", inode: 1, mtime: 1)
        let alphaDoc = try file(store, "alpha.txt", .doc, inode: 4, mtime: 5)
        let beta = try file(store, "beta.jpg", inode: 2, mtime: 3)
        let both = try file(store, "both.jpg", inode: 3, mtime: 2)
        try store.addTags(["alpha"], toFile: alpha)
        try store.addTags(["alpha"], toFile: alphaDoc)
        try store.addTags(["beta"], toFile: beta)
        try store.addTags(["alpha", "beta"], toFile: both)
        for id in [alpha, alphaDoc, beta, both] {
            try store.addSegment(file: id, kind: .chunk, modality: .text, text: "shared word")
        }
        let searcher = try Searcher(store: store, loadVectors: false)

        let single = try searcher.tagged([TagTerm(name: "alpha")], limit: 10)
        #expect(single.hits.map(\.path) == ["/terms/alpha.txt", "/terms/both.jpg", "/terms/alpha.jpg"])
        #expect(single.hits.allSatisfy { $0.tag == "alpha" })
        #expect(single.kindTotals[.doc] == 1)
        #expect(single.kindTotals[.image] == 2)
        #expect(single.sectionTotals["all"] == 3)
        #expect(single.sectionTotals["images"] == 2)
        #expect(single.sectionTotals["documents"] == 1)

        let union = try searcher.tagged([TagTerm(name: "alpha"), TagTerm(name: "beta", op: .or)], limit: 10)
        #expect(union.hits.map(\.path) == ["/terms/alpha.txt", "/terms/beta.jpg", "/terms/both.jpg",
                                           "/terms/alpha.jpg"])
        #expect(union.hits.allSatisfy { $0.tag == nil })   // more than one term: no single tag to name
        let subtract = try searcher.tagged([TagTerm(name: "alpha"), TagTerm(name: "beta", op: .not)], limit: 10)
        #expect(subtract.hits.map(\.path) == ["/terms/alpha.txt", "/terms/alpha.jpg"])
        #expect(subtract.hits.allSatisfy { $0.tag == nil })
        let subtractSet = try searcher.tagSet([TagTerm(name: "alpha"), TagTerm(name: "beta", op: .not)])
        #expect(try searcher.paths(of: subtractSet) == ["/terms/alpha.txt", "/terms/alpha.jpg"])

        let except = try searcher.tagged([TagTerm(name: "beta", op: .not)], limit: 10)
        #expect(except.hits.map(\.path) == ["/terms/alpha.txt", "/terms/alpha.jpg"])
        #expect(except.sectionTotals["all"] == 2)
        #expect(except.sectionTotals["images"] == 1)

        // The section filter pages over the same set; the chips' totals stay the whole expression's.
        let images = try searcher.tagged([TagTerm(name: "alpha"), TagTerm(name: "beta", op: .or)],
                                         section: .images, limit: 1, offset: 0)
        #expect(images.hits.map(\.path) == ["/terms/beta.jpg"])
        #expect(images.total == 3)
        #expect(images.sectionTotals["all"] == 4)
        #expect(images.sectionTotals["documents"] == 1)
        let second = try searcher.tagged([TagTerm(name: "alpha"), TagTerm(name: "beta", op: .or)],
                                         section: .images, limit: 10, offset: 1)
        #expect(second.hits.map(\.path) == ["/terms/both.jpg", "/terms/alpha.jpg"])

        // A word query keeps Q and the expression: Q ∩ S, with the section totals over S ∩ Q.
        let page = try searcher.page("shared", queryVector: nil, limit: 10,
                                     tagTerms: [TagTerm(name: "alpha"), TagTerm(name: "beta", op: .not)])
        #expect(Set(page.hits.map(\.path)) == ["/terms/alpha.txt", "/terms/alpha.jpg"])
        #expect(page.total == 2)
        #expect(page.sectionTotals["all"] == 2)
        #expect(page.sectionTotals["images"] == 1)
        #expect(page.sectionTotals["documents"] == 1)
        let noMatch = try searcher.page("shared", queryVector: nil, limit: 10,
                                        tagTerms: [TagTerm(name: "alpha"), TagTerm(name: "alpha", op: .not)])
        #expect(noMatch.total == 0)
        #expect(noMatch.sectionTotals["all"] == 0)
    }

    @Test func anImportedOrRenamedTagFollowsTheExpressionName() throws {
        let store = try IndexStore(directory: folder)
        let photo = try file(store, "one.jpg", inode: 1, mtime: 1)
        try store.addTags(["Beach"], toFile: photo)
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.tagged([TagTerm(name: "Beach")]).total == 1)
        #expect(try searcher.tagged([TagTerm(name: "Sea")]).total == 0)
        try store.renameTag("Beach", to: "Sea")
        #expect(try searcher.tagged([TagTerm(name: "Sea")]).total == 1)
        // A proper prefix of the renamed tag still resolves through the alias.
        #expect(try searcher.tagged([TagTerm(name: "Beach")]).total == 1)
        try store.deleteTag("Sea")
        #expect(try searcher.tagged([TagTerm(name: "Sea")]).total == 0)
    }
}
