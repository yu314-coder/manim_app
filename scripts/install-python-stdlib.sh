#!/bin/bash
# install-python-stdlib.sh — Run Script build phase.
# 1. Copies BeeWare's Python stdlib into <bundle>/python-stdlib/
# 2. Re-signs every .so/.dylib (rsync + SwiftPM strip signatures, iOS rejects unsigned)
# 3. Rewrites PyAV's hardcoded /tmp/ffmpeg-ios/... install_names → @rpath/...
# 4. Bundles standalone dylibs (libfortran_io_stubs, libsf_error_state) into Frameworks/
set -e

BEEWARE="${SRCROOT}/../_vendor/beeware/Python.xcframework"
# CRITICAL: during archive builds, BUILT_PRODUCTS_DIR and CODESIGNING_FOLDER_PATH
# point at DIFFERENT bundle copies — Xcode signs the CODESIGNING_FOLDER_PATH copy.
# wrap-loose-dylibs.sh uses CODESIGNING_FOLDER_PATH; if we write to the other path
# our wrapped frameworks don't reach the validator. Always prefer CODESIGNING_FOLDER_PATH.
if [ -n "${CODESIGNING_FOLDER_PATH}" ] && [ -d "${CODESIGNING_FOLDER_PATH}" ]; then
  APP="${CODESIGNING_FOLDER_PATH}"
else
  APP="${BUILT_PRODUCTS_DIR}/${CONTENTS_FOLDER_PATH}"
fi
DST="$APP/python-stdlib"
FRAMEWORKS="$APP/Frameworks"
IDENT="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
echo "install-python-stdlib: APP=$APP"

# ── 0. Every python-ios-lib resource bundle must already be in the app.
#
# Step 9 flattens the SwiftPM bundles into app_packages/site-packages, so
# they have to be copied in first. Xcode doesn't order that copy against
# script phases by itself: a clean local build copied them after every
# script (nothing flattened, no .so wrapped) and an incremental one
# re-copied them after this script, leaving the previous build's
# app_packages/site-packages — first on sys.path — to shadow the updated
# lib. Archives only got it right because compiling took long enough.
# The bundles are this phase's inputs (scripts/python-ios-lib-bundles.xcfilelist),
# which makes Xcode copy them first; this checks that it did.
BUNDLE_LIST="${SRCROOT}/../scripts/python-ios-lib-bundles.xcfilelist"
UNLISTED=""
MISSING=""
shopt -s nullglob
for b in "${BUILT_PRODUCTS_DIR}"/python-ios-lib_*.bundle; do
  grep -qF "/$(basename "$b")" "$BUNDLE_LIST" || UNLISTED="$UNLISTED $(basename "$b")"
done
shopt -u nullglob
for name in $(grep -o 'python-ios-lib_[A-Za-z0-9_]*\.bundle' "$BUNDLE_LIST"); do
  [ -d "$APP/$name" ] || MISSING="$MISSING $name"
done
if [ -n "$UNLISTED" ]; then
  echo "error: SwiftPM built python-ios-lib bundle(s) not in scripts/python-ios-lib-bundles.xcfilelist:$UNLISTED"
  echo "error: add a line for each, or Xcode may copy them after this script and they won't be flattened into app_packages. (If the app no longer uses one, delete it from \$BUILT_PRODUCTS_DIR.)"
  exit 1
fi
if [ -n "$MISSING" ]; then
  echo "error: python-ios-lib bundle(s) not copied into the app before this script ran:$MISSING"
  exit 1
fi

# ── 0b. Build app_packages from scratch every time.
#
# The steps below copy into it, merge bundles over it and move its .so
# files out into Frameworks/site-packages.*.framework. Kept between builds,
# files the lib has since changed or removed survive: the package copies
# below skip a package whose folder looks up to date, and the merge never
# deletes. Starting empty makes every build match the pinned lib, as a
# clean build does.
rm -rf "$APP/app_packages"
rm -rf "$APP/Frameworks"/site-packages.*.framework

# ── Copy fontTools into app_packages/site-packages (run early so it
# isn't skipped if a later codesign step fails under set -e).
#
# python-ios-lib's manimpango shim (upstream c069984b) does:
#     from fontTools.ttLib import TTFont
#     from fontTools.pens.svgPathPen import SVGPathPen
# fontTools is bundled in app_packages/site-packages/fontTools/ but
# python-ios-lib's `Manim` SwiftPM library product doesn't list it as
# a target, so it never ships into the .app. ImportError fires, the
# shim falls through to its minimal-SVG path, and every Text(...)
# mobject renders as an invisible bounding-box-only object.
# Locate python-ios-lib's app_packages/site-packages — the source of
# truth for every pure-Python package that python-ios-lib's
# Package.swift forgot to expose to the `Manim` SwiftPM library.
PIL_SP=""
# Find SwiftPM's checkout by walking up, not by a fixed number of "..".
#
# `${BUILD_ROOT}/../../SourcePackages` holds for a normal build, where
# BUILD_ROOT is <DerivedData>/Build/Products. It does NOT hold for an archive,
# where BUILD_ROOT is
# <DerivedData>/Build/Intermediates.noindex/ArchiveIntermediates/<Scheme>/BuildProductsPath
# — so the path missed, the loop fell through to the _vendor clone, and
# archives quietly built their curated packages from whatever revision that
# tree happened to be pinned at. It was three months behind, which is how
# kiwisolver and contourpy came to be "not present" in a release build while
# being present in every debug one.
_SPM_SP=""
_dir="${BUILD_ROOT}"
for _ in 1 2 3 4 5 6 7 8; do
  if [ -d "${_dir}/SourcePackages/checkouts/python-ios-lib/app_packages/site-packages" ]; then
    _SPM_SP="${_dir}/SourcePackages/checkouts/python-ios-lib/app_packages/site-packages"
    break
  fi
  _dir="${_dir}/.."
done
for cand in \
  "${_SPM_SP}" \
  "${BUILD_ROOT}/../../SourcePackages/checkouts/python-ios-lib/app_packages/site-packages" \
  "${SRCROOT}/../_vendor/python-ios-lib/app_packages/site-packages" \
  ; do
  if [ -d "$cand" ]; then PIL_SP="$cand"; break; fi
done
# The rest of the pinned checkout — FFmpeg dylibs, Monaco, the import hook,
# the Fortran stub — comes from the same tree. These used to be read from
# the _vendor clone, months behind the pin: the app shipped its libavcodec
# without python-ios-lib's max_pending_frames patch (18a9365), so the
# VideoToolbox frame hand-back never reached a release build.
LIB_ROOT="${SRCROOT}/../_vendor/python-ios-lib"
[ -n "$PIL_SP" ] && LIB_ROOT="${PIL_SP%/app_packages/site-packages}"
PYIOSLIB_FW="$LIB_ROOT/Frameworks"
if [ -z "$PIL_SP" ]; then
  echo "warning: python-ios-lib site-packages not found — Text(), requests, sympy, etc. will all fail."
