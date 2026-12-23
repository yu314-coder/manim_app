"""ManimStudio's adjustments to the terminal shell.

The terminal runs offlinai_shell from python-ios-lib, the shell CodeBench
ships. ManimStudio bundles it as is (python-ios-lib isn't edited from this
repository) and fits it to this app at startup instead: PythonRuntime calls
install() once, before the REPL starts.

* Commands with no backend here are removed, so `help` doesn't list them and
  typing one isn't a wait for an error.
* Commands that need what iOS won't give an app (psutil's native half, a
  process to quit) are replaced.
* Commands that are broken on this build are patched in place.

Each step is applied on its own; one that fails is reported on stderr and the
rest still apply. install-python-stdlib.sh copies this file into the app's
python-metadata/ next to offlinai_shell.py.
"""

import builtins
import contextlib
import functools
import os
import re
import sys
import tempfile
import threading
import time

# The shell's colour codes, copied in install() so output matches.
BOLD = DIM = RED = GRN = YLW = CYN = RESET = ""

_shell = None  # the offlinai_shell module


def install(shell_module):
    global _shell, BOLD, DIM, RED, GRN, YLW, CYN, RESET
    _shell = shell_module
    BOLD, DIM, RED, GRN, YLW, CYN, RESET = (
        getattr(shell_module, name, "")
        for name in ("BOLD", "DIM", "RED", "GRN", "YLW", "CYN", "RESET"))
    for step in (_remove_unsupported, _replace_exit, _replace_top_and_ps,
                 _fix_documents_paths, _fix_missing_imports, _fix_debug, _fix_markdown,
                 _fix_http_fetch, _limit_git, _fit_test_libs, _offline_pip,
                 _fit_own_commands,
                 _fit_benchmarks, _accept_pipes, _wrap_run_line, _fix_prompt_user,
                 _defer_inline_backends, _fit_progress_bars, _manim_command):
        try:
            step()
        except Exception as e:
            sys.stderr.write(f"[manimstudio_shell] {step.__name__}: "
                             f"{type(e).__name__}: {e}\n")


def _wrap(name, make):
    """Replace builtin `name` with make(original), if the shell has it."""
    original = _shell.BUILTINS.get(name)
    if original is not None:
        _shell.BUILTINS[name] = make(original)


# ── Commands with no backend ──────────────────────────────────────────

# Command → what to tell someone who types it.
_UNSUPPORTED = {
    # ai: CodeBench's local-LLM assistant. offlinai_ai downloads a GGUF
    # model for a Swift LlamaRunner; ManimStudio ships neither. With it
    # gone, PTYBridge's AI mode never switches on either — only offlinai_ai
    # emits the marker that enables it.
    "ai": "there's no local AI model runner",
    # pkg: python-ios-lib's installer for packages of your own (files,
    # folders, GitHub links). ManimStudio's packages come built in and it
    # doesn't add others.
    "pkg": "its packages come built in; the Packages tab lists them",
    # C, C++ and Fortran: the shell hands the source to CodeBench's Swift
    # compiler runtime over $TMPDIR/native_signals and waited 30 s for an
    # answer that never came.
    **dict.fromkeys(("cc", "gcc", "clang", "c++", "g++", "clang++",
                     "gfortran", "f77", "f90", "f95"),
                    "there's no C, C++ or Fortran compiler"),
    # swift: calls CodeBench's cb_swift_execute bridge.
    "swift": "there's no Swift interpreter",
    # debug-gui: steps through CodeBench's editor.
    "debug-gui": "use `debug` to step through a script with pdb",
}


def _remove_unsupported():
    for name in _UNSUPPORTED:
        _shell.BUILTINS.pop(name, None)


def _refuse_unsupported(line):
    """True (after saying why) if `line` runs a removed command. Without
    this, the line fell through to Python and failed with a NameError or
    SyntaxError. Lines that are valid Python (`cc = 5`) still run."""
    words = line.split()
    if not words or words[0] not in _UNSUPPORTED:
        return False
    # `c++ t.cpp` happens to be valid Python (c + (+t.cpp)), but a name
    # with a "+" can't be a variable, so only real identifiers get the
    # benefit of the doubt.
    if len(words) > 1 and words[0].isidentifier():
        try:
            compile(line, "<shell>", "exec")
            return False
        except SyntaxError:
            pass
    print(f"{RED}{words[0]}:{RESET} not available in ManimStudio — "
          f"{_UNSUPPORTED[words[0]]}.")
    return True


# ── exit / quit ───────────────────────────────────────────────────────

class _Quitter:
    """exit() / quit() for Python code. site's versions close sys.stdin
    before raising SystemExit; the shell reads every later command from
    that stdin, so these only raise."""

    def __init__(self, name):
        self.name = name

    def __repr__(self):
        return f"Use {self.name}() or Ctrl-D (i.e. EOF) to exit"

    def __call__(self, code=None):
        raise SystemExit(code)


def _replace_exit():
    # CodeBench's exit / quit end the process with os._exit(), which here
    # would close ManimStudio itself.
    def exit_(sh, argv):
        """exit | quit  — the terminal is part of ManimStudio and stays open."""
        print(f"{DIM}The terminal stays open while ManimStudio runs — switch "
              f"tabs to leave it, or `clear` to wipe the screen.{RESET}")

    _shell.BUILTINS["exit"] = exit_
    _shell.BUILTINS["quit"] = exit_
    builtins.exit = _Quitter("exit")
    builtins.quit = _Quitter("quit")


# ── top, htop, ps ─────────────────────────────────────────────────────
#
# The shell's versions need psutil, whose native half python-ios-lib's App
# Store builds delete (_psutil_osx uses private API, ITMS-90338), so they
# printed "psutil not available". These read public sysctl and Mach task
# info instead. iOS apps can't see other processes, so they show
# ManimStudio's own.

_libc = None


def _c_library():
    global _libc
    if _libc is None:
        import ctypes
        import ctypes.util
        lib = ctypes.CDLL(ctypes.util.find_library("c") or "libc.dylib")
        lib.sysctlbyname.argtypes = [ctypes.c_char_p, ctypes.c_void_p,
                                     ctypes.POINTER(ctypes.c_size_t),
                                     ctypes.c_void_p, ctypes.c_size_t]
        lib.sysctlbyname.restype = ctypes.c_int
        lib.task_info.argtypes = [ctypes.c_uint32, ctypes.c_int,
                                  ctypes.c_void_p,
                                  ctypes.POINTER(ctypes.c_uint32)]
        lib.task_info.restype = ctypes.c_int
        _libc = lib
    return _libc


