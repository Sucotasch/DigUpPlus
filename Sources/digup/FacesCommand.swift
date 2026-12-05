// DOWNSTREAM-FORK (2026-11-18): `digup faces` and the face questions of `search-service` (docs/person-recognition.md §10, §17).
import DigUpKit
import Foundation

private func cropJSON(_ crop: FaceCrop) -> [String: Any] {
    var row: [String: Any] = ["id": crop.id, "path": crop.path, "x": crop.box.x, "y": crop.box.y,
                              "w": crop.box.w, "h": crop.box.h]
    if crop.size > 0 {
        row["size"] = crop.size
        row["modified"] = Double(crop.mtime)
    }
    return row
}

/// One photo of an album or a suggestion: the path and what the face scan saw of it, so a move or delete from People
/// can refuse a file replaced since that scan.
private func photoJSON(_ entry: AlbumEntry) -> [String: Any] {
    var row: [String: Any] = ["path": entry.path, "taken": entry.taken, "copies": entry.copies.count,
                              "source": entry.source.rawValue, "face": entry.faceID.map { $0 as Any } ?? NSNull()]
    if entry.size > 0 {
        row["size"] = entry.size
        row["modified"] = Double(entry.mtime)
    }
    return row
}

/// The face questions a shell asks (`faces_*` ops), answered from the faces file as the *search* service, which owns people and corrections.
/// Groups are made by the index service (or `digup faces group`); this only reads them and writes names.
func faceOp(_ op: String, _ request: [String: Any], store: FaceStore) throws -> [String: Any] {
    func int(_ key: String) throws -> Int64 {
        guard let value = (request[key] as? NSNumber)?.int64Value else { throw CLIError("\(op) needs \(key)") }
        return value
    }
    func name() throws -> String {
        let text = (request["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 200 else { throw CLIError("a name needs 1 to 200 characters") }
        return text
    }
    switch op {
    case "faces_status":
        let c = try store.counts()
        return ["faces": c.faces, "photos": c.photosWithFaces, "scanned": c.scanned, "failed": c.failed, "groups": c.groups,
                "people": c.people, "named_faces": c.namedFaces, "unnamed_faces": c.ungroupedFaces,
                "suggested": c.suggested]
    case "faces_groups":
        let sample = min(max(request["sample"] as? Int ?? 6, 1), 12)
        let limit = request["limit"] as? Int ?? 100
        let offset = max(0, request["offset"] as? Int ?? 0)
        let groups = try store.unnamedGroups(sample: sample)
        return ["total": groups.count, "groups": groups.dropFirst(offset).prefix(limit).map {
            ["id": $0.group.id, "faces": $0.group.faceIDs.count, "photos": $0.group.photos,
             "samples": $0.samples.map(cropJSON)] as [String: Any]
        }]
    case "faces_group":
        let id = try int("group")
        guard let group = try store.groups().first(where: { $0.id == id }) else { throw CLIError("there is no group \(id)") }
        let limit = request["limit"] as? Int ?? 80
        let offset = max(0, request["offset"] as? Int ?? 0)
        // The faces still waiting for a name, as the card counts them: a face already confirmed is not offered again.
        let named = try store.confirmedFaceIDs()
        let waiting = group.faceIDs.filter { !named.contains($0) }
        var photos = 0
        if !waiting.isEmpty {
            let marks = Array(repeating: "?", count: waiting.count).joined(separator: ",")
            try store.db.query("SELECT COUNT(DISTINCT COALESCE(content_key, path)) FROM face WHERE id IN (\(marks))",
                               waiting.map { .int($0) }) { photos = Int($0.int(0)) }
        }
        return ["faces": try store.crops(ids: Array(waiting.dropFirst(offset).prefix(limit))).map(cropJSON),
                "total": waiting.count, "photos": photos]
    case "faces_people":
        return ["people": try store.summaries().map { person in
            var row: [String: Any] = ["id": person.id, "name": person.name, "aliases": person.aliases,
                                      "photos": person.photos, "suggested": person.suggested,
                                      "tag": person.tag ?? NSNull()]
            if let face = try store.sampleFaces(ofPerson: person.id, limit: 1).first { row["sample"] = cropJSON(face) }
            return row
        }]
    case "faces_group_exclude":
        // "Not in this group" for a face or a selection: they leave this guess and stay available (Singles, another group).
        let group = try int("group")
        let list: [Int64]
        if let sent = request["faces"] as? [NSNumber] { list = sent.map(\.int64Value) }
        else { list = [try int("face")] }
        try store.exclude(faces: list, from: group)
        return ["ok": true]
    case "faces_bans":
        let wanted: [Int64]
        if let sent = request["faces"] as? [NSNumber] { wanted = sent.map(\.int64Value) }
        else { wanted = [try int("face")] }
        return ["bans": try store.bans(faces: wanted).map { ban -> [String: Any] in
            var row: [String: Any] = ["face": ban.face, "group": ban.group, "faces": ban.faces]
            if let sample = ban.sample { row["sample"] = cropJSON(sample) }
            return row
        }]
    case "faces_clear_bans":
        try store.clearBans(faces: (request["faces"] as? [NSNumber] ?? []).map(\.int64Value))
        return ["ok": true]
    case "faces_clear_ban":
        try store.clearBan(face: try int("face"), group: try int("group"))
        return ["ok": true]
    case "faces_assign":
        try store.assign(faces: (request["faces"] as? [NSNumber] ?? []).map(\.int64Value), to: try int("person"))
        return ["ok": true]
    case "faces_ungrouped":
        let limit = request["limit"] as? Int ?? 40
        let offset = max(0, request["offset"] as? Int ?? 0)
        // "usable" is the grouper's pool; "low" is what it cannot cluster, shown apart so it can still be named.
        let quality = request["quality"] as? String
        let usable: Bool? = quality == "usable" ? true : quality == "low" ? false : nil
        return ["faces": try store.ungroupedFaces(limit: limit, offset: offset, usable: usable).map(cropJSON),
                "total": try store.ungroupedCount(usable: usable)]
    case "faces_suggestions":
        let limit = max(1, request["limit"] as? Int ?? 120)
        let groups = try store.suggestions(limit: limit)
        return ["total": groups.reduce(0) { $0 + $1.photos.count }, "people": groups.map { group in
            ["id": group.person.id, "name": group.person.name, "photos": group.photos.map(photoJSON)] as [String: Any]
        }]
    case "faces_person":
        let id = try int("person")
        let limit = request["limit"] as? Int ?? 60
        return ["faces": try store.sampleFaces(ofPerson: id, limit: limit).map(cropJSON)]
    case "faces_album":
        let id = try int("person")
        let entries = try store.album(of: id)
        let offset = max(0, request["offset"] as? Int ?? 0)
        return ["photos": entries.dropFirst(offset).prefix(request["limit"] as? Int ?? 200).map(photoJSON),
                "total": entries.count]
    case "faces_name":
        // A group becomes a new person, or (with `person`) joins one that exists; a chosen face can be named alone.
        if let chosen = request["faces"] as? [NSNumber] {
            return ["person": try store.enrol(faces: chosen.map(\.int64Value), as: try name())]
        }
        let group = try int("group")
        if let person = (request["person"] as? NSNumber)?.int64Value {
            try store.add(group: group, to: person)
            return ["person": person]
        }
        return ["person": try store.name(group: group, as: try name())]
    case "faces_confirm":
        try store.confirm(face: try int("face"), person: try int("person"))
        return ["ok": true]
    case "faces_tag":
        // nil follows the person's name, "" turns the tag off, a value is the person's own tag name.
        let name = (request["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        try store.setTagName(person: try int("person"), name)
        return ["ok": true]
    case "faces_split":
        let person = try int("person")
        let faces = (request["faces"] as? [NSNumber] ?? []).map(\.int64Value)
        return ["person": try store.split(person: person, faces: faces, as: try name())]
    case "faces_dissolve":
        try store.dissolve(person: try int("person"))
        return ["ok": true]
    case "faces_restore":
        try store.restore(faces: (request["faces"] as? [NSNumber] ?? []).map(\.int64Value))
        return ["ok": true]
    case "faces_rename":
        try store.rename(person: try int("person"), to: try name())
        return ["ok": true]
    case "faces_aliases":
        // Other names for the person, comma-separated in the window: they are also tag synonyms.
        let person = try int("person")
        let aliases = (request["aliases"] as? [String] ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        try store.setAliases(person: person, aliases)
        return ["ok": true, "person": person]
    case "faces_review":
        // Labels whose face could not be found again after a change: the photo still carries the name.
        let labels = try store.reviewList()
        var names: [Int64: String] = [:]
        for person in try store.people() { names[person.id] = person.name }
        return ["total": labels.count, "labels": labels.prefix(max(0, request["limit"] as? Int ?? 200)).map { label in
            ["id": label.id, "path": label.path, "x": label.box.x, "y": label.box.y, "w": label.box.w,
             "h": label.box.h, "person": label.personID.flatMap { names[$0] } ?? "",
             "source": label.source.rawValue] as [String: Any]
        }]
    case "faces_review_forget":
        try store.forget(labels: (request["labels"] as? [NSNumber] ?? []).map(\.int64Value))
        return ["ok": true]
    case "faces_merge":
        try store.merge(person: try int("from"), into: try int("into"))
        return ["ok": true]
    case "faces_ignore_group":
        try store.ignore(group: try int("group"))
        return ["ok": true]
    case "faces_ignore":
        try store.ignore(faces: (request["faces"] as? [NSNumber] ?? []).map(\.int64Value))
        return ["ok": true]
    case "faces_not_person":
        try store.reject(face: try int("face"), notPerson: try int("person"))
        return ["ok": true]
    case "faces_undo":
        return ["undone": (try store.undo()) ?? NSNull()]
    default:
        throw CLIError("unknown op \(op)")
    }
}

/// `digup faces <what>`: for the developer; the shell's People window uses the same operations through `search-service`.
///   status | group | groups [-n N] | people | name <group> <name…> | undo
func facesCommand(_ args: Arguments) throws -> Int32 {
    let what = args.positional.first ?? "status"
    let rest = Array(args.positional.dropFirst())
    func show(_ value: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    }
    if what == "forget-tags" {
        let index = try IndexStore(directory: args.indexFolder, file: IndexStore.mainFile)
        let removed = try index.clearFaceTags()
        show(["ok": true, "tags": removed])
        return 0
    }
    if what == "group" {
        // The index service's job done by hand: match faces to people, then cluster the rest into groups.
        let store = try FaceStore(directory: args.indexFolder, role: .index)
        let started = Date()
        let groups = try store.recluster()
        print("\(groups.count) groups from \(try store.faceCount()) faces in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        for group in groups.sorted(by: { $0.faceIDs.count > $1.faceIDs.count }).prefix(15) {
            print("  group \(group.id): \(group.faceIDs.count) faces in \(group.photos) photos")
        }
        return 0
    }
    let store = try FaceStore(directory: args.indexFolder, role: .search)
    switch what {
    case "status": show(try faceOp("faces_status", [:], store: store))
    case "groups": show(try faceOp("faces_groups", ["limit": args.values["-n"].flatMap(Int.init) ?? 20], store: store))
    case "ungrouped": show(try faceOp("faces_ungrouped", ["limit": args.values["-n"].flatMap(Int.init) ?? 40], store: store))
    case "people": show(try faceOp("faces_people", [:], store: store))
    case "name":
        guard rest.count >= 2, let group = Int64(rest[0]) else { throw CLIError("usage: digup faces name <group> <name…>") }
        let reply = try faceOp("faces_name", ["group": group, "name": rest.dropFirst().joined(separator: " ")], store: store)
        if let person = (reply["person"] as? NSNumber)?.int64Value {
            let index = try IndexStore(directory: args.indexFolder, file: IndexStore.mainFile)
            try FaceTags.sync(person: person, faces: store, index: index)
        }
        show(reply)
    case "undo":
        let reply = try faceOp("faces_undo", [:], store: store)
        let index = try IndexStore(directory: args.indexFolder, file: IndexStore.mainFile)
        try FaceTags.syncAll(faces: store, index: index)
        show(reply)
    default: throw CLIError("digup faces status|group|groups|people|name <group> <name>|undo")
    }
    return 0
}
