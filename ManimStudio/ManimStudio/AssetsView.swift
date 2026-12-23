// AssetsView.swift — the Assets tab: the files in Documents/Assets, which a
// scene loads by name. Import them, sort them into folders, look at them, put
// them in the scene. The Files app shows the same folder (UIFileSharingEnabled
// in Info.plist), so files can also come and go there.
import SwiftUI
import QuickLook
import QuickLookThumbnailing
import UIKit

struct AssetsView: View {
    @ObservedObject private var theme = ThemeManager.shared   // accent → live retint
    @Environment(\.scenePhase) private var phase
    @State private var entries: [Entry] = []
    @State private var currentDir = AssetImport.folder
    @State private var showImporter = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var openURL: URL?
    @State private var shareURL: URL?
    @State private var toDelete: Entry?
    @State private var problem: Problem?

    struct Entry: Identifiable, Hashable {
        let url: URL
        let isDir: Bool
        let size: Int64
        let modified: Date
        var id: URL { url }
        var name: String { url.lastPathComponent }
        var icon: String {
            if isDir { return "folder.fill" }
            switch url.pathExtension.lowercased() {
            case "png", "jpg", "jpeg", "webp", "gif", "heic", "bmp": return "photo"
            case "mp4", "mov", "m4v", "webm":           return "film"
            case "mp3", "wav", "m4a", "aac", "flac", "ogg": return "music.note"
            case "ttf", "otf", "woff", "woff2":         return "textformat"
            case "py":                                  return "chevron.left.forwardslash.chevron.right"
            case "tex":                                 return "function"
            case "json", "yml", "yaml", "toml":         return "doc.text"
            case "svg":                                 return "scribble"
            default:                                    return "doc"
            }
        }
    }

    private struct Problem {
        let title: String
        let detail: String
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Assets").font(.system(size: 28, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    actionBtn(icon: "square.and.arrow.down", label: "Import") { showImporter = true }
                    actionBtn(icon: "folder.badge.plus", label: "New Folder") { showNewFolder = true }
                }

                let crumbs = Self.crumbs(to: currentDir)
                if crumbs.count > 1 { breadcrumbs(crumbs) }

