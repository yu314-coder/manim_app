// TerminalPane.swift — SwiftUI host for the real SwiftTerm-backed
// TerminalPaneViewController + PTYBridge. Drops the fake TextField
// "chat box" terminal; this is now a true ANSI/xterm terminal that
// pipes Python's stdin/stdout/stderr through pipes (PTYBridge).
import SwiftUI
import UIKit
import SwiftTerm

struct TerminalPane: View {
    /// The app's memory use in the title bar.
    var showsMemory = false
    // Toggles to "Copied" briefly after a successful copy so the user
    // gets visual confirmation. Reset on a timer.
    @State private var justCopied: Bool = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 11)).foregroundStyle(Theme.cyan)
                Text("Render Log").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Circle().fill(Theme.success).frame(width: 6, height: 6)
                Text("manim output")
                    .font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                Spacer()
                if showsMemory { CompactRAMGraph() }
                // Copy — grab the terminal's current selection (or all
                // visible text if nothing is selected) onto the system
                // clipboard, so the user can paste output elsewhere.
                //
                // The button briefly says so, then goes back after ~1.4 s.
                Button {
                    copyTerminal()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: justCopied
                              ? "checkmark.circle.fill"
                              : "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(justCopied
                                             ? Theme.success
                                             : Theme.textSecondary)
                        if justCopied {
                            Text("Copied")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.success)
                                .transition(.opacity.combined(with: .scale))
                        }
                    }
                    .padding(.horizontal, justCopied ? 6 : 0)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgTertiary))
                }
                .buttonStyle(.plain)
                .help(justCopied ? "Copied to clipboard" : "Copy")
                .accessibilityLabel(justCopied ? "Copied" : "Copy")
                .animation(.easeInOut(duration: 0.18), value: justCopied)
                Button(action: clearTerminal) {
                    Image(systemName: "trash")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgTertiary))
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.bgSecondary)
            .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)

            SwiftTermContainer()
                .background(Color.black)
        }
    }

    /// Drops what has scrolled away, then clears the screen as ⌃L does: the
    /// line the cursor is on stays, or the prompt would be gone with the rest.
    private func clearTerminal() {
        let bridge = PTYBridge.shared
        guard let terminal = bridge.terminalView else { return }
        bridge.showStatus(nil)
        terminal.feed(text: "\u{1b}[3J")
        bridge.send(source: terminal, data: [0x0C])
    }

    /// Grab terminal text on a background queue, write to the
    /// pasteboard on main, flash the "Copied" pill.
    private func copyTerminal() {
        // Snapshot on the main thread (SwiftTerm's TerminalView isn't
        // documented as thread-safe), then format + write the pasteboard
        // off-main.
        //
        // If the user has an active selection, copy exactly that. Otherwise
        // copy the ENTIRE terminal — full scrollback, not just the visible
        // viewport. term.getBufferAsData() walks 0..<buffer.lines.count
        // (scrollback + on-screen), unlike the old getLine(row:) loop which
        // only saw the `rows` visible lines.
        guard let tv = PTYBridge.shared.terminalView else { return }
        let selection = tv.getSelection()
        let term = tv.getTerminal()
        let selected: String? = (selection?.isEmpty == false) ? selection : nil
        let fullData: Data? = selected == nil ? term.getBufferAsData() : nil

        DispatchQueue.global(qos: .userInitiated).async {
            let text: String
            if let s = selected {
                text = s
            } else {
                // Decode the full buffer, then trim the trailing run of
                // blank lines the emulator pads the grid out with so the
                // clipboard ends at the last real line of output.
                let raw = fullData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                var lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
                while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.removeLast()
                }
                text = lines.joined(separator: "\n")
            }
            DispatchQueue.main.async {
                UIPasteboard.general.string = text
                withAnimation(.easeOut(duration: 0.15)) {
                    justCopied = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation(.easeIn(duration: 0.2)) {
                        justCopied = false
                    }
                }
            }
        }
    }
}

private struct SwiftTermContainer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> TerminalPaneViewController {
        let vc = TerminalPaneViewController()
        // PTY pipes must exist before Py_Initialize because PythonRuntime
        // redirects sys.stdout/stderr through stdoutPipeWriteFD as part of
        // its own setup chain.
        PTYBridge.shared.setupIfNeeded()
        // ensureRuntimeReady() schedules Py_Initialize on PythonRuntime's
        // serial queue and — once init completes there — calls
        // startInteractiveShellIfNeeded() itself. So we just kick this
        // off and let the queue serialize boot → REPL-thread spawn.
        // Calling startInteractiveShellIfNeeded() ourselves would race
        // Py_Initialize and trip "Fatal Python error: take_gil".
        PythonRuntime.shared.ensureRuntimeReady()
        return vc
    }
    func updateUIViewController(_ vc: TerminalPaneViewController, context: Context) {
        // The phone layout (a pane at a time), also chosen for narrow
        // windows the system still calls regular.
        vc.isOnlyPane = context.environment.horizontalSizeClass == .compact
    }
}
