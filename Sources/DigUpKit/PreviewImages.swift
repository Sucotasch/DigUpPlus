import Foundation

/// Pictures for a shell's previews and thumbnails (`digup search-service`'s render op): a PDF's page, a video's frame at
/// a moment, or a picture a web view can't show (HEIC off macOS, RAW), as JPEG.
public enum PreviewImages {
    public enum Kind: String, Sendable {
        case pdf, video, image
    }

    /// Writes the picture into `folder` and returns its path, with the source picture's own size when it is a picture
    /// (0 × 0 for a page or a frame: their source has no pixels of its own to report). `loc` is the page (from 1) or the
    /// second; `pixels` 0 keeps a video frame at the file's own size (a PDF page is still rasterized at its ceiling).
    public static func make(_ kind: Kind, of path: String, at loc: Double?, pixels: Int, in folder: URL) throws
        -> (path: String, width: Int, height: Int) {
        let url = URL(fileURLWithPath: path)
        let out = folder.appendingPathComponent(UUID().uuidString + ".jpg")
        switch kind {
        case .pdf:
            try PDFExtractor.renderPage(Int(loc ?? 1), of: url, pixels: pixels > 0 ? pixels : 2048, to: out)
        case .video:
            let seconds = loc ?? 0
            try runBlocking { try await VideoExtractor.frame(at: seconds, of: url, pixels: pixels, to: out) }
        case .image:
            let prepared = try ImageExtractor.prepare(url, maxPixel: pixels > 0 ? pixels : 4096, minSide: 0,
                                                      to: folder, png: false)
            // The size the picture is shown at: a camera-turned photo's stored width and height are swapped.
            return (prepared.path, prepared.displayedWidth, prepared.displayedHeight)
        }
        return (out.path, 0, 0)
    }
}