def _sysctl_str(name):
    try:
        import ctypes
        lib = _c_library()
        size = ctypes.c_size_t(0)
        if lib.sysctlbyname(name.encode(), None, ctypes.byref(size), None, 0) != 0 \
                or size.value == 0:
            return ""
        buf = ctypes.create_string_buffer(size.value)
        if lib.sysctlbyname(name.encode(), buf, ctypes.byref(size), None, 0) != 0:
            return ""
        return buf.value.decode("utf-8", "replace")
    except Exception:
        return ""


def _sysctl_u64(name):
    try:
        import ctypes
        value = ctypes.c_uint64(0)
        size = ctypes.c_size_t(8)
        if _c_library().sysctlbyname(name.encode(), ctypes.byref(value),
                                     ctypes.byref(size), None, 0) != 0:
            return 0
        return value.value
    except Exception:
        return 0


def _uptime_seconds():
    # kern.boottime is a struct timeval: 8-byte seconds + 8-byte microseconds.
    try:
        import ctypes
        import struct
        size = ctypes.c_size_t(16)
        buf = ctypes.create_string_buffer(16)
        if _c_library().sysctlbyname(b"kern.boottime", buf, ctypes.byref(size),
                                     None, 0) != 0:
            return 0
        sec, usec = struct.unpack_from("<qq", buf.raw, 0)
        return max(0, time.time() - sec - usec / 1e6)
    except Exception:
        return 0


def _footprint():
    """Memory charged to this process — phys_footprint, the figure jetsam
    and Xcode's memory gauge use — or 0. mach_task_self_ is a variable, so
    it's read, never called."""
    try:
        import ctypes
        import struct
        lib = _c_library()
        task = ctypes.c_uint32.in_dll(lib, "mach_task_self_").value
        words = (ctypes.c_uint32 * 128)()
        count = ctypes.c_uint32(len(words))
        if lib.task_info(task, 22, words, ctypes.byref(count)) != 0:  # TASK_VM_INFO
            return 0
        if count.value < 38:  # phys_footprint arrived in revision 1
            return 0
        return struct.unpack_from("<Q", bytes(words), 144)[0]
    except Exception:
        return 0


def _peak_rss():
    try:
        import resource
        return int(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)  # bytes on Darwin
    except Exception:
        return 0


def _fmt_bytes(n):
    n = float(n)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if n < 1024:
            return f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TiB"


def _fmt_uptime(s):
    s = int(s)
    m, s = divmod(s, 60)
    h, m = divmod(m, 60)
    d, h = divmod(h, 24)
    if d:
        return f"{d}d {h}h {m}m"
    if h:
        return f"{h}h {m}m {s}s"
    if m:
        return f"{m}m {s}s"
    return f"{s}s"


def _top(sh, argv):
    """top | htop  — device and ManimStudio process stats (one snapshot)."""
    import platform
    import socket
    times = os.times()
    total_ram = _sysctl_u64("hw.memsize")
    ncpu = _sysctl_u64("hw.ncpu") or _sysctl_u64("hw.activecpu")
    machine = _sysctl_str("hw.machine") or platform.machine() or "—"
    try:
        host = socket.gethostname() or "device"
    except Exception:
        host = "device"
    uptime = _uptime_seconds()
    footprint, peak = _footprint(), _peak_rss()

    print(f"{BOLD}ManimStudio · top{RESET}  {DIM}{host} ({machine}){RESET}")
    print(f"{DIM}OS{RESET}         {platform.platform()}")
    if uptime > 0:
        print(f"{DIM}Uptime{RESET}     {_fmt_uptime(uptime)}")
    if ncpu:
        print(f"{DIM}CPUs{RESET}       {ncpu}")
    if total_ram:
        print(f"{DIM}RAM total{RESET}  {_fmt_bytes(total_ram)}")
    print("")
    print(f"{BOLD}This process{RESET}")
    print(f"{DIM}PID{RESET}        {os.getpid()}")
    if footprint:
        print(f"{DIM}Memory{RESET}     {GRN}{_fmt_bytes(footprint)}{RESET}")
    if peak:
        print(f"{DIM}RSS peak{RESET}   {GRN}{_fmt_bytes(peak)}{RESET}")
    print(f"{DIM}CPU time{RESET}   {CYN}user {times.user:.2f}s · sys "
          f"{times.system:.2f}s (total {times.user + times.system:.2f}s){RESET}")
    print(f"{DIM}Threads{RESET}    {threading.active_count()} Python")


def _ps(sh, argv):
    """ps  — ManimStudio's process and its Python threads.

    iOS apps can't see other processes, so this lists the one running the
    editor, the renders and this terminal."""
    times = os.times()
    minutes, seconds = divmod(times.user + times.system, 60)
    memory = _footprint() or _peak_rss()
    print(f"{BOLD}{'PID':>7}  {'TIME':>9}  {'MEM':>10}  COMMAND{RESET}")
    print(f"{os.getpid():>7}  {int(minutes):>3}:{seconds:05.2f}  "
          f"{_fmt_bytes(memory) if memory else '—':>10}  ManimStudio")
    threads = threading.enumerate()
    current = threading.current_thread()
    print(f"\n{BOLD}Python threads ({len(threads)}){RESET}")
    for thread in threads:
        notes = [n for n, on in (("this shell", thread is current),
                                  ("daemon", thread.daemon)) if on]
        print(f"  {thread.native_id or '?':>8}  {thread.name}"
              + (f"  {DIM}({', '.join(notes)}){RESET}" if notes else ""))


def _replace_top_and_ps():
    _shell.BUILTINS["top"] = _top
    _shell.BUILTINS["htop"] = _top
    _shell.BUILTINS["ps"] = _ps


# ── Documents paths ───────────────────────────────────────────────────
#
# PythonRuntime points HOME at Documents, so `~` is writable for user code.
# The shell was written for iOS's own HOME, the container root, and spells
# the Documents folder "~/Documents" — here that's Documents/Documents.

@contextlib.contextmanager
def _container_home():
    """HOME as iOS sets it, for shell code that says ~/Documents."""
    home = os.environ.get("HOME", "").rstrip("/")
    if os.path.basename(home) != "Documents":
        yield
        return
    os.environ["HOME"] = os.path.dirname(home)
    try:
        yield
    finally:
        os.environ["HOME"] = home


