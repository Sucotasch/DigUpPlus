// A sidecar writer for the tags: `dc:subject` for every tag and `lr:hierarchicalSubject` for the paths, beside the
// media (never in it). The reader is `XMPReader`/`EXIF.read`; the media's own time is untouched (docs/people-tags-plan.md,
// D6: sidecar by default, in-file later as an explicit opt-in).
//
// shortcut: only the kinds `EXIF.read` covers (pictures, HEIF, WebP, PDF) take a sidecar back into the index; a video's
// sidecar is write-only for other programs until a video metadata reader exists.

import Foundation

public enum XMPSidecar {
    public static func path(for file: String) -> String { file + ".xmp" }

    public static func xml(tags: [String]) -> String {
        let subjects = tags.map { "      <rdf:li>\(escape($0))</rdf:li>" }.joined(separator: "\n")
        let paths = tags.filter { $0.contains("/") }
            .map { "      <rdf:li>\(escape($0.replacingOccurrences(of: "/", with: "|")))</rdf:li>" }
            .joined(separator: "\n")
        return """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:lr="http://ns.adobe.com/lightroom/1.0/">
           <dc:subject>
            <rdf:Bag>
        \(subjects)
            </rdf:Bag>
           </dc:subject>
           <lr:hierarchicalSubject>
            <rdf:Bag>
        \(paths)
            </rdf:Bag>
           </lr:hierarchicalSubject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    /// Writes the sidecar atomically; returns its URL. Only the sidecar is written, never the media file.
    @discardableResult
    public static func write(tags: [String], for file: String) throws -> URL {
        let url = URL(fileURLWithPath: path(for: file))
        try Data(xml(tags: tags).utf8).write(to: url, options: .atomic)
        return url
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