else
  echo "install-python-stdlib: PIL_SP=$PIL_SP"
  case "$PIL_SP" in
    *_vendor*) echo "warning: using the _vendor clone, not SwiftPM's checkout — "\
                    "its revision is whatever that tree is at, which may be "\
                    "older than Package.resolved. Curated packages below come "\
                    "from there." ;;
  esac
  APP_SP="$APP/app_packages/site-packages"
  mkdir -p "$APP_SP"
  # Each entry below is a top-level package directory under PIL_SP that
  # the `Manim` SwiftPM library doesn't ship but real user scripts
  # depend on. app_packages starts empty every build (step 0b), so each is
  # copied every time.
  #
  #   (pyparsing, kiwisolver and contourpy were copied here until
  #   python-ios-lib dfd6a5d8 made them targets of the Matplotlib product.
  #   They now arrive as SwiftPM resource bundles, which is better: their
  #   .so stay inside a .bundle instead of being wrapped as frameworks,
  #   where an MH_BUNDLE executable is what Apple rejects.)
  #
  #   fontTools           manimpango 0.6.1 shim hard-imports
  #                       (fontTools.ttLib, fontTools.pens.svgPathPen);
  #                       without this Text() renders invisible.
  #   requests, urllib3,
  #   certifi, idna,
  #   charset_normalizer  the HTTP stack — requests.get() / pip / any
  #                       download fails without these. certifi also
  #                       provides cacert.pem that SSL_CERT_FILE points at.
  #   mpmath              SymPy arbitrary-precision dep.
  #   yaml (PyYAML)       manim.config + many third-party libs read YAML.
  #   jsonschema +
  #   referencing +
  #   rpds +
  #   jsonschema_specifications  schema validation (Plotly, Jupyter, …).
  #   attr, attrs         widely-used class decorators.
  #   regex               transformers tokenizer needs this.
  #   filelock            huggingface_hub lock files.
  #   fsspec              huggingface_hub file-abstraction layer.
  #   pycparser           cffi ABI parsing.
  #   joblib              scikit-learn imports it unconditionally from
  #                       sklearn/utils/parallel.py. sklearn itself arrives
  #                       as SwiftPM resource bundles, so without this the
  #                       app ships 100+ working sklearn frameworks that
  #                       cannot be imported at all — `import sklearn`
  #                       raises ModuleNotFoundError. joblib is pure
  #                       Python and vendors its own cloudpickle/loky.
  #                       (threadpoolctl, its other hard dep, is a single
  #                       .py and so is copied by the module loop below.)
  # CRITICAL: do NOT use the variable name `DST` in this loop — the
  # outer script sets `DST="$APP/python-stdlib"` at the top and relies
  # on it later (line ~134, "Copy stdlib + per-arch lib-dynload").
  # Earlier this loop clobbered DST to point at the last package copied
  # (e.g. ".../site-packages/pycparser"), so when the stdlib step then
  # ran `mkdir -p "$DST"; rsync ... "$DST/"`, the stdlib went into the
  # wrong directory and the running app booted with python-stdlib MISSING
  # → "ensureRuntimeReady: env setup failed" at first launch → every
  # Preview / Render button click silently did nothing. Use distinct
  # variable names here.
  for _missing_pkg in \
      fontTools \
      requests urllib3 certifi idna charset_normalizer \
      mpmath yaml \
      jsonschema referencing rpds jsonschema_specifications \
      attr attrs \
      regex filelock fsspec pycparser \
      joblib \
      ; do
    PKG_SRC="$PIL_SP/$_missing_pkg"
    PKG_DST="$APP_SP/$_missing_pkg"
    if [ -d "$PKG_SRC" ]; then
      if [ ! -d "$PKG_DST" ] || [ "$PKG_SRC" -nt "$PKG_DST" ]; then
        rsync -a --delete \
          --exclude '__pycache__' --exclude '*.pyc' --exclude 'tests' \
          "$PKG_SRC/" "$PKG_DST/"
        echo "note: copied $_missing_pkg ($(du -sh "$PKG_DST" | cut -f1))"
      fi
    else
      echo "warning: $_missing_pkg not present in $PIL_SP — skipping."
    fi
  done
  unset _missing_pkg PKG_SRC PKG_DST
  # ── Single-file top-level modules ───────────────────────────────
  # The loop above only mirrors package *directories*, so a bare .py
  # module at the top of site-packages is silently skipped.
  #
  #   codebench_inline  the shell imports this at launch to start its
  #                     rich-output backend. Missing, it printed
  #                     "[shell] codebench_inline init failed: No module
  #                     named 'codebench_inline'" on every cold start.
  #                     It writes captured matplotlib / plotly / PIL
  #                     artifacts into $TMPDIR/latex_signals/, which this
  #                     app already watches, so bundling it both silences
  #                     the error and makes inline figure output work.
  #   threadpoolctl     scikit-learn's other unconditional import (see
  #                     the joblib note above). Ships as a bare
  #                     threadpoolctl.py, not a package, so only this
  #                     loop picks it up.
  #   _offlinai_7z,     the terminal's 7z / extract / unar and binwalk /
  #   _offlinai_binwalk simg2img commands import these. Both are pure
  #                     Python over stdlib zlib / bz2 / lzma, so without
  #                     them the commands were listed in `help` and
  #                     failed with ModuleNotFoundError when run.
  #   codebench_repl    the terminal's `repl` command, same situation — a
  #                     single pure-Python module.
  #   test_libs         the terminal's `test-libs`: "No module named
  #                     'test_libs'" without it.
  #   offlinai_bench    cpu-z, gpu-z and spec over the app's native code
  #                     (Bench/, GPUBench.swift). offlinai_shell imports it
  #                     at load, so without it the terminal doesn't start.
  #   benchcode_pip     the terminal's offline pip: list, show, freeze and
  #                     check read the bundled packages' metadata.
  #   benchcode_custom  the terminal's cmd / alias / pkg (your own commands
  #                     and pure-Python packages). Without it they fail with
  #                     "No module named 'benchcode_custom'".
  for _mod in \
      codebench_inline \
      threadpoolctl \
      _offlinai_7z _offlinai_binwalk \
      codebench_repl \
      test_libs \
      offlinai_bench \
      benchcode_pip \
      benchcode_custom \
      ; do
    MOD_SRC="$PIL_SP/$_mod.py"
    MOD_DST="$APP_SP/$_mod.py"
    if [ -f "$MOD_SRC" ]; then
      if [ ! -f "$MOD_DST" ] || [ "$MOD_SRC" -nt "$MOD_DST" ]; then
        cp -f "$MOD_SRC" "$MOD_DST"
        echo "note: copied $_mod.py ($(du -h "$MOD_DST" | cut -f1))"
      fi
    else
      echo "warning: $_mod.py not present in $PIL_SP — skipping."
    fi
  done
  unset _mod MOD_SRC MOD_DST

  # dist-info directories — pip / importlib.metadata look for these to
  # answer `requests.__version__`, `pip show requests`, etc.
  for di in \
      requests-2.33.1.dist-info \
      urllib3-2.6.3.dist-info \
      certifi-2026.2.25.dist-info \
      idna-3.11.dist-info \
      charset_normalizer-3.4.7.dist-info \
      mpmath-1.4.1.dist-info \
      pyyaml-6.0.3.dist-info \
      jsonschema-4.26.0.dist-info \
      joblib-1.5.3.dist-info \
      threadpoolctl-3.6.0.dist-info \
      ; do
    if [ -d "$PIL_SP/$di" ] && [ ! -d "$APP_SP/$di" ]; then
      rsync -a "$PIL_SP/$di/" "$APP_SP/$di/"
    fi
  done

  # ── CairoMetal GPU rasterizer shim ──────────────────────────────
  # cairo_metal is a compiled CPython extension (.so) + a Metal runtime
  # dir, NOT a pure-Python package dir, so the loop above (which copies
  # directories) misses it. Copy the loose .so + the runtime dir and
  # re-sign the .so (SwiftPM/rsync strips signatures; iOS rejects
  # unsigned Mach-O). manimstudio_gpu.py draws large frames with it when
  # GPU acceleration is on, and with pycairo if it isn't there.
  CM_SO=$(ls "$PIL_SP"/cairo_metal*.so 2>/dev/null | head -1)
  if [ -n "$CM_SO" ]; then
    cp -f "$CM_SO" "$APP_SP/$(basename "$CM_SO")"
    # The Metal runtime (metallib + shaders) MUST ship alongside the .so —
    # copy it BEFORE the codesign so a signing failure (e.g. dev build with
    # CODE_SIGNING_ALLOWED=NO) can't abort the script under `set -e` and
    # leave the runtime missing.
    if [ -d "$PIL_SP/cairo_metal_runtime" ]; then
      rsync -a --delete "$PIL_SP/cairo_metal_runtime/" "$APP_SP/cairo_metal_runtime/"
      echo "note: copied cairo_metal_runtime (metallib + shaders)"
    fi
    # Re-sign the .so (SwiftPM/rsync strips signatures; iOS rejects unsigned
    # Mach-O). Non-fatal: `|| true` so a dev build without a real identity
    # doesn't abort the rest of the install under `set -e`.
    { codesign --force --sign "$IDENT" --timestamp=none \
        --preserve-metadata=identifier,entitlements,flags \
        "$APP_SP/$(basename "$CM_SO")" 2>/dev/null \
      || codesign --force --sign "$IDENT" --timestamp=none \
           "$APP_SP/$(basename "$CM_SO")" 2>/dev/null ; } || true
    echo "note: copied cairo_metal shim ($(basename "$CM_SO"))"
  else
    echo "note: cairo_metal shim not in $PIL_SP — GPU rasterization will fall back to software cairo"
  fi

  # Make everything copied above writable — LAST, after every copy.
  #
  # SwiftPM checkouts are read-only, and both rsync -a and cp carry the source
  # mode across, so the copies arrive -r--r--r--. fix-macho-type.py opens each
  # framework binary "r+b" to flip MH_BUNDLE → MH_DYLIB and add LC_ID_DYLIB, so
  # a read-only copy fails with EACCES; it logs the error per file and carries
  # on, and the un-flipped binary reaches the validator:
  #
  #     ITMS-90124  ... has type 'BUNDLE' ... Only 'EXECUTE' is permitted.
  #     ITMS-90171  ... binary file is not permitted.
  #
  # This sits at the end of the block on purpose. An earlier attempt put it
  # just after the package loop, which covered kiwisolver and contourpy but not
  # the CairoMetal shim copied further down — so the same rejection came back
  # naming cairo_metal instead. Anything copied above is covered here.
  chmod -R u+w "$APP_SP" 2>/dev/null || true
