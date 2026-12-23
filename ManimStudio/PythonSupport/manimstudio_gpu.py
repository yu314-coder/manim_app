"""Draws large frames on the GPU while the app's GPU switch is on.

python-ios-lib's CairoMetal has pycairo's API and draws with Metal. manim's
camera draws everything through the `cairo` module it imported, so that is
what is exchanged here, frame by frame, around CairoRenderer.update_frame.
Everything else (fonts, a script's own `import cairo`) keeps pycairo.

Large frames only. Measured in the app on an M4: at 4K a frame full of shapes
takes 8.7 ms instead of 15 (with 20,000 of them 0.25 s instead of 4.4), at 8K
31 instead of 58, while at 1080p and below the two are about the same. And Metal smooths edges with 4 samples a pixel to
pycairo's 255: nothing to see at 4K, but at 480p a thin line looks different.

Frame by frame, because iOS takes the GPU away from an app that isn't in
front, and a render goes on in the background. A frame the GPU refused comes
back without what was drawn on it, and CairoMetal only logs that. So a frame
the app wasn't in front for from start to end is drawn again with pycairo, and
so is one that failed in any other way.

ManimStudio's code, installed by manimstudio_shell when manim is imported.
"""

import ctypes
import os

__all__ = ["in_front", "install", "new_render"]


class _AppState(ctypes.Structure):
    """What the app says about itself, in memory it shares (AppState.swift)."""

    _fields_ = [
        # Goes up by one when the app leaves the screen and when it comes
        # back, so it is even while the app is in front.
        ("moves", ctypes.c_int32),
        ("gpu_wanted", ctypes.c_int32),
    ]


#: Frames with at least this many pixels are drawn on the GPU (4K).
LARGE = 3840 * 2160
#: The most pixels a Metal texture has on a side. CairoMetal doesn't check, and
#: Metal ends the app over one that is larger.
MAX_SIDE = 16384
#: A frame that takes the GPU this long, in ms, is too near the point where the
#: system stops it. What was drawn until then is in the picture, the rest isn't.
TOO_LONG = 1500

#: cairo_metal once it has drawn a test picture, False if it can't.
_metal = None
#: Frames of this render it failed to draw with the app in front. After three
#: the CPU draws the rest.
_failures = 0
#: Whether the last frame was drawn on the GPU, for the log.
_last = False


def _state():
    address = os.environ.get("MS_APP_STATE")
    return _AppState.from_address(int(address)) if address else None


def in_front():
    """Whether the app is on screen, and so may use the GPU and the encoders."""
    state = _state()
    return state is None or state.moves % 2 == 0


def _log(message):
    print(f"[manim] {message}", flush=True)


def new_render():
    """The GPU gets another chance, and the log says again if it draws."""
    global _last, _failures
    _last, _failures = False, 0


def _load():
    """cairo_metal, or False if this device can't draw with it."""
    try:
        import cairo_metal
        import numpy as np

        # Its shaders are beside it, and it looks for them only in the app
        # and in this variable.
        os.environ.setdefault("CM_METALLIB", os.path.join(
            os.path.dirname(cairo_metal.__file__), "cairo_metal_runtime", "default.metallib"))
        pixels = np.zeros((32, 32, 4), np.uint8)
        context = cairo_metal.Context(cairo_metal.ImageSurface.create_for_data(
            pixels.data, cairo_metal.FORMAT_ARGB32, 32, 32))
        context.set_source_rgba(1, 1, 1, 1)
        context.rectangle(8, 8, 16, 16)
        context.fill()
        cairo_metal._flush_all()
        if not pixels[16, 16].all() or pixels[2, 2].any():
            raise RuntimeError("the test picture came out wrong")
        return cairo_metal
    except Exception as error:
        _log(f"the GPU can't be used for drawing here ({type(error).__name__}: {error})")
        return False


