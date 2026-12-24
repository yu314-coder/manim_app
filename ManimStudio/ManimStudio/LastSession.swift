// LastSession.swift — where the user was, for the next launch.
//
// iOS closes an app in the background whenever it wants the memory, and says
// nothing. To the user they only looked at another app, so coming back has to
// show what they left: the same tab, scene and video, not the Gallery. (The
// code is kept by itself, as "manim_source".)
import SwiftUI

@MainActor
enum LastSession {
    private static let tabKey = "manim_last_tab"
    private static let sceneKey = "manim_last_scene"
    private static let outputKey = "manim_last_output"
    private static let startingKey = "manim_starting"

    /// False if the last launch ended before it got going. Then what it
    /// brought back may be why, and would end this one too.
    private static let usable: Bool = {
        let d = UserDefaults.standard
        let usable = !d.bool(forKey: startingKey)
        d.set(true, forKey: startingKey)
        return usable
    }()

    /// The app is up, or was left in good order.
    static func started() { UserDefaults.standard.set(false, forKey: startingKey) }

    static var tab: AppTab {
        guard usable else { return .gallery }
        return UserDefaults.standard.string(forKey: tabKey).flatMap(AppTab.init) ?? .gallery
    }

    /// The scene picked beside Render, if the code still has it.
    static var scene: String {
        let d = UserDefaults.standard
        guard usable, let scene = d.string(forKey: sceneKey), let code = d.string(forKey: "manim_source"),
              SceneDetector.detect(in: code).contains(scene) else { return "" }
        return scene
    }

    /// What the preview showed, if it is still there.
    static var output: URL? {
        guard usable, let path = UserDefaults.standard.string(forKey: outputKey) else { return nil }
        let url = URL.documentsDirectory.appending(path: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func keep(tab: AppTab) { UserDefaults.standard.set(tab.rawValue, forKey: tabKey) }
    static func keep(scene: String) { UserDefaults.standard.set(scene, forKey: sceneKey) }

    /// Kept from Documents on: the folder above it is another one after an
    /// update of the app.
    static func keep(output: URL?) {
        let documents = URL.documentsDirectory.resolvingSymlinksInPath().path + "/"
        let path = output?.resolvingSymlinksInPath().path
        UserDefaults.standard.set(path.flatMap { $0.hasPrefix(documents) ? String($0.dropFirst(documents.count)) : nil },
                                  forKey: outputKey)
    }
}

/// Keeps LastSession up to date.
struct KeepsSession: ViewModifier {
    let tab: AppTab
    let scene: String
    let output: URL?

    func body(content: Content) -> some View {
        content
            .onChange(of: tab) { _, tab in LastSession.keep(tab: tab) }
            .onChange(of: scene) { _, scene in LastSession.keep(scene: scene) }
            .onChange(of: output) { _, output in LastSession.keep(output: output) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                LastSession.started()
            }
            .task {
                try? await Task.sleep(for: .seconds(5))
                LastSession.started()
            }
    }
}