fi

if [ ! -d "$BEEWARE" ]; then
  echo "warning: BeeWare Python.xcframework not at $BEEWARE — Python stdlib won't be bundled."
  exit 0
fi

# ── Pick the slice for this platform / arch.
case "$PLATFORM_NAME" in
  iphoneos)        SLICE="ios-arm64" ;;
  iphonesimulator) SLICE="ios-arm64_x86_64-simulator" ;;
  *) echo "warning: unknown PLATFORM_NAME '$PLATFORM_NAME'"; exit 0 ;;
esac
ARCH="${CURRENT_ARCH:-${ARCHS%% *}}"
[ "$ARCH" = "undefined_arch" ] && ARCH="arm64"

DYNLOAD_SRC="$BEEWARE/$SLICE/lib-$ARCH/python3.14/lib-dynload"
[ ! -d "$DYNLOAD_SRC" ] && DYNLOAD_SRC="$BEEWARE/$SLICE/lib/python3.14/lib-dynload"
PERARCH_DIR="$BEEWARE/$SLICE/lib-$ARCH/python3.14"
STDLIB_SRC="$BEEWARE/lib/python3.14"

# ── 1. Copy stdlib + per-arch lib-dynload + sysconfigdata.
mkdir -p "$DST"
# Left out (size, not function): CPython's own test suite (/test, 34 MB)
# and the parts that need a desktop toolkit or an installer iOS doesn't
# have — tkinter / idlelib / turtledemo (Tk) and ensurepip (pip wheels;
# packages can't be installed in the app).
rsync -a --delete --delete-excluded --exclude '__pycache__' --exclude 'lib-dynload' \
  --exclude '/test/' --exclude '/idlelib/' --exclude '/tkinter/' \
  --exclude '/turtledemo/' --exclude '/ensurepip/' \
  "$STDLIB_SRC/" "$DST/"
[ -d "$DYNLOAD_SRC" ] && rsync -a --delete "$DYNLOAD_SRC/" "$DST/lib-dynload/"
[ -d "$PERARCH_DIR" ] && find "$PERARCH_DIR" -maxdepth 1 -name "_sysconfigdata__*.py" -exec cp -f {} "$DST/" \;

# ── 2. Re-sign stdlib .so files.
echo "note: re-signing python-stdlib lib-dynload"
find "$DST/lib-dynload" -name "*.so" -print0 2>/dev/null | while IFS= read -r -d '' so; do
  codesign --force --sign "$IDENT" --timestamp=none --preserve-metadata=identifier,entitlements,flags "$so" 2>/dev/null \
    || codesign --force --sign "$IDENT" --timestamp=none "$so"
done

# ── 3. Bundle standalone dylibs from python-ios-lib/Frameworks/ → app Frameworks/
mkdir -p "$FRAMEWORKS"
DYLIB_COUNT=0
if [ -d "$PYIOSLIB_FW" ]; then
  while IFS= read -r -d '' src; do
    base=$(basename "$src")
    cp -f "$src" "$FRAMEWORKS/$base"
    codesign --force --sign "$IDENT" --timestamp=none "$FRAMEWORKS/$base" 2>/dev/null || true
    DYLIB_COUNT=$((DYLIB_COUNT + 1))
  done < <(find "$PYIOSLIB_FW" -maxdepth 2 -name "*.dylib" -print0)
fi
echo "note: bundled $DYLIB_COUNT dylib(s) from python-ios-lib/Frameworks → app Frameworks/"

# ── 4. Re-sign every .so/.dylib in python-ios-lib_*.bundle (SwiftPM strips sigs).
SO_COUNT=0
for b in "$APP"/python-ios-lib_*.bundle; do
  [ -d "$b" ] || continue
  while IFS= read -r -d '' lib; do
    codesign --force --sign "$IDENT" --timestamp=none --preserve-metadata=identifier,entitlements,flags "$lib" 2>/dev/null \
      || codesign --force --sign "$IDENT" --timestamp=none "$lib"
    SO_COUNT=$((SO_COUNT + 1))
  done < <(find "$b" \( -name "*.so" -o -name "*.dylib" \) -print0)
done
echo "note: re-signed $SO_COUNT shared libs across python-ios-lib_*.bundle"

# ── 5. Rewrite PyAV's hardcoded /tmp/ffmpeg-ios/... → @rpath/... and re-sign.
AV_BUNDLE="$APP/python-ios-lib_FFmpegPyAV.bundle"
fix_install_names() {
  local lib="$1"
  for old in $(otool -L "$lib" 2>/dev/null | awk '/\/tmp\/ffmpeg-ios/{print $1}'); do
    base=$(basename "$old")
    install_name_tool -change "$old" "@rpath/$base" "$lib" 2>/dev/null || true
  done
  for old in $(otool -D "$lib" 2>/dev/null | awk 'NR==2 && /\/tmp\/ffmpeg-ios/{print $1}'); do
    base=$(basename "$old")
    install_name_tool -id "@rpath/$base" "$lib" 2>/dev/null || true
  done
}
FIXED=0
for lib in "$FRAMEWORKS"/libav*.dylib "$FRAMEWORKS"/libsw*.dylib; do
  [ -f "$lib" ] && { fix_install_names "$lib"; FIXED=$((FIXED + 1)); \
    codesign --force --sign "$IDENT" --timestamp=none "$lib" 2>/dev/null || true; }
