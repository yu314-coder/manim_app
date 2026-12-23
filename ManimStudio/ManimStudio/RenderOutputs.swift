// RenderOutputs.swift — the renders in Documents/ToolOutputs: which files
// there are results, and the only code that deletes any of them.
//
//   manim_<id>/      a Final render. Kept until the user deletes it.
//   preview_<id>/    a Preview. Only the newest few are kept.
//   chart_<id>.png   a chart a script showed with matplotlib; .html if with
//                    plotly. picture_<id>.png: Pillow's Image.show().
//
// A run's folder also holds what manim worked with: a clip for every
// animation, each text and formula as an SVG. None of that is a result, and
// `tidy` clears it away once the run is over.
import Foundation

nonisolated struct RenderItem: Identifiable, Hashable, Sendable {
    let url: URL
    let kind: RenderOutputs.Kind
    /// Made with Preview rather than Render.
    let isPreview: Bool
    let modified: Date
    let size: Int64

    var id: URL { url }
    var name: String { url.lastPathComponent }

    var icon: String {
        switch kind {
        case .video: return "film"
        case .image: return "photo"
        case .page:  return "globe"
        }
    }

    /// "Today 14:32 · 12.4 MB"
    var subtitle: String {
        let time = modified.formatted(date: .omitted, time: .shortened)
        let day: String
        if Calendar.current.isDateInToday(modified) {
            day = "Today"
        } else if Calendar.current.isDateInYesterday(modified) {
            day = "Yesterday"
        } else {
            day = modified.formatted(.dateTime.day().month(.abbreviated))
        }
        return "\(day) \(time) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
    }
}

nonisolated enum RenderOutputs {
    enum Kind: Sendable { case video, image, page }

    /// How many Preview runs stay on disk.
    private static let previewsKept = 5

    /// Folders of manim's own work files.
    private static let workFolders: Set<String> = [
        "partial_movie_files", "texts", "Tex", "cjk_text", "fontcache", "__pycache__",
    ]

    static var folder: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("ToolOutputs", isDirectory: true)
    }

    /// What a file is to the user, or nil for one that isn't a result.
    static func kind(of url: URL) -> Kind? {
        let name = url.lastPathComponent
        if name.hasPrefix(".") || name.hasPrefix("_") || name.hasPrefix("uncached_") { return nil }
        switch url.pathExtension.lowercased() {
        case "mp4", "mov", "m4v", "webm":           return .video
        case "gif", "png", "jpg", "jpeg", "webp":   return .image
        case "html":                                return .page
        default:                                    return nil
        }
    }

    /// The video a page made with the HTML format plays. It lies beside the
    /// page. Nil for a chart, or a page without its video.
    static func video(of page: URL) -> URL? {
        guard kind(of: page) == .page else { return nil }
        let video = page.deletingPathExtension().appendingPathExtension("mp4")
        return FileManager.default.fileExists(atPath: video.path) ? video : nil
    }

    /// The file as the terminal knows it, where ~ is the app's Documents.
    static func terminalPath(of url: URL) -> String {
        guard let folder else { return url.path }
        let home = folder.deletingLastPathComponent().resolvingSymlinksInPath().path
        let path = url.resolvingSymlinksInPath().path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: listing

    /// Every result of the runs that began before `date`, newest first.
    static func all(before date: Date = .distantFuture) -> [RenderItem] {
        guard let folder else { return [] }
        var found: [RenderItem] = []
        for entry in contents(of: folder) {
            guard created(entry) < date else { continue }
            let isPreview = entry.lastPathComponent.hasPrefix("preview_")
            for url in isFolder(entry) ? files(in: entry) : [entry] {
                guard let kind = kind(of: url),
                      let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let size = v.fileSize, size > 0
                else { continue }
                found.append(RenderItem(url: url, kind: kind, isPreview: isPreview,
                                        modified: v.contentModificationDate ?? .distantPast,
                                        size: Int64(size)))
            }
        }
        return found.sorted { $0.modified > $1.modified }
    }

    // MARK: deleting

    static func delete(_ item: RenderItem) {
        try? FileManager.default.removeItem(at: item.url)
        if let run = runFolder(of: item.url) { tidy(run: run) }
    }

    /// Deletes every render that began before `date`. The other files in
    /// ToolOutputs (the font set-up, a running render's own) aren't renders
    /// and stay.
    static func deleteAll(before date: Date) {
        guard let folder else { return }
        for item in all(before: date) {
            try? FileManager.default.removeItem(at: item.url)
        }
        for run in contents(of: folder) where isRun(run) && created(run) < date {
            try? FileManager.default.removeItem(at: run)
        }
    }

    /// Clears away what the runs that began before `date` have left over,
    /// and all but the newest previews. A Final render's results are never
    /// touched.
    static func tidy(before date: Date) {
        guard let folder else { return }
        let runs = contents(of: folder).filter { isRun($0) && created($0) < date }
        let previews = runs.filter { $0.lastPathComponent.hasPrefix("preview_") }
            .sorted { created($0) > created($1) }
        let old = Set(previews.dropFirst(previewsKept))
        for run in runs {
            if old.contains(run) {
                try? FileManager.default.removeItem(at: run)
            } else {
                tidy(run: run)
            }
        }
    }

    private static func tidy(run: URL) {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: run, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var kept = 0
        for case let url as URL in walker {
            if isFolder(url) {
                if workFolders.contains(url.lastPathComponent) {
                    walker.skipDescendants()
                    try? fm.removeItem(at: url)
                }
                continue
            }
            let name = url.lastPathComponent
            // The preview's player page, a file whose writing was broken
            // off, and the sound manim mixes before it goes in the video.
            let soundOfVideo = url.pathExtension == "wav"
                && ["mp4", "mov", "webm"].contains {
                    fm.fileExists(atPath: url.deletingPathExtension().appendingPathExtension($0).path)
                }
            if name.hasPrefix(".") || name == "_preview_player.html" || soundOfVideo {
                try? fm.removeItem(at: url)
            } else {
                kept += 1
            }
        }
        if kept == 0 { try? fm.removeItem(at: run) }
    }

    // MARK: files

    private static func isRun(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return (name.hasPrefix("manim_") || name.hasPrefix("preview_")) && isFolder(url)
    }

    private static func runFolder(of url: URL) -> URL? {
        var parent = url.deletingLastPathComponent()
        while parent.pathComponents.count > 1 {
            if isRun(parent), parent.deletingLastPathComponent().lastPathComponent == "ToolOutputs" { return parent }
            parent.deleteLastPathComponent()
        }
        return nil
    }

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles])) ?? []
    }

    /// The files below `folder`, without manim's work folders.
    private static func files(in folder: URL) -> [URL] {
        if workFolders.contains(folder.lastPathComponent) { return [] }
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walker {
            if !isFolder(url) {
                found.append(url)
            } else if workFolders.contains(url.lastPathComponent) {
                walker.skipDescendants()
            }
        }
        return found
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private static func created(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
    }
}
