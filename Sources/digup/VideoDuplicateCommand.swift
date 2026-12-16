// `digup video-duplicates <folder>...`: finds likely copies of the same video in another quality by comparing
// sixteen sampled frame pHashes and requiring close durations. Exact byte copies are deliberately not its job; a
// trailer or short clip has a different duration and never groups with the full film.
import DigUpKit
import Foundation

/// `digup video-phash [--limit N]`: fills stored video fingerprints for indexed videos (the Duplicate videos window
/// computes them on demand too). Reads each video with sixteen seeks, no embedding and no file changes.
func videoPhash(_ args: Arguments) throws -> Int32 {
    let store = try IndexStore(directory: args.indexFolder)
    let limit = max(1, Int(args.values["--limit"] ?? "500") ?? 500)
    let started = Date()
    let files = try store.filesMissingVideoFingerprint(limit: limit)
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("DigUp-video-phash-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    var fingerprinted = 0, unreadable = 0
    for file in files {
        do {
            let fingerprint = try VideoFingerprint.make(of: URL(fileURLWithPath: file.path), scratch: scratch)
            try store.setVideoFingerprint(fingerprint, file: file.id)
            fingerprinted += 1
        } catch {
            unreadable += 1
        }
    }
    let left = try store.filesMissingVideoFingerprint(limit: 1).count
    emit(["event": "video-phash", "fingerprinted": fingerprinted, "unreadable": unreadable, "left": left,
          "ms": Int(Date().timeIntervalSince(started) * 1000)])
    return 0
}

func videoDuplicates(_ args: Arguments) throws -> Int32 {
    let maximumDifference = Double(args.values["--difference"] ?? "") ?? VideoFingerprint.defaultMaximumDifference
    guard (0...100).contains(maximumDifference) else {
        throw CLIError("--difference is a percentage from 0 to 100")
    }
    let durationTolerance = Double(args.values["--duration-tolerance"] ?? "")
        ?? VideoFingerprint.defaultDurationTolerance
    guard (0...1).contains(durationTolerance) else {
        throw CLIError("--duration-tolerance is a ratio from 0 to 1")
    }
    let started = Date()
    let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "3gp", "3g2", "mpg", "mpeg", "m2v", "ogv", "mxf",
        "ts", "mts", "m2ts",
    ]
    var files: [URL] = []
    var errors: [(path: String, error: String)] = []
    for input in args.positional {
        let url = Arguments.folderURL(input)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            errors.append((url.path, "not found"))
            continue
        }
        if !isDirectory.boolValue {
            if videoExtensions.contains(url.pathExtension.lowercased()) { files.append(url) }
            continue
        }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else {
            errors.append((url.path, "can't list folder"))
            continue
        }
        while let item = walker.nextObject() as? URL {
            let ext = item.pathExtension.lowercased()
            guard videoExtensions.contains(ext) else { continue }
            if ["ts", "mts", "m2ts"].contains(ext), !Rules.isMPEGTransportStream(item) { continue }
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            files.append(item)
        }
    }
    files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("DigUp-video-duplicates-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let json = args.flags.contains("--json")
    var fingerprints: [String: VideoFingerprint] = [:]
    for (index, file) in files.enumerated() {
        if !json {
            FileHandle.standardError.write(Data("[\(index + 1)/\(files.count)] \(file.lastPathComponent)\n".utf8))
        }
        do {
            fingerprints[file.path] = try VideoFingerprint.make(of: file, scratch: scratch)
        } catch {
            errors.append((file.path, "\(error)"))
        }
    }
    let groups = VideoDuplicates.groups(paths: files.map(\.path), fingerprints: fingerprints,
                                        maximumDifference: maximumDifference,
                                        durationTolerance: durationTolerance)
    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
    if json {
        emit([
            "event": "video-duplicates",
            "files": files.count,
            "fingerprinted": fingerprints.count,
            "errors": errors.map { ["path": $0.path, "error": $0.error] },
            "maximumDifference": maximumDifference,
            "durationTolerance": durationTolerance,
            "groups": groups.map {
                ["paths": $0.paths, "difference": $0.difference, "durationSpread": $0.durationSpread] as [String: Any]
            },
            "ms": elapsed,
        ])
        return 0
    }
    print("\(fingerprints.count) of \(files.count) videos fingerprinted"
          + (errors.isEmpty ? "" : ", \(errors.count) unreadable"))
    for error in errors { print("  unreadable: \(error.path) (\(error.error))") }
    if groups.isEmpty {
        print("No similar videos within \(String(format: "%.1f", maximumDifference))% frame difference"
              + " and \(String(format: "%.1f", durationTolerance * 100))% duration difference.")
    } else {
        for (index, group) in groups.enumerated() {
            print("Group \(index + 1): \(group.paths.count) files,"
                  + String(format: " up to %.1f%% frame difference, %.1f%% duration spread",
                           group.difference, group.durationSpread * 100))
            for path in group.paths {
                let duration = fingerprints[path].map { clock($0.duration) } ?? "?"
                print("  \(path)  (\(duration))")
            }
        }
    }
    return 0
}
