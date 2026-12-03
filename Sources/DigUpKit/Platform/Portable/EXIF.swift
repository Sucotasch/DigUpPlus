// The two EXIF facts the indexer wants where ImageIO isn't there (Linux, Windows): the way the camera held the picture
// (orientation) and when it took it (DateTimeOriginal, as written). Found in a JPEG's APP1 segment, a TIFF's own tags,
// a WebP's EXIF chunk or a HEIF/AVIF file's Exif item; each holds a TIFF header в†’ IFD0 в†’ Exif IFD.
#if !canImport(ImageIO)
import Foundation

struct EXIF {
    var orientation = 1
    var dateTimeOriginal: String?
    /// The file is a TIFF that keeps its pixels in tiles (TileWidth in IFD0), which ffmpeg decodes as black.
    var tiled = false
    /// Tags the file states: XMP dc:subject/lr:hierarchicalSubject, IPTC keywords, EXIF XPKeywords.
    var tags: [String] = []
    /// What an AI generator saved, when the file says.
    var generation: GenerationMetadata?
    var imageDescription: String?
    var make: String?
    var model: String?
    var userComment: String?

    /// Reads the file's headers and its `.xmp` sidecar, if there is one. Nil when neither has a block this reader knows.
    static func read(_ url: URL) -> EXIF? {
        let base = readFile(url)
        let sidecar = URL(fileURLWithPath: url.path + ".xmp")
        // A stray huge `.xmp` is not a sidecar worth decoding: the reader's own cap applies after the bytes are in.
        let attributes = try? FileManager.default.attributesOfItem(atPath: sidecar.path)
        guard let size = attributes?[.size] as? Int, size <= 8 << 20,
              let text = try? String(contentsOf: sidecar, encoding: .utf8),
              let parsed = XMPReader.parse(text) else { return base }
        var exif = base ?? EXIF()
        exif.tags.append(contentsOf: parsed.subjects)
        exif.tags.append(contentsOf: parsed.hierarchical)
        var seen = Set<String>()
        exif.tags = exif.tags.compactMap { IndexStore.tagName($0)?.name }
            .filter { seen.insert($0.lowercased()).inserted }
        return exif
    }

