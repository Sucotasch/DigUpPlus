// DOWNSTREAM-FORK (2026-11-17): person recognition (docs/person-recognition.md §7). Clustering for the unnamed pool:
// a face joins the nearest group only when its centroid is close enough AND clearly closer than any other group, else
// it starts a group. The first version (Chinese Whispers over a k-nearest-neighbour graph) chained lookalikes: on the
// real 6,418-face library one group held 1,762 faces of strangers, because a path of 0.45-similar pairs leads anywhere.
// A centroid is a mean, so one link cannot drag a stranger in. Pure: it reads vectors and returns groups.
import Foundation

public struct ClusterInput: Sendable {
    public var id: Int64
    public var path: String
    public var embedding: [Float]
    public init(id: Int64, path: String, embedding: [Float]) { (self.id, self.path, self.embedding) = (id, path, embedding) }
}

public enum FaceClustering {
    public struct Cancelled: Error {}

    /// The recipe recorded in `faces.sqlite`: a changed recipe drops the groups made by the old one and regroups.
    /// `/2` also changed the matching threshold and the two-look rule, so stored thresholds are reset once.
    public static let recipe = "centroid-margin/2"

    /// The groups as lists of indices into `faces`, each sorted, the groups ordered by their first index. Singletons
    /// are included (the caller decides what a group must hold). Two faces of one photo never share a group.
    /// `shouldStop` is polled once per face; it throws `Cancelled`, and nothing is written by the caller then.
    public static func cluster(_ faces: [ClusterInput], threshold: Double, margin: Double,
                               shouldStop: () -> Bool = { false }) throws -> [[Int]] {
        let n = faces.count
        guard n > 0 else { return [] }
        let dimension = faces.map { $0.embedding.count }.max() ?? 0
        guard dimension > 0 else { return faces.indices.map { [$0] } }

        // Each group's vector sum and the number of faces in it: the centroid is the normalized sum. A group that
        // already holds a photo's face is skipped, so one photo can never supply two members.
        var sums = [Float](repeating: 0, count: n * dimension)
        var counts = [Int](repeating: 0, count: n)
        var lengths = [Float](repeating: 0, count: n)   // |sum|, kept incrementally
        var photos = [Set<String>](repeating: [], count: n)
        var members = [[Int]]()
        var groupCount = 0

        try faces.withUnsafeBufferPointer { inputs in
            try sums.withUnsafeMutableBufferPointer { sums in
                for i in 0..<n {
                    if shouldStop() { throw Cancelled() }
                    let embedding = inputs[i].embedding
                    var vectorLength2: Float = 0
                    for value in embedding { vectorLength2 += value * value }
                    let vectorLength = Double(vectorLength2).squareRoot()
                    var best = -1
                    var bestScore = -2.0
                    var runnerUp = -2.0
                    for g in 0..<groupCount where !photos[g].contains(inputs[i].path) {
                        let base = g * dimension
                        var dot: Float = 0
                        for d in 0..<min(dimension, embedding.count) { dot += sums[base + d] * embedding[d] }
                        let score = Double(dot) / (Double(max(lengths[g], 1e-9)) * max(vectorLength, 1e-9))
                        if score > bestScore { runnerUp = bestScore; bestScore = score; best = g }
                        else if score > runnerUp { runnerUp = score }
                    }
                    if best >= 0, bestScore >= threshold, bestScore - runnerUp >= margin {
                        let base = best * dimension
                        for d in 0..<min(dimension, embedding.count) { sums[base + d] += embedding[d] }
                        // |sum + v|² = |sum|² + 2·sum·v + |v|².
                        let rawDot = bestScore * Double(lengths[best]) * vectorLength
                        let length = Float((Double(lengths[best]) * Double(lengths[best]) + 2 * rawDot
                                            + Double(vectorLength2)).squareRoot())
                        lengths[best] = length
                        counts[best] += 1
                        photos[best].insert(inputs[i].path)
                        members[best].append(i)
                    } else {
                        let base = groupCount * dimension
                        for d in 0..<min(dimension, embedding.count) { sums[base + d] = embedding[d] }
                        lengths[groupCount] = Float(vectorLength)
                        counts[groupCount] = 1
                        photos[groupCount] = [inputs[i].path]
                        members.append([i])
                        groupCount += 1
                    }
                }
            }
        }
        return members.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }
}