done
if [ -d "$AV_BUNDLE/av" ]; then
  while IFS= read -r -d '' so; do
    fix_install_names "$so"
    codesign --force --sign "$IDENT" --timestamp=none --preserve-metadata=identifier,entitlements,flags "$so" 2>/dev/null \
      || codesign --force --sign "$IDENT" --timestamp=none "$so"
    FIXED=$((FIXED + 1))
  done < <(find "$AV_BUNDLE/av" -name "*.so" -print0)
fi
echo "note: install_name fixups + re-sign on $FIXED dylib/so for PyAV"

# ── 6. Copy *.dist-info metadata dirs into <bundle>/python-metadata/.
# python-ios-lib's SwiftPM products only copy the package source folders
# (click/, cloup/, …) but skip *-*.dist-info dirs. importlib.metadata
# requires those dirs to resolve `version("click")` (cloup/_util.py
# crashes on this at import time). We harvest them once from the source
# repo's app_packages/site-packages/ and put them all in one dir.
#
# From the pinned python-ios-lib checkout (PIL_SP), like the shell below:
# the _vendor clone is months old, so python-metadata said manim 0.19.0
# while the bundled code was 0.20.0 and then 0.22.1.
META_SRC="${PIL_SP:-${SRCROOT}/../_vendor/python-ios-lib/app_packages/site-packages}"
if [ -z "$PIL_SP" ]; then
  echo "warning: *.dist-info taken from the _vendor clone — the pinned python-ios-lib checkout wasn't found, so package versions may be stale."
fi
META_DST="$APP/python-metadata"
META_COUNT=0
# Start empty: on a rebuild `cp -R dir existing-dir` nests a second copy
# inside the first (python-metadata/x.dist-info/x.dist-info/), and dist-info
# folders the source no longer has would stay.
rm -rf "$META_DST"
if [ -d "$META_SRC" ]; then
  mkdir -p "$META_DST"
  while IFS= read -r -d '' d; do
    base=$(basename "$d")
    cp -R "$d" "$META_DST/$base"
    META_COUNT=$((META_COUNT + 1))
  done < <(find "$META_SRC" -maxdepth 1 -type d -name "*.dist-info" -print0)
fi
echo "note: copied $META_COUNT *.dist-info dirs to $META_DST"

# ── 6b. offlinai_shell isn't exposed as a SwiftPM product but ships in
# the same site-packages tree. Without it, the in-app terminal's
# `offlinai_shell.run_line(...)` call fails with ModuleNotFoundError.
# Copy the .py and its dist-info into python-metadata/ which is on
# PYTHONPATH (set by PythonRuntime.configurePythonPathsIfNeeded).
#
# Take it from the python-ios-lib revision the project pins (PIL_SP, found
# above), not the _vendor clone: that clone is months old, so the terminal
# shipped a shell 485 lines behind the rest of the bundled library — the
# same staleness 5d2aeb4 fixed for the curated packages, missed here.
SHELL_SRC="${PIL_SP:-${SRCROOT}/../_vendor/python-ios-lib/app_packages/site-packages}"
if [ -z "$PIL_SP" ]; then
  echo "warning: offlinai_shell.py taken from the _vendor clone — the pinned python-ios-lib checkout wasn't found, so the terminal may be stale."
fi
if [ -f "$SHELL_SRC/offlinai_shell.py" ]; then
  cp -f "$SHELL_SRC/offlinai_shell.py" "$META_DST/offlinai_shell.py"
  if [ -d "$SHELL_SRC/offlinai_shell-0.1.0.dist-info" ]; then
    rm -rf "$META_DST/offlinai_shell-0.1.0.dist-info"
    cp -R "$SHELL_SRC/offlinai_shell-0.1.0.dist-info" "$META_DST/"
  fi
  # Hard rebrand: rewrite "CodeBench shell" → "ManimStudio shell"
  # directly in the bundled source. The runtime monkey-patch on
  # builtins.print was unreliable (something about __builtins__ in
  # the offlinai_shell module's globals), so we just sed the literal
  # at install time and skip the dance entirely. Two banner sites in
  # the file (line ~504 in `python` builtin help, ~6286 in repl()
  # banner) — sed catches both.
  sed -i '' 's/CodeBench shell/ManimStudio shell/g' "$META_DST/offlinai_shell.py"
  echo "note: bundled offlinai_shell.py into python-metadata/ (rebranded)"
fi
# ManimStudio's own Python modules: manimstudio_shell.py adjusts that
# shell (hidden / replaced / patched commands) right before the REPL
# starts; manimstudio_encoder.py keeps a render going when iOS takes the
# hardware video encoder away; manimstudio_gpu.py draws large frames with
# Metal; manimstudio_text.py draws the letters of Text; manimstudio_output.py
# makes the finished files; manimstudio_charts.py
# shows what plt.show() and fig.show() show. All are imported from
# python-metadata/.
for MS_MOD in manimstudio_shell manimstudio_encoder manimstudio_gpu manimstudio_text manimstudio_output manimstudio_charts; do
  MS_SRC="${SRCROOT}/PythonSupport/${MS_MOD}.py"
  if [ -f "$MS_SRC" ]; then
    cp -f "$MS_SRC" "$META_DST/${MS_MOD}.py"
  else
    echo "warning: $MS_SRC missing"
  fi
done

# ── 7. Copy Monaco editor bundle. Has duplicate filenames in
# subfolders (vs/basic-languages/*/monaco.contribution.js, etc.) so
# synchronized-folder flattening breaks it — rsync preserves structure.
# The editor is only ever Python: the other languages' highlighters
# (vs/<language>-<hash>.js) and the TypeScript, CSS, HTML and JSON
# language workers (8 of the bundle's 14 MB) are left out. Monaco loads
# them only for a model in their language. Kept: the editor itself, its
# own worker and its shared chunks, Python, and the UI translations.
MONACO_SRC="$LIB_ROOT/Monaco"
MONACO_DST="$APP/Monaco"
if [ -d "$MONACO_SRC" ]; then
  rsync -a --delete --delete-excluded --exclude '__pycache__' \
    --include '/vs/editor.api-*.js' --include '/vs/python-*.js' \
    --include '/vs/_commonjsHelpers-*.js' --include '/vs/workers-*.js' --include '/vs/nls.*' \
    --exclude '/vs/*-*.js' \
    --exclude '/vs/assets/ts.worker-*' --exclude '/vs/assets/css.worker-*' \
    --exclude '/vs/assets/html.worker-*' --exclude '/vs/assets/json.worker-*' \
    "$MONACO_SRC/" "$MONACO_DST/"
  echo "note: Monaco editor bundle installed at $MONACO_DST"
fi
echo "note: Python stdlib installed at $DST (slice=$SLICE, arch=$ARCH)"

# ── 8. Copy the import hook companion to wrap-loose-dylibs.sh.
# Read by PythonRuntime right after Py_Initialize so wrapped C
# extensions resolve to <App>.app/Frameworks/<X>.framework/<X>
# instead of the original (now placeholder) .so path.
HOOK_SRC=""
for cand in \
  "${BUILD_ROOT}/../../SourcePackages/checkouts/python-ios-lib/scripts/appstore/python_ios_lib_import_hook.py" \
  "$LIB_ROOT/scripts/appstore/python_ios_lib_import_hook.py"