def install(manim):
    """Exchanges the engine in manim's camera for each frame, from now on."""
    state = _state()
    from manim.renderer.cairo_renderer import CairoRenderer
    if state is None or hasattr(CairoRenderer, "_ms_gpu"):
        return
    CairoRenderer._ms_gpu = True

    import cairo
    from manim.camera import camera as module
    from manim.constants import CapStyleType, LineJointType

    Camera = module.Camera

    def maps(engine):
        """The camera's own tables, with this engine's constants."""
        join, cap = engine.LineJoin, engine.LineCap
        return {
            LineJointType.AUTO: join.MITER, LineJointType.ROUND: join.ROUND,
            LineJointType.BEVEL: join.BEVEL, LineJointType.MITER: join.MITER,
        }, {
            CapStyleType.AUTO: cap.BUTT, CapStyleType.ROUND: cap.ROUND,
            CapStyleType.BUTT: cap.BUTT, CapStyleType.SQUARE: cap.SQUARE,
        }

    tables = {"cairo": (module.LINE_JOIN_MAP, module.CAP_STYLE_MAP)}

    def use(engine):
        module.cairo = engine
        module.LINE_JOIN_MAP, module.CAP_STYLE_MAP = tables[engine.__name__]

    def on_gpu(camera):
        """cairo_metal if the next frame is to be drawn with it."""
        global _metal
        if not state.gpu_wanted or state.moves % 2 or _failures >= 3:
            return None
        if camera.pixel_width * camera.pixel_height < LARGE:
            return None
        if max(camera.pixel_width, camera.pixel_height) > MAX_SIDE:
            return None
        if _metal is None:
            moves = state.moves
            loaded = _load()
            if not loaded and state.moves != moves:
                return None     # the app was leaving: nothing is proven
            _metal = loaded
            if _metal:
                tables[_metal.__name__] = maps(_metal)
        return _metal or None

    def note(gpu):
        global _last
        if gpu != _last:
            _last = gpu
            _log(f"drawing on the GPU ({_metal.metal_device_name()})" if gpu
                 else "drawing on the CPU from here on")

    draw = CairoRenderer.update_frame

    def update_frame(self, scene, mobjects=None, *args, **kwargs):
        global _metal, _failures
        metal = on_gpu(self.camera)
        if metal is not None:
            if mobjects is not None:
                mobjects = list(mobjects)   # they may be needed twice
            moves = state.moves
            use(metal)
            try:
                draw(self, scene, mobjects, *args, **kwargs)
                # The time of the last piece of work it was given. (It was
                # above 0 before this frame: _load has drawn a picture.)
                took = metal.last_gpu_ms()
                if took <= 0:
                    raise RuntimeError("it returned an empty picture")
                if took > TOO_LONG:
                    _failures = 2
                    raise RuntimeError(f"it needed {took / 1000:.1f} s for it")
                if state.moves == moves:
                    note(True)
                    return
            except Exception as error:
                # Whatever is still waiting to be drawn goes into the picture
                # now, before that is begun again, and not into a later one.
                try:
                    metal._flush_all()
                except Exception:
                    pass
                if state.moves == moves:
                    # If it is the script's own, drawing the frame again,
                    # below, raises it again.
                    _failures += 1
                    _log(f"the GPU couldn't draw a frame ({type(error).__name__}: {error})")
            finally:
                use(cairo)
            _metal = None       # it draws the test picture before the next frame
        draw(self, scene, mobjects, *args, **kwargs)
        note(False)

    CairoRenderer.update_frame = update_frame

    # A camera keeps a context for the array it draws in. Where the engine has
    # changed since, that context is made again with everything manim sets on
    # one and doesn't set again for each shape.
    cached = Camera.get_cached_cairo_context

    def get_cached_cairo_context(self, pixel_array):
        old = cached(self, pixel_array)
        engine = module.cairo
        if old is None or type(old) is engine.Context:
            return old
        new = engine.Context(engine.ImageSurface.create_for_data(
            pixel_array.data, engine.FORMAT_ARGB32, self.pixel_width, self.pixel_height))
        m = old.get_matrix()
        new.set_matrix(engine.Matrix(m.xx, m.yx, m.xy, m.yy, m.x0, m.y0))
        new.set_line_width(old.get_line_width())
        new.set_line_join(int(old.get_line_join()))
        new.set_line_cap(int(old.get_line_cap()))
        self.cache_cairo_context(pixel_array, new)
        return new

    Camera.get_cached_cairo_context = get_cached_cairo_context

    move = Camera._move_cairo_context

    def _move_cairo_context(self, old, new):
        self.get_cached_cairo_context(old)      # in the engine now in use
        move(self, old, new)

    Camera._move_cairo_context = _move_cairo_context
