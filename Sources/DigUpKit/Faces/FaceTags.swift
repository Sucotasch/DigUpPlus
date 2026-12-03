// DOWNSTREAM-FORK (2026-12-03): the bridge from a confirmed person to the index's tags. A named person becomes a
// `People/<name>` tag with source `face:<id>`, so `tag:Helena wedding` is an exact constraint and a manual `user` tag
// on the same photo is never overwritten (docs/faces-plan.md, Decision 5).
import Foundation

public enum FaceTags {
    /// The tag a person is known by. The short `tag:Helena` finds it by suffix when no exact key matches. Nil when
    /// the person's tag was turned off in the tag manager; the faces and the name stay.
    public static func name(of person: Person) -> String? {
        if let tag = person.tagName { return tag.isEmpty ? nil : tag }
        return "People/\(person.name)"
    }

    /// Mirrors one person into `index.sqlite`: the files in their album carry the tag with this person's source.
    /// A person the face store no longer has loses their rows (deleted, merged away, or undone).
    public static func sync(person id: Int64, faces: FaceStore, index: IndexStore) throws {
        guard let person = try faces.people().first(where: { $0.id == id }) else {
            try index.clearFaceTags(person: id)
            return
        }
        guard let tag = name(of: person) else {
            try index.clearFaceTags(person: id)
            return
        }
        // A person's other names are tag synonyms: `tag:Mary` finds `People/Mary Ann`. An exact tag of that name wins.
        try index.setFaceSynonyms(person: id, aliases: person.aliases, tag: tag)
        var files: [Int64] = []
        // Confirmed labels only: a suggestion is the model's, and a tag is the user's. A copy of the photo carries
        // the tag too, so the tag's files and the album's entry cover the same pictures.
        for entry in try faces.album(of: id, includeSuggested: false) {
            for path in [entry.path] + entry.copies {
                if let file = try index.file(at: path) { files.append(file.id) }
            }
        }
        try index.setFaceTags(person: id, tag: tag, files: files)
    }

    /// Every named person, once: the first faces question after an upgrade, or an undo that changed several.
    public static func syncAll(faces: FaceStore, index: IndexStore) throws {
        for person in try faces.people() { try sync(person: person.id, faces: faces, index: index) }
    }
}
