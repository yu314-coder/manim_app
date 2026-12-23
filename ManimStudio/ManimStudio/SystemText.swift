// SystemText.swift — Text in the fonts of iOS, for manimstudio_text.py.
//
// The app brings the fonts most scenes need. A script can also ask for one of
// the system's by name (font="Avenir Next"), and only the system has Arabic,
// Hebrew, Hindi, Thai and other scripts that join or reorder their letters.
// CoreText sets such lines. Python calls the functions below by name and gets
// the outline and the place of every glyph.

import CoreText
import Foundation

private nonisolated enum SystemText {

    /// What Python asks for: a text, and the font of each piece of it.
    struct Order: Decodable {
        struct Piece: Decodable {
            /// Where it ends, in UTF-16 units. It starts where the last ended.
            var end: Int
            /// A font file, or a family of the system's, or neither.
            var path: String?
            var family: String?
            var weight: Double
            var slanted: Bool
            var size: Double
            var spacing: Double
        }
        var text: String
        var pieces: [Piece]
        /// How long a line may get. 0: everything on one line.
        var width: Double
        var justify: Bool
    }

    struct Answer: Encodable {
        struct Line: Encodable {
            var rightToLeft = false
            var glyphs: [Glyph] = []
        }
        struct Glyph: Encodable {
            /// The character it stands for, in UTF-16 units.
            var at: Int
            var x: Double
            var y: Double
            var width: Double
            /// Its number in `paths`; -1 if it has nothing to draw, -2 if no
            /// font has the character or only a picture of it.
            var path: Int
            var face: Int
        }
        struct Face: Encodable {
            var name: String
            var size: Double
            var ascent: Double
            var descent: Double
            var underline: Double
            var thickness: Double
        }
        var lines: [Line] = []
        var paths: [String] = []
        var faces: [Face] = []
    }

    /// The family used for whatever has no font of its own. CoreText goes on
    /// from there to the font it has for a script.
    static let usual = "Helvetica Neue"

    static func families() -> [String] {
        (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    // MARK: Fonts

    /// CoreText's measure of weight for the usual one (400 is regular).
    private static func trait(ofWeight weight: Double) -> Double {
        let known: [(Double, Double)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23),
                                         (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]
        guard let after = known.firstIndex(where: { $0.0 >= weight }) else { return known.last!.1 }
        guard after > 0 else { return known[0].1 }
        let (low, high) = (known[after - 1], known[after])
        return low.1 + (high.1 - low.1) * (weight - low.0) / (high.0 - low.0)
    }

    private static func traits(of face: CTFontDescriptor) -> (weight: Double, slanted: Bool, condensed: Bool) {
        let all = CTFontDescriptorCopyAttribute(face, kCTFontTraitsAttribute) as? [CFString: Any] ?? [:]
        let kind = CTFontSymbolicTraits(rawValue: (all[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0)
        return ((all[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0,
                kind.contains(.traitItalic), kind.contains(.traitCondensed))
    }

    private static func nearest(of faces: [CTFontDescriptor], to piece: Order.Piece) -> CTFontDescriptor? {
        let weight = trait(ofWeight: piece.weight)
        func distance(_ face: CTFontDescriptor) -> Double {
            let its = traits(of: face)
            return abs(its.weight - weight) + (its.slanted == piece.slanted ? 0 : 0.15) + (its.condensed ? 1 : 0)
        }
        return faces.min { distance($0) < distance($1) }
    }

    private static func font(for piece: Order.Piece) -> CTFont {
        var faces: [CTFontDescriptor] = []
        if let path = piece.path {
            faces = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: path) as CFURL)
                as? [CTFontDescriptor] ?? []
        }
        for family in [piece.family, usual] where faces.isEmpty {
            guard let family else { continue }
            let wanted = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
            faces = CTFontDescriptorCreateMatchingFontDescriptors(wanted, Set([kCTFontFamilyNameAttribute]) as CFSet)
                as? [CTFontDescriptor] ?? []
        }
        guard let face = nearest(of: faces, to: piece) else {
            return CTFontCreateWithName(usual as CFString, piece.size, nil)
        }
        return CTFontCreateWithFontDescriptor(face, piece.size, nil)
    }

    // MARK: Setting

    static func set(_ order: Order) -> Answer {
        let text = NSMutableAttributedString(string: order.text)
        var start = 0
        for piece in order.pieces where piece.end > start && piece.end <= text.length {
            var looks: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font(for: piece),
                // Only the ligatures a script can't do without, so that every
                // letter stays a part of its own.
                NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
                slanted: piece.slanted,
            ]
            if piece.spacing != 0 {
                looks[NSAttributedString.Key(kCTTrackingAttributeName as String)] = piece.spacing
            }
            text.setAttributes(looks, range: NSRange(location: start, length: piece.end - start))
            start = piece.end
        }

        var answer = Answer()
        let setter = CTTypesetterCreateWithAttributedString(text)
        var at = 0
        repeat {
            var count = text.length - at
            if order.width > 0 {
                count = min(max(CTTypesetterSuggestLineBreak(setter, at, order.width), 1), count)
            }
            var line = CTTypesetterCreateLine(setter, CFRange(location: at, length: count))
            at += count
            if order.justify, at < text.length, let even = CTLineCreateJustifiedLine(line, 1, order.width) {
                line = even
            }
            add(line, to: &answer)
        } while at < text.length
        return answer
    }

    private static let slanted = NSAttributedString.Key("MSSlanted")

    private static func add(_ line: CTLine, to answer: inout Answer) {
        var drawn = Answer.Line()
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        // A line that starts with a script read from the right belongs there.
        if let first = runs.min(by: { CTRunGetStringRange($0).location < CTRunGetStringRange($1).location }) {
            drawn.rightToLeft = CTRunGetStatus(first).contains(.rightToLeft)
        }
        for run in runs {
            let count = CTRunGetGlyphCount(run), all = CFRange(location: 0, length: 0)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var places = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, all, &glyphs)
            CTRunGetPositions(run, all, &places)
            CTRunGetAdvances(run, all, &advances)
            CTRunGetStringIndices(run, all, &indices)

            let looks = CTRunGetAttributes(run) as NSDictionary
            // (The attribute is always a font; `as?` can't tell for CF types.)
            let font = looks[kCTFontAttributeName] as! CTFont
            let name = CTFontCopyPostScriptName(font) as String
            let size = CTFontGetSize(font)
            let face = answer.faces.firstIndex { $0.name == name && $0.size == size } ?? answer.faces.count
            if face == answer.faces.count {
                answer.faces.append(.init(name: name, size: size, ascent: CTFontGetAscent(font),
                                          descent: CTFontGetDescent(font), underline: -CTFontGetUnderlinePosition(font),
                                          thickness: CTFontGetUnderlineThickness(font)))
            }
            // A family without italics leans over instead.
            let leaning = looks[slanted.rawValue] as? Bool == true
                && !CTFontGetSymbolicTraits(font).contains(.traitItalic)
            var lean = CGAffineTransform(a: 1, b: 0, c: leaning ? 0.2 : 0, d: 1, tx: 0, ty: 0)
            let nowhere = name == "LastResort"
            let pictures = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)

            for i in 0..<count {
                var path = -1
                if nowhere || glyphs[i] == 0 {
                    path = -2
                } else if let outline = CTFontCreatePathForGlyph(font, glyphs[i], &lean), !outline.isEmpty {
                    let drawing = svg(outline)
                    path = answer.paths.firstIndex(of: drawing) ?? answer.paths.count
                    if path == answer.paths.count { answer.paths.append(drawing) }
                } else if pictures, advances[i].width > 0 {
                    path = -2
                }
                drawn.glyphs.append(.init(at: indices[i], x: places[i].x, y: places[i].y,
                                          width: advances[i].width, path: path, face: face))
            }
        }
        answer.lines.append(drawn)
    }

    /// An outline as the data of an SVG path, with y going up.
    private static func svg(_ outline: CGPath) -> String {
        var data = ""
        func add(_ letter: String, _ points: UnsafeMutablePointer<CGPoint>, _ count: Int) {
            data += letter
            for i in 0..<count {
                data += "\(number(points[i].x)) \(number(points[i].y)) "
            }
        }
        outline.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: add("M", points, 1)
            case .addLineToPoint: add("L", points, 1)
            case .addQuadCurveToPoint: add("Q", points, 2)
            case .addCurveToPoint: add("C", points, 3)
            case .closeSubpath: data += "Z"
            @unknown default: break
            }
        }
        return data
    }

    private static func number(_ value: CGFloat) -> String {
        let hundredths = Int((value * 100).rounded())
        return hundredths % 100 == 0 ? "\(hundredths / 100)" : "\(Double(hundredths) / 100)"
    }
}

/// The families Text can use besides the app's own, as a JSON list. The caller
/// frees the string. Returns nil at once for 0.
@_cdecl("ms_text_families")
public nonisolated func ms_text_families(_ wanted: Int32) -> UnsafeMutablePointer<CChar>? {
    autoreleasepool {
        guard wanted != 0, let data = try? JSONEncoder().encode(SystemText.families()) else { return nil }
        return strdup(String(decoding: data, as: UTF8.self))
    }
}

/// Sets a text. Takes a SystemText.Order and returns a SystemText.Answer, both
/// as JSON, or nil if it can't be done. The caller frees the string.
@_cdecl("ms_text_set")
public nonisolated func ms_text_set(_ order: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    autoreleasepool {
        guard let order,
              let wanted = try? JSONDecoder().decode(SystemText.Order.self, from: Data(String(cString: order).utf8)),
              let data = try? JSONEncoder().encode(SystemText.set(wanted)) else { return nil }
        return strdup(String(decoding: data, as: UTF8.self))
    }
}

/// Keeps the two functions above in the Release binary's export table, like
/// _cbGPUBenchKeepAlive.
public func _msSystemTextKeepAlive() -> Bool {
    ms_text_families(0) == nil && ms_text_set(nil) == nil
}