def _fix_documents_paths():
    # The shell starts in ~/Documents/Workspace when that exists, and
    # `reveal` created it (Documents/Documents/Workspace), so after one
    # reveal the terminal opened in that nested folder instead of the
    # Workspace PythonRuntime had just moved it to.
    home = os.path.expanduser("~")
    workspace = os.path.join(home, "Workspace")
    try:
        if os.path.samefile(os.getcwd(), os.path.join(home, "Documents", "Workspace")) \
                and os.path.isdir(workspace):
            os.chdir(workspace)
    except OSError:
        pass

    # reveal copies into ~/Documents/Workspace: the Workspace the Files app
    # shows, not a nested one.
    def make(original):
        @functools.wraps(original)
        def reveal(sh, argv):
            with _container_home():
                return original(sh, argv)
        return reveal
    _wrap("reveal", make)


# ── Names the shell uses without importing ────────────────────────────

def _fix_missing_imports():
    # `nb` / `notebook` / `ipynb` stopped with "name 'tempfile' is not
    # defined", and `cd /tmp` would too: those paths use a module-level
    # `tempfile` the shell never imports.
    if not hasattr(_shell, "tempfile"):
        _shell.tempfile = tempfile


# ── debug ─────────────────────────────────────────────────────────────

def _pdb_with_runscript():
    """`debug` runs the script with Pdb._runscript, which Python 3.11 folded
    into Pdb._run, so it failed with AttributeError. This supplies one with
    _run's steps, except that the script gets its own namespace: _run
    empties the real __main__, which here holds the app's interpreter state."""
    import pdb
    if hasattr(pdb.Pdb, "_runscript"):
        return

    def _runscript(self, filename):
        filename = os.path.abspath(filename)
        with open(filename, "rb") as f:
            code = compile(f.read(), filename, "exec")
        namespace = {"__name__": "__main__", "__file__": filename,
                     "__builtins__": builtins}
        # Stop on the script's first line, not inside the exec machinery.
        self._wait_for_mainpyfile = True
        self._user_requested_quit = False
        self.mainpyfile = self.canonic(filename)
        self.run(code, namespace, namespace)

    pdb.Pdb._runscript = _runscript


def _fix_debug():
    def make(original):
        @functools.wraps(original)
        def debug(sh, argv):
            _pdb_with_runscript()
            return original(sh, argv)
        return debug
    _wrap("debug", make)


# ── md / nb ───────────────────────────────────────────────────────────

def _markdown_without_linkify():
    """md and nb render with markdown-it's "gfm-like" preset, which turns
    linkify on. linkify-it-py isn't bundled, so rendering stopped with
    "Linkify enabled but not installed": the shell leaves the option out
    when linkify-it is missing, but then the preset's own True stands."""
    try:
        import linkify_it  # noqa: F401
        return
    except ImportError:
        pass
    from markdown_it import main
    for preset in main._PRESETS.values():
        preset.get("options", {})["linkify"] = False


def _fix_markdown():
    def make(original):
        @functools.wraps(original)
        def render(sh, argv):
            _markdown_without_linkify()
            return original(sh, argv)
        return render
    for name in ("md", "markdown", "nb", "notebook", "ipynb"):
        _wrap(name, make)


# ── curl / wget ───────────────────────────────────────────────────────

def _http_fetch(method, url, headers, data, follow, out_path, silent, max_show=4096):
    """Shared HTTP transport for wget / curl. Returns exit code.

    The shell's version read the whole body into memory before showing
    4 KB of it, twice over (bytes, then text): `curl` on a large file — a
    model download, say — peaked at 4.4x the file size and could take the
    app down. This one streams: to disk with -o / -O as before, and to the
    screen it reads only what it shows."""
    try:
        import requests
    except ImportError:
        print(f"{RED}http:{RESET} `requests` not available")
        return 1
    try:
        r = requests.request(method.upper(), url, headers=headers, data=data,
                             allow_redirects=follow, stream=True, timeout=30)
    except requests.RequestException as e:
        print(f"{RED}http:{RESET} {e}")
        return 1
    with r:
        if out_path:
            if not silent:
                print(f"{DIM}{r.status_code} {r.reason}  "
                      f"{r.headers.get('content-length', '?')} bytes{RESET}")
            written = 0
            try:
                with open(os.path.expanduser(out_path), "wb") as f:
                    for chunk in r.iter_content(chunk_size=64 * 1024):
                        if chunk:
                            f.write(chunk)
                            written += len(chunk)
            except OSError as e:
                print(f"{RED}http:{RESET} cannot write {out_path}: {e}")
                return 1
            except requests.RequestException as e:
                print(f"{RED}http:{RESET} {e}")
                return 1
            if not silent:
                print(f"  saved {_fmt_bytes(written)} → {out_path}")
        else:
            head = bytearray()
            try:
                for chunk in r.iter_content(chunk_size=16 * 1024):
                    head += chunk
                    if len(head) > max_show:
                        break
            except requests.RequestException as e:
                print(f"{RED}http:{RESET} {e}")
                return 1
            complete = len(head) <= max_show
            if not silent:
                size = (len(head) if complete
                        else r.headers.get("content-length") or f"more than {max_show}")
                print(f"{DIM}{r.status_code} {r.reason}  {size} bytes{RESET}")
            shown = bytes(head[:max_show])
            if b"\x00" in shown:
                print(f"{DIM}(binary data — use -o FILE to save it){RESET}")
            else:
                charset = requests.utils.get_encoding_from_headers(r.headers)
                content_type = r.headers.get("content-type", "")
                if "charset" not in content_type.lower():
                    charset = "utf-8"
                try:
                    text = shown.decode(charset or "utf-8", errors="replace")
                except LookupError:
                    text = shown.decode("utf-8", errors="replace")
                sys.stdout.write(text)
                if not complete:
                    print(f"\n{DIM}… truncated after {max_show} bytes "
                          f"(use -o FILE to save the rest){RESET}")
                elif not text.endswith("\n"):
                    sys.stdout.write("\n")
    return 0 if r.status_code < 400 else 1


def _fix_http_fetch():
    _shell._http_fetch = _http_fetch


# ── git ───────────────────────────────────────────────────────────────

