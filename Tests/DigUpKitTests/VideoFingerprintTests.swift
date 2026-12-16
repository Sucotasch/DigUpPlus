import Foundation
import Testing
@testable import DigUpKit

@Suite final class VideoFingerprintTests {
    let zeros = [Phash256](repeating: Phash256(w0: 0), count: VideoFingerprint.sampleCount)
    let ones = [Phash256](repeating: Phash256(w0: UInt64.max), count: VideoFingerprint.sampleCount)

    @Test func fingerprintsKeepSixteenHashesAndNameTheirRecipe() {
        #expect(VideoFingerprint.sampleFractions.count == VideoFingerprint.sampleCount)
        #expect(VideoFingerprint.sampleFractions.first == 0.5 / 16)
        #expect(VideoFingerprint.sampleFractions.last == 15.5 / 16)
        #expect(!VideoFingerprint.recipe.isEmpty)
    }

    @Test func identicalVideosMatchWithZeroDifference() throws {
        let a = VideoFingerprint(duration: 5400, hashes: zeros)
        let b = VideoFingerprint(duration: 5400, hashes: zeros)
        let match = try #require(a.match(with: b))
        #expect(match.difference == 0)
        #expect(match.durationDifference == 0)
        let groups = VideoDuplicates.groups(paths: ["/a", "/b"], fingerprints: ["/a": a, "/b": b])
        #expect(groups.map(\.paths) == [["/a", "/b"]])
        #expect(groups.first?.difference == 0 && groups.first?.durationSpread == 0)
    }

    @Test func aReencodedCopyWithinTheThresholdMatches() throws {
        // One bit in every sampled frame: 1/256 of the bits = 0.39% difference.
        let reencodedHashes = [Phash256](repeating: Phash256(w0: 1), count: VideoFingerprint.sampleCount)
        let original = VideoFingerprint(duration: 5400, hashes: zeros)
        let copy = VideoFingerprint(duration: 5360, hashes: reencodedHashes)
        let match = try #require(original.match(with: copy))
        #expect(abs(match.difference - 100.0 / 256.0) < 0.001)
        #expect(abs(match.durationDifference - 40.0 / 5400.0) < 0.0001)
        // Same content but 25% of bits different does not match the default threshold.
        let other = VideoFingerprint(duration: 5400, hashes: ones)
        #expect(original.match(with: other) == nil)
        #expect(original.match(with: other, maximumDifference: 30) != nil)
    }

    /// A trailer has frames from the same film, but its duration is far from the feature's and it must never become
    /// a duplicate (or "best copy") of the full film.
    @Test func durationProtectsTheFullFilmFromATrailerOrShortClip() throws {
        let film = VideoFingerprint(duration: 5400, hashes: zeros)
        let trailer = VideoFingerprint(duration: 180, hashes: zeros)
        let clipped = VideoFingerprint(duration: 5000, hashes: zeros)   // an 8% shorter cut
        #expect(film.match(with: trailer) == nil)
        #expect(film.match(with: clipped) == nil)
        #expect(film.match(with: trailer, durationTolerance: 1) != nil)  // only if the caller deliberately allows it
        // Within the 5% default: a 25/24 fps speed difference is about 4%.
        let sped = VideoFingerprint(duration: 5400 * 24 / 25, hashes: zeros)
        #expect(film.match(with: sped) != nil)
    }

    @Test func groupsKeepOnlyMatchingSameDurationPairsAndInputOrder() {
        let original = VideoFingerprint(duration: 5400, hashes: zeros)
        let reencodedHashes = [Phash256](repeating: Phash256(w0: 1), count: VideoFingerprint.sampleCount)
        let reencoded = VideoFingerprint(duration: 5360, hashes: reencodedHashes)
        let trailer = VideoFingerprint(duration: 180, hashes: zeros)
        let otherFilm = VideoFingerprint(duration: 5400, hashes: ones)
        let fingerprints = ["/orig": original, "/reencoded": reencoded, "/trailer": trailer, "/other": otherFilm]
        let groups = VideoDuplicates.groups(paths: ["/reencoded", "/trailer", "/orig", "/other", "/missing"],
                                            fingerprints: fingerprints)
        #expect(groups.count == 1)
        #expect(groups.first?.paths == ["/reencoded", "/orig"])
        #expect(groups.first?.difference ?? 100 < 0.5)
        #expect(groups.first?.durationSpread == 40.0 / 5400.0)
    }

    @Test func malformedFingerprintsDoNotMatch() {
        let good = VideoFingerprint(duration: 100, hashes: zeros)
        let short = VideoFingerprint(duration: 100, hashes: Array(zeros.prefix(4)))
        #expect(good.match(with: short) == nil)
        #expect(good.match(with: VideoFingerprint(duration: 0, hashes: zeros)) == nil)
    }

    @Test func fingerprintBytesRoundTripAndRejectOtherLengths() throws {
        let original = VideoFingerprint(duration: 5400.25, hashes: zeros)
        #expect(original.data.count == 8 + VideoFingerprint.sampleCount * 32)
        let decoded = try #require(VideoFingerprint(data: original.data))
        #expect(decoded == original)
        #expect(VideoFingerprint(data: Data()) == nil)
        #expect(VideoFingerprint(data: original.data.dropLast()) == nil)
        let short = VideoFingerprint(duration: 10, hashes: Array(zeros.prefix(4)))
        #expect(short.data.isEmpty)
    }
}
