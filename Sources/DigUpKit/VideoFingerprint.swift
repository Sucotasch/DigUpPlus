// A video's compact look-alike fingerprint for finding copies of the same film in another quality. Instead of
// hashing the whole file (exact copies are not the goal), it samples frames at fixed fractions of the running time
// and keeps a Phash256 of each. Two videos match only when their durations agree within a tolerance — a trailer or
// a short clip has matching frames but is not a copy of the full film.
import Foundation

public struct VideoMatch: Sendable, Equatable {
    /// Mean Phash256 difference over all samples, in percent of the 256 bits (0...100).
    public let difference: Double
    /// Relative duration difference, 0...1.
    public let durationDifference: Double
}

public struct VideoDuplicateGroup: Sendable, Equatable {
    public let paths: [String]
    /// Largest matching pair difference inside the group (percent of 256 bits).
    public let difference: Double
    /// Largest relative duration spread inside the group.
    public let durationSpread: Double
}

public struct VideoFingerprint: Sendable, Equatable {
    /// The recipe name a future index column would store; changing the sample points or hash invalidates old values.
    public static let recipe = "video-phash16-v1"
    public static let sampleCount = 16
    /// Midpoints of sixteen equal stretches, avoiding the very start/end (logos, black frames before the first shot).
    public static let sampleFractions: [Double] = (0..<sampleCount).map {
        (Double($0) + 0.5) / Double(sampleCount)
    }
    public static let defaultMaximumDifference = 22.0
    public static let defaultDurationTolerance = 0.05

    public let duration: Double
    public let hashes: [Phash256]

    public init(duration: Double, hashes: [Phash256]) {
        self.duration = duration
        self.hashes = hashes
    }

    /// The 520 bytes an index column keeps: duration (8-byte little-endian double) and sixteen 32-byte hashes.
    public var data: Data {
        guard hashes.count == Self.sampleCount else { return Data() }
        var bytes = Data(capacity: 8 + Self.sampleCount * 32)
        var bits = duration.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
        for hash in hashes { bytes.append(hash.data) }
        return bytes
    }

    public init?(data: Data) {
        guard data.count == 8 + Self.sampleCount * 32 else { return nil }
        let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
        let duration = Double(bitPattern: UInt64(littleEndian: bits))
        guard duration.isFinite, duration > 0 else { return nil }
        var hashes: [Phash256] = []
        hashes.reserveCapacity(Self.sampleCount)
        for index in 0..<Self.sampleCount {
            let start = 8 + index * 32
            guard let hash = Phash256(data: data.subdata(in: start..<(start + 32))) else { return nil }
            hashes.append(hash)
        }
        self.init(duration: duration, hashes: hashes)
    }

    /// Reads sixteen frames through the platform video extractor (seeking each time, not decoding the whole film)
    /// and returns their look-alike hashes. The frames are written to `scratch` and removed again.
    public static func make(of url: URL, scratch: URL) throws -> VideoFingerprint {
        guard let duration = MediaInfo.duration(of: url), duration.isFinite, duration > 0 else {
            throw ExtractError.unreadable("the video's duration couldn't be read")
        }
        let folder = scratch.appendingPathComponent("video-fingerprint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appendingPathComponent("frame.jpg")
        var hashes: [Phash256] = []
        hashes.reserveCapacity(sampleCount)
        for fraction in sampleFractions {
            let at = min(max(duration * fraction, 0), max(0, duration - 0.001))
            try runBlocking {
                try await VideoExtractor.frame(at: at, of: url, pixels: 160, to: out)
            }
            guard let hash = Phash256.ofFile(out.path) else {
                throw ExtractError.unreadable("frame at \(at) s couldn't be fingerprinted")
            }
            hashes.append(hash)
        }
        return VideoFingerprint(duration: duration, hashes: hashes)
    }

    /// Nil when the durations differ by more than `durationTolerance` (trailer/short clip vs full film), or when the
    /// mean frame-hash difference is over `maximumDifference`. Both thresholds are percentages/ratios in 0...100/0...1.
    public func match(with other: VideoFingerprint, maximumDifference: Double = defaultMaximumDifference,
                      durationTolerance: Double = defaultDurationTolerance) -> VideoMatch? {
        guard duration > 0, other.duration > 0,
              hashes.count == Self.sampleCount, other.hashes.count == Self.sampleCount else { return nil }
        let longest = max(duration, other.duration)
        let durationDifference = abs(duration - other.duration) / longest
        guard durationDifference <= max(0, durationTolerance) else { return nil }
        let totalBits = zip(hashes, other.hashes).reduce(0) { $0 + $1.0.hamming($1.1) }
        let difference = 100 * Double(totalBits) / Double(Self.sampleCount * Phash256.bits)
        guard difference <= max(0, maximumDifference) else { return nil }
        return VideoMatch(difference: difference, durationDifference: durationDifference)
    }
}

public enum VideoDuplicates {
    /// Connected groups of two or more fingerprints under the same duration and difference rules as
    /// `VideoFingerprint.match`. Paths keep their input order inside a group; groups are in first-seen order.
    public static func groups(paths: [String], fingerprints: [String: VideoFingerprint],
                              maximumDifference: Double = VideoFingerprint.defaultMaximumDifference,
                              durationTolerance: Double = VideoFingerprint.defaultDurationTolerance)
        -> [VideoDuplicateGroup] {
        let items = paths.compactMap { path in fingerprints[path].map { (path: path, fingerprint: $0) } }
        guard items.count > 1 else { return [] }
        var parent = Array(0..<items.count)
        func find(_ index: Int) -> Int {
            var index = index
            while parent[index] != index {
                parent[index] = parent[parent[index]]
                index = parent[index]
            }
            return index
        }
        for i in 0..<items.count {
            for j in (i + 1)..<items.count
            where items[i].fingerprint.match(with: items[j].fingerprint, maximumDifference: maximumDifference,
                                             durationTolerance: durationTolerance) != nil {
                let a = find(i), b = find(j)
                if a != b { parent[b] = a }
            }
        }
        var byRoot: [Int: [Int]] = [:]
        for index in items.indices { byRoot[find(index), default: []].append(index) }
        var result: [VideoDuplicateGroup] = []
        for root in byRoot.keys.sorted() {
            guard let members = byRoot[root], members.count > 1 else { continue }
            var worst = 0.0
            var spread = 0.0
            for a in 0..<members.count {
                for b in (a + 1)..<members.count {
                    let first = items[members[a]].fingerprint
                    let second = items[members[b]].fingerprint
                    spread = max(spread, abs(first.duration - second.duration) / max(first.duration, second.duration))
                    let total = zip(first.hashes, second.hashes).reduce(0) { $0 + $1.0.hamming($1.1) }
                    worst = max(worst, 100 * Double(total) / Double(VideoFingerprint.sampleCount * Phash256.bits))
                }
            }
            result.append(VideoDuplicateGroup(paths: members.map { items[$0].path },
                                               difference: worst, durationSpread: spread))
        }
        return result
    }
}