def _limit_git():
    # Only `clone` is built in: it downloads the repository snapshot (a
    # zipball) without .git history. Every other subcommand needs dulwich,
    # which the shell tries to pip-install, and there's no pip here.
    def make(original):
        def git(sh, argv):
            """git clone <url> [dir]  — download a repository's files.

            Fetches the snapshot GitHub, GitLab, Bitbucket, Codeberg and Gitea
            serve as a zip: the files, without .git history. Other git
            subcommands aren't available in ManimStudio."""
            sub = argv[0] if argv else ""
            if sub == "clone":
                return original(sh, argv)
            if sub and sub != "help" and not _shell._is_help_tok(sub):
                print(f"{RED}git {sub}:{RESET} not available in ManimStudio — only "
                      f"`git clone` is, and it downloads the files without the "
                      f".git history.")
                return
            print("usage: git clone <url> [dir]")
            print(f"{DIM}  Downloads the repository's files (GitHub, GitLab, Bitbucket, "
                  f"Codeberg, Gitea), without .git history.{RESET}")
        return git
    _wrap("git", make)


# ── test-libs ─────────────────────────────────────────────────────────

# Libraries test_libs checks that ManimStudio has never shipped: CodeBench's
# ML stack and its LLM assistant.
_NOT_SHIPPED = {"torch", "tokenizers", "transformers", "huggingface_hub",
                "safetensors", "offlinai_ai"}


def _skip_psutil():
    # top and ps don't need it (see _replace_top_and_ps).
    return "SKIP: native module not shipped (App Store)"


def _process_probe():
    """test_libs' per-library memory / CPU columns, without psutil."""
    ncpu = os.cpu_count() or 1
    last = [time.perf_counter(), sum(os.times()[:2])]

    def snapshot():
        now, cpu = time.perf_counter(), sum(os.times()[:2])
        wall = now - last[0]
        percent = (cpu - last[1]) / wall * 100 if wall > 0 else 0.0
        last[:] = [now, cpu]
        memory = _footprint()
        if not memory:
            return None
        return {"rss": memory, "cpu": percent,
                "thr": threading.active_count(), "ncpu": ncpu}
    return snapshot


def _fit_test_libs():
    # The command imports test_libs, which ManimStudio now bundles
    # (install-python-stdlib.sh). Its list includes libraries ManimStudio
    # doesn't ship, and psutil, which can't import without its native
    # half; those would only ever read as failures.
    def make(original):
        def test_libs(sh, argv):
            """test-libs [name|category…]  — smoke-test the bundled libraries.

            Imports each library ManimStudio ships, makes one cheap call, and
            prints PASS / FAIL / SKIP per library with timing and memory. Name
            libraries or categories to run just those:
                test-libs numpy manim
                test-libs viz media
            Categories: numerical, viz, media, web, util, manim-dep, custom."""
            import importlib
            sys.modules.pop("test_libs", None)
            try:
                tl = importlib.import_module("test_libs")
            except ImportError as e:
                print(f"{RED}test-libs:{RESET} can't import test_libs: {e}")
                return
            tl.TESTS[:] = [(cat, name, _skip_psutil if name == "psutil" else fn)
                           for cat, name, fn in tl.TESTS if name not in _NOT_SHIPPED]
            tl._make_process_probe = _process_probe
            try:
                rc = tl.main(["test-libs"] + list(argv))
            except SystemExit as e:
                rc = e.code if isinstance(e.code, int) else (1 if e.code else 0)
            except KeyboardInterrupt:
                print(f"\n{YLW}^C{RESET} (test run aborted; partial results above)")
                return
            if rc:
                print(f"{YLW}test-libs exited with code {rc}{RESET}")
        return test_libs
    _wrap("test-libs", make)
    _wrap("test_libs", make)


# ── pip ───────────────────────────────────────────────────────────────

# benchcode_pip speaks of BenchCode, and of its Library tab.
_PIP_WORDING = (
    ("BenchCode's packages come built in and work offline. Library lists every package included.",
     "ManimStudio's packages come built in and work offline; the Packages tab lists every one."),
    ("Library lists every one", "the Packages tab lists every one"),
    # pip points at pkg, which ManimStudio doesn't have.
    ("A package file you have is added with pkg (pure Python only):",
     "pip can't install package files in ManimStudio: its packages come built in, "
     "and the Packages tab lists every one."),
    ("  pkg add ", None),
    ("A pure-Python package's file (.whl or .tar.gz) or its GitHub link: pkg add adds it.", None),
    ("Packages you added come out with pkg:",
     "These aren't ManimStudio's own packages; delete them from "
     "ManimStudio › site-packages in the Files app:"),
    ("  pkg remove ", "  "),
    ("BenchCode", "ManimStudio"),
)


# Distributions whose import name isn't their own and whose metadata here
# doesn't say (no top_level.txt, a RECORD of only the .dist-info).
_IMPORT_NAMES = {
    "beautifulsoup4": "bs4", "scikit-learn": "sklearn", "pycairo": "cairo",
    "skia-pathops": "pathops", "rpds-py": "rpds", "markdown-it-py": "markdown_it",
    "audioop-lts": "audioop", "pyyaml": "yaml", "pillow": "PIL", "fonttools": "fontTools",
    "python-dateutil": "dateutil", "attrs": "attr",
}


def _import_names(dist):
    """The top-level names `dist` can be imported by: top_level.txt, the
    top folders and modules its RECORD lists, and its own name."""
    names = []
    try:
        names += (dist.read_text("top_level.txt") or "").split()
    except Exception:
        pass
    try:
        # Some of the app's distributions raise here (TypeError from
        # importlib.metadata's make_file).
        files = dist.files or ()
    except Exception:
        files = ()
    for f in files:
        # Relative entries only: several RECORDs here list absolute paths.
        head = f.parts[0] if f.parts and not f.is_absolute() else ""
        if head and head != ".." and not head.endswith((".dist-info", ".egg-info", ".data")):
            names.append(head[:-3] if head.endswith(".py") else head)
    name = dist.metadata["Name"] or ""
    canonical = re.sub(r"[-_.]+", "-", name).lower()
    if canonical in _IMPORT_NAMES:
        names.append(_IMPORT_NAMES[canonical])
    names += [name.replace("-", "_"), name.replace("-", "_").lower()]
    return list(dict.fromkeys(n for n in names if n.isidentifier()))


