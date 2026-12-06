import Foundation
import Testing
@testable import DigUpKit
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Pictures in the formats stb doesn't read, and a JPEG (Pictures/, from scripts/testbed/make_test_pictures.swift): a
/// 400×240 pattern of four colored quadrants (red, green above blue, yellow) with a DateTimeOriginal, stored turned
/// (orientation 6) except the AVIF. ImageIO reads them on macOS, stb or ffmpeg elsewhere: each must hand the model the
/// picture as it's shown, and the date.
@Suite final class ImageTests {
    static let pictures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Pictures")
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    @Test(arguments: ["pattern-o6.jpg", "pattern-o6.heic", "pattern-o6.webp", "pattern-o6.tiff", "pattern.avif"])
    func preparedAsShown(_ name: String) throws {
        let prepared = try ImageExtractor.prepare(Self.pictures.appendingPathComponent(name), maxPixel: 1024,
                                                  minSide: 256, to: folder, png: true)
        #expect(Set([prepared.width, prepared.height]) == [400, 240])
        #expect(prepared.taken == "2024:05:17 10:30:00")
        let shown = try Self.decode(prepared.path)
        if name.contains("-o6") {   // turned 90° clockwise: blue and red on top, yellow and green below
            #expect(shown.width == 240 && shown.height == 400)
            #expect(shown.quadrants == ["B", "R", "Y", "G"])
        } else {
            #expect(shown.width == 400 && shown.height == 240)
            #expect(shown.quadrants == ["R", "G", "B", "Y"])
        }
    }

    /// A picture decoded whole (PNG and the other stb formats) is bounded by its pixels: 80 MP of RGB is ~240 MB.
    /// Exactly the limit is allowed; a 200 MP file is refused with its size in the note.
    @Test func aPictureTooLargeToDecodeIsRefusedWithItsSize() throws {
        try ImageExtractor.checkDecodeSize(400, 240)
        try ImageExtractor.checkDecodeSize(10_000, 8_000)
        do {
            try ImageExtractor.checkDecodeSize(20_000, 10_000)
            Issue.record("a 200 megapixel picture was accepted")
        } catch {
            #expect(String(describing: error).contains("20000×10000"))
            #expect(String(describing: error).contains("80 megapixels"))
        }
    }

    @Test func aRenderReportsTheSizeThePictureIsShownAt() throws {
        let made = try PreviewImages.make(.image, of: Self.pictures.appendingPathComponent("pattern-o6.jpg").path,
                                          at: nil, pixels: 64, in: folder)
        // Stored 400 x 240, shown turned: the editor's crop is in the shown picture's pixels.
        #expect(made.width == 240 && made.height == 400)
    }

