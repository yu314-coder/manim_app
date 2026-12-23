// HistoryView.swift — the History tab: every render on disk with a thumbnail,
// newest first. Tap one to watch it, share it, drag it into another app, or
// delete it.
import SwiftUI
import UIKit
import QuickLook

struct HistoryView: View {
    @ObservedObject private var theme = ThemeManager.shared   // accent → live retint
    @ObservedObject private var library = RenderLibraryStore.shared
    @ObservedObject private var thumbs = RenderThumbnailCache.shared
    @State private var openURL: URL? = nil
    @State private var shareURL: URL? = nil
    @State private var confirmDelete: RenderItem? = nil
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Render History").font(.system(size: 22, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    if !library.items.isEmpty {
                        Text("\(library.items.count) \(library.items.count == 1 ? "file" : "files") · \(ByteCountFormatter.string(fromByteCount: library.totalSize, countStyle: .file))")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
                Button { confirmClear = true } label: {
                    Label("Delete All", systemImage: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Theme.error))
                }
                .buttonStyle(.plain)
                .opacity(library.items.isEmpty ? 0.35 : 1)
                .disabled(library.items.isEmpty)
            }

            if library.items.isEmpty && !library.scanned {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 48))
                        .foregroundStyle(Theme.textDim)
                    Text("No renders yet")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    Text("Hit Render or Preview to start")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textDim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(library.items) { row($0) }
                        Text("Final renders stay until you delete them. Of the previews, only the latest few are kept.")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textDim)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 8)
                    }
                }
            }
        }
        .padding(16)
        .background(Theme.bgPrimary)
        // Files can also come and go in the Files app.
        .onAppear { library.refresh() }
        .sheet(item: Binding(
            get: { shareURL.map { ShareItem(url: $0) } },
            set: { shareURL = $0?.url }
        )) { item in
            ShareSheet(items: [item.url])
        }
        // Quick Look plays videos and GIFs and shows pictures, whatever the
        // render made.
        .quickLookPreview($openURL, in: library.items.filter { $0.kind != .page }.map(\.url))
        .alert("Delete this render?",
               isPresented: Binding(get: { confirmDelete != nil },
                                    set: { if !$0 { confirmDelete = nil } }),
               presenting: confirmDelete) { item in
            Button("Delete", role: .destructive) { library.delete(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("\(item.name) will be deleted. This can't be undone.")
        }
        .alert("Delete every render?", isPresented: $confirmClear) {
            Button("Delete All", role: .destructive) { library.deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(library.items.count) \(library.items.count == 1 ? "file" : "files") will be deleted. This can't be undone.")
        }
    }

    private func row(_ item: RenderItem) -> some View {
        HStack(spacing: 12) {
            Button { open(item) } label: {
                HStack(spacing: 12) {
                    thumbnail(item)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1).truncationMode(.middle)
                        Text(item.subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if item.isPreview {
                            Text("PREVIEW")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Capsule().fill(Theme.bgTertiary))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.name), \(item.subtitle)")
            .accessibilityHint(item.kind == .page ? "Shares the page" : "Opens the render")

            iconBtn("square.and.arrow.up", "Share \(item.name)") { shareURL = item.url }
            iconBtn("trash", "Delete \(item.name)") { confirmDelete = item }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.bgSecondary))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.borderSubtle, lineWidth: 1))
        // Drag a finished render straight out to Keynote / Notes / Files /
        // Mail — a file-backed item provider so the receiving app gets the
        // actual video/image, not just a URL string.
        .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
        .hoverEffect(.lift)   // trackpad: shows the row is grabbable
    }

    /// A web page (an HTML export, a chart) opens where pages do; the rest
    /// in Quick Look.
    private func open(_ item: RenderItem) {
        if item.kind == .page { shareURL = item.url } else { openURL = item.url }
    }

    private func thumbnail(_ item: RenderItem) -> some View {
        ZStack {
            Color.black
            if let image = thumbs.image(for: item.url) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: item.icon)
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.accentPrimary)
            }
            if item.kind == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(5)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(3)
            }
        }
        .frame(width: 86, height: 50)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.borderSubtle, lineWidth: 1))
        .onAppear { thumbs.request(for: item.url) }
    }

    private func iconBtn(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.bgTertiary))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// Wraps a URL so .sheet(item:) can identify it.
private struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

/// UIActivityViewController bridge for the share sheet.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    /// Called when the sheet is done with; true when something was shared,
    /// false when it was put away.
    var onFinish: ((Bool) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let onFinish {
            vc.completionWithItemsHandler = { _, completed, _, _ in onFinish(completed) }
        }
        return vc
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
