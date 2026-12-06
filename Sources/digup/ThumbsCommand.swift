// `digup thumbs [--limit N] [--threads N]`: fills the stored 512 px grid copies of pictures already in the index.
// Pictures indexed from schema 19 on get one while they are read; this is for an index made before that, or for one
// whose pictures were never viewed. It reads the originals once — no embedding, no vectors, no file touched — and
// prints one JSON line per chunk so a caller can show progress.
//
// The app's per-cell render answers from these rows, so browsing an index this has filled never reads the originals.

import DigUpKit
import Foundation

func thumbs(_ args: Arguments) throws -> Int32 {
    let store = try IndexStore(directory: args.indexFolder)
    let limit = max(1, Int(args.values["--limit"] ?? "5000") ?? 5000)
    let threads = max(1, Int(args.values["--threads"] ?? "4") ?? 4)
    let started = Date()
    let files = try store.filesMissingThumbnail(limit: limit)
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("DigUp-thumbs-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.removeItem(at: scratch)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    var made = 0, unreadable = 0
    var start = 0
    // A chunk at a time: the rendered bytes for the whole index would be hundreds of megabytes in memory.
    while start < files.count {
        let chunk = Array(files[start..<min(files.count, start + 200)])
        start += chunk.count
        // The workers write through a box of their own, as `PhashBulk` does; the store stays on this thread.
        final class Box: @unchecked Sendable {
            var result: [Int64: IndexStore.Thumbnail] = [:]
            let lock = NSLock()
            func put(_ thumb: IndexStore.Thumbnail, for id: Int64) {
                lock.lock(); result[id] = thumb; lock.unlock()
            }
        }
        let box = Box()
        let folder = scratch
        let workers = max(1, min(chunk.count, threads))
        let size = max(1, chunk.count / workers)
        DispatchQueue.concurrentPerform(iterations: (chunk.count + size - 1) / size) { part in
            for index in (part * size)..<min(chunk.count, (part + 1) * size) {
                let file = chunk[index]
                guard let picture = try? PreviewImages.make(.image, of: file.path, at: nil,
                                                            pixels: IndexStore.thumbnailPixels, in: folder)
                else { continue }
                defer { try? FileManager.default.removeItem(atPath: picture.path) }
                guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: picture.path)) else { continue }
                box.put(IndexStore.Thumbnail(width: picture.width, height: picture.height,
                                             recipe: IndexStore.thumbnailRecipe, bytes: bytes), for: file.id)
            }
        }
        try store.db.transaction {
            for file in chunk {
                if let picture = box.result[file.id] {
                    try store.setThumbnail(file: file.id, width: picture.width, height: picture.height,
                                           recipe: picture.recipe, bytes: picture.bytes)
                }
            }
        }
        made += box.result.count
        unreadable += chunk.count - box.result.count
        emit(["event": "thumbs", "made": made, "unreadable": unreadable, "total": files.count,
              "ms": Int(Date().timeIntervalSince(started) * 1000)])
    }
    let left = try store.filesMissingThumbnail(limit: 1).count
    emit(["event": "thumbs-done", "made": made, "unreadable": unreadable, "left": left,
          "ms": Int(Date().timeIntervalSince(started) * 1000)])
    return 0
}