    @Test(arguments: ["pattern-o6.jpg", "pattern-o6.heic", "pattern-o6.webp"])
    func smallPicturesAreSkipped(_ name: String) {
        #expect(throws: ExtractError.self) {
            try ImageExtractor.prepare(Self.pictures.appendingPathComponent(name), maxPixel: 1024, minSide: 401,
                                       to: folder, png: true)
        }
    }

    #if !canImport(ImageIO)
    @Test func malformedHeifExtentsAreIgnored() throws {
        func bigEndian(_ value: UInt64, width: Int) -> [UInt8] {
            (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            bigEndian(UInt64(body.count + 8), width: 4) + Array(type.utf8) + body
        }
        let infe = box("infe", [2, 0, 0, 0] + bigEndian(1, width: 2) + [0, 0] + Array("Exif".utf8) + [0])
        let iinf = box("iinf", [0, 0, 0, 0] + bigEndian(1, width: 2) + infe)
        let ftyp = box("ftyp", Array("heic".utf8) + [0, 0, 0, 0])

        let extents: [(UInt64, UInt64, UInt64)] = [(UInt64(Int.max), 1, 4), (12, 0, UInt64(Int.max))]
        for (base, offset, length) in extents {
            let iloc = box("iloc", [0, 0, 0, 0, 0x88, 0x80] + bigEndian(1, width: 2)
                + bigEndian(1, width: 2) + [0, 0] + bigEndian(base, width: 8)
                + bigEndian(1, width: 2) + bigEndian(offset, width: 8) + bigEndian(length, width: 8))
            let file = folder.appendingPathComponent("bad-extent-\(base).heic")
            try Data(ftyp + box("meta", [0, 0, 0, 0] + iinf + iloc)).write(to: file)
            #expect(EXIF.read(file)?.orientation == nil)
        }
    }
    #endif

    #if canImport(AppKit)
    @Test func vectorPicturesAreDrawn() throws {
        // An SVG, which ImageIO doesn't open: red on the left, blue on the right, 800×400 points.
        let chart = folder.appendingPathComponent("chart.svg")
        try ##"<svg xmlns="http://www.w3.org/2000/svg" width="800" height="400"><rect width="400" height="400" fill="#f00"/><rect x="400" width="400" height="400" fill="#00f"/></svg>"##
            .write(to: chart, atomically: true, encoding: .utf8)
        let prepared = try ImageExtractor.prepare(chart, maxPixel: 1024, minSide: 256, to: folder, png: true)
        #expect(prepared.width == 800 && prepared.height == 400)
        let shown = try Self.decode(prepared.path)
        #expect(shown.width == 1024 && shown.height == 512)
        #expect(shown.quadrants == ["R", "B", "R", "B"])
        // An icon is still too small to say much.
        let icon = folder.appendingPathComponent("icon.svg")
        try ##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="24" height="24" fill="#0f0"/></svg>"##
            .write(to: icon, atomically: true, encoding: .utf8)
        do {
            _ = try ImageExtractor.prepare(icon, maxPixel: 1024, minSide: 256, to: folder, png: true)
            Issue.record("a 24-point icon was read")
        } catch {
            #expect("\(error)" == "small image 24×24")
        }
    }
    #endif

    #if canImport(CWIC)
    @Test func wicPrefersPackedRows() throws {
        // WIC pads each row of its 24-bit output to four bytes; read as packed pixels, every row slips by a byte or
        // three and the picture is torn diagonally (0.1.12 showed that as torn, half-grey previews). A width that is
        // not a multiple of four is all it takes, and it never scales here: 302 < 1024.
        let (width, height) = (302, 220)
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let at = (y * width + x) * 3
                let top = y < height / 2, left = x < width / 2
                let color: [UInt8] = top ? (left ? [255, 0, 0] : [0, 255, 0]) : (left ? [0, 0, 255] : [255, 255, 0])
                (pixels[at], pixels[at + 1], pixels[at + 2]) = (color[0], color[1], color[2])
            }
        }
        let source = folder.appendingPathComponent("quadrants-302.jpg")
        try RGBImage(width: width, height: height, pixels: pixels).write(to: source, png: false)
        // Ask WIC itself: `prepare` falls back to stb when WIC refuses, and stb reads this file correctly, so a broken
        // WIC path could still leave the prepared output right. One retry for a transient lock under the full parallel
        // suite (an AV scanner can hold a fresh file for a moment); a second refusal is real.
        var wic: (image: RGBImage, source: (width: Int, height: Int))?
        for _ in 0..<2 {
            wic = ImageExtractor.wicImage(source.path, maxPixel: 1024)
            if wic != nil { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let decoded = try #require(wic?.image)
        #expect(decoded.width == width && decoded.height == height)
        #expect(Self.quadrants(decoded.pixels, width: decoded.width, height: decoded.height) == ["R", "G", "B", "Y"])
    }
    #endif

    /// A picture's size and the color in the middle of each quadrant (top left, top right, bottom left, bottom right),
    /// as R, G, B or Y.
    static func decode(_ path: String) throws -> (width: Int, height: Int, quadrants: [String]) {
        let (width, height, rgb) = try pixels(path)
        return (width, height, quadrants(rgb, width: width, height: height))
    }

    /// The color in the middle of each quadrant of packed 8-bit RGB pixels.
    static func quadrants(_ rgb: [UInt8], width: Int, height: Int) -> [String] {
        [(1, 1), (3, 1), (1, 3), (3, 3)].map { (qx, qy) -> String in
            let i = ((qy * height / 4) * width + qx * width / 4) * 3
            let high = (rgb[i] > 128, rgb[i + 1] > 128, rgb[i + 2] > 128)
            switch high {
            case (true, false, false): return "R"
            case (false, true, false): return "G"
            case (false, false, true): return "B"
            case (true, true, false): return "Y"
            default: return "(\(rgb[i]),\(rgb[i + 1]),\(rgb[i + 2]))"
            }
        }
    }

    /// Packed 8-bit RGB, decoded by the system's own reader.
    static func pixels(_ path: String) throws -> (Int, Int, [UInt8]) {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ExtractError.unreadable(path) }
        let (width, height) = (image.width, image.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ExtractError.unreadable(path) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var rgb = [UInt8]()
        rgb.reserveCapacity(width * height * 3)
        for i in stride(from: 0, to: rgba.count, by: 4) { rgb += rgba[i..<(i + 3)] }
        return (width, height, rgb)
        #else
        guard let image = RGBImage.load(path) else { throw ExtractError.unreadable(path) }
        return (image.width, image.height, image.pixels)
        #endif
    }
}
