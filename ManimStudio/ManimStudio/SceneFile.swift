// SceneFile.swift — the file the scene code belongs to, and whether the code
// has anything in it that exists nowhere else.
//
// The editor holds one scene ("manim_source"), kept between launches. New,
// Open and a Gallery card all put other code in its place, so ContentView
// asks here first and offers to save. (A file the terminal opened is another
// matter: EditedFile saves that as it is typed.)
import Combine
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SceneFile: ObservableObject {
    static let shared = SceneFile()

    /// The file the code was opened from or last saved to, if any.
    @Published private(set) var name: String?

    /// Of the code as it is in that file.
    private var savedDigest: String?

    private static let nameKey = "manim_scene_file"
    private static let digestKey = "manim_scene_file_digest"

    private init() {
        name = UserDefaults.standard.string(forKey: Self.nameKey)
        savedDigest = UserDefaults.standard.string(forKey: Self.digestKey)
    }

    /// The code now is what this file holds.
    func set(name: String?, code: String) {
        self.name = name
        savedDigest = name == nil ? nil : Self.digest(code)
        UserDefaults.standard.set(self.name, forKey: Self.nameKey)
        UserDefaults.standard.set(savedDigest, forKey: Self.digestKey)
    }

    /// Whether replacing `code` would lose something: it isn't empty, a
    /// Gallery scene as it came, or what its file holds.
    func hasUnsavedWork(_ code: String) -> Bool {
        let text = Self.trimmed(code)
        if text.isEmpty || text == Self.trimmed(Self.firstLaunchCode) { return false }
        if GalleryTemplate.all.contains(where: { Self.trimmed($0.code) == text }) { return false }
        return savedDigest != Self.digest(code)
    }

    /// The name for the editor's title bar: "scene.py", or "scene.py ●" once
    /// it has changes the file doesn't.
    func title(for code: String) -> String? {
        name.map { savedDigest == Self.digest(code) ? $0 : "\($0) ●" }
    }

    /// The name to offer when saving: the file's own, or the first scene's.
    func suggestedName(for code: String) -> String {
        if let name { return (name as NSString).deletingPathExtension }
        return SceneDetector.detect(in: code).first ?? "scene"
    }

    private static func trimmed(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func digest(_ code: String) -> String {
        SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: reading

    /// The text of a file someone picked. Most are UTF-8; an older one can be
    /// in Big5, GBK, Shift JIS or Latin-1, or have Windows line ends.
    static func text(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            var converted: NSString?
            _ = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false],
                                        convertedString: &converted, usedLossyConversion: nil)
            text = converted as String?
        }
        guard var text else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Keeps a file another app sent ("Open in ManimStudio") in Workspace,
    /// the terminal's folder, so it is still there when other code takes its
    /// place in the editor. One already in the app's folder stays where it is.
    static func keep(_ url: URL) throws -> URL {
        let files = FileManager.default
        let documents = URL.documentsDirectory.resolvingSymlinksInPath().path + "/"
        let path = url.resolvingSymlinksInPath().path
        // iOS leaves its copy in Inbox, which is ours to clear.
        let inInbox = path.hasPrefix(documents + "Inbox/")
        if path.hasPrefix(documents), !inInbox { return url }

        let data = try Data(contentsOf: url)
        let folder = URL.documentsDirectory.appending(path: "Workspace", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        let type = url.pathExtension.isEmpty ? "py" : url.pathExtension
        var kept = folder.appending(path: "\(name).\(type)")
        var number = 2
        // Never over another file; the same one again needs no second copy.
        while files.fileExists(atPath: kept.path), (try? Data(contentsOf: kept)) != data {
            kept = folder.appending(path: "\(name) \(number).\(type)")
            number += 1
        }
        if !files.fileExists(atPath: kept.path) { try data.write(to: kept, options: .atomic) }
        if inInbox { try? files.removeItem(at: url) }
        return kept
    }

    /// What the editor shows the first time the app is opened.
    static let firstLaunchCode = """
    from manim import *

    class HelloManim(Scene):
        def construct(self):
            title = Text("Hello, ManimStudio!").scale(0.9)
            self.play(Write(title))
            self.wait(0.5)
            self.play(title.animate.shift(UP*0.5).set_color(BLUE))
            self.wait(1)
    """
}

// MARK: - New, Open, Save

/// What the header, the menus and the Gallery ask for.
enum SceneFileRequest: Equatable {
    case new, open, save
    /// The Gallery scene with this id.
    case gallery(String)
}

/// Carries out a SceneFileRequest. Code that exists nowhere else isn't
/// replaced without asking, and can be saved first.
struct SceneFileActions: ViewModifier {
    @Binding var request: SceneFileRequest?
    @Binding var code: String
    @Binding var selectedScene: String
    @Binding var selectedTab: AppTab

    /// Code on its way into the editor.
    private struct NewCode {
        var text = ""
        var scene = ""
        /// The file it comes from.
        var file: String?
    }
    private struct Problem {
        let title: String
        let detail: String
    }

    @State private var newCode: NewCode?
    @State private var askToReplace = false
    @State private var showOpener = false
    @State private var showSaver = false
    @State private var document: PythonSourceDoc?
    @State private var documentName = "scene"
    /// The document is the scene, not a file the terminal opened.
    @State private var documentIsScene = true
    @State private var problem: Problem?

    /// The scene's code, also while the editor shows a terminal's file.
    private var scene: String { EditedFile.shared.scene ?? code }

    func body(content: Content) -> some View {
        content
            .onChange(of: request) { _, asked in
                guard let asked else { return }
                request = nil
                carryOut(asked)
            }
            // A .py file from another app's share sheet, or from Files.
            .onOpenURL { url in
                if url.isFileURL { open(url, keepingCopy: true) }
            }
            .background(
                DocumentPicker(isPresented: $showOpener,
                               contentTypes: [.pythonScript, .plainText, .sourceCode, .text],
                               allowsMultiple: false) { urls in
                    if let url = urls.first { open(url) }
                }
            )
            .fileExporter(isPresented: $showSaver, document: document, contentTypes: [.pythonScript],
                          defaultFilename: documentName) { result in
                switch result {
                case .success(let url): saved(as: url.lastPathComponent)
                case .failure(let error):
                    newCode = nil
                    problem = Problem(title: "The file couldn't be saved", detail: error.localizedDescription)
                }
            } onCancellation: {
                newCode = nil
            }
            .alert("Replace the code in the editor?", isPresented: $askToReplace) {
                Button("Save First…") { save(scene, isScene: true) }
                Button("Replace", role: .destructive) { replace() }
                Button("Cancel", role: .cancel) { newCode = nil }
            } message: {
                Text(SceneFile.shared.name.map { "What you changed since \($0) was saved will be lost." }
                     ?? "It isn't saved to a file, so it will be lost.")
            }
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil },
                                                              set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem?.detail ?? "")
            }
    }

    private func carryOut(_ request: SceneFileRequest) {
        switch request {
        case .new:
            replace(with: NewCode())
        case .open:
            showOpener = true
        case .gallery(let id):
            guard let template = GalleryTemplate.all.first(where: { $0.id == id }) else { return }
            replace(with: NewCode(text: template.code, scene: template.sceneName))
        case .save:
            // With what was typed in the last moment (see triggerRender).
            let editor = MonacoEditorView.shared()
            guard editor.currentText == code else { return save(code, isScene: EditedFile.shared.url == nil) }
            editor.latestText { text in
                save(text ?? code, isScene: EditedFile.shared.url == nil)
            }
        }
    }

    private func open(_ url: URL, keepingCopy: Bool = false) {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try SceneFile.text(of: url)
            let file = keepingCopy ? try SceneFile.keep(url) : url
            replace(with: NewCode(text: text, file: file.lastPathComponent))
        } catch {
            problem = Problem(title: "\(url.lastPathComponent) couldn't be opened",
                              detail: error.localizedDescription)
        }
    }

    private func save(_ text: String, isScene: Bool) {
        document = PythonSourceDoc(text: text)
        documentName = isScene ? SceneFile.shared.suggestedName(for: text)
            : EditedFile.shared.url?.deletingPathExtension().lastPathComponent ?? "scene"
        documentIsScene = isScene
        showSaver = true
    }

    private func saved(as name: String) {
        if documentIsScene, let document { SceneFile.shared.set(name: name, code: document.text) }
        if newCode != nil { replace() }
    }

    private func replace(with new: NewCode) {
        newCode = new
        if SceneFile.shared.hasUnsavedWork(scene) { askToReplace = true } else { replace() }
    }

    private func replace() {
        guard let new = newCode else { return }
        newCode = nil
        EditedFile.shared.release()
        SceneFile.shared.set(name: new.file, code: new.text)
        code = new.text
        selectedScene = new.scene
        withAnimation(.easeInOut(duration: 0.22)) { selectedTab = .workspace }
        NotificationCenter.default.post(name: .editorShowsFile, object: nil)
    }
}