do
  if [ -f "$cand" ]; then HOOK_SRC="$cand"; break; fi
done
if [ -n "$HOOK_SRC" ]; then
  cp -f "$HOOK_SRC" "$DST/python_ios_lib_import_hook.py"
  echo "note: import hook installed at $DST/python_ios_lib_import_hook.py"
fi

# ── 9. Consolidate SwiftPM `python-ios-lib_*.bundle/<pkg>/` into a
# BeeWare-shaped `app_packages/site-packages/<pkg>/` tree. The
# App Store wrap script (wrap-loose-dylibs.sh) only scans
# `app_packages/`, so without this consolidation our SwiftPM-shipped
# .so files never get wrapped/re-signed and dlopen rejects them on
# device with "code signature invalid". Once consolidated, the wrap
# script sees the same layout it was designed for in CodeBench.
SITE="$APP/app_packages/site-packages"
mkdir -p "$SITE"
CONSOLIDATED=0
shopt -s nullglob
for b in "$APP"/python-ios-lib_*.bundle; do
  [ -d "$b" ] || continue
  for child in "$b"/*; do
    [ -e "$child" ] || continue
    name=$(basename "$child")
    # Skip Info.plist + _CodeSignature — bundle-only artifacts.
    case "$name" in
      Info.plist|_CodeSignature) continue ;;
    esac
    if [ -d "$child" ]; then
      # Sub-package directory — rsync into site-packages/<name>/
      # (so two bundles contributing to same pkg name merge).
      rsync -a "$child/" "$SITE/$name/"
    else
      # Single-file modules (decorator.py, six.py, etc.) — copy direct.
      cp -f "$child" "$SITE/$name"
    fi
    CONSOLIDATED=$((CONSOLIDATED + 1))
  done
  rm -rf "$b"
done
shopt -u nullglob
echo "note: consolidated $CONSOLIDATED entries into $SITE (SwiftPM bundles flattened to BeeWare layout)"

# ── 9a. Packages' own test suites (numpy/…/tests, sklearn/…/tests,
# tornado/test …, ~16 MB): nothing imports them at runtime. Directories
# only — jinja2/tests.py is a real module.
TESTDIRS=0
while IFS= read -r -d '' d; do
  rm -rf "$d"
  TESTDIRS=$((TESTDIRS + 1))
done < <(find "$SITE" -type d \( -name tests -o -name test \) -prune -print0)
echo "note: removed $TESTDIRS package test-suite folder(s) from $SITE"

# ── 9b. Scrub URLs from U.S.-embargoed countries out of the bundled
#       site-packages. Apple's App Review scans the binary for any
#       string starting with "https://" and pointing at a top-level
#       domain on the OFAC list (.ir, .kp, .sy, .cu, …). Even a
#       blog citation in a docstring is enough for a Guideline 5
#       Legal rejection (see networkx/algorithms/operators/product.py
#       which cites a Persian math blog on graph theory).
#
# We sed each .py and METADATA file replacing the URL prefix with a
# neutral "[redacted]" placeholder. The change is idempotent and
# affects only string contents the user never reads — the docstrings
# still document what the function does.
# Match only URLs whose HOSTNAME ends in an embargoed TLD — i.e.
# the .ir/.kp/.sy/.cu must be the last segment of the host
# (before the next "/" or end-of-URL), not a .cu file extension
# inside a github path. The hostname class excludes "/" so
# github.com/.../foo.cu does NOT match.
#
# Walks the *entire* .app this time (not just $SITE / $META_DST)
# so any .py file inside SwiftPM resource bundles, frameworks, or
# python-stdlib catches the scrub too. Apple's reviewer scans the
# whole binary for embargoed strings; we should mirror that.
# Note: sed delimiter is "," not "|" because the regex itself
# contains | as the alternation operator inside (ir|kp|sy|cu).
# BSD sed treats the outer "|" as the s-command separator and
# bails with "parentheses not balanced" if both are pipes.
SCRUB_COUNT=0
EMBARGOED_HOST_RE='https?://[^/ ")]*\.(ir|kp|sy|cu)(/[^ ")]*)?'
while IFS= read -r -d '' f; do
  if grep -qE "$EMBARGOED_HOST_RE" "$f" 2>/dev/null; then
    sed -i '' -E "s,$EMBARGOED_HOST_RE,[redacted-embargoed-url],g" "$f"
    SCRUB_COUNT=$((SCRUB_COUNT + 1))
  fi
done < <(find "$APP" \( -name "*.py" -o -name "METADATA" -o -name "*.rst" -o -name "*.txt" -o -name "*.md" \) -type f -print0 2>/dev/null)
echo "note: scrubbed embargoed-TLD URLs from $SCRUB_COUNT bundled file(s)"

# ── 10. Wrap every .so into <name>.framework + .fwork pointer.
# This mirrors BeeWare's `install_dylib` from Python.xcframework/build/utils.sh.
# App Store rejects raw .so files anywhere in the bundle; they MUST be
# repackaged as <name>.framework/<name> with an Info.plist, and the original
# .so location replaced with a .fwork text file containing the framework
# path. BeeWare's patched _imp module reads .fwork at import time and
# dlopens the framework binary instead.
#
# Without this step, App Store Connect rejects the upload with ~250
# "binary file is not permitted" errors covering python-stdlib/lib-dynload
# and app_packages/site-packages.
PLIST_TPL="$BEEWARE/build/iOS-dylib-Info-template.plist"
BUNDLE_ID="${PRODUCT_BUNDLE_IDENTIFIER:-ai.manimstudio.app}"
WRAPPED=0

wrap_so_to_framework() {
  local FULL_EXT="$1"      # absolute path to .so
  local INSTALL_BASE="$2"  # path inside $APP, e.g. "python-stdlib/lib-dynload/" or "app_packages/"
  local EXT MODULE_PATH MODULE_NAME RELATIVE_EXT PYTHON_EXT FULL_MODULE_NAME
  local FRAMEWORK_BUNDLE_ID FRAMEWORK_FOLDER FW_DIR FW_BIN FWORK_FILE

  EXT=$(basename "$FULL_EXT")
  MODULE_PATH=$(dirname "$FULL_EXT")
  MODULE_NAME=$(echo "$EXT" | cut -d "." -f 1)
  RELATIVE_EXT=${FULL_EXT#$APP/}                      # e.g. python-stdlib/lib-dynload/_struct.cpython-...so
  PYTHON_EXT=${RELATIVE_EXT#$INSTALL_BASE}            # e.g. _struct.cpython-...so OR site-packages/numpy/_core/foo.so
  FULL_MODULE_NAME=$(echo "$PYTHON_EXT" | cut -d "." -f 1 | tr "/" ".")

  # ITMS-90338 private-API blocklist: these C extensions reference
  # private CoreText / IOKit symbols (CTFontCopyDefaultCascadeList,
  # IOPSCopyPowerSourcesInfo, etc). Per python-ios-lib README, the
  # pure-Python shims in manimpango/__init__.py and psutil's iOS subset
  # cover their public API without these binaries. Delete the .so
  # outright instead of wrapping — wrap-loose-dylibs.sh would normally
  # delete the wrapped .framework in Step 0, but only if it actually
  # runs in the right order on the right APP path. Doing it here is
  # idempotent and order-independent.
  case "$FULL_MODULE_NAME" in
    site-packages.manimpango._register_font|\
    site-packages.manimpango.cmanimpango|\
    site-packages.manimpango.enums|\
    site-packages.psutil._psutil_osx)
      rm -f "$FULL_EXT"
      return 0
      ;;
  esac

  FRAMEWORK_BUNDLE_ID=$(echo "$BUNDLE_ID.$FULL_MODULE_NAME" | tr "_" "-")
  FRAMEWORK_FOLDER="Frameworks/$FULL_MODULE_NAME.framework"
  FW_DIR="$APP/$FRAMEWORK_FOLDER"
  FW_BIN="$FW_DIR/$FULL_MODULE_NAME"
  FWORK_FILE="${FULL_EXT%.so}.fwork"

  if [ ! -d "$FW_DIR" ]; then
    mkdir -p "$FW_DIR"
    cp "$PLIST_TPL" "$FW_DIR/Info.plist"
    plutil -replace CFBundleExecutable -string "$FULL_MODULE_NAME" "$FW_DIR/Info.plist"
    plutil -replace CFBundleIdentifier -string "$FRAMEWORK_BUNDLE_ID" "$FW_DIR/Info.plist"
    # ITMS-90208 fix: BeeWare's iOS-dylib-Info-template.plist hardcodes
    # MinimumOSVersion=13.0, but the binaries are built with LC_BUILD_VERSION
    # minos matching the app's IPHONEOS_DEPLOYMENT_TARGET (17.0+). App Store
    # rejects mismatch with "does not support the minimum OS Version".
    plutil -replace MinimumOSVersion -string "${IPHONEOS_DEPLOYMENT_TARGET:-17.0}" "$FW_DIR/Info.plist"
  fi
  mv -f "$FULL_EXT" "$FW_BIN"
  echo "$FRAMEWORK_FOLDER/$FULL_MODULE_NAME" > "$FWORK_FILE"
  echo "${RELATIVE_EXT%.so}.fwork" > "$FW_DIR/$FULL_MODULE_NAME.origin"
  # Leave Mach-O as MH_BUNDLE for now — wrap-loose-dylibs.sh's
  # fix-macho-type.py handles the MH_BUNDLE→MH_DYLIB flip + LC_ID_DYLIB
  # insertion properly for archive builds. Don't run install_name_tool here:
  # it can't add a new LC_ID_DYLIB to a precompiled binary that lacks header
  # padding, leading to "MH_DYLIB is missing LC_ID_DYLIB" runtime errors.
  #
  # DO re-sign with the correct identifier matching CFBundleIdentifier.
  # iOS install rejects the bundle when the binary's code-sign identifier
  # (e.g. "codeccontext.cpython-314-iphoneos" inherited from the original
  # .so) doesn't match the framework's CFBundleIdentifier (e.g.
  # "euleryu.ManimStudio.site-packages.av.video.codeccontext").
  # codesign --remove-signature first because --preserve-metadata=identifier
  # would keep the original mismatched identifier; explicit --identifier
  # forces the new value.
  codesign --remove-signature "$FW_BIN" 2>/dev/null || true
  codesign --force --sign "$IDENT" --timestamp=none \
    --identifier "$FRAMEWORK_BUNDLE_ID" "$FW_BIN" 2>/dev/null || true
  WRAPPED=$((WRAPPED + 1))
}

if [ -f "$PLIST_TPL" ]; then
  echo "note: wrapping .so files into Frameworks/ (BeeWare install_dylib pattern)"
  # 10a. python-stdlib/lib-dynload/*.so → Frameworks/<modname>.framework/
  if [ -d "$DST/lib-dynload" ]; then
    while IFS= read -r -d '' so; do
      wrap_so_to_framework "$so" "python-stdlib/lib-dynload/"
    done < <(find "$DST/lib-dynload" -name "*.so" -type f -print0)
  fi
  # 10b. app_packages/site-packages/**/*.so → Frameworks/site-packages.<dotted>.framework/
  if [ -d "$APP/app_packages" ]; then
    while IFS= read -r -d '' so; do
      wrap_so_to_framework "$so" "app_packages/"
    done < <(find "$APP/app_packages" -name "*.so" -type f -print0)
  fi
  echo "note: wrapped $WRAPPED .so files into Frameworks/<name>.framework/"
