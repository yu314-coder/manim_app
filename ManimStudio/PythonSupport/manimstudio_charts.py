"""Shows the charts and pictures a script shows.

plt.show(), fig.show() and Pillow's Image.show() open a window on a desktop.
python-ios-lib saves a picture instead and leaves a note about it for
CodeBench's app, which nothing in this app reads. So whatever a window would
show is saved with the renders, as ToolOutputs/chart_<id>.png (.html from
plotly, which stays interactive) or picture_<id>.png. For a script run from the
editor the preview pane shows it, for one run in the terminal Quick Look, and
the History tab lists them all.

ManimStudio's code, installed by manimstudio_shell when the terminal starts and
by the render wrapper (PythonRuntime.swift), whichever is first. Nothing is
imported for it: the hooks go in when a script imports matplotlib or plotly.
"""

import os
import shutil
import sys
import tempfile
import time
import uuid

__all__ = ["install", "quick_look", "run_ended", "show_open_figures"]

#: Takes the path of a finished file and has the preview pane show it. Set by
#: the render wrapper while a script from the editor runs.
preview = None

#: Dots per inch, for a sharp picture on a Retina screen, as long as neither
#: side gets longer than this.
_SHARP = 200
_LONGEST = 4096

#: Makes a plotly chart fill the page it is on, also when that changes size.
_FILL_THE_PAGE = """<style>
html, body { margin: 0 !important; padding: 0 !important; width: 100% !important;
             height: 100% !important; overflow: hidden !important; }
body > div:first-child, .plotly-graph-div, .js-plotly-plot, .svg-container, .main-svg {
             width: 100% !important; height: 100% !important; }
</style>
<script>
window.addEventListener('load', function () {
  if (!window.Plotly) return;
  function fill() {
    document.querySelectorAll('.js-plotly-plot').forEach(function (plot) {
      try { Plotly.Plots.resize(plot); } catch (e) {}
    });
  }
  fill(); setTimeout(fill, 80); setTimeout(fill, 300);
  window.addEventListener('resize', fill);
  if (window.ResizeObserver) new ResizeObserver(fill).observe(document.body);
});
</script>"""


def _new_file(kind, extension):
    from manimstudio_shell import _documents
    folder = os.path.join(_documents(), "ToolOutputs")
    os.makedirs(folder, exist_ok=True)
    return os.path.join(folder, f"{kind}_{uuid.uuid4().hex[:8]}.{extension}")


def quick_look(path):
    """Has the app open the file in Quick Look."""
    signals = os.path.join(tempfile.gettempdir(), "latex_signals")
    os.makedirs(signals, exist_ok=True)
    with open(os.path.join(signals, "preview_request.txt"), "w", encoding="utf-8") as f:
        f.write(path)


def _present(path, needs_javascript=False):
    print(f"[plot saved] {path}", flush=True)
    if preview is not None:
        preview(path)
    elif needs_javascript:
        # Quick Look runs none.
        print("Open it from the History tab.", flush=True)
    else:
        quick_look(path)


# ── matplotlib ────────────────────────────────────────────────────────

def _save_figure(figure):
    path = _new_file("chart", "png")
    dpi = max(figure.dpi, min(_SHARP, _LONGEST / max(figure.get_size_inches())))
    figure.savefig(path, dpi=dpi, bbox_inches="tight")
    return path


def _on_matplotlib(matplotlib):
    # Draws without a screen. Left to itself, matplotlib tries every desktop
    # toolkit first.
    matplotlib.use("Agg", force=True)


def _on_figure(module):
    def show(self, warn=True):
        """Show the figure."""
        _present(_save_figure(self))

    module.Figure.show = show


def _on_pyplot(pyplot):
    def show(*args, block=None, **kwargs):
        """Show all open figures."""
        paths = [_save_figure(pyplot.figure(n)) for n in pyplot.get_fignums()]
        if block is not False:
            pyplot.close("all")     # as when their windows are closed
        for path in paths:
            _present(path)

    def pause(interval):
        """Wait for `interval` seconds."""
        # pyplot's own shows the figures each time. A chart that is redrawn in
        # a loop would leave a picture for every round of it; as it is, the
        # last one is shown when the script ends.
        time.sleep(interval)

    pyplot.show, pyplot.pause = show, pause


def show_open_figures():
    """What a script has drawn but not shown, at its end."""
    pyplot = sys.modules.get("matplotlib.pyplot")
    if pyplot is not None and pyplot.get_fignums():
        pyplot.show()


# ── plotly ────────────────────────────────────────────────────────────

def _on_plotly(plotly_io):
    def show(fig, *args, **kwargs):
        """Show a figure."""
        import plotly.graph_objects as go
        # A copy: the script may go on with its own.
        fig = go.Figure(fig)
        fig.update_layout(autosize=True, width=None, height=None)
        # Plotly's own margins take half of a small pane.
        margin = fig.layout.margin
        for side, pixels in (("l", 40), ("r", 20), ("t", 40), ("b", 40)):
            if margin[side] is None:
                margin[side] = pixels
        page = fig.to_html(include_plotlyjs=True, full_html=True, default_width="100%",
                           default_height="100%",
                           config={"responsive": True, "displayModeBar": False})
        path = _new_file("chart", "html")
        with open(path, "w", encoding="utf-8") as f:
            f.write(page.replace("<head>", "<head>" + _FILL_THE_PAGE, 1))
        _present(path, needs_javascript=True)

    plotly_io.show = show


# ── Pillow, and whatever else python-ios-lib would leave a note about ─

def _show_png(path, caption=""):
    import codebench_inline
    if os.path.dirname(path) == codebench_inline._inline_image_dir():
        kept = _new_file("picture", "png")
        shutil.move(path, kept)
        path = kept
    _present(path)


def _show_html(html, caption=""):
    path = _new_file("page", "html")
    with open(path, "w", encoding="utf-8") as f:
        f.write(html if "<html" in html[:500].lower() else
                '<!DOCTYPE html><html><head><meta charset="utf-8">'
                '<meta name="viewport" content="width=device-width, initial-scale=1">'
                f'</head><body style="background: white">{html}</body></html>')
    _present(path)


def install():
    from manimstudio_shell import after_import
    for name, hook in (("matplotlib", _on_matplotlib), ("matplotlib.figure", _on_figure),
                       ("matplotlib.pyplot", _on_pyplot), ("plotly.io", _on_plotly)):
        after_import(name, hook, key="charts")
    try:
        import codebench_inline
    except ImportError:
        return
    codebench_inline.show_png = _show_png
    codebench_inline.show_html = _show_html


def run_ended():
    """Nothing one script from the editor drew or set up is there for the next."""
    global preview
    preview = None
    matplotlib = sys.modules.get("matplotlib")
    pyplot = sys.modules.get("matplotlib.pyplot")
    if pyplot is not None:
        pyplot.close("all")
        matplotlib.rcdefaults()     # styles and settings