def _shipped(dist):
    """True if the package `dist` describes is in the app. python-metadata/
    carries the metadata of every python-ios-lib package, ManimStudio's
    and the ones it leaves out (torch, transformers, …), and pip list
    would have claimed those."""
    import importlib.util
    for name in _import_names(dist):
        try:
            if importlib.util.find_spec(name) is not None:
                return True
        except (ImportError, ValueError):
            pass
    return False


def _offline_pip():
    # The shell's pip runs benchcode_pip once `import pip` fails: list,
    # show, freeze and check read the bundled packages' metadata; install
    # and the other verbs that download say why they can't. It is called
    # directly here: the shell's own path first creates and puts on
    # sys.path ~/Documents/site-packages, which with HOME at Documents is
    # a nested Documents/Documents.
    import benchcode_pip
    every = benchcode_pip.installed
    shipped = {}

    def installed():
        dists = every()
        for key, dist in dists.items():
            if key not in shipped:
                shipped[key] = _shipped(dist)
        return {key: dist for key, dist in dists.items() if shipped[key]}

    benchcode_pip.installed = installed

    def pip(sh, argv):
        """pip list | show <package> | freeze | check  — the packages built into ManimStudio.

        They come with the app and work offline: pip list, show, freeze and
        check read them. pip install can't download anything; it says which
        of the requested packages are already built in. The Packages tab
        lists every one."""
        with _rewriting_stdout(*_PIP_WORDING):
            benchcode_pip.main(_shell._normalize_help_arg(list(argv)))

    for name in ("pip", "pip3"):
        if name in _shell.BUILTINS:
            _shell.BUILTINS[name] = pip


# ── cmd / alias ───────────────────────────────────────────────────────

# benchcode_custom (python-ios-lib) speaks of BenchCode and its My work
# folder, and its help lists pkg, which ManimStudio removes (see
# _UNSUPPORTED).
_OWN_WORDING = (
    ("Your own commands & packages", "Your own commands"),
    ("(pkg add; `help <command>` shows its own help)", "(`help <command>` shows its own help)"),
    ("My work › Commands (~/Documents/Workspace/Commands)",
     "Workspace › Commands (~/Workspace/Commands)"),
    ("My work › Commands", "Workspace › Commands"),
    ("BenchCode", "ManimStudio"),
)


def _documents():
    """The Documents folder. HOME is Documents here, so the module's own
    ~/Documents/... would be a nested Documents/Documents."""
    home = os.path.expanduser("~").rstrip("/")
    return home if os.path.basename(home) == "Documents" else os.path.join(home, "Documents")


def _fit_own_commands():
    # cmd / alias / unalias stay; pkg is removed with the unsupported commands.
    try:
        import benchcode_custom as bc
    except ImportError:
        return  # a lib without cmd / alias
    from pathlib import Path

    # Your commands in Workspace/Commands. site-packages is where commands
    # of packages already there are found (Documents/site-packages is on
    # PYTHONPATH for the terminal and Render).
    bc.commands_dir = lambda: Path(_documents(), "Workspace", "Commands")
    bc.user_site = lambda: Path(_documents(), "site-packages")

    def make(original):
        @functools.wraps(original)
        def reworded(sh, argv):
            with _rewriting_stdout(*_OWN_WORDING):
                return original(sh, argv)
        return reworded

    for name in ("cmd", "alias", "unalias", "help", "which"):
        _wrap(name, make)


# ── cpu-z / gpu-z / spec ──────────────────────────────────────────────

class _RewritingStream:
    """Rewrites what's written. A replacement of None drops the write that
    holds it, and the newline print() writes after it."""

    def __init__(self, stream, replacements):
        self._stream = stream
        self._replacements = replacements
        self._dropped = False

    def write(self, text):
        if isinstance(text, str):
            if self._dropped and text == "\n":
                self._dropped = False
                return len(text)
            self._dropped = False
            for old, new in self._replacements:
                if new is None:
                    if old in text:
                        self._dropped = not text.endswith("\n")
                        return len(text)
                    continue
                text = text.replace(old, new)
        return self._stream.write(text)

    def __getattr__(self, name):
        return getattr(self._stream, name)


@contextlib.contextmanager
def _rewriting_stdout(*replacements):
    # These commands write their header with sys.stdout.write, which the
    # CodeBench → ManimStudio rename on print() doesn't see.
    saved = sys.stdout
    sys.stdout = _RewritingStream(saved, replacements)
    try:
        yield
    finally:
        sys.stdout = saved


# The benchmarks' wording: their native code came from CodeBench and is
# built into ManimStudio.
_BENCH_WORDING = (
    ("CodeBench edition", "ManimStudio edition"),
    ("CodeBench CPU suite", "ManimStudio CPU suite"),
    ("CodeBench's", "ManimStudio's"),
    ("CodeBench", "ManimStudio"),
)

# Their help, for graphs that are a picture by default here (see
# _fit_benchmarks).
_GRAPH_HELP = (
    ("an HTML page (plotly) by default", "a picture, opened in Quick Look"),
    ("the graph as html (default), png,", "the graph as png (default), html,"),
)


