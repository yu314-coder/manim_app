// EditorPane.swift — code editor panel hosting Monaco in WKWebView.
import PhotosUI
import SwiftUI

struct EditorPane: View {
    @ObservedObject private var theme = ThemeManager.shared   // accent → live retint
    @Binding var source: String
    @Binding var renderError: RenderError?
    /// Shows the render log, where it isn't in view (a phone).
    var onShowLog: (() -> Void)?
    /// Monaco's 13 until the menu picks another; kept between launches.
    @AppStorage("editor_font_size") private var fontSize: Double = 13
    @State private var monaco = MonacoController()

    @State private var showStructure = false
    @State private var showFilePicker = false
    @State private var showPhotoPicker = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var pictureProblem: String?
    @ObservedObject private var editedFile = EditedFile.shared
    @ObservedObject private var sceneFile = SceneFile.shared

    var body: some View {
        VStack(spacing: 0) {
            // Title bar — only the three keep-buttons + font size, all wired.
            HStack(spacing: 8) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 11)).foregroundStyle(Theme.accentPrimary)
                // The title gives way first in a narrow column (the iPhone
                // Duo opened flat): gone rather than "C…r".
                ViewThatFits(in: .horizontal) {
                    Text(editedFile.url != nil ? editedFile.displayName : sceneFile.title(for: source) ?? "Code Editor")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Color.clear.frame(width: 0, height: 0)
                }
                Spacer()

                // Open — a .py file from Files, iCloud or another app
                // (SceneFileActions). The title shows the file's name.
                toolBtn("folder", "Open file") {
                    NotificationCenter.default.post(name: .menuFileOpen, object: nil)
                }

                // Copies a picture to Assets and adds the code that shows it.
                Menu {
                    Button { showPhotoPicker = true } label: {
                        Label("Photo Library…", systemImage: "photo.on.rectangle")
                    }
                    Button { showFilePicker = true } label: { Label("Files…", systemImage: "folder") }
                } label: {
                    toolIcon("photo.badge.plus")
                }
                .buttonStyle(.plain)
                .help("Insert a picture")
                .accessibilityLabel("Insert a picture")

                // Search — opens Monaco's built-in find widget.
                toolBtn("magnifyingglass", "Find (⌘F)") {
                    monaco.showFind()
                }

                // The scenes in the code; tapping one goes to its line.
                toolBtn("list.bullet.indent", "Scene Outline") {
                    showStructure.toggle()
                }
                .popover(isPresented: $showStructure, arrowEdge: .top) {
                    structurePopover
                        .presentationCompactAdaptation(.popover)
                }

                // The list in Help.
                toolBtn("keyboard", "Keyboard shortcuts (⇧⌘K)") {
                    NotificationCenter.default.post(name: .menuHelpShortcuts, object: nil)
                }

