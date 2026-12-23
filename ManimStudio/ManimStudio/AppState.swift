// AppState.swift — what a render has to know about the app while it runs, in
// memory Python reads directly (manimstudio_gpu.py). The environment can't
// carry it: Python reads that once, when it starts.
import UIKit

enum AppState {
    /// The same as _AppState in manimstudio_gpu.py.
    private struct Shared {
        /// Goes up by one when the app leaves the screen and when it comes
        /// back, so it is even while the app is in front. iOS doesn't let an
        /// app in the background use the GPU.
        var moves: Int32 = 0
        /// The GPU switch.
        var gpuWanted: Int32 = 1
    }

    private static let shared: UnsafeMutablePointer<Shared> = {
        let memory = UnsafeMutablePointer<Shared>.allocate(capacity: 1)
        memory.initialize(to: Shared())
        return memory
    }()

    /// Before Python starts: it gets the address from its environment.
    static func share() {
        setenv("MS_APP_STATE", String(UInt(bitPattern: shared)), 1)
        readSwitch()
        observe(UserDefaults.didChangeNotification) { readSwitch() }
        observe(UIApplication.didEnterBackgroundNotification) {
            if shared.pointee.moves % 2 == 0 { shared.pointee.moves += 1 }
        }
        observe(UIApplication.willEnterForegroundNotification) {
            if shared.pointee.moves % 2 == 1 { shared.pointee.moves += 1 }
        }
    }

    private static func readSwitch() {
        shared.pointee.gpuWanted = UserDefaults.standard.object(forKey: "manim_gpu_on") as? Bool ?? true ? 1 : 0
    }

    private static func observe(_ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(action)
        }
    }
}