def _fit_benchmarks():
    # cpu-z, gpu-z and spec run native code built into the app (Bench/ and
    # GPUBench.swift, from CodeBench) through offlinai_bench.
    import offlinai_bench

    # Results and graphs go to ~/Documents/Workspace/Benchmarks: with HOME
    # at Documents that is Documents/Documents. The Workspace the Files app
    # shows instead.
    offlinai_bench._RESULTS_DIR = os.path.join("~", "Workspace", "Benchmarks")

    # The graph's title names the app.
    save_graph = offlinai_bench._save_graph

    def _save_graph(title, panels, path, stats=()):
        return save_graph(title.replace("CodeBench", "ManimStudio"), panels, path, stats)

    offlinai_bench._save_graph = _save_graph

    # The graph opens in Quick Look, as pdflatex's and md's output does.
    # (CodeBench's preview reads the "[plot saved]" line; nothing here
    # does.) An HTML graph is plotly, which needs JavaScript and Quick Look
    # runs none, so it is saved only.
    def _announce_graph(path):
        sys.stdout.write(f"  {BOLD}Saved{RESET}      {CYN}{offlinai_bench._short(path)}{RESET}\n")
        if os.path.dirname(os.path.realpath(path)) == os.path.realpath(offlinai_bench._results_dir()):
            sys.stdout.write(f"  {DIM}           in the Files app: Workspace › Benchmarks{RESET}\n")
        if path.lower().endswith(".html"):
            return
        try:
            from manimstudio_charts import quick_look
            quick_look(path)
        except OSError:
            pass

    offlinai_bench._announce_graph = _announce_graph

    def graph_png(argv):
        # A picture by default, which Quick Look shows.
        if "graph" in argv and offlinai_bench._option(argv, "--out") is None:
            return argv + ["--out", "png"]
        return argv

    def make(original, adjust=graph_png):
        @functools.wraps(original)
        def command(sh, argv):
            argv = adjust(argv)
            if argv is None:
                return
            with _rewriting_stdout(*_BENCH_WORDING):
                return original(sh, argv)
        doc = original.__doc__ or ""
        for old, new in _BENCH_WORDING + _GRAPH_HELP:
            doc = doc.replace(old, new)
        command.__doc__ = doc
        return command

    def gpuz_argv(argv):
        if "--torch" in argv:
            print(f"{RED}gpu-z --torch:{RESET} not available in ManimStudio — "
                  f"PyTorch isn't part of the app; gpu-z measures on Metal directly.")
            return None
        # A build without the native entry points falls back to the shell's
        # torch benchmark, which ends in a failed torch import here: the
        # device table only.
        if offlinai_bench.native() is None and "-i" not in argv:
            return argv + ["-i"]
        return graph_png(argv)

    def gpuz(original):
        command = make(original, gpuz_argv)
        # Its help without the --torch option.
        doc = re.sub(r"\n *--torch .*\n *copies included.*", "", command.__doc__)
        command.__doc__ = doc.replace(" [--torch]", "")
        return command

    for name in ("gpu-z", "gpuz"):
        _wrap(name, gpuz)
    for name in ("cpu-z", "cpuz", "spec"):
        _wrap(name, make)


# ── Command lines: $VAR expansion, removed commands ───────────────────

_VARIABLE = re.compile(r"\$(?:\{(\w+)\}|(\w+))")


def _expand(line):
    """Expand $NAME and ${NAME} from the environment the way sh does: not
    inside single quotes or after a backslash; unset names expand to
    nothing. Outside double quotes the value is quoted, so it stays one
    word."""
    import shlex
    out = []
    i, single, double = 0, False, False
    while i < len(line):
        ch = line[i]
        if ch == "\\" and not single:
            out.append(line[i:i + 2])
            i += 2
            continue
        if ch == "'" and not double:
            single = not single
        elif ch == '"' and not single:
            double = not double
        elif ch == "$" and not single:
            m = _VARIABLE.match(line, i)
            if m:
                value = os.environ.get(m.group(1) or m.group(2), "")
                if double:
                    out.append(value.replace("\\", "\\\\").replace('"', '\\"'))
                else:
                    out.append(shlex.quote(value) if value else "")
                i = m.end()
                continue
        out.append(ch)
        i += 1
    return "".join(out)


# ── Joined commands ───────────────────────────────────────────────────
#
# The shell runs a line as one command, though its own help for tr and uniq
# shows them in a pipe: `echo hi | tr a-z A-Z` printed "hi | tr a-z A-Z", and
# `ls > files.txt` looked for folders called ">" and "files.txt". These join
# commands the way sh does.

_JOINTS = ("&&", "||", ">>", ";", "|", ">", "<")
# These take code or a sum, in which the signs mean something else.
_TAKE_CODE = {"js", "node", "bc"}
# These read a file but not standard input, so a pipe gives them a file.
_NEED_A_FILE = ("base64", "cat", "head", "hexdump", "less", "markdown", "md",
                "more", "tail", "xxd")
_COLOUR = re.compile(r"\x1b\[[0-9;?]*[@-~]")
_WORD = re.compile(r"""\s*((?:[^\s"'\\]|\\.|"(?:\\.|[^"\\])*"|'[^']*')+)""")

_incoming = None  # the text a pipe brings to the command being run


class _Enough(BaseException):
    """Ends a command whose reader has all it wants (`yes | head`)."""


class _Command:
    """One command of a joined line, and where its input and output go."""

    def __init__(self, after, text):
        self.after = after  # ";", "&&", "||", "|" or "" for the first
        self.text = text
        self.reads = self.writes = self.errors = None
        self.adds = False


def _pieces(line):
    """The line cut at the joints outside quotes, as (joint, what follows)."""
    out, joint, start, i, quote = [], "", 0, 0, ""
    while i < len(line):
        ch = line[i]
        if ch == "\\" and quote != "'":
            i += 2
            continue
        if quote:
            quote = "" if ch == quote else quote
        elif ch in "\"'":
            quote = ch
        else:
            found = next((j for j in _JOINTS if line.startswith(j, i)), None)
            if found:
                out.append((joint, line[start:i]))
                joint, i = found, i + len(found)
                start = i
                continue
        i += 1
    out.append((joint, line[start:]))
    return out


def _joined(sh, line):
    """The commands of a joined line; None for a single command, or Python."""
    import shlex
    words = line.split(maxsplit=2)
    head = sh.aliases.get(words[0], words[0]).split(maxsplit=1)[0] if words else ""
    if head not in _shell.BUILTINS or head in _TAKE_CODE:
        return None
    if len(words) > 1 and words[1] in getattr(_shell, "_PY_OPERATORS", ()):
        return None  # `cat = 5; dog = 6`
    if "$(" in line or "`" in line or "<<" in line:
        return None  # not done here
    pieces = _pieces(line)
    if len(pieces) == 1:
        return None
    commands = []
    for joint, text in pieces:
        if joint not in (">", ">>", "<"):
            commands.append(_Command(joint, text))
            continue
        command, errors, both = commands[-1], False, False
        before = command.text
        if joint != "<" and before[-1:] in ("1", "2", "&") and before[-2:-1] in ("", " "):
            errors, both = before[-1] == "2", before[-1] == "&"
            command.text = before[:-1]
        if text[:2] in ("&1", "&2"):  # errors already go where the rest goes
            command.text += text[2:]
            continue
        target = _WORD.match(text)
        if target is None:
            raise SyntaxError(f"no file after {joint}")
        name = os.path.expanduser(shlex.split(_expand(target.group(1)))[0])
        command.text += " " + text[target.end():]
        if joint == "<":
            command.reads = name
        else:
            command.adds = joint == ">>"
            if errors or both:
                command.errors = name
            if not errors:
                command.writes = name
    if not commands[-1].text.strip() and commands[-1].after == ";":
        commands.pop()
    for command in commands:
        if not command.text.strip():
            raise SyntaxError(f"no command next to {command.after or commands[1].after}")
    return commands


