import Foundation
import ImageIO

/// What a shot shows, so the site knows how to frame it.
enum ShotKind: String, Codable {
    case menubar, popover, window, panel
}

/// One line of `manifest.json`: a shot's name, its pixel size (the @2x PNG) and its kind. Both
/// themes share the entry, so a shot must come out the same size in light and dark.
struct ManifestEntry: Codable, Equatable {
    let name: String
    let width: Int
    let height: Int
    let kind: ShotKind
}

enum Manifest {
    /// The pixel size of a PNG on disk, or nil when it cannot be read.
    static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    /// Writes the entries in shot order as a JSON array, keys sorted so reruns are byte-identical.
    static func write(_ entries: [ManifestEntry], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(entries)
        data.append(0x0A)
        try data.write(to: url)
    }
}
