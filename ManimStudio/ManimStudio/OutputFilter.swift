// OutputFilter.swift — keeps the renderer's running commentary out of the
// terminal. All of it is in the log file (Help › log).
import Foundation

/// Takes lines out of a stream of bytes that comes in pieces, cut anywhere:
/// from the marker such a line starts with through its line end. The marker
/// may also come after other text: the renderer's threads write into the
/// line a progress bar is on, which goes on once the line is out.
nonisolated struct OutputFilter {
    private struct Marker {
        let bytes: [UInt8]
        let hides: Bool
    }

    /// The first one that fits counts. They all start with "[m".
    private static let markers = [
        // Trouble while writing the video.
        Marker(bytes: Array("[manim-debug] !".utf8), hides: false),
        // One for every few frames.
        Marker(bytes: Array("[manim-debug]".utf8), hides: true),
        // Where the file is. The line at the end of the render says it too.
        Marker(bytes: Array("[manim rendered]".utf8), hides: true),
        // How it draws text, and where a copy of the drawing is.
        Marker(bytes: Array("[manimpango] ".utf8), hides: true),
        // One for every animation. Controls shows the same under Queue depth.
        Marker(bytes: Array("[manim] frame queue:".utf8), hides: true),
    ]

    /// The end of the last piece, if it may be the start of a marker.
    private var held: [UInt8] = []
    /// Inside a line that is being taken out.
    private var hiding = false
    private var last: UInt8 = 0

    /// What is left of `piece`, after what was held back of the one before.
    mutating func pass(_ piece: [UInt8]) -> [UInt8] {
        let bytes = held.isEmpty ? piece : held + piece
        held = []
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if hiding {
                if byte == 0x0A { hiding = false }
                i += 1
                continue
            }
            // Not the end of a colour code (ESC [ m).
            if byte == UInt8(ascii: "["), last != 0x1B {
                let rest = bytes[i...]
                var fits: Marker?
                var mayFit = false
                for marker in Self.markers {
                    if rest.starts(with: marker.bytes) { fits = marker; break }
                    // A lone "[" isn't held back: a question may end in one.
                    if rest.count > 1, rest.count < marker.bytes.count, marker.bytes.starts(with: rest) {
                        mayFit = true
                        break
                    }
                }
                if mayFit {
                    held = Array(rest)
                    return out
                }
                if let fits {
                    if fits.hides { hiding = true } else { out.append(contentsOf: fits.bytes) }
                    last = fits.bytes.last ?? last
                    i += fits.bytes.count
                    continue
                }
            }
            out.append(byte)
            last = byte
            i += 1
        }
        return out
    }
}