def _run_joined(sh, commands):
    went_well, i = True, 0
    while i < len(commands):
        j = i + 1
        while j < len(commands) and commands[j].after == "|":
            j += 1
        after = commands[i].after
        if not (after == "&&" and not went_well or after == "||" and went_well):
            went_well, stopped = _run_pipeline(sh, commands[i:j])
            if stopped:  # Ctrl-C ends the whole line
                return
        i = j


def _run_pipeline(sh, commands):
    """Runs commands joined by |. Returns whether the last one went well and
    whether the user stopped it."""
    import io
    global _incoming
    outer, text, watch = _incoming, None, None
    # Commands here say that they failed only by what they print, on standard
    # output like the rest: their name in red.
    error_line = re.compile(re.escape(RED) + r"[\w.+-]+:.*", re.S)
    failed = re.compile(re.escape(RED) + r"[\w.+-]+:|Traceback \(most recent call last\)"
                                         r"|exited with code|exited:")

    class Watch:
        """sys.stdout or sys.stderr that notes how the command went."""
        went_well, stopped = True, False

        def __init__(self, stream, limit=None):
            self._stream, self._left = stream, limit

        def write(self, s):
            if failed.search(s):
                watch.went_well = False
            if "^C" in s and s.strip() == f"{YLW}^C{RESET}":
                watch.stopped = True
            n = self._stream.write(s)
            if self._left is not None:
                self._left -= len(s)
                if self._left < 0:
                    raise _Enough
            return n

        def __getattr__(self, name):
            return getattr(self._stream, name)

    for n, command in enumerate(commands):
        last = n == len(commands) - 1
        real = sys.stdin, sys.stdout, sys.stderr
        files = []
        try:
            if command.reads:
                with open(command.reads, encoding="utf-8", errors="replace") as f:
                    text = f.read()
            # Opened before the command runs, as sh does.
            for name in (command.writes, command.errors):
                files.append(open(name, "a" if command.adds else "w", encoding="utf-8")
                             if name else None)
        except OSError as e:
            print(f"{RED}{e.filename}:{RESET} {e.strerror}")
            for f in files:
                if f:
                    f.close()
            return False, False
        caught = None
        if command.writes or command.errors or not last:
            caught = io.TextIOWrapper(io.BytesIO(), encoding="utf-8", errors="replace",
                                      newline="", write_through=True)
        wants_little = not last and commands[n + 1].text.split()[0] == "head"
        watch = Watch(caught or real[1], 1 << 20 if wants_little else None)
        sys.stdout, sys.stderr = watch, Watch(files[1] or real[2])
        _incoming = text
        if text is not None:
            sys.stdin = io.TextIOWrapper(io.BytesIO(text.encode("utf-8", "replace")), encoding="utf-8")
        try:
            sh.run_line(command.text.strip())
        except _Enough:
            pass
        finally:
            _incoming = outer
            sys.stdin, sys.stdout, sys.stderr = real
            if caught is not None:
                # What it wrote goes into the pipe or the file, its errors
                # to the terminal or to a file of their own.
                wrote, wrong = [], []
                for one in caught.buffer.getvalue().decode("utf-8", "replace").splitlines(keepends=True):
                    (wrong if error_line.match(one) else wrote).append(one)
                text, wrong = "".join(wrote), "".join(wrong)
                if files[1]:
                    files[1].write(_COLOUR.sub("", wrong))
                else:
                    real[1].write(wrong)
                if files[0]:
                    files[0].write(_COLOUR.sub("", text))
                    text = ""
                elif last:
                    real[1].write(text)
                else:
                    text = _COLOUR.sub("", text)
            for f in files:
                if f:
                    f.close()
        if watch.stopped:
            return False, True
    return watch.went_well, False


def _grep_in_pipe(argv, text):
    """grep [-i] [-v] [-n] [-c] [-w] [-F] PATTERN, on what a pipe brings."""
    flags = "".join(a[1:] for a in argv if a.startswith("-"))
    patterns = [a for a in argv if not a.startswith("-")]
    if len(patterns) != 1:
        print(f"{RED}grep:{RESET} usage in a pipe: grep [-ivncwF] PATTERN")
        return
    pattern = re.escape(patterns[0]) if "F" in flags else patterns[0]
    try:
        regex = re.compile(rf"\b(?:{pattern})\b" if "w" in flags else pattern,
                           re.IGNORECASE if "i" in flags else 0)
    except re.error as e:
        print(f"{RED}grep:{RESET} {patterns[0]}: {e}")
        return
    hits = [(n, line) for n, line in enumerate(text.splitlines(), 1)
            if bool(regex.search(line)) != ("v" in flags)]
    if "c" in flags:
        print(len(hits))
        return
    for n, line in hits:
        print(f"{GRN}{n}{RESET}:{line}" if "n" in flags else line)


def _accept_pipes():
    def from_a_file(original):
        @functools.wraps(original)
        def command(sh, argv):
            if _incoming is None:
                return original(sh, argv)
            with tempfile.TemporaryDirectory() as folder:
                path = os.path.join(folder, "stdin")
                with open(path, "w", encoding="utf-8") as f:
                    f.write(_incoming)
                return original(sh, [*argv, path])
        return command

    def grep(original):
        @functools.wraps(original)
        def command(sh, argv):
            if _incoming is None:
                return original(sh, argv)
            return _grep_in_pipe(argv, _incoming)
        return command

    for name in _NEED_A_FILE:
        _wrap(name, from_a_file)
    _wrap("grep", grep)


def _wrap_run_line():
    # The shell tokenizes with shlex, which doesn't expand variables, so
    # `echo $HOME` printed "$HOME". Lines for shell commands are expanded
    # first; anything else is Python and is left alone. Removed commands
    # are answered here too (see _refuse_unsupported).
    shell_class = _shell.Shell
    run_line = shell_class.run_line

    @functools.wraps(run_line)
    def counted_run_line(self, line):
        global _running
        _running += 1
        try:
            return adjusted_run_line(self, line)
        finally:
            _running -= 1

    def adjusted_run_line(self, line):
        if not self.pending:
            if _refuse_unsupported(line):
                return
            try:
                joined = _joined(self, line)
            except (SyntaxError, ValueError) as e:
                print(f"{RED}syntax error:{RESET} {e}")
                return
            if joined is not None:
                return _run_joined(self, joined)
            if "$" in line:
                words = line.split(maxsplit=1)
                head = words[0] if words else ""
                head = self.aliases.get(head, head).split(maxsplit=1)[0] if head else ""
                if head in _shell.BUILTINS:
                    line = _expand(line)
        return run_line(self, line)

    shell_class.run_line = counted_run_line