else
  echo "warning: $PLIST_TPL missing — skipping .so→framework wrap (App Store will reject)"
fi

# ── 11. Relocate vendored .dylib files OUT of app_packages/ (App Store
# rejects raw dylibs anywhere; wrap-loose-dylibs.sh only wraps things in
# Frameworks/ top-level + scans app_packages/ but our ffmpeg/scipy dylibs
# need to be visible there for it to find them). Move into Frameworks/.
echo "note: relocating vendored .dylib from app_packages/ → Frameworks/"
RELOC=0
# 11a. ffmpeg dylibs (libavcodec, libavformat, libavutil, libswscale, libswresample, libavfilter, libavdevice)
if [ -d "$APP/app_packages/site-packages/ffmpeg" ]; then
  while IFS= read -r -d '' d; do
    mv -f "$d" "$FRAMEWORKS/$(basename "$d")"
    RELOC=$((RELOC + 1))
  done < <(find "$APP/app_packages/site-packages/ffmpeg" -name "*.dylib" -type f -print0)
  rm -rf "$APP/app_packages/site-packages/ffmpeg"
fi
# 11b. scipy_runtime dylibs
if [ -d "$APP/app_packages/site-packages/scipy_runtime" ]; then
  while IFS= read -r -d '' d; do
    mv -f "$d" "$FRAMEWORKS/$(basename "$d")"
    RELOC=$((RELOC + 1))
  done < <(find "$APP/app_packages/site-packages/scipy_runtime" -name "*.dylib" -type f -print0)
  rm -rf "$APP/app_packages/site-packages/scipy_runtime"
fi
# 11c. scipy/.dylibs/ (macOS-arm64 fortran runtimes — wrap-loose-dylibs deletes these in Step 0)
if [ -d "$APP/app_packages/site-packages/scipy/.dylibs" ]; then
  rm -rf "$APP/app_packages/site-packages/scipy/.dylibs"
fi
# 11d. scipy/special/libsf_error_state.dylib — duplicate of one in scipy_runtime
[ -f "$APP/app_packages/site-packages/scipy/special/libsf_error_state.dylib" ] && \
  rm -f "$APP/app_packages/site-packages/scipy/special/libsf_error_state.dylib"
echo "note: relocated $RELOC dylib(s) from app_packages → Frameworks/"

# ── 12. Delete nested xcframeworks under app_packages/site-packages/latex/.
# App Store validator rejects any Mach-O binary anywhere in the bundle
# except inside top-level Frameworks/<X>.framework/. The latex/ directory
# ships pdftex.xcframework + kpathsea.xcframework + ios_system.xcframework
# from the busytex bundle — but per python-ios-lib's README, the native
# pdflatex builtin is "gated off pending replacement of the 2019-era
# pdftex.xcframework" (math rendering goes through SwiftMath instead).
# So these binaries aren't called at runtime and can be safely deleted —
# the .py loader code in latex/__init__.py just skips initialization
# when the binaries are absent.
#
# What's left after that is latex/texmf (42 MB), which nothing reads
# either: busytex has the same files packed into offlinai-texmf.data (built
# from this tree), and offlinai_latex / WebLaTeXEngine look under
# Frameworks/latex, which the app doesn't have. Remove the whole folder.
LATEX_DIR="$APP/app_packages/site-packages/latex"
if [ -d "$LATEX_DIR" ]; then
  rm -rf "$LATEX_DIR"
  echo "note: removed unused app_packages/site-packages/latex/ (texmf duplicate of offlinai-texmf.data)"