                Text("Your scene finds these files by name, for example ImageMobject(\"\(example(in: crumbs))\"). In the Files app they are in \((["\(Self.device)", "ManimStudio"] + crumbs.map(\.name)).joined(separator: " › ")).")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)

                if entries.isEmpty {
                    emptyState
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
                        ForEach(entries) { tile($0) }
                    }
                }
            }
            .padding(16)
        }
        .background(
            LinearGradient(colors: [Theme.bgPrimary, Theme.bgSecondary],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .onAppear { reload() }
        // Back from the Files app, maybe with new files.
        .onChange(of: phase) { _, phase in
            if phase == .active { reload() }
        }
        .background(DocumentPicker(isPresented: $showImporter, onPick: importFiles))
        .quickLookPreview($openURL, in: entries.filter { !$0.isDir }.map(\.url))
        .alert("New folder", isPresented: $showNewFolder) {
            TextField("Folder name", text: $newFolderName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Create") { createFolder() }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        } message: {
            Text("Created inside the current location.")
        }
        .alert(toDelete?.isDir == true ? "Delete this folder?" : "Delete this file?",
               isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
               presenting: toDelete) { entry in
            Button("Delete", role: .destructive) { delete(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("\(entry.name)\(entry.isDir ? " and everything in it" : "") will be deleted. This can't be undone.")
        }
        .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil },
                                                          set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem?.detail ?? "")
        }
        .sheet(item: Binding(
            get: { shareURL.map { Identified(url: $0) } },
            set: { shareURL = $0?.url }
        )) { item in
            ShareSheet(items: [item.url])
        }
    }

    // MARK: subviews

    private typealias Crumb = (name: String, url: URL)

    private func breadcrumbs(_ crumbs: [Crumb]) -> some View {
        let path = HStack(spacing: 4) {
            ForEach(crumbs.indices, id: \.self) { i in
                let crumb = crumbs[i]
                let isLast = i == crumbs.count - 1
                Button { show(crumb.url) } label: {
                    Text(crumb.name)
                        .font(.system(size: 12, weight: isLast ? .bold : .regular))
                        .foregroundStyle(isLast ? Theme.textPrimary : Theme.textSecondary)
                        .lineLimit(1)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !isLast {
                    Image(systemName: "chevron.right").font(.system(size: 8))
                        .foregroundStyle(Theme.textDim)
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            path.fixedSize()
            // Deep down, the folder you are in is the one to see. (With the
            // scroll view alone, a short path would stick to the right too.)
            ScrollView(.horizontal) { path }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 36)).foregroundStyle(Theme.textDim)
            Text("Empty folder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text("Tap Import to add pictures, sounds, fonts and other files from iCloud Drive or this \(Self.isPhone ? "iPhone" : "iPad").")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textDim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    private func tile(_ entry: Entry) -> some View {
        Button { open(entry) } label: {
            VStack(spacing: 8) {
                AssetThumbnail(entry: entry)
                Text(entry.name).font(.system(size: 11))
                    .foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(entry.isDir ? "Folder" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
            }
            .glassCard(padding: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .contextMenu {
            if entry.isDir {
                Button { open(entry) } label: { Label("Open", systemImage: "folder") }
            } else {
                Button { open(entry) } label: { Label("Quick Look", systemImage: "eye") }
                Button { insert(entry) } label: {
                    Label("Insert into Editor", systemImage: "text.insert")
                }
                Button { shareURL = entry.url } label: { Label("Share", systemImage: "square.and.arrow.up") }
            }
            Divider()
            Button(role: .destructive) { toDelete = entry } label: { Label("Delete…", systemImage: "trash") }
        }
    }

    private func actionBtn(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11))
                Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1).fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Theme.signatureGradient))
        }
        .buttonStyle(.plain)
    }

    private static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private static var device: String { isPhone ? "On My iPhone" : "On My iPad" }

    /// How a script names a picture in the folder on show: a subfolder is
    /// part of the name.
    private func example(in crumbs: [Crumb]) -> String {
        let picture = entries.first { !$0.isDir && ["png", "jpg", "jpeg"].contains($0.url.pathExtension.lowercased()) }
        return (crumbs.dropFirst().map(\.name) + [picture?.name ?? "photo.png"]).joined(separator: "/")
    }

    // MARK: files

    private static func crumbs(to folder: URL) -> [Crumb] {
        let root = AssetImport.folder
        var crumbs: [Crumb] = [(name: "Assets", url: root)]
        let below = folder.standardizedFileURL.pathComponents
            .dropFirst(root.standardizedFileURL.pathComponents.count)
        for name in below {
            crumbs.append((name, crumbs[crumbs.count - 1].url.appendingPathComponent(name, isDirectory: true)))
        }
        return crumbs
    }

    private func show(_ folder: URL) {
        currentDir = folder
        reload()
    }

    private func open(_ entry: Entry) {
        if entry.isDir { show(entry.url) } else { openURL = entry.url }
    }

    private func reload() {
        // The folder on show may have been deleted in the Files app.
        if !FileManager.default.fileExists(atPath: currentDir.path) { currentDir = AssetImport.folder }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: currentDir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        entries = urls.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return Entry(url: url, isDir: values?.isDirectory == true, size: Int64(values?.fileSize ?? 0),
                         modified: values?.contentModificationDate ?? .distantPast)
        }
        .sorted {
            $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func importFiles(_ files: [URL]) {
        let folder = currentDir
        Task {
            // A video can be big, and the disk full.
            let failed = await Task.detached {
                files.compactMap { file -> String? in
                    do {
                        _ = try AssetImport.copy(file, to: folder)
                        return nil
                    } catch {
                        return "\(file.lastPathComponent): \(error.localizedDescription)"
                    }
                }
            }.value
            reload()
            if !failed.isEmpty {
                problem = Problem(title: failed.count == 1 ? "A file wasn't imported" : "\(failed.count) files weren't imported",
                                  detail: failed.prefix(5).joined(separator: "\n"))
            }
        }
    }

    /// Puts code that uses the file where the cursor is.
    private func insert(_ entry: Entry) {
        Task {
            do {
                let code = try await Task.detached { try AssetImport.code(using: entry.url) }.value
                NotificationCenter.default.post(name: .editorInsertCode, object: nil, userInfo: ["code": code])
            } catch {
                problem = Problem(title: "\(entry.name) can't be used in a scene", detail: error.localizedDescription)
            }
        }
    }

    private func createFolder() {
        let name = newFolderName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        newFolderName = ""
        // One that starts with a dot would never be seen again.
        guard !name.isEmpty, !name.hasPrefix(".") else { return }
        do {
            try FileManager.default.createDirectory(at: AssetImport.unused(name, in: currentDir),
                                                    withIntermediateDirectories: true)
        } catch {
            problem = Problem(title: "The folder wasn't created", detail: error.localizedDescription)
        }
        reload()
    }

    private func delete(_ entry: Entry) {
        do {
            try FileManager.default.removeItem(at: entry.url)
        } catch {
            problem = Problem(title: "\(entry.name) wasn't deleted", detail: error.localizedDescription)
        }
        reload()
    }
}

/// What a file looks like, for the kinds Quick Look knows; an icon for others.
private struct AssetThumbnail: View {
    let entry: AssetsView.Entry
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Theme.bgTertiary
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: entry.icon)
                    .font(.system(size: 28))
                    .foregroundStyle(Theme.accentPrimary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 80)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: entry) {
            guard !entry.isDir else { return }
            let request = QLThumbnailGenerator.Request(
                fileAt: entry.url, size: CGSize(width: 160, height: 80), scale: scale,
                representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
    }
}

private struct Identified: Identifiable {
    let url: URL
    var id: URL { url }
}
