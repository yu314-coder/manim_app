// PythonFormatter.swift — minimal, safe-by-default formatter for the
// editor buffer. Triggered by ⌥⌘L from the Code menu.
//
// What it does:
//   • Replaces leading tabs with 4 spaces (PEP 8 default).
//   • Strips trailing whitespace on every line.
//   • Collapses runs of 3+ blank lines to exactly 2.
//   • Ensures the file ends with exactly one trailing newline.
//   • Adds a single space after `#` for comments that don't have one
//     (`#foo` → `# foo`), never for a `#` inside a string.
//
// What it deliberately doesn't do:
//   • Reflow long lines, reorder imports, change quote style, or
//     touch indentation depth — anything that requires real parsing
//     can break working code on iOS where we don't ship `black`.
//   • Change anything inside a triple-quoted string, blank lines
//     included: that is the program's text, not its layout.
//
// Round-trips on its own output.
import Foundation

nonisolated enum PythonFormatter {
    static func format(_ source: String) -> String {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }

        var result: [String] = []
        var openString: Character? = nil  // " or ' of the triple quotes a line starts in
        var blankRun = 0

        for original in lines {
            let startsInString = openString != nil
            let scanned = scan(Array(original), openString: openString)
            openString = scanned.openString
            if startsInString {
                result.append(original)
                blankRun = 0
                continue
            }

            // `#foo` → `# foo`; not `#!`, a row of `#`, or the markers
            // `#:` and `#%%`.
            var chars = Array(original)
            if let comment = scanned.comment, comment + 1 < chars.count,
               ![" ", "\t", "#", "!", ":", "%"].contains(chars[comment + 1]) {
                chars.insert(" ", at: comment + 1)
            }
            // Leading tabs → 4 spaces. Only the indentation; tabs INSIDE
            // a line are too risky to touch.
            let indentation = chars.prefix { $0 == " " || $0 == "\t" }
            var line = indentation.map { $0 == "\t" ? "    " : " " }.joined()
                + String(chars.dropFirst(indentation.count))
            // Trailing whitespace, unless a string that opened here goes on.
            if openString == nil {
                while let last = line.last, last == " " || last == "\t" { line.removeLast() }
            }

            // At most 2 blank lines in a row, none at the top.
            blankRun = line.isEmpty ? blankRun + 1 : 0
            if line.isEmpty, blankRun > 2 || result.isEmpty { continue }
            result.append(line)
        }
        // Exactly one newline at the end.
        if openString == nil {
            while result.last == "" { result.removeLast() }
        }
        return result.joined(separator: "\n") + "\n"
    }

    /// For each line, whether it starts inside a triple-quoted string.
    static func linesInsideStrings(_ lines: [String]) -> [Bool] {
        var openString: Character? = nil
        return lines.map { line in
            let inside = openString != nil
            openString = scan(Array(line), openString: openString).openString
            return inside
        }
    }

    // MARK: helpers

    /// Reads one line that starts inside the triple-quoted string
    /// `openString` (nil: outside any). Returns the one it ends in, and
    /// where its comment starts.
    private static func scan(_ chars: [Character],
                             openString: Character?) -> (openString: Character?, comment: Int?) {
        var state = openString
        var i = 0
        func isTriple(_ quote: Character) -> Bool {
            i + 2 < chars.count && chars[i] == quote && chars[i + 1] == quote && chars[i + 2] == quote
        }
        while i < chars.count {
            if let quote = state {
                if chars[i] == "\\" { i += 2; continue }
                if isTriple(quote) { state = nil; i += 3 } else { i += 1 }
            } else if chars[i] == "#" {
                return (nil, i)
            } else if chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]
                if isTriple(quote) { state = quote; i += 3; continue }
                // A string on one line: skip past its end.
                i += 1
                while i < chars.count, chars[i] != quote { i += chars[i] == "\\" ? 2 : 1 }
                i += 1
            } else {
                i += 1
            }
        }
        return (state, nil)
    }
}