fi

# ── 13. NO Swift dylib bundling. CodeBench (which uploads successfully)
# has zero libswift*.dylib in its app/Frameworks AND zero @rpath/libswift
# references anywhere. Apple's validator only demands SwiftSupport when
# it detects a @rpath/libswift reference. The moment we bundle libswift
# dylibs, those dylibs reference each other via @rpath/libswift* — which
# triggers the validator into demanding SwiftSupport, which triggers
# ITMS-90429 "files aren't at app/Frameworks". Don't bundle. Match
# CodeBench's known-working layout: use system Swift (/usr/lib/swift),
# bundle nothing, no SwiftSupport, no @rpath/libswift refs.
echo "note: skipping Swift dylib bundling — system Swift (deployment target ≥ 17) is sufficient"

# ── 13b. Normalize .fwork file contents based on build type.
# For dev/Run builds: .fwork must contain RELATIVE paths like
#   "Frameworks/X.framework/X"
# BeeWare's _imp module resolves these against bundle root, then dlopen()
# loads them. dlopen on iOS treats @executable_path in user-passed path
# strings as a literal directory (not magic), so an @executable_path-
# prefixed .fwork content fails to load with
#   "no such file" at <App>.app/@executable_path/Frameworks/X.framework/X.
#
# For archive builds: wrap-loose-dylibs.sh's Step 0b3 rewrites .fwork to
#   "@executable_path/Frameworks/X.framework/X"
# which IS resolved by dyld in iOS hardened mode (which rejects relative
# paths). That step runs only during archive (we guarded the build phase).
#
# Problem: a previous archive run leaves @executable_path/-prefixed
# .fwork files in DerivedData. install-python-stdlib.sh's wrap function
# only rewrites .fwork if the .so is at its original location — after a
# previous run moved the .so, the wrap function skips. So old .fwork
# content lingers across builds.
#
# Fix: walk every .fwork in the build output. For dev/Run builds, strip
# any @executable_path/ prefix to restore the relative form.
IS_ARCHIVE_NOW=0
[ "$ACTION" = "install" ] && IS_ARCHIVE_NOW=1
[ -n "$ARCHIVE_PATH" ] && IS_ARCHIVE_NOW=1
if [ "$IS_ARCHIVE_NOW" != "1" ]; then
  echo "note: dev/Run build — normalizing .fwork files to relative paths"
  STRIPPED=0
  while IFS= read -r -d '' f; do
    content=$(cat "$f" 2>/dev/null)
    case "$content" in
      "@executable_path/"*)
        printf '%s' "${content#@executable_path/}" > "$f"
        STRIPPED=$((STRIPPED + 1))
        ;;
    esac
  done < <(find "$APP" -name "*.fwork" -type f -print0 2>/dev/null)
  echo "note: stripped @executable_path/ from $STRIPPED stale .fwork files"
fi

# ── 14. Flip MH_BUNDLE → MH_DYLIB + insert LC_ID_DYLIB on every wrapped
# framework binary. App Store rejects MH_BUNDLE inside .framework dirs
# ("type 'BUNDLE' that is not valid"). The proper tool is
# python-ios-lib's fix-macho-type.py which patches the byte-12 filetype
# AND inserts LC_ID_DYLIB into existing header padding (install_name_tool
# fails on padding-less precompiled binaries).
#
# Why do this here in install-python-stdlib.sh instead of relying on
# wrap-loose-dylibs.sh: that script's path resolution
# (BUILD_ROOT/../../SourcePackages/...) breaks across build configs,
# leading to silent skips. Calling fix-macho-type.py directly from
# our local scripts/ dir is reliable.
# GUARD: only run fix-macho-type.py for archive builds. For dev/Run builds
# (Xcode "build" action), we want to keep MH_BUNDLE so dlopen works
# normally — flipping to MH_DYLIB without proper LC_ID_DYLIB padding
# breaks _ctypes/_asyncio/etc loading at runtime. Apple's App Store
# validator only sees archive builds, where wrap-loose-dylibs.sh already
# runs fix-macho-type.py via its Step 3d.
IS_ARCHIVE=0
[ "$ACTION" = "install" ] && IS_ARCHIVE=1
[ -n "$ARCHIVE_PATH" ] && IS_ARCHIVE=1
case "$CONFIGURATION" in *[Rr]elease*) [ -n "$INSTALL_PATH" ] && IS_ARCHIVE=1 ;; esac

FIX_PY="${SRCROOT}/../scripts/fix-macho-type.py"
if [ "$IS_ARCHIVE" = "1" ] && [ -f "$FIX_PY" ]; then
  echo "note: archive build — running fix-macho-type.py on $APP"
  python3 "$FIX_PY" "$APP" 2>&1 | sed 's/^/  /'

  # fix-macho-type.py modifies the Mach-O bytes; re-sign each framework
  # binary with the correct CFBundleIdentifier-matching identifier so
  # the App Store validator's "code signature identifier" check passes.
  echo "note: re-signing wrapped frameworks after fix-macho-type"
  RESIGN_COUNT=0
  for fw in "$FRAMEWORKS"/site-packages.*.framework "$FRAMEWORKS"/[a-z_]*.framework; do
    [ -d "$fw" ] || continue
    plist="$fw/Info.plist"
    [ -f "$plist" ] || continue
    exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist" 2>/dev/null)
    bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist" 2>/dev/null)
    bin="$fw/$exe"
    [ -f "$bin" ] || continue
    [ -z "$bid" ] && continue
    codesign --remove-signature "$bin" 2>/dev/null || true
    codesign --force --sign "$IDENT" --timestamp=none --identifier "$bid" "$bin" 2>/dev/null || true
    RESIGN_COUNT=$((RESIGN_COUNT + 1))
  done
  echo "note: re-signed $RESIGN_COUNT wrapped framework binaries"
elif [ "$IS_ARCHIVE" = "1" ]; then
  echo "warning: fix-macho-type.py not found at $FIX_PY — App Store will reject MH_BUNDLE"
else
  echo "note: dev/Run build (ACTION=$ACTION) — skipping fix-macho-type.py to keep dlopen working"
fi

# ── 15. Compile + bundle a BLAS stub framework for scipy.
#
# scipy.linalg.cython_blas.so links Accelerate.framework (which ships
# the bulk of BLAS / LAPACK) but references two Fortran-mangled symbols
# Apple's iOS Accelerate doesn't export:
#   _dcabs1_   — |Re(z)| + |Im(z)| for complex double
#   _lsame_    — case-insensitive single-char compare
# Both are tiny BLAS reference helpers. Without them dyld fails the
# load with "symbol not found in flat namespace '_dcabs1_'" the moment
# Python runs `from scipy.linalg import get_lapack_funcs` (or any
# scipy import that pulls cython_blas through scipy.sparse.linalg).
#
# Fix: compile a 10-line stub dylib that exports both symbols, wrap it
# as a .framework so iOS embeds it normally, and let dyld find them in
# the flat namespace. The framework is loaded eagerly by PythonRuntime
# at startup (see preloadBlasStubs) so symbols are visible before any
# `import scipy` runs.
BLAS_STUB_FW="$FRAMEWORKS/libscipy_blas_stubs.framework"
BLAS_STUB_BIN="$BLAS_STUB_FW/libscipy_blas_stubs"
if [ ! -f "$BLAS_STUB_BIN" ] || [ ! -f "$BLAS_STUB_FW/Info.plist" ]; then
  echo "note: building BLAS stub framework (libscipy_blas_stubs)"
  mkdir -p "$BLAS_STUB_FW"
  BLAS_STUB_C="${TEMP_DIR:-/tmp}/scipy_blas_stub.c"
  cat > "$BLAS_STUB_C" <<'STUB_EOF'