    /// The file's own headers, without the sidecar.
    private static func readFile(_ url: URL) -> EXIF? {
        guard let file = FileBytes(url), let start = file.bytes(0, 12) else { return nil }
        if start[0] == 0xFF, start[1] == 0xD8 { return jpeg(file) }
        let tiffHeaders: [[UInt8]] = [[0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x00, 0x2A]]
        if tiffHeaders.contains(where: { start[0..<4].elementsEqual($0) }) {
            guard var exif = parse(file, tiff: 0, end: file.size) else { return nil }
            finish(&exif, fields: fields(exif), xmp: nil, iptc: [], comments: [], png: [:])
            return exif
        }
        if start[0..<4].elementsEqual("RIFF".utf8), start[8..<12].elementsEqual("WEBP".utf8) { return webp(file) }
        if start[4..<8].elementsEqual("ftyp".utf8) {
            guard var exif = heif(file) else { return nil }
            finish(&exif, fields: fields(exif), xmp: nil, iptc: [], comments: [], png: [:])
            return exif
        }
        if start[0..<8].elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return png(file)
        }
        return nil
    }

    /// Every header segment before the image data: EXIF, XMP, IPTC and comments. The prompt and the tags may come from
    /// different ones, so this no longer stops at the first EXIF block.
    private static func jpeg(_ file: FileBytes) -> EXIF? {
        var parsed: EXIF?
        var xmp: String?
        var iptc: [UInt8] = []
        var comments: [String] = []
        let xmpHeader = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
        var i = 2
        while i < 1 << 20, file.byte(i) == 0xFF, let marker = file.byte(i + 1) {
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) {   // markers without a length
                i += 2
                continue
            }
            if marker == 0xDA || marker == 0xD9 { break }   // the image data: no more headers
            guard let length = file.u16(i + 2, little: false), length >= 2 else { return nil }
            let start = i + 4, end = min(file.size, i + 2 + length)
            if marker == 0xE1, end > start {
                if file.bytes(start, min(6, end - start))?.elementsEqual("Exif\0\0".utf8) == true {
                    if parsed == nil { parsed = parse(file, tiff: start + 6, end: end) }
                } else if end - start > xmpHeader.count,
                          file.bytes(start, xmpHeader.count)?.elementsEqual(xmpHeader) == true,
                          let data = file.bytes(start + xmpHeader.count, end - start - xmpHeader.count) {
                    xmp = String(decoding: data, as: UTF8.self)
                }
            } else if marker == 0xED, end > start {
                iptc = file.bytes(start, end - start) ?? []
            } else if marker == 0xFE, end > start, let data = file.bytes(start, end - start) {
                comments.append(String(bytes: data, encoding: .utf8)
                    ?? String(bytes: data, encoding: .isoLatin1) ?? "")
            }
            i += 2 + length
        }
        guard parsed != nil || xmp != nil || !iptc.isEmpty || !comments.isEmpty else { return nil }
        var exif = parsed ?? EXIF()
        finish(&exif, fields: fields(exif), xmp: xmp, iptc: iptc, comments: comments, png: [:])
        return exif
    }

    /// The RIFF chunks "EXIF" and "XMP " (after the image data, as WebP files order them).
    private static func webp(_ file: FileBytes) -> EXIF? {
        var parsed: EXIF?
        var xmp: String?
        var i = 12
        while let name = file.bytes(i, 4), let size = file.u32(i + 4, little: true) {
            guard let start = file.offset(i, by: 8), let end = file.offset(start, by: size),
                  let next = file.offset(end, by: size & 1) else { return nil }
            if name.elementsEqual("EXIF".utf8) {
                let tiff = file.bytes(start, 6)?.elementsEqual("Exif\0\0".utf8) == true
                    ? file.offset(start, by: 6) : start
                if let tiff, tiff <= end { parsed = parse(file, tiff: tiff, end: end) }
            } else if name.elementsEqual("XMP ".utf8), let data = file.bytes(start, end - start) {
                xmp = String(decoding: data, as: UTF8.self)
            }
            i = next
        }
        guard parsed != nil || xmp != nil else { return nil }
        var exif = parsed ?? EXIF()
        finish(&exif, fields: fields(exif), xmp: xmp, iptc: [], comments: [], png: [:])
        return exif
    }

    /// PNG tEXt/iTXt chunks: A1111's `parameters`, ComfyUI's `prompt`/`workflow`, and the XMP packet.
    private static func png(_ file: FileBytes) -> EXIF? {
        var chunks: [String: String] = [:]
        var i = 8   // signature
        while i + 8 <= file.size, let length = file.u32(i, little: false), let name = file.bytes(i + 4, 4) {
            let start = i + 8
            guard let end = file.offset(start, by: length), end + 4 <= file.size else { break }
            if name.elementsEqual("tEXt".utf8), let data = file.bytes(start, length),
               let zero = data.firstIndex(of: 0), zero > 0 {
                let key = String(decoding: data[..<zero], as: UTF8.self)
                let value = String(bytes: data[(zero + 1)...], encoding: .isoLatin1)
                    ?? String(decoding: data[(zero + 1)...], as: UTF8.self)
                chunks[key] = value
            } else if name.elementsEqual("iTXt".utf8), let data = file.bytes(start, length) {
                if let (key, value) = itxt(data) { chunks[key] = value }
            }
            i = end + 4
        }
        guard !chunks.isEmpty else { return nil }
        var exif = EXIF()
        finish(&exif, fields: [:], xmp: chunks["XML:com.adobe.xmp"], iptc: [], comments: [], png: chunks)
        return exif
    }

    /// iTXt: keyword\0 compressionFlag compressionMethod language\0 translated\0 text. Only uncompressed text is read;
    /// the generators here write uncompressed chunks.
    private static func itxt(_ data: [UInt8]) -> (String, String)? {
        guard let first = data.firstIndex(of: 0), first + 2 < data.count else { return nil }
        let key = String(decoding: data[..<first], as: UTF8.self)
        let compressed = data[first + 1] != 0
        var i = first + 3
        guard let language = data[i...].firstIndex(of: 0) else { return nil }
        i = language + 1
        guard let translated = data[i...].firstIndex(of: 0) else { return nil }
        i = translated + 1
        guard !compressed, i <= data.count else { return nil }
        return (key, String(decoding: data[i...], as: UTF8.self))
    }

    private static func fields(_ exif: EXIF) -> [String: String] {
        var out: [String: String] = [:]
        if let value = exif.make { out["Make"] = value }
        if let value = exif.model { out["Model"] = value }
        if let value = exif.imageDescription { out["ImageDescription"] = value }
        if let value = exif.userComment { out["UserComment"] = value }
        return out
    }

    private static func finish(_ exif: inout EXIF, fields: [String: String], xmp: String?, iptc: [UInt8],
                               comments: [String], png: [String: String]) {
        let parsedXMP = xmp.flatMap(XMPReader.parse)
        var tags = exif.tags
        if let parsedXMP {
            tags.append(contentsOf: parsedXMP.subjects)
            tags.append(contentsOf: parsedXMP.hierarchical)
        }
        tags.append(contentsOf: IPTCReader.keywords(from: iptc))
        var seen = Set<String>()
        exif.tags = tags.compactMap { IndexStore.tagName($0)?.name }
            .filter { seen.insert($0.lowercased()).inserted }
        exif.generation = GenerationParser.detect(png: png, fields: fields, xmp: parsedXMP, comments: comments)
    }

    private static func xpKeywords(_ raw: [UInt8]) -> [String] {
        var bytes = raw
        if bytes.count % 2 == 1 { bytes.removeLast() }
        let data = Data(bytes)
        let text = String(data: data, encoding: .utf16LittleEndian)
            ?? String(data: data, encoding: .utf16BigEndian) ?? ""
        return text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// HEIF and AVIF: the meta box lists the file's items (iinf) and where their bytes are (iloc). The Exif item's
    /// bytes start with the offset of the TIFF header after them (ISO/IEC 23008-12, annex A).
    private static func heif(_ file: FileBytes) -> EXIF? {
        guard let meta = box("meta", in: 0..<file.size, file),
              let firstChild = file.offset(meta.lowerBound, by: 4), firstChild <= meta.upperBound
        else { return nil }
        let children = firstChild..<meta.upperBound   // meta is a full box: version and flags first
        guard let iinf = box("iinf", in: children, file), let iloc = box("iloc", in: children, file),
              let exifItem = item(ofType: "Exif", in: iinf, file),
              let bytes = extent(ofItem: exifItem, in: iloc, file), bytes.length >= 4,
              let afterOffset = file.offset(bytes.start, by: 4),
              let skip = file.u32(bytes.start, little: false),
              let tiff = file.offset(afterOffset, by: skip),
              let end = file.offset(bytes.start, by: bytes.length), tiff <= end
        else { return nil }
        return parse(file, tiff: tiff, end: end)
    }

    /// The body (after size and type) of the first box named `type` among the boxes filling `range`.
    private static func box(_ type: String, in range: Range<Int>, _ file: FileBytes) -> Range<Int>? {
        var i = range.lowerBound
        while let body = file.offset(i, by: 8), body <= range.upperBound,
              let declared = file.u32(i, little: false), let name = file.bytes(i + 4, 4) {
            var header = 8, size = declared
            if declared == 1 {   // a 64-bit size follows
                guard let large = file.uint(body, 8) else { return nil }
                (header, size) = (16, large)
            } else if declared == 0 {   // to the end
                size = range.upperBound - i
            }
            guard size >= header, let end = file.offset(i, by: size), end <= range.upperBound else { return nil }
            if name.elementsEqual(type.utf8) { return (i + header)..<end }
            i = end
        }
        return nil
    }

    /// The id of the first item of `type` in an iinf box (its infe entries, version 2 or 3).
    private static func item(ofType type: String, in iinf: Range<Int>, _ file: FileBytes) -> Int? {
        guard let version = file.byte(iinf.lowerBound) else { return nil }
        guard let start = file.offset(iinf.lowerBound, by: version == 0 ? 6 : 8),
              start <= iinf.upperBound else { return nil }
        var i = start
        while let body = file.offset(i, by: 8), body <= iinf.upperBound,
              let size = file.u32(i, little: false), size >= 8 {
            if file.bytes(i + 4, 4)?.elementsEqual("infe".utf8) == true, let infeVersion = file.byte(body),
               infeVersion >= 2 {
                let idSize = infeVersion == 2 ? 2 : 4
                if file.bytes(body + 4 + idSize + 2, 4)?.elementsEqual(type.utf8) == true {
                    return file.uint(body + 4, idSize)
                }
            }
            guard let end = file.offset(i, by: size), end <= iinf.upperBound else { return nil }
            i = end
        }
        return nil
    }

    /// Where an item's bytes start in the file, and how many there are (its first extent), from an iloc box. Nil for
    /// bytes kept anywhere but the file itself.
    private static func extent(ofItem wanted: Int, in iloc: Range<Int>, _ file: FileBytes)
        -> (start: Int, length: Int)? {
        guard let version = file.byte(iloc.lowerBound), let sizes = file.byte(iloc.lowerBound + 4),
              let more = file.byte(iloc.lowerBound + 5) else { return nil }
        let offsetSize = Int(sizes >> 4), lengthSize = Int(sizes & 15), baseSize = Int(more >> 4)
        let indexSize = version == 1 || version == 2 ? Int(more & 15) : 0
        var i = iloc.lowerBound + 6
        guard let count = file.uint(i, version < 2 ? 2 : 4) else { return nil }
        i += version < 2 ? 2 : 4
        for _ in 0..<min(count, 100_000) {
            guard let id = file.uint(i, version < 2 ? 2 : 4) else { return nil }
            i += version < 2 ? 2 : 4
            var method = 0
            if version == 1 || version == 2 {
                guard let value = file.uint(i, 2) else { return nil }
                method = value & 15
                i += 2
            }
            i += 2   // data_reference_index
            guard let base = file.uint(i, baseSize), let extents = file.uint(i + baseSize, 2) else { return nil }
            i += baseSize + 2
            var first: (start: Int, length: Int)?
            for _ in 0..<extents {
                i += indexSize
                guard let offset = file.uint(i, offsetSize), let length = file.uint(i + offsetSize, lengthSize)
                else { return nil }
                i += offsetSize + lengthSize
                if first == nil {
                    guard let start = file.offset(base, by: offset), file.offset(start, by: length) != nil
                    else { return nil }
                    first = (start, length)
                }
            }
            if id == wanted { return method == 0 ? first : nil }
            guard i < iloc.upperBound else { return nil }
        }
        return nil
    }

    /// A TIFF header at `tiff` and the IFDs it points to, within `end`.
    private static func parse(_ file: FileBytes, tiff: Int, end: Int) -> EXIF? {
        guard let headerEnd = file.offset(tiff, by: 8), headerEnd <= end,
              let order = file.bytes(tiff, 2) else { return nil }
        let little: Bool
        if order == [0x49, 0x49] { little = true }
        else if order == [0x4D, 0x4D] { little = false }
        else { return nil }
        func u16(_ at: Int) -> Int? {
            guard at >= tiff, let after = file.offset(at, by: 2), after <= end else { return nil }
            return file.u16(at, little: little)
        }
        func u32(_ at: Int) -> Int? {
            guard at >= tiff, let after = file.offset(at, by: 4), after <= end else { return nil }
            return file.u32(at, little: little)
        }
        /// Calls `visit(tag, type, count, valueAt)` for each entry of the IFD at `at`.
        func scan(_ at: Int, _ visit: (Int, Int, Int, Int) -> Void) {
            guard let count = u16(at) else { return }
            for n in 0..<min(count, 500) {
                guard let entry = file.offset(at, by: 2 + n * 12) else { return }
                guard let tag = u16(entry), let type = u16(entry + 2), let number = u32(entry + 4) else { return }
                visit(tag, type, number, entry + 8)
            }
        }
        func raw(_ at: Int, type: Int, count: Int) -> [UInt8]? {
            let unit: Int
            switch type {
            case 1, 2, 7: unit = 1
            case 3: unit = 2
            case 4, 9: unit = 4
            case 5, 10: unit = 8
            default: unit = 1
            }
            let length = unit * count
            guard length >= 0, length <= 8 << 20 else { return nil }
            if length <= 4 { return file.bytes(at, length) }
            guard let offset = u32(at), let start = file.offset(tiff, by: offset),
                  let after = file.offset(start, by: length), after <= end else { return nil }
            return file.bytes(start, length)
        }
        func ascii(_ raw: [UInt8]) -> String {
            let end = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func undefined(_ raw: [UInt8]) -> String {
            var bytes = raw
            if bytes.starts(with: Array("UNICODE\0".utf8)) {
                bytes.removeFirst(8)
                while bytes.count % 2 == 1 { bytes.removeLast() }
                let data = Data(bytes)
                for encoding in [String.Encoding.utf16BigEndian, .utf16LittleEndian] {
                    if let text = String(data: data, encoding: encoding) { return text }
                }
                return ""
            }
            if bytes.starts(with: Array("ASCII\0\0\0".utf8)) { bytes.removeFirst(8) }
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(bytes: bytes[..<end], encoding: .utf8)
                ?? String(bytes: bytes[..<end], encoding: .isoLatin1) ?? ""
        }
        var exif = EXIF()
        var exifIFD: Int?
        guard let ifd0 = u32(tiff + 4) else { return nil }
        guard let ifd0Start = file.offset(tiff, by: ifd0), ifd0Start <= end else { return nil }
        scan(ifd0Start) { tag, type, count, at in
            if tag == 0x0112, type == 3, let value = u16(at) { exif.orientation = value }
            if tag == 0x8769, type == 4, let offset = u32(at),
               let start = file.offset(tiff, by: offset), start <= end { exifIFD = start }
            if tag == 0x0142, tiff == 0 { exif.tiled = true }
            if tag == 0x010E, type == 2, let value = raw(at, type: type, count: count) {
                exif.imageDescription = ascii(value)
            }
            if tag == 0x010F, type == 2, let value = raw(at, type: type, count: count) { exif.make = ascii(value) }
            if tag == 0x0110, type == 2, let value = raw(at, type: type, count: count) { exif.model = ascii(value) }
            if tag == 0x9C9E, type == 1 || type == 7, let value = raw(at, type: type, count: count) {
                exif.tags.append(contentsOf: xpKeywords(value))
            }
        }
        if let exifIFD {
            scan(exifIFD) { tag, type, count, at in
                if tag == 0x9003, type == 2, count >= 19, let value = raw(at, type: type, count: 19) {
                    exif.dateTimeOriginal = String(decoding: value, as: UTF8.self)
                }
                if tag == 0x9286, type == 7 || type == 2, let value = raw(at, type: type, count: count) {
                    exif.userComment = undefined(value)
                }
            }
        }
        return exif
    }
}

/// A file read where asked, 64 KB at a time: a TIFF's tags often sit after its pixels, and the file can be big.
private final class FileBytes {
    static let blockSize = 1 << 16
    let size: Int
    private let handle: FileHandle
    private var blocks: [Int: [UInt8]] = [:]

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url), let end = try? handle.seekToEnd(),
              end <= UInt64(Int.max) else { return nil }
        self.handle = handle
        size = Int(end)
    }

    deinit { try? handle.close() }

    func byte(_ at: Int) -> UInt8? {
        guard at >= 0, at < size else { return nil }
        let index = at / Self.blockSize
        if blocks[index] == nil {
            guard blocks.count < 256 else { return nil }   // 16 MB of headers: not a picture this reader knows
            try? handle.seek(toOffset: UInt64(index * Self.blockSize))
            blocks[index] = (try? handle.read(upToCount: Self.blockSize)).map { [UInt8]($0) } ?? []
        }
        let block = blocks[index]!, offset = at - index * Self.blockSize
        return offset < block.count ? block[offset] : nil
    }

    func bytes(_ at: Int, _ count: Int) -> [UInt8]? {
        guard offset(at, by: count) != nil else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var position = at
        while position < at + count {
            let index = position / Self.blockSize
            if blocks[index] == nil {
                guard blocks.count < 256 else { return nil }   // 16 MB of headers; a PNG's chunks sit before or after IDAT
                try? handle.seek(toOffset: UInt64(index * Self.blockSize))
                blocks[index] = (try? handle.read(upToCount: Self.blockSize)).map { [UInt8]($0) } ?? []
            }
            guard let block = blocks[index] else { return nil }
            let offset = position - index * Self.blockSize
            guard offset < block.count else { return nil }
            let length = min(at + count - position, block.count - offset)
            out.append(contentsOf: block[offset..<offset + length])
            position += length
        }
        return out
    }

    /// Add a file-derived position and length only when the resulting position is inside the file.
    func offset(_ at: Int, by count: Int) -> Int? {
        guard at >= 0, at <= size, count >= 0, count <= size - at else { return nil }
        return at + count
    }

    /// An unsigned big-endian number of `width` bytes (0, 1, 2, 4 or 8; 0 reads as 0, as iloc means it).
    func uint(_ at: Int, _ width: Int) -> Int? {
        guard width > 0 else { return 0 }
        guard width <= 8, let raw = bytes(at, width) else { return nil }
        let value = raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return value <= UInt64(Int.max) ? Int(value) : nil
    }

    func u16(_ at: Int, little: Bool) -> Int? {
        guard let b = bytes(at, 2) else { return nil }
        return little ? Int(b[0]) | Int(b[1]) << 8 : Int(b[0]) << 8 | Int(b[1])
    }

    func u32(_ at: Int, little: Bool) -> Int? {
        guard let b = bytes(at, 4) else { return nil }
        return little ? Int(b[0]) | Int(b[1]) << 8 | Int(b[2]) << 16 | Int(b[3]) << 24
                      : Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
    }
}
#endif
