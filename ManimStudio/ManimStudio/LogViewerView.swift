// LogViewerView.swift — in-app text viewer for the crash/render log.
// Shown from Settings → Diagnostics → "View log" and by Show Log in the
// Help menu and the command palette. Auto-tails when the
// log changes while the view is open so the user sees live render
// output without leaving the screen.
import SwiftUI

struct LogViewerView: View {
    let url: URL

    @State private var contents: String = ""
    @State private var lineCount: Int = 0
    /// Only the end of the log is shown.
    @State private var shortened = false
    @State private var sizeBytes: Int64 = 0
    @State private var autoScroll = true
    @State private var query = ""
    @State private var refreshTimer: Timer?

    var body: some View {
        VStack(spacing: 0) {
            // Header row — file stats + controls.
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    Text("\(shortened ? "last " : "")\(lineCount) lines · \(formattedSize)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Tail", isOn: $autoScroll)
                    .toggleStyle(.button)
                    .controlSize(.small)
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Reload")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Theme.bgSecondary)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    Text(contents.isEmpty ? "The log is empty." : filtered)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                        .id("end")  // anchor for autoscroll
                }
                .background(Theme.bgPrimary)
                .onChange(of: contents) { _, _ in
                    if autoScroll {
                        withAnimation(.linear(duration: 0.1)) {
                            proxy.scrollTo("end", anchor: .bottom)
                        }
                    }
                }
                .onAppear {
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
        }
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Filter lines…")
        .onAppear {
            reload()
            // Tail every 0.8 s while the view is visible. Cheap — we
            // only re-read when mtime changes.
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { _ in
                reloadIfChanged()
            }
        }
        .onDisappear {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private var filtered: String {
        guard !query.isEmpty else { return contents }
        let q = query.lowercased()
        return contents
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.lowercased().contains(q) }
            .joined(separator: "\n")
    }

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    private var lastModified: Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            ?? .distantPast
    }
    @State private var lastSeenMTime: Date = .distantPast

    private func reload() {
        // Cap to last ~256 KB so a 5 MB log doesn't freeze the
        // SwiftUI Text. Tail is what matters for live diagnosis.
        let tail = (try? readTail(of: url, bytes: 256 * 1024)) ?? (text: "", cut: false)
        contents = tail.text
        shortened = tail.cut
        lineCount = tail.text.isEmpty ? 0 : tail.text.split(separator: "\n", omittingEmptySubsequences: false).count
        sizeBytes = Int64(((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0))
        lastSeenMTime = lastModified
    }

    private func reloadIfChanged() {
        let mtime = lastModified
        if mtime != lastSeenMTime { reload() }
    }

    /// Read the last `bytes` of `url`. Avoids loading multi-MB logs
    /// into memory at once; we want the tail only.
    private func readTail(of url: URL, bytes: Int) throws -> (text: String, cut: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let total = (try? handle.seekToEnd()) ?? 0
        let want = UInt64(bytes)
        let start = total > want ? total - want : 0
        try handle.seek(toOffset: start)
        var data = (try handle.readToEnd()) ?? Data()
        // Cut mid-line, and maybe in the middle of a character: drop that line.
        if start > 0, let end = data.firstIndex(of: 0x0A) { data = data[data.index(after: end)...] }
        return (Self.readable(String(decoding: data, as: UTF8.self)), start > 0)
    }

    /// The log is what went to the terminal. Here without its colour codes,
    /// and with a progress bar's line as it was in the end.
    private static func readable(_ log: String) -> String {
        log.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)",
                                 with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "\r").last { !$0.allSatisfy(\.isWhitespace) } ?? "" }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }
}