// libscipy_blas_stubs — provides the two Fortran-named BLAS reference
// helpers iOS Accelerate doesn't export. scipy.linalg.cython_blas.so
// references both via flat-namespace lookup; without these stubs the
// .so fails to load with "symbol not found in flat namespace".
#include <math.h>
#include <ctype.h>

// dcabs1(z) = |Re(z)| + |Im(z)|. Complex passed by reference as a
// 2-double struct (Fortran calling convention). Used by zaxpy / zrotg
// argument validation paths on tiny inputs.
double dcabs1_(const double *z) {
    return fabs(z[0]) + fabs(z[1]);
}

// lsame(ca, cb) — case-insensitive char compare returning Fortran
// LOGICAL (int 0/1). Called constantly by every BLAS routine to
// branch on UPLO / TRANS / DIAG flags ('U'/'L', 'N'/'T'/'C', etc.).
int lsame_(const char *ca, const char *cb) {
    if (!ca || !cb) return 0;
    return (toupper((unsigned char)*ca) == toupper((unsigned char)*cb)) ? 1 : 0;
}
STUB_EOF
  XCRUN_SDK="$(xcrun --sdk "$PLATFORM_NAME" --show-sdk-path)"
  if xcrun --sdk "$PLATFORM_NAME" clang \
      -arch "$ARCH" \
      -isysroot "$XCRUN_SDK" \
      -mios-version-min="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}" \
      -dynamiclib \
      -install_name "@rpath/libscipy_blas_stubs.framework/libscipy_blas_stubs" \
      -o "$BLAS_STUB_BIN" \
      "$BLAS_STUB_C"; then
    cat > "$BLAS_STUB_FW/Info.plist" <<STUB_PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key>      <string>en</string>
  <key>CFBundleExecutable</key>             <string>libscipy_blas_stubs</string>
  <key>CFBundleIdentifier</key>             <string>com.manimstudio.dylib.libscipy-blas-stubs</string>
  <key>CFBundleInfoDictionaryVersion</key>  <string>6.0</string>
  <key>CFBundleName</key>                   <string>libscipy_blas_stubs</string>
  <key>CFBundlePackageType</key>            <string>FMWK</string>
  <key>CFBundleShortVersionString</key>     <string>1.0</string>
  <key>CFBundleVersion</key>                <string>1</string>
  <key>MinimumOSVersion</key>               <string>${IPHONEOS_DEPLOYMENT_TARGET:-17.0}</string>
  <key>CFBundleSupportedPlatforms</key>     <array><string>iPhoneOS</string></array>
</dict></plist>
STUB_PLIST_EOF
    codesign --remove-signature "$BLAS_STUB_BIN" 2>/dev/null || true
    codesign --force --sign "$IDENT" --timestamp=none \
      --identifier "com.manimstudio.dylib.libscipy-blas-stubs" "$BLAS_STUB_BIN" || true
    echo "note: built libscipy_blas_stubs.framework"
  else
    echo "warning: failed to build libscipy_blas_stubs — scipy.linalg will trip flat-namespace lookup"
    rm -rf "$BLAS_STUB_FW"
  fi
fi

# ── 16. Bundle libfortran_io_stubs as a framework for scipy arpack/propack.
#
# scipy.sparse.linalg._eigen.arpack._arpack.so was compiled against
# the LLVM Flang Fortran runtime. It references symbols like
#   __FortranAioBeginExternalFormattedOutput
#   __FortranAStopStatement
# that are NOT in iOS Accelerate or libSystem. python-ios-lib ships a
# pre-built `libfortran_io_stubs.dylib` (66 KB) that provides every
# `__FortranA*` symbol arpack/propack pull in. Wrap it as a framework
# so iOS embeds it, then dlopen-preload at app launch (see
# preloadFortranStubs in PythonRuntime).
FORTRAN_STUB_LOOSE="$FRAMEWORKS/libfortran_io_stubs.dylib"
FORTRAN_STUB_SRC="$LIB_ROOT/fortran/libfortran_io_stubs.dylib"
FORTRAN_STUB_FW="$FRAMEWORKS/libfortran_io_stubs.framework"
FORTRAN_STUB_BIN="$FORTRAN_STUB_FW/libfortran_io_stubs"
# Step 3 placed the loose dylib into Frameworks/. Promote it to a
# .framework here (App Store rejects raw dylibs at top level), then
# delete the loose form so wrap-loose-dylibs.sh doesn't double-wrap.
if [ ! -f "$FORTRAN_STUB_BIN" ] || [ ! -f "$FORTRAN_STUB_FW/Info.plist" ]; then
  echo "note: bundling libfortran_io_stubs.framework"
  mkdir -p "$FORTRAN_STUB_FW"
  if [ -f "$FORTRAN_STUB_LOOSE" ]; then
    mv -f "$FORTRAN_STUB_LOOSE" "$FORTRAN_STUB_BIN"
  elif [ -f "$FORTRAN_STUB_SRC" ]; then
    cp "$FORTRAN_STUB_SRC" "$FORTRAN_STUB_BIN"
  else
    echo "warning: libfortran_io_stubs.dylib not found at $FORTRAN_STUB_SRC; arpack/propack will fail to load"
    rm -rf "$FORTRAN_STUB_FW"
  fi
fi
# Always remove any leftover loose copy (idempotent across rebuilds).
rm -f "$FORTRAN_STUB_LOOSE"
# Only finalize the framework if we actually populated the binary.
if [ -f "$FORTRAN_STUB_BIN" ] && [ ! -f "$FORTRAN_STUB_FW/Info.plist" ]; then
  install_name_tool -id \
    "@rpath/libfortran_io_stubs.framework/libfortran_io_stubs" \
    "$FORTRAN_STUB_BIN" 2>/dev/null || true
  cat > "$FORTRAN_STUB_FW/Info.plist" <<FORTRAN_PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key>      <string>en</string>
  <key>CFBundleExecutable</key>             <string>libfortran_io_stubs</string>
  <key>CFBundleIdentifier</key>             <string>com.manimstudio.dylib.libfortran-io-stubs</string>
  <key>CFBundleInfoDictionaryVersion</key>  <string>6.0</string>
  <key>CFBundleName</key>                   <string>libfortran_io_stubs</string>
  <key>CFBundlePackageType</key>            <string>FMWK</string>
  <key>CFBundleShortVersionString</key>     <string>1.0</string>
  <key>CFBundleVersion</key>                <string>1</string>
  <key>MinimumOSVersion</key>               <string>${IPHONEOS_DEPLOYMENT_TARGET:-17.0}</string>
  <key>CFBundleSupportedPlatforms</key>     <array><string>iPhoneOS</string></array>
</dict></plist>
FORTRAN_PLIST_EOF
  codesign --remove-signature "$FORTRAN_STUB_BIN" 2>/dev/null || true
  codesign --force --sign "$IDENT" --timestamp=none \
    --identifier "com.manimstudio.dylib.libfortran-io-stubs" "$FORTRAN_STUB_BIN" || true
  echo "note: bundled libfortran_io_stubs.framework"
fi

