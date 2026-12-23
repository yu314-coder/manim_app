import Foundation

private typealias PyObjectPointer = OpaquePointer
private typealias PyGILStateState = Int32
private typealias PySsizeT = Int

@_silgen_name("Py_IsInitialized") private func Py_IsInitialized() -> Int32
@_silgen_name("Py_Initialize") private func Py_Initialize()
@_silgen_name("PyGILState_Ensure") private func PyGILState_Ensure() -> PyGILStateState
@_silgen_name("PyGILState_Release") private func PyGILState_Release(_ state: PyGILStateState)
@_silgen_name("PyImport_AddModule") private func PyImport_AddModule(_ name: UnsafePointer<CChar>) -> PyObjectPointer?
@_silgen_name("PyModule_GetDict") private func PyModule_GetDict(_ module: PyObjectPointer?) -> PyObjectPointer?
@_silgen_name("Py_CompileString") private func Py_CompileString(_ code: UnsafePointer<CChar>, _ filename: UnsafePointer<CChar>, _ mode: Int32) -> PyObjectPointer?
@_silgen_name("PyEval_EvalCode") private func PyEval_EvalCode(_ code: PyObjectPointer?, _ globals: PyObjectPointer?, _ locals: PyObjectPointer?) -> PyObjectPointer?
@_silgen_name("Py_DecRef") private func Py_DecRef(_ object: PyObjectPointer?)
@_silgen_name("PyUnicode_FromString") private func PyUnicode_FromString(_ value: UnsafePointer<CChar>) -> PyObjectPointer?
@_silgen_name("PyDict_SetItemString") private func PyDict_SetItemString(_ dict: PyObjectPointer?, _ key: UnsafePointer<CChar>, _ item: PyObjectPointer?) -> Int32
@_silgen_name("PyDict_GetItemString") private func PyDict_GetItemString(_ dict: PyObjectPointer?, _ key: UnsafePointer<CChar>) -> PyObjectPointer?
@_silgen_name("PyUnicode_AsUTF8AndSize") private func PyUnicode_AsUTF8AndSize(_ object: PyObjectPointer?, _ size: UnsafeMutablePointer<PySsizeT>?) -> UnsafePointer<CChar>?
@_silgen_name("PyObject_Str") private func PyObject_Str(_ object: PyObjectPointer?) -> PyObjectPointer?
@_silgen_name("PyErr_Occurred") private func PyErr_Occurred() -> PyObjectPointer?
@_silgen_name("PyErr_Fetch") private func PyErr_Fetch(_ type: UnsafeMutablePointer<PyObjectPointer?>?, _ value: UnsafeMutablePointer<PyObjectPointer?>?, _ traceback: UnsafeMutablePointer<PyObjectPointer?>?)
@_silgen_name("PyErr_NormalizeException") private func PyErr_NormalizeException(_ type: UnsafeMutablePointer<PyObjectPointer?>?, _ value: UnsafeMutablePointer<PyObjectPointer?>?, _ traceback: UnsafeMutablePointer<PyObjectPointer?>?)
@_silgen_name("PyEval_SaveThread") private func PyEval_SaveThread() -> OpaquePointer?
@_silgen_name("PyRun_SimpleString") private func PyRun_SimpleString(_ code: UnsafePointer<CChar>) -> Int32
@_silgen_name("PyErr_SetInterrupt") private func PyErr_SetInterrupt()
@_silgen_name("PyGILState_Check") private func PyGILState_Check() -> Int32

final class PythonRuntime {
    static let shared = PythonRuntime()

    /// An error a script ended with, for the editor.
    struct ScriptError: Decodable {
        /// Where it comes from in the script. Nil if it isn't the script's.
        let line: Int?
        let column: Int
        let message: String
    }

    struct ExecutionResult {
        let output: String
        /// The run's finished file: a video, picture, web page or chart.
        let imagePath: String?
        /// The script or one of its scenes ended with an error. There can be
        /// a file all the same, from the scenes that worked.
        var failed = false
        var errors: [ScriptError] = []
        /// The terminal's prompt. Empty while a command runs there.
        var prompt = ""
    }

    struct LibraryProbe: Equatable {
        enum State: String {
            case installed
            case shim
            case missing
            case error
        }

        let name: String
        let state: State
        let detail: String?
    }