                Menu {
                    ForEach([10, 12, 13, 14, 16, 18, 20, 24], id: \.self) { sz in
                        Button("\(sz)px") { fontSize = Double(sz) }
                    }
                } label: {
                    Text("\(Int(fontSize))px")
                        .font(.system(size: 11))
                        .lineLimit(1).fixedSize()
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgTertiary))
                }
                .help("Editor font size")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.bgSecondary)
            .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)

            // A file the terminal opened (cmd edit): saved as you
            // type; Done brings the scene back.
            if editedFile.url != nil {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11)).foregroundStyle(Theme.accentPrimary)
                    Text("Editing \(editedFile.displayName) — saved as you type")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Done") { editedFile.close() }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accentPrimary)
                        .buttonStyle(.borderless)
                        .help("Save the file and show your scene again")
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.bgTertiary)
                .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)
            }

            if let renderError { errorBar(renderError) }

            // Editor body — Monaco in WKWebView.
            ZStack {
                MonacoEditor(text: $source, fontSize: CGFloat(fontSize), controller: monaco)
            }
            .background(Theme.bgPrimary)
            // SwiftUI doesn't always call MonacoEditor.updateUIView when
            // only the binding's value changes (the representable itself
            // is unchanged), so a Gallery load could leave the previous
            // code on screen while the new code was what got rendered.
            // Push it here.
            .onChange(of: source) { _, newValue in monaco.showText(newValue) }
            // Likewise the size menu's choice.
            .onChange(of: fontSize) { _, size in monaco.setFontSize(CGFloat(size)) }
        }
        .background(Theme.bgPrimary)
        .background(
            DocumentPicker(isPresented: $showFilePicker, contentTypes: [.image], allowsMultiple: false) { urls in
                if let url = urls.first { insertPicture(url) }
            }
        )
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickedPhoto, matching: .images)
        .onChange(of: pickedPhoto) { _, photo in
            guard let photo else { return }
            pickedPhoto = nil
            insertPhoto(photo)
        }
        .alert("The picture couldn't be added", isPresented: Binding(get: { pictureProblem != nil },
                                                                     set: { if !$0 { pictureProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pictureProblem ?? "")
        }
        // Menu-bar (Magic Keyboard) editor actions — these forward to
        // Monaco's built-in command IDs via the controller's runAction.
        .onReceive(NotificationCenter.default.publisher(for: .menuEditFind))
            { _ in monaco.runAction("actions.find") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditFindReplace))
            { _ in monaco.runAction("editor.action.startFindReplaceAction") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditComment))
            { _ in monaco.runAction("editor.action.commentLine") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditIndent))
            { _ in monaco.runAction("editor.action.indentLines") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditOutdent))
            { _ in monaco.runAction("editor.action.outdentLines") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditMoveUp))
            { _ in monaco.runAction("editor.action.moveLinesUpAction") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditMoveDown))
            { _ in monaco.runAction("editor.action.moveLinesDownAction") }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditDuplicate))
            { _ in monaco.runAction("editor.action.copyLinesDownAction") }
        // Only spacing: blank lines, trailing spaces, tabs. Monaco has no
        // formatter for Python, and black isn't bundled.
        .onReceive(NotificationCenter.default.publisher(for: .menuEditFormat))
            { _ in monaco.reformat(PythonFormatter.format) }
        .onReceive(NotificationCenter.default.publisher(for: .menuEditTriggerSuggest))
            { _ in monaco.runAction("editor.action.triggerSuggest") }
    }

    /// What the last render ended in. Tapping it goes to the line.
    private func errorBar(_ error: RenderError) -> some View {
        HStack(spacing: 8) {
            Button {
                if let line = error.line { monaco.goToLine(line) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(Theme.error)
                    Text((error.line.map { "Line \($0): " } ?? "") + error.message)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(error.line == nil ? "" : "Go to the line")
            if let onShowLog {
                Button("Log", action: onShowLog)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accentPrimary)
                    .buttonStyle(.borderless)
            }
            Button { renderError = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Theme.error.opacity(0.14))
        .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)
    }

    // MARK: pictures

    private func insertPicture(_ file: URL) {
        Task {
            do {
                let code = try await Task.detached { try AssetImport.code(using: file) }.value
                NotificationCenter.default.post(name: .editorInsertCode, object: nil, userInfo: ["code": code])
            } catch {
                pictureProblem = error.localizedDescription
            }
        }
    }

    private func insertPhoto(_ photo: PhotosPickerItem) {
        Task {
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                // Photos doesn't tell its name.
                let ext = photo.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("photo.\(ext)")
                try data.write(to: file)
                insertPicture(file)
            } catch {
                pictureProblem = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func toolBtn(_ icon: String, _ tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { toolIcon(icon) }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(tooltip)
    }

    private func toolIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgTertiary))
    }

    @ViewBuilder
    private var structurePopover: some View {
        let scenes = SceneDetector.scenes(in: source)
        VStack(alignment: .leading, spacing: 6) {
            Text("Scene Outline")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            if scenes.isEmpty {
                Text("No scenes yet.\nWrite a `class MyScene(Scene):` with a `construct(self)`.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                ViewThatFits(in: .vertical) {
                    outline(scenes)
                    ScrollView { outline(scenes) }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 240, maxHeight: 420, alignment: .leading)
    }

    private func outline(_ scenes: [SceneDetector.Scene]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(scenes) { scene in
                Button {
                    showStructure = false
                    monaco.goToLine(scene.line)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.stack").font(.system(size: 10))
                            .foregroundStyle(Theme.accentPrimary)
                        Text(scene.name).font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 16)
                        Text("\(scene.line)").font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textDim)
                    }
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
