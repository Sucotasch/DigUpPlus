import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The XMP fields tags and prompts come from. `dc:subject` is the flat keyword list; `lr:hierarchicalSubject` is a
/// Lightroom path whose `|` separator `IndexStore.tagName` turns into `/` (one hierarchy with the face tags).
struct XMPFields: Sendable {
    var subjects: [String] = []
    var hierarchical: [String] = []
    var description: String?
    var userComment: String?
    var creatorTool: String?
}

enum XMPReader {
    static func parse(_ xml: String) -> XMPFields? {
        #if canImport(FoundationXML)
        guard !xml.isEmpty, xml.utf8.count <= 8 << 20 else { return nil }
        let delegate = Delegate()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), delegate.sawAnything else { return nil }
        return delegate.fields
        #else
        return nil
        #endif
    }

    #if canImport(FoundationXML)
    private final class Delegate: NSObject, XMLParserDelegate {
        var fields = XMPFields()
        var sawAnything = false
        private var subject = false
        private var hierarchical = false
        private var inDescription = false
        private var inUserComment = false
        private var inCreatorTool = false
        private var buffer = ""

        private func namespace(_ uri: String?) -> String {
            uri ?? ""
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let ns = namespace(namespaceURI)
            switch elementName {
            case "subject" where ns == "http://purl.org/dc/elements/1.1/":
                subject = true
                sawAnything = true
            case "hierarchicalSubject" where ns == "http://ns.adobe.com/lightroom/1.0/":
                hierarchical = true
                sawAnything = true
            case "description" where ns == "http://purl.org/dc/elements/1.1/":
                inDescription = true
                buffer = ""
                sawAnything = true
            case "UserComment" where ns == "http://ns.adobe.com/exif/1.0/":
                inUserComment = true
                buffer = ""
                sawAnything = true
            case "CreatorTool" where ns == "http://ns.adobe.com/xap/1.0/":
                inCreatorTool = true
                buffer = ""
                sawAnything = true
            case "li" where subject || hierarchical:
                buffer = ""
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard subject || hierarchical || inDescription || inUserComment || inCreatorTool else { return }
            buffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if elementName == "li" {
                if subject || hierarchical {
                    let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty {
                        if subject { fields.subjects.append(value) } else { fields.hierarchical.append(value) }
                    }
                    buffer = ""
                }
            } else if elementName == "description", inDescription {
                fields.description = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                inDescription = false
                buffer = ""
            } else if elementName == "UserComment", inUserComment {
                fields.userComment = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                inUserComment = false
                buffer = ""
            } else if elementName == "CreatorTool", inCreatorTool {
                fields.creatorTool = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                inCreatorTool = false
                buffer = ""
            } else if elementName == "subject" {
                subject = false
            } else if elementName == "hierarchicalSubject" {
                hierarchical = false
            }
        }
    }
    #endif
}

/// IPTC IIM keywords, as Photoshop stores them in a JPEG APP13 segment. The album/caption datasets are left to XMP:
/// this version only needs tags.
enum IPTCReader {
    static func keywords(from payload: [UInt8]) -> [String] {
        guard payload.count > 14 else { return [] }
        let header = Array("Photoshop 3.0\0".utf8)
        guard Array(payload.prefix(header.count)) == header else { return [] }
        var out: [String] = []
        var i = header.count
        while i + 12 <= payload.count {
            guard payload[i] == 0x38, payload[i + 1] == 0x42, payload[i + 2] == 0x49, payload[i + 3] == 0x4D else {
                break
            }
            let id = UInt16(payload[i + 4]) << 8 | UInt16(payload[i + 5])
            let nameLength = Int(payload[i + 6])
            var cursor = i + 7 + nameLength
            if nameLength % 2 == 0 { cursor += 1 }   // Pascal string with a length byte is padded to even
            guard cursor + 4 <= payload.count else { break }
            let size = Int(payload[cursor]) << 24 | Int(payload[cursor + 1]) << 16
                | Int(payload[cursor + 2]) << 8 | Int(payload[cursor + 3])
            cursor += 4
            guard size >= 0, cursor + size <= payload.count else { break }
            if id == 0x0404 {
                out.append(contentsOf: iim(payload[cursor ..< cursor + size]))
            }
            i = cursor + size
        }
        return out
    }

    private static func iim(_ bytes: ArraySlice<UInt8>) -> [String] {
        let data = Array(bytes)
        var out: [String] = []
        var i = 0
        while i + 5 <= data.count, data[i] == 0x1C {
            let record = data[i + 1], dataset = data[i + 2]
            var length = Int(data[i + 3]) << 8 | Int(data[i + 4])
            i += 5
            if length & 0x8000 != 0 {
                let width = length & 0x7FFF
                guard width > 0, width <= 4, i + width <= data.count else { break }
                length = data[i ..< i + width].reduce(0) { $0 << 8 | Int($1) }
                i += width
            }
            guard length >= 0, i + length <= data.count else { break }
            if record == 2, dataset == 25 {
                let raw = Array(data[i ..< i + length])
                if let text = String(bytes: raw, encoding: .utf8) ?? String(bytes: raw, encoding: .isoLatin1) {
                    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { out.append(value) }
                }
            }
            i += length
        }
        return out
    }
}