    private enum RuntimeError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let value):
                return value
            }
        }
    }

    private let queue = DispatchQueue(label: "codebench.python.runtime")
    private let queueKey = DispatchSpecificKey<Void>()
    private var pathsConfigured = false
    private var toolOutputDirectoryURL: URL?
    private var environmentConfigured = false
    private let fileInputMode: Int32 = 257 // Py_file_input

    private init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    /// Runs one of the app's own lookups (the package list, the network
    /// check) and waits for it.
    func execute(code: String) -> ExecutionResult {
        run(code: code, targetScene: "", forUser: false, onOutput: nil)
    }

    /// Runs the user's script and renders its scenes: all of them when
    /// `targetScene` is nil or empty, else the one with that class name.
    /// Stop (`requestRenderCancel`) ends it.
    func execute(code: String, targetScene: String?, onOutput: ((String) -> Void)?) -> ExecutionResult {
        run(code: code, targetScene: targetScene ?? "", forUser: true, onOutput: onOutput)
    }

    private func run(code: String, targetScene: String, forUser: Bool,
                     onOutput: ((String) -> Void)?) -> ExecutionResult {
        if let onOutput = onOutput {
            // Streaming mode: run Python on its queue, poll output file from caller thread
            let semaphore = DispatchSemaphore(value: 0)
            var result = ExecutionResult(output: "", imagePath: nil)

            // Pre-compute stream file path on calling thread
            let toolDir: String
            do {
                toolDir = try ensureToolOutputDirectory().path
            } catch {
                toolDir = NSTemporaryDirectory()
            }
            let streamFile = (toolDir as NSString).appendingPathComponent("_stream_stdout.txt")
            let stderrFile = (toolDir as NSString).appendingPathComponent("_stream_stderr.txt")

            // Delete stale stream files from previous run
            try? FileManager.default.removeItem(atPath: streamFile)
            try? FileManager.default.removeItem(atPath: stderrFile)

            queue.async {
                result = self.executeSync(code: code, targetScene: targetScene, forUser: forUser)
                semaphore.signal()
            }

            // Poll both stdout and stderr stream files while Python runs.
            // We MUST poll at least once per iteration regardless of
            // whether the semaphore was already signalled — otherwise
            // a fast render (manim finishes in <250ms) lets the wait()
            // return .success immediately and the loop body never runs,
            // so all output dumps only via the post-loop final-flush
            // (which the user perceives as "no streaming").
            var stdoutOffset: UInt64 = 0
            var stderrOffset: UInt64 = 0
            var pythonDone = false

            while !pythonDone {
                // Tight 50 ms poll interval so 1-second renders still
                // get ~20 ticks of live updates.
                if semaphore.wait(timeout: .now() + .milliseconds(50)) == .success {
                    pythonDone = true
                }
                let newStdout = self.readNewStreamBytes(from: streamFile, offset: &stdoutOffset)
                if !newStdout.isEmpty { onOutput(newStdout) }
                let newStderr = self.readNewStreamBytes(from: stderrFile, offset: &stderrOffset)
                if !newStderr.isEmpty { onOutput(newStderr) }
            }

            // Final flush — read any remaining content from both streams
            let remainOut = self.readNewStreamBytes(from: streamFile, offset: &stdoutOffset)
            if !remainOut.isEmpty {
                onOutput(remainOut)
            }
            let remainErr = self.readNewStreamBytes(from: stderrFile, offset: &stderrOffset)
            if !remainErr.isEmpty {
                onOutput(remainErr)
            }

            return result
        }

        // Non-streaming mode (original behavior)
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return executeSync(code: code, targetScene: targetScene, forUser: forUser)
        }
        return queue.sync {
            executeSync(code: code, targetScene: targetScene, forUser: forUser)
        }
    }

    /// Read new bytes from a stream file starting at the given offset. Fully defensive — never throws.
    ///
    /// Uses a FileHandle + seek so each 50 ms poll tick reads only the
    /// bytes appended since last time — O(new bytes) instead of re-reading
    /// the whole file every tick (which was O(n²) over a long render).
    ///
    /// UTF-8 safety: the appended chunk can end in the middle of a
    /// multibyte codepoint (the writer flushes mid-character). If we
    /// decoded that blindly we'd emit a U+FFFD replacement char and, worse,
    /// advance the offset past the split byte so the codepoint never heals.
    /// Instead we decode only the complete-codepoint prefix and hold back
    /// the trailing incomplete bytes by NOT advancing the offset past them,
    /// so they get re-read (now complete) on the next tick.
    private func readNewStreamBytes(from path: String, offset: inout UInt64) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return ""
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return ""
        }
        let newData: Data
        if let remaining = try? handle.readToEnd() {
            newData = remaining
        } else {
            newData = Data()
        }
        guard !newData.isEmpty else { return "" }

        // Find the largest prefix of `newData` that ends on a UTF-8
        // codepoint boundary. A continuation byte has the high bits 10xxxxxx
        // (0x80..0xBF); a lead byte tells us how many bytes the codepoint
        // spans. Scan back from the end over at most 3 trailing bytes to see
        // whether the final codepoint is complete.
        var validCount = newData.count
        let bytes = [UInt8](newData)
        var i = bytes.count - 1
        var trailing = 0
        while i >= 0 && trailing < 4 {
            let b = bytes[i]
            if b & 0xC0 == 0x80 {
                // continuation byte — keep walking back to the lead byte
                trailing += 1
                i -= 1
                continue
            }
            // `b` is a lead/ASCII byte; how many bytes should this codepoint span?
            let expected: Int
            if b & 0x80 == 0 { expected = 1 }            // 0xxxxxxx ASCII
            else if b & 0xE0 == 0xC0 { expected = 2 }    // 110xxxxx
            else if b & 0xF0 == 0xE0 { expected = 3 }    // 1110xxxx
            else if b & 0xF8 == 0xF0 { expected = 4 }    // 11110xxx
            else { expected = 1 }                         // invalid lead — treat as single byte
            let have = trailing + 1
            if have < expected {
                // Codepoint is split across the chunk boundary. Hold back
                // these `have` trailing bytes so they're re-read next tick.
                validCount = i
            }
            break
        }

        guard validCount > 0 else { return "" }
        let decodable = validCount == newData.count ? newData : newData.prefix(validCount)
        offset += UInt64(validCount)
        return String(data: decodable, encoding: .utf8) ?? ""
    }

    private static var replStarted = false
    private static let replLock = NSLock()

    /// Raise KeyboardInterrupt in the Python main thread. Safe to
    /// call from any thread (Swift's Ctrl-C handler, usually); the
    /// interrupt is set asynchronously and takes effect at the next
    /// Python bytecode boundary. This is how a user interrupts a
    /// long-running computation (`while True: ...` etc.).
    ///
    /// Only meaningful once Python is initialized; before that we
    /// just swallow the request.
    func interruptPythonMainThread() {
        guard Py_IsInitialized() != 0 else { return }
        // PyErr_SetInterrupt is one of the few Python C-API calls
        // that's safe to invoke without holding the GIL.
        PyErr_SetInterrupt()
    }

    /// Asks the running render or script to stop. PyErr_SetInterrupt alone
    /// can't: it reaches only Python's *main* thread, and renders run on
    /// another. The render wrapper looks for this file for as long as a run
    /// lasts and raises KeyboardInterrupt in the thread that runs it.
    func requestRenderCancel() {
        guard let url = renderFile("_cancel_render.txt") else { return }
        try? Data("stop".utf8).write(to: url)
    }

    /// Called when a run is started, before it is queued: a Stop left over
    /// from an earlier run goes, one tapped from now on counts.
    func prepareForRender() {
        for name in ["_cancel_render.txt", "_latest_result.txt"] {
            if let url = renderFile(name) { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// The newest finished file of the run in progress — a scene's video, a
    /// chart — which the wrapper names as soon as it is complete.
    func latestResult() -> URL? {
        guard let url = renderFile("_latest_result.txt"),
              let path = try? String(contentsOf: url, encoding: .utf8), !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private func renderFile(_ name: String) -> URL? {
        (try? ensureToolOutputDirectory())?.appendingPathComponent(name)
    }

    /// Where the render wrapper keeps the running render's progress (JSON:
    /// scene, animation index and frames, phase). Read by the background
    /// task that shows it in the system's progress UI.
    func renderProgressURL() -> URL? {
        (try? ensureToolOutputDirectory())?.appendingPathComponent("_render_progress.json")
    }

    /// Map a quality label ("480p"…"14K") to manim's 0-7 preset index.
    /// Single source of truth for the conversion: both settings surfaces
    /// (the ControlsSidebar drawer and the gear Settings sheet) store the
    /// human label, and the renderer converts it here so neither UI has to
    /// be alive for the choice to take effect.
    static func qualityIndex(_ q: String) -> Int {
        switch q.lowercased() {
        case "120p", "240p", "360p", "480p": return 0
        case "720p":  return 1
        case "1080p": return 2
        case "1440p": return 3
        case "4k":    return 4
        case "8k":    return 5
        case "12k":   return 6
        case "14k":   return 7
        default:      return 2
        }
    }

    /// Eagerly boot Python (Py_Initialize + stdio redirect) and start
    /// the REPL thread. Call this from CodeEditorViewController when
    /// the terminal view appears, so the user can type commands
    /// immediately instead of having to hit Run first.
    ///
    /// Idempotent — subsequent calls are no-ops.
    func ensureRuntimeReady() {
        queue.async {
            if Py_IsInitialized() == 0 {
                do {
                    try self.configureEnvironmentBeforeInitialize()
                    PTYBridge.exportTTYEnv()
                    PTYBridge.shared.setupIfNeeded()
                    Py_Initialize()
                    guard Py_IsInitialized() != 0 else {
                        NSLog("[python] ensureRuntimeReady: Py_Initialize failed")
                        return
                    }

                    // Redirect sys.stdout / sys.stderr to the pipe at
                    // the Python level (same snippet as runTool uses).
                    let pipeFD = PTYBridge.shared.stdoutPipeWriteFD
                    let redirectSrc = """
                    import sys, os, io
                    try:
                        _fd = \(pipeFD)
                        if _fd >= 0:
                            # Build an unbuffered text writer that
                            # cannot get stuck on partial-line output
                            # (the shell prompt is "% " — no newline,
                            # so any line-buffered wrapper holds it).
                            # io.FileIO + io.TextIOWrapper(write_through=
                            # True, line_buffering=False) bypasses both
                            # the BufferedWriter buffer AND the text
                            # buffer — every write reaches the fd
                            # immediately. Tested working on iOS.
                            _raw = io.FileIO(_fd, mode='wb', closefd=False)
                            _w = io.TextIOWrapper(_raw,
                                                  encoding='utf-8',
                                                  errors='replace',
                                                  line_buffering=False,
                                                  write_through=True)
                            sys.stdout = _w
                            sys.stderr = _w
                    except Exception as _e:
                        pass
                    """
                    _ = redirectSrc.withCString { PyRun_SimpleString($0) }

                    // Install the python-ios-lib App Store import hook.
                    // After wrap-loose-dylibs.sh runs at build time,
                    // every C extension lives at
                    //   <App>.app/Frameworks/<sanitized>.framework/<X>
                    // not at its original .so path. Without this hook
                    // every `import numpy._core._multiarray_umath` etc.
                    // fails. The hook reads the wrap script's manifest
                    // and installs a MetaPathFinder that routes
                    // module-name lookups to the framework binaries.
                    let hookSrc = """
                    import sys, os
                    _stdlib = os.path.join(os.environ.get('PYTHONHOME', ''), '')
                    if _stdlib and _stdlib not in sys.path:
                        sys.path.insert(0, _stdlib)
                    try:
                        import python_ios_lib_import_hook
                        python_ios_lib_import_hook.install()
                    except Exception as _e:
                        # Hook absent (dev/TestFlight builds skip the
                        # wrap script) — every .so is still at its
                        # original path, so plain import resolution
                        # works without the hook.
                        pass
                    """
                    _ = hookSrc.withCString { PyRun_SimpleString($0) }

                    // Release the initial GIL so the REPL thread can
                    // acquire it.
                    let _ = PyEval_SaveThread()
                } catch {
                    NSLog("[python] ensureRuntimeReady: env setup failed: \(error)")
                    return
                }
            }
            PythonRuntime.startInteractiveShellIfNeeded()
        }
    }

    // MARK: The terminal's size

    private var pendingResize: DispatchWorkItem?

    /// Hands COLUMNS and LINES on to Python, whose os.environ is a copy from
    /// when it started. A moment later, for a window being resized.
    func terminalResized() {
        pendingResize?.cancel()
        let work = DispatchWorkItem {
            guard Py_IsInitialized() != 0 else { return }   // it will start with them
            let gil = PyGILState_Ensure()
            defer { PyGILState_Release(gil) }
            Self.passOnTerminalSize()
        }
        pendingResize = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Call with the GIL held.
    private static func passOnTerminalSize() {
        guard let columns = getenv("COLUMNS").flatMap({ Int(String(cString: $0)) }),
              let lines = getenv("LINES").flatMap({ Int(String(cString: $0)) }) else { return }
        _ = PyRun_SimpleString("__import__('os').environ.update(COLUMNS='\(columns)', LINES='\(lines)')")
    }

    /// Start the interactive shell REPL on a background thread. Idempotent
    /// — subsequent calls are no-ops. Reads forever from sys.stdin (which
    /// is dup2'd onto the PTY slave by PTYBridge), so everything the user
    /// types into the SwiftTerm view becomes a dispatch call into
    /// offlinai_shell.
    static func startInteractiveShellIfNeeded() {
        replLock.lock()
        let alreadyStarted = replStarted
        replStarted = true
        replLock.unlock()
        guard !alreadyStarted else { return }

        DispatchQueue.global(qos: .userInitiated).async {
            let gil = PyGILState_Ensure()
            defer { PyGILState_Release(gil) }
            passOnTerminalSize()
            let ok = PyRun_SimpleString("""
            import threading, traceback, sys, faulthandler
            # Enable faulthandler at the bootstrap level so any C-level
            # crash during `import offlinai_shell` (or its transitive
            # imports — manimpango, torch, av, …) prints a Python stack
            # trace to stderr instead of surfacing as a bare  
            # EXC_BAD_ACCESS in the codebench-repl thread with no clue
            # where it came from. The shell's repl() re-enables it
            # later with all_threads=True; this earlier call covers
            # the import window.
            try:
                # Prefer the persistent log file at
                # Documents/Logs/manim_studio.log so a Python C-extension
                # segfault (manim → cairo, scipy → fortran, av → ffmpeg)
                # leaves a traceback the user can read in the Files app
                # after iOS reaps the process. If the path is unavailable
                # for any reason, fall back to stderr (the terminal pane).
                _faultlog_path = r"\(CrashLogger.shared.pythonFaultlogPath)"
                _fault_target = sys.stderr
                if _faultlog_path:
                    try:
                        _fault_target = open(_faultlog_path, "a", buffering=1)
                    except Exception:
                        _fault_target = sys.stderr
                faulthandler.enable(file=_fault_target, all_threads=True)
            except Exception:
                # iOS sandbox occasionally blocks faulthandler.enable when
                # the underlying stream lacks fileno(). Harmless — the
                # shell's repl() re-tries later with the cooked stream.
                pass
            # Suppress noisy third-party warnings that fire during bootstrap
            # imports (pydub's "couldn't find ffmpeg" — ffmpeg is bundled
            # under a different path; pydub doesn't know about it).
            try:
                import warnings as _w
                _w.filterwarnings("ignore", message=r".*ffmpeg or avconv.*")
                _w.filterwarnings("ignore", category=RuntimeWarning, module=r"pydub\\..*")
            except Exception:
                pass
            # Rebrand the bundled shell's banner from "CodeBench shell"
            # to "ManimStudio shell" without forking the package. The
            # literal lives inside an f-string at two sites in
            # offlinai_shell.py (banner emit + `python` builtin help),
            # so we wrap builtins.print with a filter that rewrites the
            # phrase wherever it appears. The filter is a no-op for any
            # other output (only one literal substitution), and it stays
            # in place for the lifetime of the interpreter — covering
            # both the initial banner and any later help-text print.
            #
            # We rebrand at the print() level rather than monkey-patching
            # offlinai_shell.repl because repl() is one giant function:
            # subclassing or replacing it would mean copying ~150 lines
            # of REPL machinery (PS1/PS2 cycling, async cancellation,
            # multi-line buffering, raw-mode key handling). Filtering
            # one phrase is a 6-line patch.
            # Set HOME + drop the user into a writable Documents/Workspace
            # directory before the shell prompt appears. Without this, the
            # interpreter starts at "/" (the read-only iOS sandbox root)
            # and EVERY filesystem builtin (ls, cd, cat, mkdir, touch, cp,
            # mv, rm, find, tree, grep, wc, …) hits PermissionError or
            # operates on a directory the app can't read. The shell has
            # an auto-chdir-to-Workspace fallback in its constructor, but
            # it only fires if the directory already exists — on a fresh
            # install it doesn't, so the fallback no-ops and cwd stays at
            # "/". Create the directory explicitly here so every shell
            # session starts in a writable place where commands work.
            try:
                import os as _os, pathlib as _pl
                _docs = _pl.Path.home() / "Documents"
                _ws   = _docs / "Workspace"
                _ws.mkdir(parents=True, exist_ok=True)
                # Mirror HOME → Documents so `~` in the prompt and
                # Path.home() in user code both resolve to a writable
                # location. iOS's default HOME points one level above
                # Documents (the container dir, which is read-only at
                # the top — Documents is the writable subdir).
                _os.environ["HOME"] = str(_docs)
                _os.chdir(str(_ws))
            except Exception:
                pass

            try:
                import builtins as _b
                _orig_print = _b.print
                def _ms_print(*args, **kwargs):
                    new_args = tuple(
                        a.replace("CodeBench shell", "ManimStudio shell")
                          .replace("CodeBench", "ManimStudio")
                        if isinstance(a, str) else a
                        for a in args
                    )
                    return _orig_print(*new_args, **kwargs)
                _b.print = _ms_print
            except Exception:
                pass
            def _codebench_start_repl():
                try:
                    import offlinai_shell  # module name kept (renaming would cascade-break dist-info + all `import` sites)
                    # Fit CodeBench's shell to this app: hide commands with no
                    # backend here (pip, ai, the C/Fortran and Swift runners),
                    # replace the ones iOS can't support as written (exit, top,
                    # ps) and patch the ones broken on this build. The module
                    # is ManimStudio's own (PythonSupport/manimstudio_shell.py).
                    try:
                        import manimstudio_shell
                        manimstudio_shell.install(offlinai_shell)
                    except Exception:
                        traceback.print_exc()
                    offlinai_shell.repl()
                except Exception:
                    traceback.print_exc()
                    sys.stderr.flush()
            _t = threading.Thread(target=_codebench_start_repl, name='codebench-repl', daemon=True)
            _t.start()
            # (the REPL thread will print its own banner to the user;
            #  Swift-side status goes to NSLog via [shell] message below)
            """)
            if ok != 0 {
                NSLog("[shell] PyRun_SimpleString failed with code \(ok)")
            } else {
            }
        }
    }

    func probeLibraries(_ libraries: [String]) -> [LibraryProbe] {
        let filtered = libraries
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !filtered.isEmpty else { return [] }

        let script = """
import importlib, json
_codebench_lib_status = []
for _name in \(pythonArrayLiteral(filtered)):
    try:
        _mod = importlib.import_module(_name)
        _file = getattr(_mod, "__file__", "")
        _shim = not bool(_file)
        _codebench_lib_status.append({
            "name": _name,
            "state": "shim" if _shim else "installed",
            "detail": _file if _file else "built-in compatibility layer"
        })
    except Exception as _exc:
        _codebench_lib_status.append({
            "name": _name,
            "state": "missing",
            "detail": f"{type(_exc).__name__}: {_exc}"
        })
print("__CODEBENCH_LIB_STATUS__=" + json.dumps(_codebench_lib_status))
"""

        let result = execute(code: script)
        let output = result.output
        guard let markerRange = output.range(of: "__CODEBENCH_LIB_STATUS__=") else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return filtered.map {
                LibraryProbe(name: $0, state: .error, detail: detail.isEmpty ? "Probe failed." : detail)
            }
        }

        let jsonText = output[markerRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return filtered.map {
                LibraryProbe(name: $0, state: .error, detail: "Probe response parsing failed.")
            }
        }

        return object.map { entry in
            let name = (entry["name"] as? String) ?? "unknown"
            let rawState = (entry["state"] as? String) ?? "error"
            let state = LibraryProbe.State(rawValue: rawState) ?? .error
            let detail = entry["detail"] as? String
            return LibraryProbe(name: name, state: state, detail: detail)
        }
    }

    private func executeSync(code: String, targetScene: String, forUser: Bool) -> ExecutionResult {
        guard code.contains(where: { !$0.isWhitespace }) else {
            return ExecutionResult(output: "Python tool error: empty code.", imagePath: nil)
        }

        do {
            if Py_IsInitialized() == 0 {
                try configureEnvironmentBeforeInitialize()

                // Set up a pseudo-terminal and dup2 it onto stdin/stdout/
                // stderr before Python opens its own file objects. This is
                // what makes pip, rich, tqdm, click, pytest etc. produce
                // proper output: `os.isatty(1)` returns True.
                PTYBridge.exportTTYEnv()
                PTYBridge.shared.setupIfNeeded()
                Py_Initialize()
                guard Py_IsInitialized() != 0 else {
                    throw RuntimeError.message("Embedded Python failed to initialize. Check bundled runtime files.")
                }

                // Redirect Python's sys.stdout and sys.stderr at the
                // PYTHON level — NOT at the C level via dup2.
                //
                // Why: iOS shares fd 1 and fd 2 across the whole process.
                //   • fd 1 — Swift print() writes here. If we dup2'd,
                //     every "[app] Returning to foreground" print from
                //     Swift would bleed into the user's terminal.
                //   • fd 2 — iOS os_log / WebKit write diagnostic msgs.
                //     If we dup2'd, OSLOG spam floods the terminal.
                //
                // Instead PTYBridge keeps the pipe write fd in
                // `stdoutPipeWriteFD` and we wrap it with os.fdopen at
                // the Python level. Swift print() stays on Xcode console;
                // only Python's sys.stdout / sys.stderr writes go to the
                // terminal.
                let pipeFD = PTYBridge.shared.stdoutPipeWriteFD
                let redirectStdioSource = """
                import sys, os, io
                try:
                    _fd = \(pipeFD)
                    if _fd >= 0:
                        _w = os.fdopen(_fd, 'w', buffering=1,
                                       encoding='utf-8', errors='replace',
                                       closefd=False)
                        sys.stdout = _w
                        sys.stderr = _w
                except Exception as _e:
                    import sys as _sys
                    _sys.__stderr__.write(f"[stdio redirect failed: {_e}]\\n")
                """
                _ = redirectStdioSource.withCString { PyRun_SimpleString($0) }

                // After Py_Initialize the calling thread holds the GIL.
                // Release it so PyGILState_Ensure works correctly from any thread.
                let _ = PyEval_SaveThread()
            } else {
            }

            // Start the interactive shell REPL on a background thread (idempotent).
            // Reads forever from sys.stdin (= PTY slave) so the user can
            // type into SwiftTerm and have their commands dispatched.
            PythonRuntime.startInteractiveShellIfNeeded()
            let gil = PyGILState_Ensure()
            defer {
                PyGILState_Release(gil)
            }

            // Dedicated module dict for tool/render code. Keeping this
            // separate from __main__ stops the long-lived REPL thread
            // (which runs user commands in __main__) and the render path
            // from racing on one shared globals dict.
            let globals = try execGlobals()
            try configurePythonPathsIfNeeded(globals: globals)

            let toolDir = try ensureToolOutputDirectory()
            // As it is in the editor: with blank lines at the top cut off,
            // the line numbers in an error would point at the wrong lines.
            Self.passOnTerminalSize()
            let encoded = Data(code.utf8).base64EncodedString()
            try setGlobalString(encoded, key: "__codebench_code_b64", globals: globals)
            try setGlobalString(toolDir.path, key: "__codebench_tool_dir", globals: globals)
            // Where typeset formulas are kept between renders and launches
            // (the vector-formula cache in the execution wrapper).
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            try setGlobalString(caches.path, key: "__ms_caches_dir", globals: globals)
            let info = Bundle.main.infoDictionary ?? [:]
            let appVersion = info["CFBundleShortVersionString"] as? String ?? ""
            let appBuild = info["CFBundleVersion"] as? String ?? ""
            try setGlobalString("\(appVersion)-\(appBuild)", key: "__ms_app_build", globals: globals)
            // Pass the PTY write fd straight through so _StreamWriter can
            // os.write() to it directly — bypassing every Python-side
            // buffering layer (os.fdopen line buffer, io.BufferedWriter,
            // io.TextIOWrapper) that was swallowing tqdm's \\r-only chunks.
            try setGlobalString(String(PTYBridge.shared.stdoutPipeWriteFD),
                                key: "__codebench_pty_fd", globals: globals)
            // Starts the render-progress counts over (see _progress in the
            // wrapper) — the interpreter and its globals outlive each run.
            try setGlobalString(UUID().uuidString, key: "__codebench_run_id", globals: globals)

            // Pass manim quality settings.
            //
            // Preview-vs-Render dispatch: ContentView sets the env var
            // OFFLINAI_MANIM_QUALITY = "low_quality" | "high_quality"
            // before each call. When it is "low_quality" we read the
            // Quick-Preview keys (manim_preview_quality / _fps); otherwise
            // the Final-render keys (manim_final_quality / _fps). Both hold
            // the human quality label ("480p"…"14K") written by either
            // ControlsSidebar or the gear Settings sheet via @AppStorage;
            // qualityIndex() converts it to manim's 0-7 preset index here.
            // Reading the keys per-call (rather than a precomputed index)
            // means a Preview honours the Quick-Preview pickers while a
            // Render honours the Final pickers — no settings surface has
            // to be on screen for the choice to take effect.
            let envQuality: String = {
                guard let p = getenv("OFFLINAI_MANIM_QUALITY") else { return "" }
                return String(cString: p)
            }()
            let isPreview = envQuality == "low_quality"
            let manimQuality: Int
            let manimFPS: Int
            if isPreview {
                // Quick Preview honours the ControlsSidebar "Quick Preview"
                // pickers (manim_preview_quality / manim_preview_fps) so those
                // controls actually do something — they used to be ignored
                // (preview was hardcoded 480p15). Defaults stay 480p @ 15 fps.
                let pq = UserDefaults.standard.string(forKey: "manim_preview_quality") ?? "480p"
                manimQuality = Self.qualityIndex(pq)
                let pf = UserDefaults.standard.integer(forKey: "manim_preview_fps")
                manimFPS     = pf > 0 ? pf : 15
            } else {
                // Final render. Read the quality/fps LABELS written by BOTH the
                // ControlsSidebar drawer AND the gear Settings sheet (they share
                // manim_final_quality / manim_final_fps via @AppStorage), and
                // convert the label to manim's 0-7 preset index HERE. Doing the
                // conversion at render time means the setting takes effect no
                // matter which settings surface is currently on screen.
                let fq = UserDefaults.standard.string(forKey: "manim_final_quality") ?? "1080p"
                manimQuality = Self.qualityIndex(fq)
                let storedFPS = UserDefaults.standard.integer(forKey: "manim_final_fps")
                manimFPS     = storedFPS > 0 ? storedFPS : 30
            }
            try setGlobalString(isPreview ? "1" : "0", key: "__codebench_is_preview", globals: globals)
            try setGlobalString(String(manimQuality), key: "__codebench_manim_quality", globals: globals)
            try setGlobalString(String(manimFPS),    key: "__codebench_manim_fps",     globals: globals)

            // Custom resolution: when the Final quality is "Custom" the app
            // passes explicit width/height; the wrapper overrides the preset
            // and derives an aspect-correct frame. 0 = use the preset.
            // Preview ignores custom (it uses the Quick-Preview quality).
            var customW = 0, customH = 0
            if !isPreview,
               (UserDefaults.standard.string(forKey: "manim_final_quality") ?? "").lowercased() == "custom" {
                (customW, customH) = RenderResolution.pixelSize(forQuality: "Custom")
            }
            try setGlobalString(String(customW), key: "__codebench_manim_width",  globals: globals)
            try setGlobalString(String(customH), key: "__codebench_manim_height", globals: globals)

            // Output format (mp4 / mov / gif / png) chosen in
            // ControlsSidebar → UserDefaults["manim_format"]. A Preview
            // run always uses mp4 for fast iteration regardless of the
            // picker; a Final render honors the chosen format. The
            // wrapper reads __codebench_manim_format and sets
            // manim.config.format + steers output resolution accordingly.
            let chosenFormat = (UserDefaults.standard.string(forKey: "manim_format") ?? "mp4").lowercased()
            // mp4 / mov / gif / html. "mov" is the transparent-background
            // (alpha) export: the wrapper flips manim's config.transparent,
            // and turns the .mov manim then writes into HEVC with alpha,
            // which iOS can play. A stale "png" from an older build falls
            // back to mp4. Preview always uses mp4.
            let allowedFormats: Set<String> = ["mp4", "mov", "gif", "html"]
            let manimFormat = isPreview ? "mp4"
                : (allowedFormats.contains(chosenFormat) ? chosenFormat : "mp4")
            try setGlobalString(manimFormat, key: "__codebench_manim_format", globals: globals)

            // Encoding controls (Controls → Encoding), applied through
            // python-ios-lib's supported API rather than by monkey-patching
            // its internals from the wrapper. Covers previews too — both go
            // through the same writer.
            //
            //   Encoder     auto -> nil, which asks the hardware what it can
            //               encode at this size (H.264 to ~4K, HEVC above).
            //   Queue depth auto -> nil, which derives the depth from the
            //               256 MB budget: 32 at 1080p, 8 at 4K, 2 at 8K.
            // Passed as Python globals rather than through the library's
            // Swift render-configuration API. That API applies by calling
            // setenv(), which is right for an app that sets it once before
            // starting the interpreter — but os.environ is a snapshot Python
            // takes when it imports `os`, so a setenv() afterwards is
            // invisible to it. These change between renders on a long-running
            // interpreter, so the environment can never carry them. The
            // wrapper assigns manim.utils.ios_encoder.settings directly from
            // these globals, which is the API the library documents for
            // script authors and is read at render time.
            let codecPref = (UserDefaults.standard.string(forKey: "manim_video_codec") ?? "auto").lowercased()
            try setGlobalString(["auto","h264","hevc","mpeg4"].contains(codecPref) ? codecPref : "auto",
                                key: "__codebench_video_codec", globals: globals)
            let qd = (UserDefaults.standard.string(forKey: "manim_queue_depth") ?? "auto").lowercased()
            try setGlobalString(["auto","2","4","8","16","32"].contains(qd) ? qd : "auto",
                                key: "__codebench_queue_depth", globals: globals)
            let qBudget = UserDefaults.standard.integer(forKey: "manim_queue_budget_mb")
            try setGlobalString(String(qBudget > 0 ? qBudget : 256),
                                key: "__codebench_queue_budget", globals: globals)

            // Only a run the user started looks for Stop. A lookup ahead of
            // it in the queue would otherwise take the Stop meant for it.
            try setGlobalString(forUser ? "1" : "0", key: "__codebench_stoppable", globals: globals)
            // Results named from here on are this run's.
            if let url = renderFile("_latest_result.txt") {
                try? FileManager.default.removeItem(at: url)
            }
            // The scene to render goes in as a literal: read from a global,
            // it has been seen to arrive empty.
            let wrapperSource = Self.executionWrapperScript.replacingOccurrences(
                of: "__CODEBENCH_TARGET_SCENE_LITERAL__",
                with: pythonQuoted(targetScene))
            try runStatements(wrapperSource, filename: "<offlinai-python-tool>", in: globals)
            let stdoutRaw = getGlobalString("__codebench_stdout", globals: globals)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = sanitizeToolStdout(stdoutRaw)
            let stderr = getGlobalString("__codebench_stderr", globals: globals)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let imagePath = getGlobalString("__codebench_plot_path", globals: globals)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // The run's result: what the wrapper settled on, or, if it came
            // to grief at the very end, the last file it said was finished.
            // Never a search of the folders: that also finds files that are
            // half-written, or not from this run.
            let finalImagePath: String? =
                !imagePath.isEmpty && FileManager.default.fileExists(atPath: imagePath)
                ? imagePath : latestResult()?.path

            let plotOnlyStdout = Self.isPlotOnlyOutput(stdout, imagePath: finalImagePath)
            var sections: [String] = []
            if !stdout.isEmpty && !plotOnlyStdout {
                sections.append(stdout)
            }
            // Filter stderr: only include actual errors, not warnings
            if !stderr.isEmpty {
                let isWarningOnly = stderr.allSatisfy(\.isWhitespace)
                    || (stderr.contains("Warning") && !stderr.contains("Error") && !stderr.contains("Traceback"))
                let isActualError = stderr.contains("Traceback") || stderr.contains("Error") || stderr.contains("Exception")
                if isActualError {
                    sections.append("stderr:\n\(stderr)")
                } else if !isWarningOnly {
                    sections.append("stderr:\n\(stderr)")
                }
                // Print warnings to Xcode console but don't pollute tool output
                if !isActualError {
                    print("[python] warning (hidden from user): \(stderr.prefix(200))")
                }
            }

            if sections.isEmpty && finalImagePath == nil {
                sections.append("Python executed successfully (no output).")
            }
            let errors = Data(getGlobalString("__codebench_errors", globals: globals).utf8)
            return ExecutionResult(output: sections.joined(separator: "\n\n"), imagePath: finalImagePath,
                                   failed: getGlobalString("__codebench_failed", globals: globals) == "1",
                                   errors: (try? JSONDecoder().decode([ScriptError].self, from: errors)) ?? [],
                                   prompt: getGlobalString("__codebench_prompt", globals: globals))
        } catch {
            return ExecutionResult(output: "Python tool error: \(error.localizedDescription)", imagePath: nil, failed: true)
        }
    }

    private static func isPlotOnlyOutput(_ stdout: String, imagePath: String?) -> Bool {
        guard imagePath != nil else { return false }
        let lines = stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return true }
        return lines.allSatisfy { line in
            line == "plt.show()"
                || line.hasPrefix("[plot saved]")
                || line.hasPrefix("[manim rendered]")
                || line == "None"
                || line == "Using built-in numpy compatibility layer."
                || line == "Using built-in matplotlib compatibility layer."
        }
    }

    private func sanitizeToolStdout(_ stdout: String) -> String {
        if stdout.isEmpty {
            return stdout
        }
        let lines = stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                if line == "plt.show()" { return false }
                if line.hasPrefix("[plot saved]") { return false }
                if line == "Using built-in numpy compatibility layer." { return false }
                if line == "Using built-in matplotlib compatibility layer." { return false }
                return true
            }
        return lines.joined(separator: "\n")
    }

    private func configurePythonPathsIfNeeded(globals: PyObjectPointer) throws {
        guard !pathsConfigured else { return }

        let bundleURL = Bundle.main.bundleURL
        let stdlibURL = bundleURL.appendingPathComponent("python-stdlib", isDirectory: true)
        guard FileManager.default.fileExists(atPath: stdlibURL.appendingPathComponent("os.py").path) else {
            throw RuntimeError.message("Python runtime not found (looked for python-stdlib/os.py).")
        }
        let versionPath = stdlibURL.path
        let dynloadPath = stdlibURL.appendingPathComponent("lib-dynload", isDirectory: true).path
        let toolDir = try ensureToolOutputDirectory().path

        // BeeWare-shaped or fallback per-bundle layout (matches the
        // logic in configureEnvironmentBeforeInitialize).
        // Add BOTH the consolidated site-packages AND any remaining
        // python-ios-lib_*.bundle dirs — consolidation can be partial,
        // and bundles may persist alongside an empty site-packages.
        let sitePackages = bundleURL
            .appendingPathComponent("app_packages/site-packages",
                                    isDirectory: true).path
        var libBundlePaths: [String] = []
        if FileManager.default.fileExists(atPath: sitePackages) {
            libBundlePaths.append(sitePackages)
        }
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: bundleURL.path) {
            var bundleList: [String] = []
            for name in entries where name.hasPrefix("python-ios-lib_") && name.hasSuffix(".bundle") {
                bundleList.append(bundleURL.appendingPathComponent(name).path)
            }
            libBundlePaths += bundleList.sorted()
        }

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let userSitePath = documentsURL?.appendingPathComponent("site-packages", isDirectory: true).path ?? ""
        if !userSitePath.isEmpty {
            try? FileManager.default.createDirectory(atPath: userSitePath, withIntermediateDirectories: true)
        }

        let metadataPath = bundleURL.appendingPathComponent("python-metadata", isDirectory: true).path
        let metadataPaths: [String] = FileManager.default.fileExists(atPath: metadataPath) ? [metadataPath] : []
        let allPaths = ([versionPath, dynloadPath] + libBundlePaths + metadataPaths + [userSitePath])
            .filter { !$0.isEmpty }
        let script = """
import os, sys
for _p in [\(allPaths.map { pythonQuoted($0) }.joined(separator: ", "))]:
    if _p and _p not in sys.path:
        sys.path.insert(0, _p)
os.environ.setdefault("MPLCONFIGDIR", \(pythonQuoted(toolDir)))
"""
        _ = globals
        try runStatements(script, filename: "<offlinai-python-paths>")
        pathsConfigured = true
    }

    /// Eagerly dlopen the BLAS stub framework so its `_dcabs1_` and
    /// `_lsame_` symbols enter the process flat namespace before any
    /// scipy import. scipy.linalg.cython_blas.so was built linking
    /// Accelerate.framework, but iOS Accelerate doesn't export those
    /// two Fortran-mangled BLAS reference helpers; without this preload
    /// dyld fails the load with "symbol not found in flat namespace
    /// '_dcabs1_'" at the first `from scipy.linalg import …` and any
    /// downstream import (manim → scipy.spatial → scipy.sparse.linalg)
    /// dies with that traceback.
    ///
    /// install-python-stdlib.sh's Step 15 builds the stub framework and
    /// drops it at <App>.app/Frameworks/libscipy_blas_stubs.framework/.
    /// It's a 10-line C dylib, so the dlopen cost is negligible.
    /// dlopen a stub framework with RTLD_GLOBAL so its symbols join the
    /// process-wide flat namespace before any scipy import runs.
    private func preloadStubFramework(_ fwName: String) {
        let path = Bundle.main.bundleURL
            .appendingPathComponent("Frameworks", isDirectory: true)
            .appendingPathComponent("\(fwName).framework", isDirectory: true)
            .appendingPathComponent(fwName).path
        guard FileManager.default.fileExists(atPath: path) else { return }
        if dlopen(path, RTLD_NOW | RTLD_GLOBAL) == nil,
           let cstr = dlerror() {
            // Interpolate instead of passing format arguments. `%s` reads a
            // C-string pointer, and a Swift String handed to it as a CVarArg
            // is not one — NSLog dereferenced it and the app died with
            // SIGSEGV inside __CFStringAppendFormatCore. This branch only
            // runs when a stub fails to load, which is why devices never hit
            // it: in the Simulator the prebuilt libfortran_io_stubs is a
            // device binary, so every Simulator launch crashed here.
            NSLog("%@", "[python] \(fwName) preload failed: \(String(cString: cstr))")
        }
    }

    /// Two stub frameworks must be in the flat namespace before scipy
    /// gets imported:
    ///   • libscipy_blas_stubs   — _dcabs1_, _lsame_ for cython_blas
    ///   • libfortran_io_stubs   — __FortranA* for arpack / propack
    /// Both ship as .frameworks under <App>.app/Frameworks/. Order
    /// doesn't matter; their symbol sets are disjoint.
    private func preloadScipySupportFrameworks() {
        preloadStubFramework("libscipy_blas_stubs")
        preloadStubFramework("libfortran_io_stubs")
    }

    private func configureEnvironmentBeforeInitialize() throws {
        guard !environmentConfigured else { return }
        preloadScipySupportFrameworks()

        let fileManager = FileManager.default
        let bundleURL = Bundle.main.bundleURL

        // BeeWare stdlib (installed by scripts/install-python-stdlib.sh).
        let stdlibURL = bundleURL.appendingPathComponent("python-stdlib", isDirectory: true)
        let stdlibPath = stdlibURL.path
        let dynloadPath = stdlibURL.appendingPathComponent("lib-dynload", isDirectory: true).path
        let osModule = stdlibURL.appendingPathComponent("os.py").path
        let encodingsDir = stdlibURL.appendingPathComponent("encodings", isDirectory: true).path
        guard fileManager.fileExists(atPath: stdlibPath),
              fileManager.fileExists(atPath: osModule),
              fileManager.fileExists(atPath: encodingsDir) else {
            throw RuntimeError.message(
                "Python stdlib missing at \(stdlibPath). " +
                "Run-Script phase 'Install Python stdlib' must succeed.")
        }

        // BeeWare-shaped layout — install-python-stdlib.sh consolidates
        // every SwiftPM `python-ios-lib_*.bundle/<pkg>` into
        // `<App>/app_packages/site-packages/<pkg>` so the App Store
        // wrap-loose-dylibs.sh script can find them.
        //
        // We add BOTH paths to sys.path because consolidation may be
        // partial (e.g. archive build moved some bundles, dev/Run build
        // didn't, or vice-versa). app_packages/site-packages may exist
        // but be empty/incomplete; the python-ios-lib_*.bundle dirs may
        // also still be present. Including both means whichever has the
        // package, Python finds it.
        let sitePackages = bundleURL
            .appendingPathComponent("app_packages/site-packages",
                                    isDirectory: true).path
        var pyLibBundles: [String] = []
        if fileManager.fileExists(atPath: sitePackages) {
            pyLibBundles.append(sitePackages)
        }
        if let entries = try? fileManager.contentsOfDirectory(atPath: bundleURL.path) {
            for name in entries where name.hasPrefix("python-ios-lib_") && name.hasSuffix(".bundle") {
                pyLibBundles.append(bundleURL.appendingPathComponent(name).path)
            }
        }
        // Stable ordering: site-packages first (consolidated wins on
        // collision), then bundles alphabetical.
        if pyLibBundles.count > 1 {
            let sp = pyLibBundles.first
            let rest = Array(pyLibBundles.dropFirst()).sorted()
            pyLibBundles = (sp.map { [$0] } ?? []) + rest
        }

        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        let userSitePath = documentsURL?.appendingPathComponent("site-packages", isDirectory: true).path ?? ""
        if !userSitePath.isEmpty {
            try? fileManager.createDirectory(atPath: userSitePath, withIntermediateDirectories: true)
        }
        // python-metadata/ holds *.dist-info dirs harvested by the build
        // script — needed for importlib.metadata.version("click") etc.
        let metadataPath = bundleURL.appendingPathComponent("python-metadata", isDirectory: true).path
        let metadataPaths: [String] = fileManager.fileExists(atPath: metadataPath) ? [metadataPath] : []

        let pythonPath = ([stdlibPath, dynloadPath] + pyLibBundles + metadataPaths + [userSitePath])
            .filter { !$0.isEmpty }
            .joined(separator: ":")
        let pythonRoot = stdlibPath
        let toolDir = try ensureToolOutputDirectory().path

        setenv("PYTHONHOME", pythonRoot, 1)
        setenv("PYTHONPATH", pythonPath, 1)
        setenv("PYTHONNOUSERSITE", "1", 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
        setenv("MPLCONFIGDIR", toolDir, 1)

        // BeeWare's per-arch _sysconfigdata; without this pydoc (used
        // transitively by scipy) crashes with AttributeError 'installed_base'.
        #if targetEnvironment(simulator)
            #if arch(arm64)
                setenv("_PYTHON_SYSCONFIGDATA_NAME", "_sysconfigdata__ios_arm64-iphonesimulator", 1)
            #else
                setenv("_PYTHON_SYSCONFIGDATA_NAME", "_sysconfigdata__ios_x86_64-iphonesimulator", 1)
            #endif
        #else
            setenv("_PYTHON_SYSCONFIGDATA_NAME", "_sysconfigdata__ios_arm64-iphoneos", 1)
        #endif

        // CRITICAL: force Python to use the system malloc for ALL
        // allocations instead of its own `pymalloc` arena allocator.
        //
        // Why: pymalloc keeps freed memory in a per-arena pool and
        // NEVER returns pages to the OS during a process's lifetime.
        // That means even after `gc.collect()` + explicit ref drops,
        // the kernel still sees our RSS as elevated, iOS jetsam
        // counts it against our budget, and a memory-heavy manim
        // scene leaves 3–7 GB of RSS "stuck" after it finishes even
        // though Python-visible objects are all dead.
        //
        // With `PYTHONMALLOC=malloc`, Python uses Darwin's system
        // malloc. Darwin DOES return freed pages on
        // `malloc_zone_pressure_relief()` (which we call from our
        // between-scene cleanup). End-to-end effect: after
        // scene.render() finishes + cleanup runs, RSS actually
        // drops back to baseline, visible to iOS, jetsam forgets.
        //
        // Cost: system malloc is slightly slower than pymalloc for
        // very small allocations — a few-percent overall. Acceptable
        // trade for not getting jetsam-killed at scene 2.
        //
        // Must be set BEFORE Py_Initialize; has no effect after.
        setenv("PYTHONMALLOC", "malloc", 1)

        // iOS's /tmp resolves to the system-owned /private/var/tmp which is
        // read-only for sandboxed apps. Point TMPDIR / TMP / TEMP at the
        // writable per-app container tmp so Python's tempfile.gettempdir(),
        // PIL's Image.save() default, pip's build cache etc. all work.
        let tmpDir = NSTemporaryDirectory()
        setenv("TMPDIR", tmpDir, 1)
        setenv("TMP",    tmpDir, 1)
        setenv("TEMP",   tmpDir, 1)

        environmentConfigured = true
    }

    private func ensureToolOutputDirectory() throws -> URL {
        if let cached = toolOutputDirectoryURL {
            return cached
        }
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw RuntimeError.message("Unable to resolve documents directory for Python tool output.")
        }
        let outputURL = documentsURL.appendingPathComponent("ToolOutputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        toolOutputDirectoryURL = outputURL
        return outputURL
    }

    private func mainGlobals() throws -> PyObjectPointer {
        guard let module = "__main__".withCString({ PyImport_AddModule($0) }) else {
            throw RuntimeError.message("Unable to load Python __main__ module.")
        }
        guard let globals = PyModule_GetDict(module) else {
            throw RuntimeError.message("Unable to access Python global dictionary.")
        }
        return globals
    }

    /// Globals dict of a DEDICATED module (`__codebench_exec__`) used to
    /// run tool/render code. Kept separate from `__main__` so the
    /// long-lived `offlinai_shell.repl` thread (which execs the user's
    /// interactive commands in `__main__`) and the render path don't race
    /// on the same module dict. PyImport_AddModule creates the module on
    /// first use and returns the existing one thereafter, so the dict is
    /// stable across runs (matching the previous `__main__` semantics).
    private func execGlobals() throws -> PyObjectPointer {
        guard let module = "__codebench_exec__".withCString({ PyImport_AddModule($0) }) else {
            throw RuntimeError.message("Unable to load Python __codebench_exec__ module.")
        }
        guard let globals = PyModule_GetDict(module) else {
            throw RuntimeError.message("Unable to access Python exec global dictionary.")
        }
        // Ensure __builtins__ is present — a freshly created module dict
        // from PyImport_AddModule does NOT have it, and exec/eval needs it
        // to resolve builtins (print, open, __import__, …).
        let hasBuiltins = "__builtins__".withCString { PyDict_GetItemString(globals, $0) } != nil
        if !hasBuiltins, let main = try? mainGlobals(),
           let mainBuiltins = "__builtins__".withCString({ PyDict_GetItemString(main, $0) }) {
            _ = "__builtins__".withCString { PyDict_SetItemString(globals, $0, mainBuiltins) }
        }
        return globals
    }

    private func runStatements(_ source: String, filename: String, in evalGlobals: PyObjectPointer? = nil) throws {
        // Crash-proof GIL guard: every path to PyEval_EvalCode must hold
        // the GIL. On Mac "Designed for iPad" we've seen EXC_BAD_ACCESS
        // deep inside the evaluator; most commonly the culprit is a
        // missing GIL acquire on a background thread. Surface the bug as
        // a throwable error instead of a SIGBUS.
        if PyGILState_Check() == 0 {
            let who = Thread.current.description
            NSLog("[PythonRuntime] runStatements called without GIL on %@ " +
                  "(filename=%@, source.count=%d) — refusing to evaluate",
                  who, filename, source.count)
            throw RuntimeError.message(
                "Python evaluator called without GIL on \(who); " +
                "wrap the call in PyGILState_Ensure / Release.")
        }
        let compiled = source.withCString { sourcePointer in
            filename.withCString { filenamePointer in
                Py_CompileString(sourcePointer, filenamePointer, fileInputMode)
            }
        }
        guard let codeObject = compiled else {
            throw RuntimeError.message(currentPythonError() ?? "Failed to compile Python source.")
        }
        defer { Py_DecRef(codeObject) }

        let globals = try evalGlobals ?? mainGlobals()
        // Breadcrumb: if PyEvK1al_EvalCode SIGBUSes (seen on Mac Designed-
        // for-iPad when an iOS-built C extension fails to properly load
        // its dylib and stores a stale function pointer), this NSLog is
        // the last thing in Console.app — tells us which source was the
        // trigger.
        guard let result = PyEval_EvalCode(codeObject, globals, globals) else {
            throw RuntimeError.message(currentPythonError() ?? "Failed to execute Python code.")
        }
        Py_DecRef(result)
    }

    private func setGlobalString(_ value: String, key: String, globals: PyObjectPointer) throws {
        let pyValue = value.withCString { PyUnicode_FromString($0) }
        guard let pyValue else {
            throw RuntimeError.message(currentPythonError() ?? "Unable to convert Swift string for Python.")
        }
        defer { Py_DecRef(pyValue) }

        let status = key.withCString { keyPointer in
            PyDict_SetItemString(globals, keyPointer, pyValue)
        }
        if status != 0 {
            throw RuntimeError.message(currentPythonError() ?? "Unable to store Python runtime variable.")
        }
    }

    private func getGlobalString(_ key: String, globals: PyObjectPointer) -> String {
        let object = key.withCString { keyPointer in
            PyDict_GetItemString(globals, keyPointer)
        }
        guard let object else { return "" }
        return pythonString(from: object) ?? ""
    }

    private func pythonString(from object: PyObjectPointer) -> String? {
        var size: PySsizeT = 0
        if let utf8 = PyUnicode_AsUTF8AndSize(object, &size) {
            return String(cString: utf8)
        }
        guard let rendered = PyObject_Str(object) else {
            return nil
        }
        defer { Py_DecRef(rendered) }
        var renderedSize: PySsizeT = 0
        guard let utf8 = PyUnicode_AsUTF8AndSize(rendered, &renderedSize) else {
            return nil
        }
        return String(cString: utf8)
    }

    private func currentPythonError() -> String? {
        guard PyErr_Occurred() != nil else {
            return nil
        }
        var type: PyObjectPointer?
        var value: PyObjectPointer?
        var traceback: PyObjectPointer?
        PyErr_Fetch(&type, &value, &traceback)
        PyErr_NormalizeException(&type, &value, &traceback)
        defer {
            if let type { Py_DecRef(type) }
            if let value { Py_DecRef(value) }
            if let traceback { Py_DecRef(traceback) }
        }
        if let value, let text = pythonString(from: value), !text.isEmpty {
            return text
        }
        if let type, let text = pythonString(from: type), !text.isEmpty {
            return text
        }
        return "Unknown Python error."
    }

    private func pythonQuoted(_ value: String) -> String {
        var escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    private func pythonArrayLiteral(_ values: [String]) -> String {
        let encoded = values.map { pythonQuoted($0) }
        return "[\(encoded.joined(separator: ", "))]"
    }


    private static let executionWrapperScript = """
import base64, io, os, sys, time, traceback, uuid, warnings
warnings.filterwarnings("ignore", category=SyntaxWarning)
warnings.filterwarnings("ignore", category=DeprecationWarning)

__codebench_stdout = ""
__codebench_stderr = ""
__codebench_plot_path = ""
__codebench_failed = ""
__codebench_prompt = ""
# The errors it ended with, as JSON: line, column, message.
__codebench_errors = "[]"
_ms_stop = None
_ms_charts = None
# The scene chosen in the app, "" for all of them. Swift puts it in as a
# literal: read from a global, it has been seen to arrive empty.
_codebench_picker_target_locked = (__CODEBENCH_TARGET_SCENE_LITERAL__ or "").strip()
_t0 = time.time()
# On iOS there's no real tty — sys.__stderr__ may be broken (Errno 5).
# Use a StringIO log buffer that we can read later if needed.
_log_buf = io.StringIO()
def _log(msg):
    # Internal wrapper diagnostics — go to Xcode console only, not to
    # the user-facing terminal. The terminal already shows real Python
    # stdout/stderr via the PTY redirect, so adding [py-exec] noise on
    # top would clutter every command (`ls`, `pip list`, etc.).
    line = f"[py-exec] [{time.time()-_t0:.2f}s] {msg}"
    _log_buf.write(line + "\\n")
    try:
        sys.__stderr__.write(line + "\\n")
        sys.__stderr__.flush()
    except Exception:
        pass

def _ms_show_result(_path):
    # Says that a finished file is ready to look at while the run goes on.
    # The app reads it from here rather than searching the folders, where it
    # would also find files that are still being written.
    try:
        _f = os.path.join(globals().get('__codebench_tool_dir', ''), '_latest_result.txt')
        with open(_f + '.tmp', 'w', encoding='utf-8') as _h:
            _h.write(_path)
        os.replace(_f + '.tmp', _f)
    except OSError:
        pass

# The Stop button writes _cancel_render.txt in the tool folder; the app
# removes a stale one when it starts a run. A thread looks for it for as long
# as the script and its renders run — a slow download, a long computation, a
# scene, joining the videos — and raises KeyboardInterrupt in the thread that
# runs them. That lands at the next line of Python, so only a single long C
# call (one cairo fill at 8K, one matrix product) still has to finish first.
class _MSStop:
    def __init__(self, watching):
        import threading
        self.path = os.path.join(globals().get('__codebench_tool_dir', ''),
                                 '_cancel_render.txt')
        self.run_thread = threading.get_ident()
        self.over = threading.Event()
        self.turn = threading.Lock()
        import ctypes
        self.nothing = ctypes.py_object()
        self.raise_there = ctypes.pythonapi.PyThreadState_SetAsyncExc
        self.raise_there.argtypes = [ctypes.c_ulong, ctypes.py_object]
        self.raise_there.restype = ctypes.c_int
        if watching:
            threading.Thread(target=self._watch, name='stop-watch', daemon=True).start()

    def _watch(self):
        while not self.over.wait(0.2):
            if not os.path.exists(self.path):
                continue
            try:
                os.remove(self.path)
            except OSError:
                pass
            # Again after a while if the run is still going: a script's bare
            # `except:` can swallow the first one. Not sooner, because manim
            # needs a few seconds to close the video it was writing.
            while True:
                with self.turn:
                    if self.over.is_set():
                        return
                    self.raise_there(self.run_thread, KeyboardInterrupt)
                if self.over.wait(15):
                    return

    def finished(self):
        # Nothing is left to stop, or the stop has arrived. One that was
        # raised but hasn't landed yet is taken back, so it can't end
        # whatever this thread does next.
        while True:
            try:
                self.over.set()
                with self.turn:
                    self.raise_there(self.run_thread, self.nothing)
                return
            except KeyboardInterrupt:
                pass

# Ends the run with a message. Not an Exception, so that nothing on the way
# out takes it for a failure to carry on from.
class _MSCannotRun(BaseException):
    pass

def _ms_failed(_error):
    # Notes the error for the editor, and says what went wrong.
    global __codebench_failed, __codebench_errors
    __codebench_failed = "1"
    try:
        import json
        import manimstudio_output as _o
        __codebench_errors = json.dumps(json.loads(__codebench_errors) + [_o.place(_error)])
        print(_o.explain(_error), end="", flush=True)
    except Exception:
        traceback.print_exception(_error)

_log("Decoding code...")
_offlinai_code = base64.b64decode(__codebench_code_b64.encode("utf-8")).decode("utf-8", "replace")
_log(f"Code decoded ({len(_offlinai_code)} chars)")

# Pre-load the Fortran I/O runtime stubs so scipy's ARPACK (and any other
# flang-compiled extension) can resolve `_Fortran*` symbols at dlopen time.
# The stubs live in the app bundle's Frameworks/ directory. Searching for
# it: iOS Python sys.path entries include the app bundle resource paths,
# so we scan them for anything that looks like the bundle root and build
# the Frameworks/libfortran_io_stubs.dylib path from there.
try:
    import ctypes
    import os as _os_stub
    _candidates = []
    # (1) Derive from entries of sys.path that point into the app bundle.
    for _p in sys.path:
        if _p.endswith(".app") or ".app/" in _p:
            # Trim everything after CodeBench.app to get bundle root.
            _root = (_p.split(".app/", 1)[0] + ".app") if ".app/" in _p else _p
            _candidates.append(_os_stub.path.join(_root, "Frameworks", "libfortran_io_stubs.dylib"))
            break
    # (2) Fallbacks
    _candidates += [
        "@rpath/libfortran_io_stubs.dylib",
        "libfortran_io_stubs.dylib",
    ]
    _loaded = False
    _errs = []
    for _candidate in _candidates:
        try:
            ctypes.CDLL(_candidate, mode=ctypes.RTLD_GLOBAL)
            _log(f"pre-loaded fortran IO stubs from {_candidate}")
            _loaded = True
            break
        except OSError as _e:
            _errs.append(f"{_candidate}: {_e}")
    if not _loaded:
        # Only surface this to the user's terminal if it actually
        # matters (scipy arpack / propack fail without the stubs).
        _log("fortran IO stubs preload failed; scipy arpack/propack will crash")
        _log(f"tried {len(_candidates)} paths:")
        for _e in _errs[:4]:
            _log(f"  {_e}")
except Exception as _fe:
    _log(f"fortran IO stubs preload skipped: {type(_fe).__name__}: {_fe}")

# Streaming stdout/stderr — writes to file immediately so Swift can poll,
# AND tees to the previously-active sys.stdout/stderr (the PTY pipe set up
# by ensureRuntimeReady) so the user sees manim/tqdm/rich output live in
# the SwiftTerm terminal pane while the render is running.
class _StreamWriter:
    # Writes to BOTH the _stream_*.txt file (for Swift polling — needed
    # because the polling loop is the canonical "Python finished" signal)
    # AND directly to the PTY pipe fd (for real-time streaming to
    # SwiftTerm). Without the PTY tee, output only appears in batches
    # whenever the OS flushes the file — on iOS device that can lag
    # several seconds, making manim/tqdm progress feel frozen.
    _pty_fd_str = globals().get('__codebench_pty_fd', '')
    _pty_fd = int(_pty_fd_str) if _pty_fd_str.isdigit() else -1

    def __init__(self, path):
        self._buf = io.StringIO()
        self._f = open(path, 'w', encoding='utf-8') if path else None
    def write(self, s):
        if s:
            try:
                self._buf.write(s)
            except (ValueError, OSError):
                pass
            if self._f:
                try:
                    self._f.write(s)
                    self._f.flush()
                except (ValueError, OSError):
                    pass
            # Tee to PTY pipe — bytes go straight to SwiftTerm with no
            # file-system buffering in the way. os.write() is unbuffered.
            if _StreamWriter._pty_fd >= 0:
                try:
                    os.write(_StreamWriter._pty_fd, s.encode('utf-8', 'replace'))
                except (ValueError, OSError, BlockingIOError):
                    pass
        return len(s) if s else 0
    def flush(self):
        if self._f:
            try:
                self._f.flush()
            except (ValueError, OSError):
                pass
    def getvalue(self):
        return self._buf.getvalue()
    def close(self):
        if self._f:
            self._f.close()
    def fileno(self):
        raise io.UnsupportedOperation("fileno")
    @property
    def encoding(self):
        return 'utf-8'
    def isatty(self):
        return True
    def readable(self):
        return False
    def writable(self):
        return True

_stream_dir = globals().get('__codebench_tool_dir', '')
_out_stream = _StreamWriter(os.path.join(_stream_dir, '_stream_stdout.txt') if _stream_dir else '')
_err_stream = _StreamWriter(os.path.join(_stream_dir, '_stream_stderr.txt') if _stream_dir else '')
_old_stdout, _old_stderr = sys.stdout, sys.stderr
sys.stdout, sys.stderr = _out_stream, _err_stream
try:
    # Import numpy and create SafeArray subclass so `if array:` never crashes
    _log("Importing numpy...")
    try:
        import numpy as np
        np.seterr(divide='ignore', invalid='ignore')

        # ndarray.__bool__ raises on multi-element arrays. We can't patch the
        # immutable builtin type, but we CAN subclass it. SafeArray.__bool__
        # falls back to .any(), and __array_finalize__ ensures ALL numpy ops
        # (ufuncs, slicing, arithmetic) propagate the subclass automatically.
        class SafeArray(np.ndarray):
            def __new__(cls, input_array):
                return np.asarray(input_array).view(cls)
            def __array_finalize__(self, obj):
                pass
            def __bool__(self):
                if self.size == 0: return False
                if self.size == 1: return bool(self.flat[0])
                return bool(self.any())
            def __and__(self, other):
                return np.bitwise_and(np.asarray(self), np.asarray(other)).view(SafeArray)
            def __or__(self, other):
                return np.bitwise_or(np.asarray(self), np.asarray(other)).view(SafeArray)

        # Patch numpy functions ONCE so they return SafeArray.
        # Guard: skip if already patched (script re-runs per execution).
        if not getattr(np, '_offlinai_patched', False):
            np._offlinai_patched = True

            _np_creators = [
                'linspace', 'arange', 'zeros', 'ones', 'array', 'asarray',
                'empty', 'full', 'zeros_like', 'ones_like', 'empty_like',
                'full_like', 'logspace', 'geomspace', 'eye', 'identity',
                'diag', 'fromfunction', 'copy',
            ]
            for _fn_name in _np_creators:
                _orig = getattr(np, _fn_name, None)
                if _orig is None:
                    continue
                def _make_safe(_orig_fn):
                    def _wrapper(*a, **k):
                        r = _orig_fn(*a, **k)
                        if isinstance(r, np.ndarray) and type(r) is np.ndarray:
                            return r.view(SafeArray)
                        return r
                    _wrapper.__name__ = _orig_fn.__name__
                    return _wrapper
                setattr(np, _fn_name, _make_safe(_orig))

            # meshgrid returns a list of arrays
            _orig_meshgrid = np.meshgrid
            def _safe_meshgrid(*a, **k):
                results = _orig_meshgrid(*a, **k)
                return [r.view(SafeArray) if isinstance(r, np.ndarray) else r for r in results]
            np.meshgrid = _safe_meshgrid

            # random functions
            for _rng_name in ['rand', 'randn', 'random', 'uniform', 'normal', 'randint']:
                _orig_rng = getattr(np.random, _rng_name, None)
                if _orig_rng:
                    def _make_safe_rng(_orig_fn):
                        def _wrapper(*a, **k):
                            r = _orig_fn(*a, **k)
                            if isinstance(r, np.ndarray) and type(r) is np.ndarray:
                                return r.view(SafeArray)
                            return r
                        return _wrapper
                    setattr(np.random, _rng_name, _make_safe_rng(_orig_rng))

            _log(f"numpy {np.__version__} OK (SafeArray patched)")
        else:
            _log(f"numpy {np.__version__} OK (already patched)")
    except Exception as _e:
        _log(f"numpy failed: {_e}")

    # What plt.show(), fig.show() and Image.show() show goes to the preview.
    # Their hooks go in when the script imports the library, not up front:
    # importing matplotlib and plotly for every run cost ~1 s, and manim
    # scenes rarely use either.
    _ms_shown = []
    def _ms_chart_shown(_path):
        _ms_shown.append(_path)
        _ms_show_result(_path)
    try:
        import manimstudio_charts as _ms_charts
        _ms_charts.install()
        _ms_charts.preview = _ms_chart_shown
    except Exception as _e:
        _ms_charts = None
        _log(f"charts can't be shown: {type(_e).__name__}: {_e}")

    # Configure manim for iOS (if available)
    try:
        import manim
        import manimstudio_output as _ms_output
        # The interpreter lives as long as the app, so one script's
        # config.background_color or Text.set_default(...) would still apply
        # to the next. Put manim's settings back to what they were before any
        # script ran; the app's own are applied below. (manimstudio_shell
        # notes them as manim is imported.)
        if not hasattr(manim, '_ms_session'):
            manim._ms_session = _ms_output.Session(manim)
        import manimstudio_gpu as _ms_gpu
        _ms_gpu.install(manim)
        _ms_gpu.new_render()
        if manim._ms_session.user == 'terminal':
            raise _MSCannotRun(
                "[manim] the terminal's manim command is still running. Wait for "
                "it to finish, or press Ctrl-C there, then render again.")
        manim._ms_session.user = 'app'
        manim._ms_session.restore()
        # Every run writes to a folder of its own. Earlier results stay until
        # the user deletes them; previews are named apart so that the app can
        # drop old ones (RenderOutputs.tidy).
        _ms_preview = globals().get('__codebench_is_preview', '0') == '1'
        _manim_media = os.path.join(
            __codebench_tool_dir,
            ('preview_' if _ms_preview else 'manim_') + uuid.uuid4().hex[:8])
        os.makedirs(_manim_media, exist_ok=True)
        manim.config.media_dir = _manim_media
        # ImageMobject("photo.png"), SVGMobject and add_sound find what the
        # Assets tab holds by its name alone.
        manim.config.assets_dir = os.path.join(
            os.path.dirname(__codebench_tool_dir), 'Assets')
        manim.config.renderer = "cairo"
        # manim reads the format, the size and the frame rate when a scene is
        # made, not when it is rendered, so they are set here, before the
        # script runs. "auto" writes an mp4, a .mov when the background is
        # transparent (a video with an alpha channel), and a PNG for a scene
        # that has no animations. GIF and HTML are made from the finished mp4.
        _ms_format = (globals().get('__codebench_manim_format', 'mp4') or 'mp4').lower()
        manim.config.format = "auto"
        manim.config.transparent = (_ms_format == 'mov')
        manim.config.preview = False
        manim.config.show_in_file_browser = False
        manim.config.disable_caching = True
        # Logger at ERROR so info-level chatter ("File ready at …",
        # caching messages, partial-movie listings) stays out of the
        # terminal. The default tqdm progress bar is left alone so the
        # user still sees per-animation progress while a long render
        # is running. Our own [manim-debug] / [diag] / [fallback]
        # prefixes are filtered to NSLog by the Swift terminal layer.
        manim.config.verbosity = "ERROR"

        # Apply a resolution index → real Manim resolution. Defined at
        # module level so the render monkey-patch below can reuse it.
        #   0=480p 1=720p 2=1080p 3=1440p 4=4K(2160p)
        #   5=8K(4320p) 6=12K(6480p) 7=14K(7560p)
        # 0-4 use Manim's built-in presets (which set pixel_width,
        # pixel_height AND frame_rate together). Manim has no preset above
        # 4K, so 5-7 set the pixel dimensions explicitly. After the resolution is
        # chosen we override frame_rate with the user's FPS pick so the
        # FPS control is real too (it was previously ignored). 4K/8K are
        # genuinely rendered at full resolution — they are very memory
        # heavy on iPad; the RAM HUD will show how close to the ceiling
        # a given resolution runs.
        def _cb_apply_quality(_cfg, q, fps):
            _preset = {0: 'low_quality', 1: 'medium_quality', 2: 'high_quality',
                       3: 'production_quality', 4: 'fourk_quality'}
            # 8K and up: 16:9 multiples of the 4K base, matching
            # RenderResolution.pixelSize on the Swift side.
            _explicit = {5: (7680, 4320), 6: (11520, 6480),
                         7: (13440, 7560)}
            if q in _preset:
                _cfg.quality = _preset[q]
            elif q in _explicit:
                # manim has no preset above 4K, so these set pixels directly.
                # frame_rate is set here only as a default; the fps selector
                # below overrides it, as it does for the presets.
                _cfg.pixel_width, _cfg.pixel_height = _explicit[q]
                _cfg.frame_rate = 60
            else:
                _cfg.quality = 'high_quality'
            # Custom resolution: the app passes explicit width/height when the
            # user picks "Custom" (else 0). Override the preset's pixel dims.
            try:
                _cw = int(globals().get('__codebench_manim_width', 0) or 0)
                _ch = int(globals().get('__codebench_manim_height', 0) or 0)
            except (TypeError, ValueError):
                _cw = _ch = 0
            if _cw >= 16 and _ch >= 16:
                # Even dimensions only -- yuv420p subsamples chroma 2x2, so an
                # odd width or height has no valid encoding. That is a codec
                # requirement, not a policy, so it stays.
                #
                # There is deliberately no upper bound. It used to clamp both
                # axes to 7680, which silently rendered something other than
                # what was asked for -- a request for 19200x10800 came back as
                # 7680x7680, wrong on both axes and wrong in aspect, with
                # nothing said about it. Whether a size is renderable belongs
                # to the device, and it already answers: the encoder probe
                # picks H.264, then HEVC, then falls to software mpeg4, and the
                # frame queue is bounded by bytes so a 19200x10800 frame (829
                # MB) simply queues fewer. Past the hardware ceiling this gets
                # slow and may fail outright -- but it fails saying so, which
                # beats quietly rendering a different resolution.
                _cfg.pixel_width = _cw - (_cw % 2)
                _cfg.pixel_height = _ch - (_ch % 2)
            # Always re-derive an aspect-correct frame (frame_height fixed at
            # 8.0) so portrait/square renders aren't stretched AND a prior
            # custom frame doesn't leak into the next preset render. For 16:9
            # presets this reproduces manim's default 14.222 × 8.
            try:
                _cfg.frame_height = 8.0
                _cfg.frame_width = 8.0 * float(_cfg.pixel_width) / float(_cfg.pixel_height)
            except Exception:
                pass
            try:
                _f = int(fps)
                if 1 <= _f <= 240:
                    _cfg.frame_rate = float(_f)
            except (TypeError, ValueError):
                pass

        _mq = int(globals().get('__codebench_manim_quality', '0') or '0')
        _mfps = int(globals().get('__codebench_manim_fps', '0') or '0')
        _cb_apply_quality(manim.config, _mq, _mfps)
        _log(f"manim quality idx={_mq} res={manim.config.pixel_width}x{manim.config.pixel_height} fps={manim.config.frame_rate}")
        _ms_app_size = (int(manim.config.pixel_width), int(manim.config.pixel_height),
                        float(manim.config.frame_rate))

        _ms_app_frame = (float(manim.config.frame_width), float(manim.config.frame_height))
        _ms_settled = None

        def _ms_settle_config():
            # Called as each scene is made. A script's own size or frame rate
            # (a 1080x1920 short, say) wins over the Quality setting, as it
            # does on a desktop. A Preview takes the script's shape but not
            # its size: it is meant to be quick.
            global _ms_format, _ms_settled
            _cfg = manim.config
            if str(_cfg.format or '').lower() == 'gif':
                # manim's own GIF is full size and holds every frame in
                # memory at once. The app's is made from the finished video.
                _cfg.format = "auto"
                if not _ms_preview:
                    _ms_format = 'gif'
            _w, _h, _fps = int(_cfg.pixel_width), int(_cfg.pixel_height), float(_cfg.frame_rate)
            _aw, _ah, _afps = _ms_app_size
            if (_w, _h, _fps) in (_ms_app_size, _ms_settled):
                return
            _nw, _nh, _nfps = _w, _h, _fps
            if _ms_preview:
                _k = min(1.0, min(_aw, _ah) / max(min(_w, _h), 1))
                _nw, _nh, _nfps = _w * _k, _h * _k, min(_fps, _afps)
            # Even sizes only: the video formats store colour at half size.
            _cfg.pixel_width = max(int(round(_nw / 2)) * 2, 2)
            _cfg.pixel_height = max(int(round(_nh / 2)) * 2, 2)
            _cfg.frame_rate = _nfps
            if ((_w, _h) != (_aw, _ah)
                    and (float(_cfg.frame_width), float(_cfg.frame_height)) == _ms_app_frame):
                # Only the pixels were set: the frame goes back from the one
                # for the app's size to manim's own, which the camera fits to
                # the new shape.
                _cfg.frame_height = 8.0
                _cfg.frame_width = 8.0 * 16 / 9
            _ms_settled = (int(_cfg.pixel_width), int(_cfg.pixel_height), float(_cfg.frame_rate))
            print(f"[manim] this script sets its own size, {_w}×{_h} at {_fps:g} fps; "
                  + (f"previewing it at {_cfg.pixel_width}×{_cfg.pixel_height}, {_nfps:g} fps"
                     if _ms_preview else
                     f"using that instead of the app's {_aw}×{_ah} at {_afps:g} fps"),
                  flush=True)

        # Render through the app: progress, Stop, the encoder's fallback and
        # the chosen output format. Installed once per launch; the functions
        # read this run's settings from the globals each time.
        if not getattr(manim.Scene, '_offlinai_patched', False):
            _orig_render = manim.Scene.render
            from manim.scene.scene_file_writer import SceneFileWriter
            _orig_write_frame = SceneFileWriter.write_frame

            # Progress for iOS's background-task indicator. While a render
            # runs the app reads this file (BackgroundTaskGuard.swift) and
            # shows it in the system's progress UI, and iOS ends a background
            # task that stops reporting progress. Manim finds its animations
            # as construct() runs, so only the current one's length is known.
            # `run` ties the counts to one execution of this wrapper
            # (__codebench_run_id); a new run starts them over. `tex` counts
            # formulas typeset and `joined` frames re-encoded while combining:
            # both take time without writing a frame, and the app treats any
            # change here as the render still moving.
            _progress = {'run': None, 'scene': '', 'phase': 'setup', 'play': -1,
                         'play_frames': 0, 'play_expected': 0, 'frames': 0,
                         'tex': 0, 'tex_pending': False, 'joined': 0}
            _progress_scene = [None]
            _progress_written = [0.0]

            def _progress_sync_run():
                _run = globals().get('__codebench_run_id', '')
                if _progress['run'] != _run:
                    _progress.update(run=_run, scene='', phase='setup', play=-1,
                                     play_frames=0, play_expected=0, frames=0,
                                     tex=0, tex_pending=False, joined=0)

            def _progress_write(force=False):
                import json as _pj, time as _pt
                _now = _pt.monotonic()
                if not force and _now - _progress_written[0] < 0.25:
                    return
                _progress_written[0] = _now
                _path = os.path.join(globals().get('__codebench_tool_dir', ''),
                                     '_render_progress.json')
                try:
                    with open(_path + '.tmp', 'w') as _pf:
                        _pj.dump(_progress, _pf)
                    os.replace(_path + '.tmp', _path)
                except Exception:
                    pass

            def _progress_phase(phase, scene=None):
                _progress_sync_run()
                _progress['phase'] = phase
                if scene is not None:
                    _progress.update(scene=scene, play=-1, play_frames=0,
                                     play_expected=0)
                _progress_write(force=True)

            def _progress_frames(fw, n):
                _progress_sync_run()
                try:
                    _play = int(fw.renderer.num_plays)
                except Exception:
                    _play = 0
                if _play != _progress['play']:
                    _progress.update(play=_play, play_frames=0, play_expected=0)
                    try:
                        _progress['play_expected'] = int(round(
                            float(_progress_scene[0].duration)
                            * float(manim.config.frame_rate)))
                    except Exception:
                        pass
                _n = int(n or 1)
                _progress['play_frames'] += _n
                _progress['frames'] += _n
                _progress['phase'] = 'render'
                _progress_write()

            # iOS invalidates the hardware encoder's session whenever the app
            # moves between the foreground and the background, and may not
            # give a background app a new one. A failed hardware encode now
            # splits the animation's clip and carries on (a fresh hardware
            # session, or the software encoder), and the clips are made one
            # encoding again when the scene is combined — see ManimStudio's
            # PythonSupport/manimstudio_encoder.py. Installed before the
            # failure note below, which then wraps its encode loop.
            def _progress_joined(_n):
                _progress_sync_run()
                _progress['joined'] = int(_n)
                _progress_write()

            try:
                import manimstudio_encoder as _ms_encoder
                from manim.utils.ios_encoder import settings as _ms_enc_settings
                _ms_encoder.install(
                    SceneFileWriter,
                    hardware_codec=_ms_enc_settings.codec_for,
                    on_phase=lambda _phase: _progress_phase(_phase),
                    on_progress=_progress_joined)
            except Exception as _mse:
                print(f"[manim] encoder fallback unavailable: "
                      f"{type(_mse).__name__}: {_mse}", flush=True)

            # Typesetting a formula writes no frames and can take seconds —
            # busytex runs xelatex in a web view — so a formula-heavy
            # construct() can go a long while without progress. Count each
            # formula, and say one is being typeset. manim's
            # tex_file_writing imports tex_to_svg from offlinai_latex at call
            # time, so wrapping the module attribute reaches it.
            try:
                import offlinai_latex as _ms_latex
                if not getattr(_ms_latex, '_ms_progress_wrapped', False):
                    _ms_orig_tex_to_svg = _ms_latex.tex_to_svg

                    def _tex_to_svg_with_progress(*a, **kw):
                        _progress_sync_run()
                        _progress['tex_pending'] = True
                        _progress_write(force=True)
                        try:
                            return _ms_orig_tex_to_svg(*a, **kw)
                        finally:
                            _progress['tex'] = _progress.get('tex', 0) + 1
                            _progress['tex_pending'] = False
                            _progress_write(force=True)

                    _ms_latex.tex_to_svg = _tex_to_svg_with_progress
                    _ms_latex._ms_progress_wrapped = True
            except Exception as _tpe:
                print(f"[manim] formula progress unavailable: "
                      f"{type(_tpe).__name__}: {_tpe}", flush=True)

            # python-ios-lib draws MathTex / Tex as vector glyphs: pdflatex in
            # busytex (about 2 s a formula), then the PDF's outlines as an SVG.
            # Its own cache lives in this process and points at the SVG in the
            # render's media folder, which is cleared when the render is over,
            # so every render typeset every formula again. Keep each vector SVG in
            # Caches, keyed by the exact document compiled, so a re-render or a
            # later launch reuses it (as MathCache does for the picture path).
            # Only formulas that came out as vectors are kept; a fallback is
            # never cached. The folder is named for the lib's LaTeX code and
            # the app build, so an update can't hand back an SVG an older
            # version made; trimmed past 50 MB.
            try:
                import offlinai_latex as _ms_latex
                if (hasattr(_ms_latex, '_try_vector_tex')
                        and not getattr(_ms_latex, '_ms_vector_cached', False)):
                    import hashlib as _ms_hl, shutil as _ms_sh
                    _ms_vdir_box = []

                    def _ms_vector_dir():
                        if _ms_vdir_box:
                            return _ms_vdir_box[0]
                        _h = _ms_hl.sha256(str(globals().get('__ms_app_build', '')).encode())
                        _pkg = os.path.dirname(_ms_latex.__file__)
                        for _f in ('__init__.py', 'pdf_vector.py'):
                            with open(os.path.join(_pkg, _f), 'rb') as _fh:
                                _h.update(_fh.read())
                        _root = os.path.join(globals()['__ms_caches_dir'], 'MathTexVector')
                        _d = os.path.join(_root, _h.hexdigest()[:16])
                        os.makedirs(_d, exist_ok=True)
                        for _old in os.listdir(_root):
                            if _old != os.path.basename(_d):
                                _ms_sh.rmtree(os.path.join(_root, _old), ignore_errors=True)
                        _files = [os.path.join(_d, _n) for _n in os.listdir(_d)]
                        _sizes = {_f: os.path.getsize(_f) for _f in _files}
                        _total = sum(_sizes.values())
                        if _total > 50 * 1024 * 1024:
                            for _f in sorted(_files, key=os.path.getmtime):
                                if _total <= 36 * 1024 * 1024:
                                    break
                                try:
                                    os.remove(_f)
                                except OSError:
                                    pass
                                _total -= _sizes[_f]
                        _ms_vdir_box.append(_d)
                        return _d

                    _ms_orig_try_vector = _ms_latex._try_vector_tex

                    def _ms_try_vector_cached(tex_template_body, svg_path):
                        try:
                            _key = _ms_hl.sha256(tex_template_body.encode('utf-8')).hexdigest()
                            _cached = os.path.join(_ms_vector_dir(), _key + '.svg')
                        except Exception:
                            return _ms_orig_try_vector(tex_template_body, svg_path)
                        if os.path.exists(_cached):
                            try:
                                os.makedirs(os.path.dirname(os.path.abspath(str(svg_path))), exist_ok=True)
                                _ms_sh.copyfile(_cached, str(svg_path))
                                os.utime(_cached)  # recently used entries survive trimming
                                return svg_path
                            except OSError:
                                pass
                        _out = _ms_orig_try_vector(tex_template_body, svg_path)
                        if _out is not None:
                            try:
                                _tmp = _cached + '.part'
                                _ms_sh.copyfile(str(_out), _tmp)
                                os.replace(_tmp, _cached)
                            except OSError:
                                pass
                        return _out

                    _ms_latex._try_vector_tex = _ms_try_vector_cached
                    _ms_latex._ms_vector_cached = True
            except Exception as _mve:
                print(f"[manim] formula cache unavailable: "
                      f"{type(_mve).__name__}: {_mve}", flush=True)

            # A writer thread whose encode fails logs "! encode CRASH" and
            # exits (listen_and_write). The renderer doesn't notice: it keeps
            # queueing frames until the bounded queue fills, then waits in
            # queue.put for good. Note the failure so write_frame ends the
            # render with it instead.
            _orig_encode_frame = SceneFileWriter.encode_and_write_frame

            def _encode_noting_failure(self_fw, frame, num_frames):
                try:
                    return _orig_encode_frame(self_fw, frame, num_frames)
                except BaseException as _ee:
                    self_fw._ms_encoder_error = f"{type(_ee).__name__}: {_ee}"
                    raise

            SceneFileWriter.encode_and_write_frame = _encode_noting_failure

            # Combining the partial movies into the final file writes no
            # frames; say so, so the progress keeps moving.
            _orig_fw_finish = SceneFileWriter.finish

            def _finish_with_progress(self_fw, *a, **kw):
                _progress_phase('finishing')
                return _orig_fw_finish(self_fw, *a, **kw)

            SceneFileWriter.finish = _finish_with_progress

            def _capture_write_frame(self_fw, frame_or_renderer, num_frames=1):
                _enc_err = getattr(self_fw, '_ms_encoder_error', None)
                if _enc_err:
                    raise RuntimeError(f"the video encoder stopped: {_enc_err}")
                _progress_frames(self_fw, num_frames)
                # Its errors end the render: manim raises here when the video
                # encoder has stopped or makes no progress.
                _orig_write_frame(self_fw, frame_or_renderer, num_frames)

            SceneFileWriter.write_frame = _capture_write_frame

            def _ms_in_terminal():
                # The terminal's manim command shares this interpreter. Its
                # renders are its own: they keep the options typed there and
                # have nothing to do with the app's buttons.
                import threading
                return threading.current_thread().name == 'codebench-repl'

            _orig_scene_init = manim.Scene.__init__

            def _ms_scene_init(self, *args, **kwargs):
                if not _ms_in_terminal():
                    _ms_settle_config()
                _orig_scene_init(self, *args, **kwargs)

            import functools as _ms_functools
            manim.Scene.__init__ = _ms_functools.wraps(_orig_scene_init)(_ms_scene_init)

            # True while the app renders the script's scenes itself; it then
            # makes the GIF or web page from the result of all of them.
            _ms_app_renders = [False]

            def _ms_scene_result(_scene):
                # What manim wrote for the scene: the video, or the picture of
                # a scene without animations. None if there is neither.
                _plan = _scene.renderer.file_writer.output_plan
                for _p in (_plan.primary_artifact, _plan.fallback_image):
                    if _p and os.path.isfile(_p) and os.path.getsize(_p) > 0:
                        return str(_p)
                _dir = _plan.image_sequence_dir
                if _dir and os.path.isdir(_dir):
                    _pngs = sorted(_n for _n in os.listdir(_dir) if _n.endswith('.png'))
                    if _pngs:
                        return os.path.join(_dir, _pngs[-1])
                return None

            def _ms_make_playable(_paths):
                # manim writes transparent video in an encoding no iPad or
                # iPhone can play; this makes it one they can.
                _progress_phase('finishing')
                try:
                    import manimstudio_encoder as _me
                    from manim.scene.scene_file_writer import to_av_frame_rate as _rate
                    for _p in _paths:
                        _ms_output.make_playable(
                            _p, rate=_rate(manim.config.frame_rate),
                            options=_me.hardware_options('hevc_videotoolbox'),
                            on_progress=_progress_joined)
                except Exception as _ce:
                    print(f"[manim] this device can't encode a transparent video of "
                          f"{manim.config.pixel_width}×{manim.config.pixel_height} "
                          f"({type(_ce).__name__}: {_ce}). It stays a QuickTime "
                          f"Animation file: video editors on a computer open it, "
                          f"this device can't play it.", flush=True)

            def _ms_in_chosen_format(_path, _title):
                # The Output format menu's GIF and HTML, from a finished video.
                if _ms_format not in ('gif', 'html') or not _path.endswith('.mp4'):
                    return _path
                _progress_phase('finishing')
                _new = os.path.splitext(_path)[0] + '.' + _ms_format
                try:
                    if _ms_format == 'gif':
                        print("[manim] making the GIF…", flush=True)
                        _gw, _gh, _gn = _ms_output.make_gif(
                            _path, _new, fps=float(manim.config.frame_rate),
                            on_progress=_progress_joined)
                        print(f"[manim] GIF: {_gw}×{_gh}, {_gn} pictures, "
                              f"{os.path.getsize(_new) / 1e6:.1f} MB", flush=True)
                    else:
                        print("[manim] making the web page…", flush=True)
                        _ms_output.make_html(_path, _new, _title)
                except Exception as _ce:
                    print(f"[manim] couldn't make the {_ms_format.upper()} "
                          f"({type(_ce).__name__}: {_ce}); here is the video instead",
                          flush=True)
                    return _path
                return _new

            def _offlinai_manim_render(self, *args, **kwargs):
                global __codebench_plot_path
                if _ms_in_terminal():
                    return _orig_render(self, *args, **kwargs)
                import manim as _m

                # Apply the Encoding controls through the library's own
                # settings object.
                #
                # Not via the environment: os.environ is a snapshot Python
                # takes when it imports `os`, so a setenv() from Swift after
                # the interpreter is up never reaches it — which is why the
                # sidebar could say 32 while the render queued 2. Globals go
                # through the interpreter itself, so they always arrive.
                try:
                    from manim.utils.ios_encoder import settings as _ios_settings
                    _c = (globals().get('__codebench_video_codec', 'auto') or 'auto').lower()
                    # An encoder that can't take this size is passed over, as
                    # Controls says. In the background none can be asked.
                    from manim.utils import ios_encoder as _enc
                    _size = (_m.config.pixel_width, _m.config.pixel_height)
                    if _ms_gpu.in_front() and (
                            (_c == 'h264' and not _enc.hardware_h264_available(*_size))
                            or (_c == 'hevc' and not _enc.hardware_hevc_available(*_size))
                            or (_c == 'mpeg4' and max(_size) > 8190)):
                        _c = 'auto'
                    _ios_settings.video_codec = {
                        'h264':  'h264_videotoolbox',
                        'hevc':  'hevc_videotoolbox',
                        'mpeg4': 'mpeg4',
                    }.get(_c)          # None for auto -> probe the hardware
                    _qd = (globals().get('__codebench_queue_depth', 'auto') or 'auto').lower()
                    _ios_settings.frame_queue_frames = None if _qd == 'auto' else int(_qd)
                    _qb = int(globals().get('__codebench_queue_budget', 256) or 256)
                    if _qb > 0:
                        _ios_settings.frame_queue_budget_mb = _qb
                    _shown = (_ios_settings.frame_queue_frames
                              if _ios_settings.frame_queue_frames is not None else 'auto')
                    print(f"[manim-debug] render settings: "
                          f"codec={_ios_settings.video_codec or 'auto'} "
                          f"queue_frames={_shown} "
                          f"budget={_ios_settings.frame_queue_budget_mb}MB", flush=True)
                except Exception as _se:
                    print(f"[manim] render settings unavailable: "
                          f"{type(_se).__name__}: {_se}", flush=True)

                _m.config.from_animation_number = 0
                _m.config.upto_animation_number = -1
                _progress_scene[0] = self
                _progress_phase('setup', scene=type(self).__name__)
                try:
                    _rerun = _orig_render(self, *args, **kwargs)
                finally:
                    # Don't keep the scene alive past its render; the cleanup
                    # after it counts on dropping every reference.
                    _progress_scene[0] = None
                _progress_phase('finishing')
                _result = _ms_scene_result(self)
                if _result is None:
                    print(f"[manim] {type(self).__name__} wrote no video or image", flush=True)
                    return _rerun
                if not _ms_app_renders[0]:
                    if _result.endswith('.mov'):
                        _ms_make_playable([_result])
                    _result = _ms_in_chosen_format(_result, type(self).__name__)
                __codebench_plot_path = _result
                # A transparent video waits until it is in an encoding this
                # device can play.
                if not (_ms_app_renders[0] and _result.endswith('.mov')):
                    _ms_show_result(_result)
                print(f"[manim rendered] {_result}", flush=True)
                return _rerun

            manim.Scene.render = _offlinai_manim_render
            manim.Scene._offlinai_patched = True

        # ── Per-animation cleanup monkey-patch ────────────────────
        # Deliberately OUTSIDE the render-patch guard above. The
        # render patch is install-once; the Python runtime is
        # long-lived, so a prior run sets `_offlinai_patched = True`
        # and the render block is skipped on subsequent runs.
        # The play patch has its OWN guard so it installs exactly
        # once, independently of the render patch. If this were
        # nested like before, re-runs never got the play patch and
        # the `[splt] play #N` lines never appeared — which is
        # exactly the symptom we debugged.
        if not getattr(manim.Scene, "_offlinai_play_patched", False):
            _orig_play = manim.Scene.play
            _play_count = [0]   # cell so closure can bump it

            def _offlinai_play_with_cleanup(self, *_a, **_kw):
                try:
                    _r = _orig_play(self, *_a, **_kw)
                finally:
                    _play_count[0] += 1
                    # PER-PLAY cleanup is intentionally MINIMAL:
                    # only safe cache drops + RSS logging. The
                    # previous attempt ran gc.collect() and
                    # malloc_pressure_relief on every play, which
                    # raced with manim's SceneFileWriter writer
                    # thread (which can still be mid-write when
                    # play() returns) and crashed with
                    # EXC_BAD_ACCESS (0x137600000-style use-
                    # after-free). Heavy cleanup belongs in the
                    # BETWEEN-SCENE hook where the writer thread
                    # has been joined.
                    try:
                        import psutil as _pp
                        import manim as _pmx
                        # Safe: clear TeX/SVG string→mob dicts.
                        # `.clear()` only drops references; nothing
                        # else is iterating over these between plays.
                        for _path, _attr in (
                                (_pmx, '_tex_string_to_mob_map'),
                                (_pmx, '_tex_cache'),
                                (getattr(_pmx, 'mobject', None),
                                 '_tex_cache'),):
                            if _path is None:
                                continue
                            _c = getattr(_path, _attr, None)
                            if _c is not None and hasattr(_c, 'clear'):
                                try: _c.clear()
                                except Exception: pass

                        _n = _play_count[0]
                        # Use phys_footprint (what Xcode/jetsam see)
                        # not psutil.rss (undercounts by ~2x on iOS
                        # because it misses compressed / IOSurface /
                        # VideoToolbox encoder buffers).
                        _phys_mb = -1
                        try:
                            import ctypes as _tc
                            _lS = _tc.CDLL("/usr/lib/libSystem.dylib")
                            _b = (_tc.c_uint64 * 64)()
                            _cnt = _tc.c_uint32(_tc.sizeof(_b) // 4)
                            _lS.mach_task_self.restype = _tc.c_uint32
                            _lS.task_info.argtypes = [
                                _tc.c_uint32, _tc.c_uint32,
                                _tc.POINTER(_tc.c_uint64),
                                _tc.POINTER(_tc.c_uint32)]
                            _lS.task_info.restype = _tc.c_int
                            if _lS.task_info(_lS.mach_task_self(),
                                             22, _b,
                                             _tc.byref(_cnt)) == 0:
                                _phys_mb = int(_b[18]) // (1024*1024)
                        except Exception:
                            pass
                        _rss = int(_pp.Process().memory_info().rss
                                   // (1024*1024))
                        if _phys_mb > 0:
                            _log(f"[splt]   play #{_n}: "
                                 f"phys={_phys_mb}MB  rss={_rss}MB")
                        else:
                            _log(f"[splt]   play #{_n}: rss={_rss}MB")
                    except Exception:
                        pass
                return _r

            manim.Scene.play = _offlinai_play_with_cleanup
            manim.Scene._offlinai_play_patched = True
            _log("[manim] Scene.play patched with per-animation cleanup")

        # Text is manim's own class: Pango draws Chinese, Japanese and Korean
        # with the bundled Noto fonts, as shapes that can be coloured, morphed
        # and written like any other. (Until 1.7 the app put a function in its
        # place that made pictures of such text.)
        #
        # Pictures in a VGroup are what scripts written here may still rely on.
        if not getattr(manim, "_ms_images_in_vgroups", False):
            manim._ms_images_in_vgroups = True
            # Make VGroup accept ImageMobject children: VGroup(image, text)
            # raises TypeError on a desktop because VGroup.add() only takes
            # VMobjects. Route the others through the base Mobject.add
            # instead — positioning / fade / scale / shift all still work on
            # mixed groups. The one operation that doesn't is per-vertex
            # `Transform()` between a VMobject and an ImageMobject, which
            # would need vector outlines the image hasn't got.
            try:
                _VGroup = manim.VGroup
                _ImageMobject = manim.ImageMobject
                if not getattr(_VGroup, "_offlinai_accepts_image_mobject", False):
                    _orig_VGroup_add = _VGroup.add
                    def _cjk_tolerant_add(self, *mobjects):
                        vmobs = []
                        others = []
                        for m in mobjects:
                            if isinstance(m, _ImageMobject):
                                others.append(m)
                            else:
                                vmobs.append(m)
                        if vmobs:
                            _orig_VGroup_add(self, *vmobs)
                        if others:
                            # Bypass `VGroup._assert_valid_submobjects`
                            # entirely — appending to `submobjects`
                            # directly is exactly what `Mobject.add`
                            # does after its type check, so every
                            # downstream group op (shift/scale/fade/
                            # animate) still works on the mixed set.
                            for _m in others:
                                if _m is self:
                                    continue
                                if _m not in self.submobjects:
                                    self.submobjects.append(_m)
                        return self
                    _VGroup.add = _cjk_tolerant_add
                    _VGroup._offlinai_accepts_image_mobject = True
                    _log("[manim] VGroup patched to accept ImageMobject")

                # Give ImageMobject a `get_anchors` so that VGroup ops
                # that walk the family (arrange / center / get_center /
                # get_critical_point / get_points_defining_boundary)
                # see the image's four corner points as its boundary
                # contribution. Without this, mixed VGroups raise
                # `AttributeError: ImageMobject has no attribute
                # 'anchors'` as soon as you call `.arrange()`.
                if not hasattr(_ImageMobject, "_offlinai_has_get_anchors"):
                    def _image_get_anchors(self):
                        try:
                            _pts = self.points
                            if _pts is not None and len(_pts):
                                return _pts
                        except Exception:
                            pass
                        import numpy as _np_local
                        return _np_local.zeros((0, 3))
                    _ImageMobject.get_anchors = _image_get_anchors
                    _ImageMobject._offlinai_has_get_anchors = True
                    _log("[manim] ImageMobject.get_anchors shim installed")

                # VMobject-style setters that VGroup.set_fill / set_stroke
                # / set_color etc. propagate to EVERY submobject. On a
                # real ImageMobject these attributes don't exist, so
                # Mobject.__getattr__ generates a stub that takes only
                # (self, value) — then VGroup passes (color, opacity,
                # family) and we get "takes 2 positional arguments but
                # 4 were given". No-ops are safe because images don't
                # have vector fill/stroke; fade/transparency still works
                # via set_opacity (which ImageMobject provides natively).
                if not hasattr(_ImageMobject, "_offlinai_has_vmobject_setters"):
                    def _image_noop_setter(*_args, **_kwargs):
                        return _args[0] if _args else None
                    for _name in ("set_fill", "set_stroke",
                                  "set_background_stroke",
                                  "set_sheen", "set_sheen_direction",
                                  "set_shade_in_3d",
                                  "set_stroke_color", "set_fill_color",
                                  "match_style",
                                  "pointwise_become_partial",
                                  "set_anchors_and_handles"):
                        if not hasattr(_ImageMobject, _name):
                            setattr(_ImageMobject, _name, _image_noop_setter)
                    # VMobject-style scalar attrs. manim's get_X
                    # auto-getter does `getattr(self, 'X')` and raises
                    # AttributeError if absent (e.g. get_stroke_width
                    # → stroke_width). Giving ImageMobject sensible
                    # defaults makes `Write`, `DrawBorderThenFill`,
                    # `ShowCreation` etc. see a no-stroke / no-fill
                    # vector — they then skip the outline phase for
                    # this child without crashing the whole render.
                    for _name, _default in (
                            ("stroke_width", 0.0),
                            ("background_stroke_width", 0.0),
                            ("fill_opacity", 1.0),
                            ("stroke_opacity", 0.0),
                            ("background_stroke_opacity", 0.0),
                            ("sheen_factor", 0.0),
                            ("sheen_direction", None),
                            ("fill_color", None),
                            ("stroke_color", None),
                            ("background_stroke_color", None),
                            ("n_points_per_curve", 1)):
                        if not hasattr(_ImageMobject, _name):
                            setattr(_ImageMobject, _name, _default)
                    _ImageMobject._offlinai_has_vmobject_setters = True
                    _log("[manim] ImageMobject VMobject shims installed")
            except Exception as _vge:
                _log(f"[manim] VGroup patch failed: {_vge}")
        _log("manim configured for iOS (Cairo → GIF animation)")
    except ImportError:
        _log("manim not available")
    except Exception as _me:
        _log(f"manim config error: {_me}")

    # Pre-import useful math modules so user code can use them
    import math
    import cmath
    from math import factorial, gcd, comb, perm, isqrt
    from fractions import Fraction
    try:
        import decimal
        from decimal import Decimal
    except ImportError:
        pass

    # Auto-inject `from manim import *` so that scripts which reference
    # Scene / VGroup / Text / etc. without their own import still run.
    # Strategy: use tokenize to find *bare identifiers* in the user's code
    # and only auto-inject `from manim import *` if at least one of a
    # known manim-name set is referenced. Plain scripts (no manim usage)
    # pay zero cost. Scripts that do their own `from manim import ...` /
    # `import manim` take the user's import as-is (we don't touch).
    _has_manim_import = (
        'from manim' in _offlinai_code or
        'import manim' in _offlinai_code
    )
    _looks_like_manim = False
    if not _has_manim_import:
        import tokenize as _tk_manim, io as _io_manim
        _manim_names = frozenset((
            # Scene types
            'Scene', 'ThreeDScene', 'MovingCameraScene', 'ZoomedScene',
            'SpecialThreeDScene', 'VectorScene', 'LinearTransformationScene',
            # Mobject hierarchy
            'Mobject', 'VMobject', 'VGroup', 'Group',
            # Text + math
            'Text', 'MarkupText', 'Paragraph', 'MathTex', 'Tex', 'Title',
            'BulletedList', 'Code',
            # Shapes
            'Circle', 'Square', 'Triangle', 'Polygon', 'Rectangle',
            'RoundedRectangle', 'Line', 'DashedLine', 'Arrow', 'Vector',
            'DoubleArrow', 'Dot', 'Star', 'RegularPolygon', 'Arc',
            # Coordinate systems / graphs
            'NumberPlane', 'Axes', 'NumberLine', 'ValueTracker',
            'ComplexPlane', 'ThreeDAxes', 'Surface', 'BarChart',
            # Animations
            'Write', 'Create', 'DrawBorderThenFill', 'Unwrite', 'Uncreate',
            'FadeIn', 'FadeOut', 'Transform', 'ReplacementTransform',
            'GrowFromCenter', 'GrowFromEdge', 'GrowArrow', 'Indicate',
            'Rotate', 'Rotating', 'MoveToTarget', 'ApplyFunction',
            'LaggedStart', 'AnimationGroup', 'Succession', 'Wait',
        ))
        try:
            _names_in_code = {
                _tok.string
                for _tok in _tk_manim.generate_tokens(_io_manim.StringIO(_offlinai_code).readline)
                if _tok.type == _tk_manim.NAME
            }
            _looks_like_manim = bool(_manim_names & _names_in_code)
        except Exception:
            # Tokenize failed (e.g. syntax error in user code) — fall back
            # to the plain substring check, which is less precise but
            # avoids blocking the user's script on our detection bug.
            _looks_like_manim = any(
                _n in _offlinai_code for _n in _manim_names
            )

    # The script runs in a module of its own, made new each time: names a
    # script leaves behind (its own `list = …`, a scene of the same name)
    # don't reach the next one, or this wrapper. It starts with the modules
    # and functions scripts here have always found ready.
    import types as _ms_types
    _ms_script = _ms_types.ModuleType('__manimstudio_script__')
    for _name in ('base64', 'io', 'os', 'sys', 'time', 'traceback', 'uuid', 'warnings',
                  'np', 'math', 'cmath', 'factorial', 'gcd', 'comb', 'perm', 'isqrt',
                  'Fraction', 'decimal', 'Decimal', 'ctypes'):
        if _name in globals():
            setattr(_ms_script, _name, globals()[_name])
    # pickle and joblib look classes up through sys.modules.
    sys.modules['__manimstudio_script__'] = _ms_script
    _ms_names = _ms_script.__dict__
    _ms_names['__builtins__'] = __builtins__
    # Where relative paths start, for `Path(__file__).parent / "data.csv"`.
    _ms_names['__file__'] = os.path.join(
        os.path.dirname(__codebench_tool_dir), 'Workspace', 'scene.py')
    _is_manim_script = _has_manim_import or _looks_like_manim
    if not _is_manim_script:
        # A plain Python script gets to run its `if __name__ == "__main__":`
        # part. A manim script doesn't, as with the manim command: the app
        # renders its scenes.
        _ms_names['__name__'] = '__main__'
        # The real __main__ is the terminal's. Let pickle and torch.save
        # find the script's own classes there.
        def _ms_script_name(_wanted):
            return getattr(sys.modules.get('__manimstudio_script__'), _wanted)
        sys.modules['__main__'].__getattr__ = _ms_script_name
    if _looks_like_manim:
        try:
            exec('from manim import *', _ms_names)
            _log("auto-injected `from manim import *` (user code references manim names)")
        except BaseException as _mi_err:
            _log(f"manim auto-import failed: {type(_mi_err).__name__}: {_mi_err}")
            print(f"[runtime] manim auto-import failed: {type(_mi_err).__name__}: {_mi_err}", flush=True)

    # exit() would also close the terminal's input; sys.exit() ends the script.
    _ms_names['exit'] = _ms_names['quit'] = sys.exit
    if '_ms_app_renders' in globals():
        _ms_app_renders[0] = False

    # Execute user code
    _log("Executing user code...")
    _ms_stop = _MSStop(watching=globals().get('__codebench_stoppable') == '1')
    _ms_exited = False
    try:
        import manimstudio_output as _ms_output
        _ms_output.run(_offlinai_code, _ms_names)
    except SystemExit as _exit:
        _ms_exited = True
        if _exit.code not in (None, 0):
            _ms_failed(_exit)
    _log("User code finished")

    # Auto-detect and render manim Scene subclasses if user didn't call render() manually.
    #
    # Only if the code looks like manim: an import statement, manim's names,
    # or a `class X(…Scene…)`.
    _user_defined_a_scene = (_is_manim_script
                             or 'class ' in _offlinai_code and 'Scene' in _offlinai_code)

    if _user_defined_a_scene and not _ms_exited and not __codebench_plot_path:
        try:
            import manim as _manim_detect
            _scene_classes = []
            _without_construct = []
            for _name, _obj in list(_ms_names.items()):
                if not isinstance(_obj, type):
                    continue
                try:
                    _is_scene = issubclass(_obj, _manim_detect.Scene) and _obj is not _manim_detect.Scene
                except TypeError:
                    _is_scene = False
                if not _is_scene:
                    continue
                # Skip manim's own classes, which `from manim import *`
                # brings in.
                if (_obj.__module__ or "").startswith("manim."):
                    continue
                if _name.startswith('_') or any(_obj is _c for _, _c in _scene_classes):
                    continue
                # A class without a construct() is there for others to build
                # on (`class Base(Scene)` with shared helpers).
                if _obj.construct is _manim_detect.Scene.construct:
                    _without_construct.append(_name)
                    continue
                _scene_classes.append((_name, _obj))
            # The script's own scenes, as with the manim command. Imported
            # ones are rendered only if it has none.
            _scene_classes = ([(_n, _c) for _n, _c in _scene_classes
                               if _c.__module__ == _ms_names['__name__']]
                              or _scene_classes)
            if _without_construct and not _scene_classes:
                print(f"[manim] nothing to render: {', '.join(_without_construct)} "
                      f"has no construct() method", flush=True)

            # ── The scene chosen in the app ─────────────────────────
            _picker_target = _codebench_picker_target_locked
            if _picker_target and _picker_target != "*":
                _matched = [(n, c) for n, c in _scene_classes if n == _picker_target]
                if _matched:
                    _log(f"Class picker: '{_picker_target}' only (of {len(_scene_classes)} detected)")
                    _scene_classes = _matched
                else:
                    print(f"[manim] there is no {_picker_target} in the script; "
                          f"rendering all scenes", flush=True)

            if _scene_classes:
                # Render every selected Scene class in definition order. With
                # several, one video of them all is made at the end; each
                # scene's own video stays next to it.
                if len(_scene_classes) > 1:
                    print(f"[manim] rendering {len(_scene_classes)} scenes: "
                          f"{', '.join(n for n, _ in _scene_classes)}",
                          flush=True)

                _results = []       # (scene, file) for each one that worked
                _stopped = False
                _ms_app_renders[0] = True
                for _scene_name, _scene_cls in _scene_classes:
                    _log(f"Auto-rendering Scene: {_scene_name}")
                    print(f"[manim] → {_scene_name}...", flush=True)
                    # manim sets config["output_file"] after every render, and
                    # the next scene would write to that same file. Reset
                    # through the dict setter: the property's own setter turns
                    # "" into a path.
                    try:
                        _manim_detect.config["output_file"] = ""
                    except Exception as _re:
                        print(f"[manim] couldn't reset output_file: {_re}",
                              flush=True)
                    __codebench_plot_path = ""
                    try:
                        _auto_scene = _scene_cls()
                        _auto_scene.render()
                        if __codebench_plot_path:
                            _results.append((_scene_name, __codebench_plot_path))
                    except KeyboardInterrupt:
                        # Stop ends this scene and the ones after it.
                        _ms_stop.finished()
                        _stopped = True
                        print("[manim] render stopped by user", flush=True)
                        break
                    except BaseException as _render_err:
                        print(f"[manim] {_scene_name} failed:", flush=True)
                        _ms_failed(_render_err)

                    # ── Inter-scene cleanup hook ─────────────────────
                    # Manim holds mobject/camera/renderer state on the
                    # Scene instance AND in module-level caches.
                    # Without explicit teardown, each finished scene
                    # stays resident in RAM when the next starts, so
                    # a 3D-heavy scene pushes us to iOS jetsam by
                    # scene 2. Aggressive 6-step teardown + logging.
                    def _rss_mb():
                        # PHYS_FOOTPRINT in MB — what Xcode's gauge
                        # shows AND what iOS jetsam uses for kill
                        # decisions. psutil's .rss undercounts
                        # because it excludes compressed memory,
                        # IOSurface / VideoToolbox encoder buffers,
                        # and mmap'd video files — all of which DO
                        # count against our budget on Darwin. Read
                        # TASK_VM_INFO via Mach task_info and pull
                        # phys_footprint at the known offset.
                        try:
                            import ctypes as _tc
                            _libSys = _tc.CDLL("/usr/lib/libSystem.dylib")
                            # TASK_VM_INFO struct: 40 × uint64 is
                            # enough to cover up through
                            # `phys_footprint` at offset 144 bytes
                            # (18 × 8). Allocate 512 bytes to be
                            # safe across Darwin versions.
                            _buf = (_tc.c_uint64 * 64)()
                            _count = _tc.c_uint32(
                                _tc.sizeof(_buf) // 4)
                            _libSys.mach_task_self.restype = _tc.c_uint32
                            _libSys.task_info.argtypes = [
                                _tc.c_uint32,
                                _tc.c_uint32,
                                _tc.POINTER(_tc.c_uint64),
                                _tc.POINTER(_tc.c_uint32)]
                            _libSys.task_info.restype = _tc.c_int
                            _TASK_VM_INFO = 22
                            _rc = _libSys.task_info(
                                _libSys.mach_task_self(),
                                _TASK_VM_INFO,
                                _buf,
                                _tc.byref(_count))
                            if _rc != 0:
                                raise RuntimeError(f"task_info rc={_rc}")
                            # phys_footprint is the 19th uint64
                            # (index 18, 144-byte offset).
                            _phys = int(_buf[18])
                            return _phys // (1024 * 1024)
                        except Exception:
                            # Fallback to psutil's rss (undercounts
                            # but at least something) if Mach call
                            # fails.
                            try:
                                import psutil as _pu
                                return int(_pu.Process().memory_info().rss
                                           // (1024 * 1024))
                            except Exception:
                                return -1

                    def _avail_mb():
                        try:
                            import psutil as _pu
                            return int(_pu.virtual_memory().available
                                       // (1024 * 1024))
                        except Exception:
                            return -1

                    _rss_before = _rss_mb()
                    _log(f"[splt] scene '{_scene_name}' done: "
                         f"RSS={_rss_before}MB  avail={_avail_mb()}MB  "
                         f"— cleaning up")

                    # Step 1 — break the scene's big attribute refs,
                    # including the frame buffer (camera.pixel_array)
                    # which is the single biggest RAM holder (a numpy
                    # array sized WxHx4 held as long as camera lives).
                    try:
                        _sc = locals().get('_auto_scene', None)
                        if _sc is not None:
                            # Explicitly drop the camera's pixel buffer
                            # before we null out the camera itself.
                            try:
                                _cam = getattr(_sc, 'camera', None)
                                if _cam is not None:
                                    for _a in ('pixel_array',
                                               'background',
                                               'background_image',
                                               'pixel_array_to_cairo_context'):
                                        try: setattr(_cam, _a, None)
                                        except Exception: pass
                            except Exception:
                                pass
                            # Close SceneFileWriter's movie file handle
                            # — otherwise ffmpeg process state / buffer
                            # stays held even after the file is flushed.
                            try:
                                _rdr = getattr(_sc, 'renderer', None)
                                _fw = getattr(_rdr, 'file_writer', None)
                                if _fw is not None:
                                    for _a in ('writing_process',
                                               'partial_movie_file',
                                               'video_path'):
                                        try: setattr(_fw, _a, None)
                                        except Exception: pass
                            except Exception:
                                pass
                            # Drop mobjects, animations, time data.
                            for _attr in ('mobjects', 'foreground_mobjects',
                                          'moving_mobjects', 'animations',
                                          'time_progression',
                                          'section_time_progression',
                                          'updaters'):
                                try: setattr(_sc, _attr, [])
                                except Exception: pass
                            for _attr in ('renderer', 'camera',
                                          'file_writer'):
                                try: setattr(_sc, _attr, None)
                                except Exception: pass
                        _auto_scene = None
                    except Exception:
                        pass

                    # Step 2 — clear manim's module-level caches.
                    try:
                        import manim as _mx
                        _caches_cleared = 0
                        for _name in ('_tex_string_to_mob_map',
                                      '_tex_cache',
                                      '_cached_font_faces'):
                            _cache = getattr(_mx, _name, None)
                            if _cache is not None and hasattr(_cache, 'clear'):
                                try:
                                    _cache.clear()
                                    _caches_cleared += 1
                                except Exception: pass
                        # Cairo camera surface cache.
                        try:
                            from manim.camera import cairo_camera as _cc
                            for _name in dir(_cc):
                                if _name.endswith('_cache'):
                                    _c = getattr(_cc, _name, None)
                                    if hasattr(_c, 'clear'):
                                        try:
                                            _c.clear()
                                            _caches_cleared += 1
                                        except Exception: pass
                        except Exception:
                            pass
                    except Exception:
                        pass

                    # Step 3 — Python GC. Three passes because cycles
                    # with __del__ methods need multiple collections
                    # to fully resolve.
                    try:
                        import gc as _gc, sys as _sys_c
                        _collected = 0
                        for _ in range(3):
                            _collected += _gc.collect()
                        try: _sys_c._clear_type_cache()
                        except Exception: pass
                    except Exception:
                        _collected = 0

                    # Step 4 — return pages to the kernel. Python's
                    # pymalloc keeps freed memory in a per-arena pool,
                    # so even after GC iOS still sees our RSS as
                    # elevated. Darwin's `malloc_zone_pressure_relief`
                    # tells the system allocator to release unused
                    # pages — this is what Apple's own frameworks do
                    # on `didReceiveMemoryWarning`.
                    _released_bytes = 0
                    try:
                        import ctypes as _ct
                        _libc = _ct.CDLL(None)
                        if hasattr(_libc, 'malloc_zone_pressure_relief'):
                            _libc.malloc_zone_pressure_relief.argtypes = [
                                _ct.c_void_p, _ct.c_size_t]
                            _libc.malloc_zone_pressure_relief.restype = \
                                _ct.c_size_t
                            # NULL zone = all zones. 0 = unlimited goal.
                            _released_bytes = int(
                                _libc.malloc_zone_pressure_relief(
                                    None, 0))
                        elif hasattr(_libc, 'malloc_trim'):
                            _libc.malloc_trim(0)
                    except Exception:
                        pass

                    _rss_after = _rss_mb()
                    _delta = (_rss_before - _rss_after) if (
                        _rss_before > 0 and _rss_after > 0) else 0
                    _log(f"[splt]   cleanup: RSS {_rss_before}MB "
                         f"→ {_rss_after}MB  "
                         f"(freed {_delta}MB, "
                         f"gc={_collected} objs, "
                         f"malloc_relief={_released_bytes // (1024*1024)}MB)")

                    # Step 5 — pre-flight RAM check for the NEXT scene.
                    # If we'd start the next scene with less than 500 MB
                    # free, stop rendering further scenes so we don't
                    # get jetsam-killed mid-render. Better to have a
                    # partial video than a crashed app.
                    try:
                        import psutil as _psu_c
                        _avail = _psu_c.virtual_memory().available
                        if _avail < 500 * 1024 * 1024:
                            _left = [_n for _n, _ in _scene_classes][
                                [_n for _n, _ in _scene_classes].index(_scene_name) + 1:]
                            if _left:
                                print(f"[manim] only {_avail // (1024*1024)} MB of memory "
                                      f"is free, so {', '.join(_left)} "
                                      f"{'was' if len(_left) == 1 else 'were'} not rendered. "
                                      f"Close other apps and render "
                                      f"{'it' if len(_left) == 1 else 'them'} from the "
                                      f"scene menu.", flush=True)
                            break
                    except Exception:
                        pass

                _ms_app_renders[0] = False
                _videos = [(_n, _p) for _n, _p in _results
                           if _p.endswith(('.mp4', '.mov', '.webm'))]
                _final = (_videos or _results or [("", "")])[-1][1]
                _title = _videos[-1][0] if len(_videos) == 1 else "All scenes"
                try:
                    if len(_videos) >= 2 and not _stopped:
                        _progress_phase('finishing')
                        _first = _videos[0][1]
                        _joined = os.path.join(os.path.dirname(_first), "combined_scenes"
                                               + os.path.splitext(_first)[1])
                        try:
                            _how = _ms_output.combine(
                                [_p for _, _p in _videos], _joined,
                                encode_again=getattr(sys.modules.get('manimstudio_encoder'),
                                                     'join', None))
                            _final = _joined
                            print(f"[manim] combined {len(_videos)} scenes into one video "
                                  f"({_how})", flush=True)
                            if len(_videos) < len(_results):
                                print(f"[manim] {len(_results) - len(_videos)} without "
                                      f"animations: saved as images instead", flush=True)
                        except Exception as _je:
                            print(f"[manim] couldn't combine the scenes "
                                  f"({type(_je).__name__}: {_je}); showing the last one. "
                                  f"Every scene's own video is in History.", flush=True)
                    if _final.endswith('.mov'):
                        # After they are combined: manim's encoding always
                        # joins by copying.
                        _ms_make_playable(dict.fromkeys(
                            [_final] + [_p for _, _p in _videos]))
                    if _final and not _stopped:
                        _final = _ms_in_chosen_format(_final, _title)
                except KeyboardInterrupt:
                    _ms_stop.finished()
                    print("[manim] render stopped by user", flush=True)
                __codebench_plot_path = _final
                if _final:
                    _ms_show_result(_final)
                    if _final != _results[-1][1]:
                        print(f"[manim rendered] {_final}", flush=True)
            else:
                _log("no user-defined Scene classes in this run — skipping auto-render")
        except ImportError:
            pass
        except Exception as _ae:
            _log(f"Auto-render outer error: {_ae}")
            _ms_failed(_ae)

    # A chart the script drew but didn't show, if it is all there is to see.
    if _ms_charts is not None and not __codebench_plot_path:
        if not _ms_shown:
            _ms_charts.show_open_figures()
        if _ms_shown:
            __codebench_plot_path = _ms_shown[-1]
except KeyboardInterrupt:
    print("[stop] stopped by user", flush=True)
except _MSCannotRun as _why:
    import json
    __codebench_failed = "1"
    __codebench_errors = json.dumps([{"line": None, "column": 1, "message": str(_why)}])
    print(_why, flush=True)
except Exception as _why:
    _ms_failed(_why)
finally:
    if _ms_stop is not None:
        _ms_stop.finished()
    if _ms_charts is not None:
        try:
            _ms_charts.run_ended()
        except Exception as _e:
            _log(f"couldn't put matplotlib back: {type(_e).__name__}: {_e}")
    # The terminal's manim starts from manim's own settings, not this run's.
    _ms_session = getattr(sys.modules.get('manim'), '_ms_session', None)
    if _ms_session is not None and _ms_session.user == 'app':
        _ms_session.user = None
        try:
            _ms_session.restore()
        except Exception:
            traceback.print_exc()
    # What the script made — arrays, scenes, models — goes now, not when the
    # next run starts.
    sys.modules.pop('__manimstudio_script__', None)
    _ms_script = _ms_names = _scene_classes = _scene_cls = _auto_scene = _obj = None
    import gc as _ms_gc
    _ms_gc.collect()
    sys.stdout, sys.stderr = _old_stdout, _old_stderr
try:
    # For the terminal, to draw again below this run's log.
    __codebench_prompt = sys.modules['manimstudio_shell'].waiting_prompt()
except Exception:
    pass
__codebench_stdout = _out_stream.getvalue()
__codebench_stderr = _err_stream.getvalue()
_out_stream.close()
_err_stream.close()
"""
}
