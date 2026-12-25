// LastSession.swift — where the user was, for the next launch.
//
// iOS closes an app in the background whenever it wants the memory, and says
// nothing. To the user they only looked at another app, so coming back has to
// show what they left: the same tab, scene and video, not the Gallery. (The
// code is kept by itself, as "manim_source".)
import SwiftUI
import MetricKit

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

    // MARK: the video and the editor

    /// Where a video was, and whether it was playing.
    struct Playback { var file: String; var time: Double; var playing: Bool }
    /// The cursor and the scroll position in code of `length` characters.
    struct Place { var line: Int; var column: Int; var top: Double; var length: Int }

    // They change all the time, so they are written when the app is left.
    private static let videoKey = "manim_last_video"
    private static let placeKey = "manim_last_place"

    private static var video: Playback? = {
        guard usable, let d = UserDefaults.standard.dictionary(forKey: videoKey),
              let file = d["file"] as? String, let time = d["time"] as? Double,
              let playing = d["playing"] as? Bool else { return nil }
        return Playback(file: file, time: time, playing: playing)
    }()

    static var place: Place? = {
        guard usable, let d = UserDefaults.standard.dictionary(forKey: placeKey),
              let line = d["line"] as? Int, let column = d["column"] as? Int,
              let top = d["top"] as? Double, let length = d["length"] as? Int else { return nil }
        return Place(line: line, column: column, top: top, length: length)
    }()

    /// Nil for another video than the last one: that starts from the front.
    static func playback(of file: URL) -> Playback? {
        video.flatMap { $0.file == file.lastPathComponent ? $0 : nil }
    }

    static func keep(time: Double, playing: Bool, of file: URL) {
        video = Playback(file: file.lastPathComponent, time: time, playing: playing)
    }

    static func save() {
        let d = UserDefaults.standard
        if let video {
            d.set(["file": video.file, "time": video.time, "playing": video.playing], forKey: videoKey)
        }
        if let place {
            d.set(["line": place.line, "column": place.column, "top": place.top, "length": place.length],
                  forKey: placeKey)
        }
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
                LastSession.save()
                CrashLogger.shared.log("left the screen, using \((RAMSampler.appFootprint() ?? 0) >> 20) MB", tag: "life")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                CrashLogger.shared.log("back on the screen, still running", tag: "life")
            }
            .task {
                ExitReasons.shared.start()
                try? await Task.sleep(for: .seconds(5))
                LastSession.started()
            }
    }
}

/// Writes to the log why iOS closed the app in the background. iOS tells once
/// a day, as counts.
final class ExitReasons: NSObject, MXMetricManagerSubscriber {
    static let shared = ExitReasons()

    func start() { MXMetricManager.shared.add(self) }

    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            guard let exits = payload.applicationExitMetrics?.backgroundExitData else { continue }
            let counts = [
                ("normal", exits.cumulativeNormalAppExitCount),
                ("memory needed elsewhere", exits.cumulativeMemoryPressureExitCount),
                ("over its memory limit", exits.cumulativeMemoryResourceLimitExitCount),
                ("over its CPU limit", exits.cumulativeCPUResourceLimitExitCount),
                ("background task too long", exits.cumulativeBackgroundTaskAssertionTimeoutExitCount),
                ("held a locked file", exits.cumulativeSuspendedWithLockedFileExitCount),
                ("watchdog", exits.cumulativeAppWatchdogExitCount),
                ("bad access", exits.cumulativeBadAccessExitCount),
                ("illegal instruction", exits.cumulativeIllegalInstructionExitCount),
                ("abnormal", exits.cumulativeAbnormalExitCount),
            ].filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
            guard !counts.isEmpty else { continue }
            let line = "closed in the background until \(payload.timeStampEnd): \(counts)"
            Task { @MainActor in CrashLogger.shared.log(line, tag: "life") }
        }
    }
}
