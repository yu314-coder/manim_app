// SceneDetector.swift — the scenes a script defines, for the scene menu and
// the Scene Outline. Goes by the same rule as the render wrapper in
// PythonRuntime.swift: a class that comes from one of manim's scene classes,
// also by way of the script's own classes, has a construct() to render, and
// a name that doesn't start with an underscore.
import Foundation

enum SceneDetector {
    struct Scene: Hashable, Identifiable {
        let name: String
        /// Line of the `class` statement, from 1.
        let line: Int
        var id: String { name }
    }

    static func detect(in source: String) -> [String] {
        scenes(in: source).map(\.name)
    }

    /// The scenes, in the order they are written.
    static func scenes(in source: String) -> [Scene] {
        let classes = classes(in: source)
        let byName = Dictionary(classes.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })

        func isScene(_ base: String, _ seen: Set<String>) -> Bool {
            guard let own = byName[base] else { return base.contains("Scene") }
            guard !seen.contains(base) else { return false }
            return own.bases.contains { isScene($0, seen.union([base])) }
        }
        func hasConstruct(_ base: String, _ seen: Set<String>) -> Bool {
            // An imported class that isn't manim's may have its own.
            guard let own = byName[base] else { return base.contains("Scene") && !manimScenes.contains(base) }
            guard !seen.contains(base) else { return false }
            return own.hasConstruct || own.bases.contains { hasConstruct($0, seen.union([base])) }
        }
        return classes.compactMap { c in
            guard !c.name.hasPrefix("_"), byName[c.name]?.line == c.line,
                  isScene(c.name, []), hasConstruct(c.name, []) else { return nil }
            return Scene(name: c.name, line: c.line)
        }
    }

    /// manim's own scene classes: their construct() does nothing.
    private static let manimScenes: Set<String> = [
        "Scene", "MovingCameraScene", "ThreeDScene", "SpecialThreeDScene",
        "ZoomedScene", "VectorScene", "LinearTransformationScene",
    ]

    private struct Class {
        let name: String
        let bases: [String]
        let line: Int
        let hasConstruct: Bool
    }

    private static let statement = try? NSRegularExpression(
        pattern: #"^[ \t]*class\s+([\p{L}_]\w*)\s*(?:\(([^)]*)\))?\s*:"#)
    private static let construct = try? NSRegularExpression(
        pattern: #"^[ \t]+(?:(?:async[ \t]+)?def[ \t]+construct\b|construct[ \t]*=)"#)

    private static func classes(in source: String) -> [Class] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Code quoted in a string isn't code.
        let quoted = PythonFormatter.linesInsideStrings(lines)

        func indent(_ line: String) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }
        func isCode(_ i: Int) -> Bool {
            guard !quoted[i], let first = lines[i].first(where: { $0 != " " && $0 != "\t" }) else { return false }
            return first != "#"
        }
        func matches(_ re: NSRegularExpression?, _ text: String) -> NSTextCheckingResult? {
            re?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        }
        // Inside a function or another class it isn't a name of the script's.
        func isNested(_ i: Int) -> Bool {
            var level = indent(lines[i])
            var j = i - 1
            while level > 0, j >= 0 {
                if isCode(j), indent(lines[j]) < level {
                    level = indent(lines[j])
                    let text = lines[j].drop { $0 == " " || $0 == "\t" }
                    if text.hasPrefix("def ") || text.hasPrefix("async def ") || text.hasPrefix("class ") { return true }
                }
                j -= 1
            }
            return false
        }

        var found: [Class] = []
        for i in lines.indices where isCode(i) && lines[i].contains("class") {
            // The list of base classes can go on over the next lines.
            let header = lines[i..<min(i + 12, lines.count)].joined(separator: "\n")
            guard let m = matches(statement, header), let name = Range(m.range(at: 1), in: header),
                  !isNested(i) else { continue }
            let bases = Range(m.range(at: 2), in: header).map { range in
                header[range].split(separator: ",").compactMap { part -> String? in
                    let base = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    // metaclass=… isn't a base; manim.Scene is Scene.
                    return base.isEmpty || base.contains("=") ? nil : base.components(separatedBy: ".").last
                }
            } ?? []
            // Its body: from the line after the header's to the first one
            // that is indented no deeper than `class`.
            let headerLines = header[Range(m.range, in: header)!].filter { $0 == "\n" }.count
            let body = lines.indices.dropFirst(i + 1 + headerLines).lazy.filter(isCode)
                .prefix { indent(lines[$0]) > indent(lines[i]) }
            let hasConstruct = body.contains { matches(construct, lines[$0]) != nil }
            found.append(Class(name: String(header[name]), bases: bases, line: i + 1, hasConstruct: hasConstruct))
        }
        return found
    }
}