# ── Prompt ────────────────────────────────────────────────────────────

_running = 0  # command lines being run; one can run another


def waiting_prompt():
    """The prompt, if the terminal is waiting at it; else "". A render's log
    goes to the same window, and the app draws the prompt again below it."""
    sh = getattr(_shell, "shell", None)
    if sh is None or _running:
        return ""
    return sh.ps2() if sh.pending else sh.prompt()


def _fix_prompt_user():
    # The prompt read "codebench@<host>": the shell's fallback when USER and
    # LOGNAME are unset, as they are in an iOS app. Use the name `whoami`
    # prints instead.
    sh = getattr(_shell, "shell", None)
    if sh is None or getattr(sh, "user", None) != "codebench":
        return
    try:
        import getpass
        sh.user = getpass.getuser() or "mobile"
    except Exception:
        sh.user = "mobile"


# ── The manim command ─────────────────────────────────────────────────

def _manim_command():
    # The `manim` command shares one interpreter, and so one set of manim
    # settings, with the app's Render. Each command starts from manim's own
    # settings, as it would in a new process (an earlier `--format gif`
    # doesn't stick), and it doesn't run while the app is rendering.
    #
    # Its CLI ends every render by asking pypi.org for the latest version and
    # then suggests `pip install -U manim` — a network request the app
    # doesn't need and advice that can't be followed here (manim is bundled).
    # That check is off.
    def remember(manim):
        from manimstudio_output import Session
        manim._ms_session = Session(manim)
        import manimstudio_gpu
        manimstudio_gpu.install(manim)
    after_import("manim", remember, key="session")

    def make(original):
        @functools.wraps(original)
        def manim_cmd(sh, argv):
            try:
                import manim
                session = manim._ms_session
            except Exception:
                return original(sh, argv)
            if session.user == "app":
                print("manim: the app is rendering. Wait for it to finish, or tap Stop.")
                return
            session.user = "terminal"
            try:
                session.restore()
                manim.config.notify_outdated_version = False
                return original(sh, argv)
            finally:
                session.restore()
                session.user = None
        return manim_cmd
    _wrap("manim", make)


# ── Progress bars ─────────────────────────────────────────────────────

def _fit_progress_bars():
    """tqdm asks for the terminal's width on the systems it knows, and iOS
    isn't one. A bar too long for its line can't be redrawn in place: on a
    phone every update left a piece of it in the render log."""
    def size(_file):
        columns = int(os.environ.get("COLUMNS") or 80)
        return min(columns - 1, 90), int(os.environ.get("LINES") or 24) - 1

    def fit(std):
        std._screen_shape_wrapper = lambda: size
        meter = std.tqdm.format_meter

        def format_meter(n, total, elapsed, **kw):
            if total and (kw.get("ncols") or 99) < 70 and kw.get("prefix") and not kw.get("bar_format"):
                # The name last: its end is what doesn't fit.
                kw["prefix"] = kw["prefix"].rstrip(": ")
                kw["bar_format"] = "{percentage:3.0f}%|{bar:8}| {n_fmt}/{total_fmt} {desc}"
            return meter(n, total, elapsed, **kw)

        std.tqdm.format_meter = staticmethod(format_meter)

    after_import("tqdm.std", fit, key="width")


# ── Inline plots without the start-up cost ────────────────────────────

class _AfterImport:
    """Meta-path finder that runs callbacks right after a module has
    finished executing (it finds the module the normal way, then wraps
    its loader). callbacks: module name → {owner key: callback}; each
    runs once."""

    def __init__(self):
        self.callbacks = {}

    def find_spec(self, name, path=None, target=None):
        pending = self.callbacks.pop(name, None)
        if not pending:
            return None

        spec = None
        for finder in sys.meta_path:
            if finder is self or not hasattr(finder, "find_spec"):
                continue
            spec = finder.find_spec(name, path, target)
            if spec is not None:
                break
        if spec is None or spec.loader is None or not hasattr(spec.loader, "exec_module"):
            return spec
        spec.loader = _ThenCall(spec.loader, name, list(pending.values()))
        return spec


class _ThenCall:
    """Loader proxy: the real loader executes the module, then the
    callbacks run. (Wrapping rather than patching: a loader object can be
    shared between modules.)"""

    def __init__(self, loader, name, callbacks):
        self._loader, self._name, self._callbacks = loader, name, callbacks

    def create_module(self, spec):
        return self._loader.create_module(spec)

    def exec_module(self, module):
        self._loader.exec_module(module)
        for callback in self._callbacks:
            try:
                callback(module)
            except Exception as e:
                sys.stderr.write(f"[manimstudio_shell] after import {self._name}: "
                                 f"{type(e).__name__}: {e}\n")

    def __getattr__(self, attr):
        return getattr(self._loader, attr)


def _defer_inline_backends():
    """codebench_inline (python-ios-lib) imports matplotlib, pyplot and plotly
    when the shell starts, to catch their show(): ~3.5 s of every launch, for
    libraries most sessions never touch. manimstudio_charts does that instead,
    at the moment the code imports them."""
    import codebench_inline
    import manimstudio_charts

    manimstudio_charts.install()
    codebench_inline._install_matplotlib = lambda: True
    codebench_inline._install_plotly = lambda: True

    # The shell lists what install() returns, "inline backend active: …",
    # above the first prompt.
    install = codebench_inline.install

    @functools.wraps(install)
    def quietly(*args, **kwargs):
        install(*args, **kwargs)
        return {}
    codebench_inline.install = quietly


_after_import_finder = None


def after_import(name, callback, key=None):
    """Call `callback(module)` once `name` has been imported — at once if
    it already has been. A pending callback with the same `key` is
    replaced."""
    global _after_import_finder
    module = sys.modules.get(name)
    if module is not None and not getattr(getattr(module, "__spec__", None), "_initializing", False):
        callback(module)
        return
    if _after_import_finder is None:
        _after_import_finder = _AfterImport()
        sys.meta_path.insert(0, _after_import_finder)
    pending = _after_import_finder.callbacks.setdefault(name, {})
    pending[key if key is not None else object()] = callback

