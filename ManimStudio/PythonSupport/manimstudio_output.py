"""Turns finished renders into what the Output format menu promises.

manim writes one video per scene. A render that asked for a GIF, for a web
page, or for several scenes in one video gets those files made here, from the
finished videos:

* make_gif() reads the video twice, once to choose 256 colours and once to
  draw with them, a frame at a time, so a long 4K render needs no more memory
  than a short one. Every frame keeps its own time: a wait() is one picture
  with a long delay.
* make_html() writes one .html file with the video inside it.
* make_playable() encodes a transparent video again as HEVC with alpha, which
  iPads and iPhones play; they have no decoder for what manim writes.
* combine() puts several scenes in one video, with their sound. Clips that
  share one encoding are copied as they are; others are encoded again.

Session keeps one script's settings out of the next. The interpreter lives as
long as the app does, and without this a script's config.background_color or
Text.set_default(...) would still apply to every script run after it.

run() runs a script, and explain() says what went wrong in it.

ManimStudio's code, imported by the render wrapper in PythonRuntime.swift and
installed next to manimstudio_encoder.py. python-ios-lib's manim is left as
it is.
"""

import functools
import html
import os
from fractions import Fraction

__all__ = ["Session", "combine", "explain", "make_gif", "make_html",
           "make_playable", "place", "run"]

#: What the script in the editor is called in a traceback.
SCRIPT = "scene.py"

#: The longest side of a GIF, in pixels. GIFs are for chats and slides, and
#: their size grows with every pixel; the video keeps the full resolution.
GIF_MAX_SIDE = 800

#: GIFs play at the video's own rate up to this, else at a whole fraction of
#: it (60 -> 20, 30 -> 15), so the motion stays even.
GIF_MAX_FPS = 25

#: GIF delays are in hundredths of a second.
_CENTI = Fraction(1, 100)


def _nothing(*_args):
    return None


def _remove(path):
    try:
        os.remove(path)
    except OSError:
        pass


# ── Scripts and their errors ─────────────────────────────────────────


def run(code, names):
    """Runs the script. A traceback can show its lines later."""
    import io
    import linecache

    linecache.cache[SCRIPT] = (len(code), None, io.StringIO(code, newline=None).readlines(), SCRIPT)
    exec(compile(code, SCRIPT, "exec", dont_inherit=True), names)


def _hint(error):
    """What to add to the error's own words, or ""."""
    import sys

    if isinstance(error, ModuleNotFoundError) and error.name:
        package = error.name.partition(".")[0]
        if package not in sys.modules:
            return f"{package} isn't built into the app. The Packages tab lists what is."
    return ""


def place(error):
    """The error for the editor's margin: which line of the script it comes
    from, the innermost if they call each other, and what it says. The line
    is None if it went wrong without the script."""
    import traceback

    says = traceback.format_exception_only(error)
    # A syntax error shows its line first. Notes come after the message.
    says = (says[-1] if isinstance(error, SyntaxError) else says[0]).strip()[:600]
    if hint := _hint(error):
        says += f". {hint}"
    seen = set()
    while error is not None and id(error) not in seen:
        seen.add(id(error))
        if isinstance(error, SyntaxError) and error.filename == SCRIPT:
            return {"line": error.lineno, "column": max(error.offset or 1, 1), "message": says}
        lines = [line for frame, line in traceback.walk_tb(error.__traceback__)
                 if frame.f_code.co_filename == SCRIPT]
        if lines:
            return {"line": lines[-1], "column": 1, "message": says}
        error = error.__cause__ or error.__context__
    return {"line": None, "column": 1, "message": says}


def explain(error):
    """The traceback of an error, from the script's first line on.

    What comes before it, the app and manim's render loop, is the same every
    time. Of a module's path only the part that says which one is left."""
    import sys
    import traceback

    if (hint := _hint(error)) and hint not in getattr(error, "__notes__", ()):
        error.add_note(hint)
    trace = traceback.TracebackException.from_exception(error)
    todo, seen = [trace], set()
    while todo:
        one = todo.pop()
        if one is None or id(one) in seen:
            continue
        seen.add(id(one))
        frames = one.stack
        ours = [i for i, frame in enumerate(frames) if frame.filename == SCRIPT]
        # Without one it went wrong elsewhere, and all of it may matter. Only
        # an error in the script's own grammar has no line of it to show.
        if ours or isinstance(error, SyntaxError):
            del frames[:ours[0] if ours else len(frames)]
        todo += [one.__cause__, one.__context__, *(one.exceptions or ())]
    try:
        from _colorize import can_colorize
        text = "".join(trace.format(colorize=can_colorize(file=sys.stderr)))
    except (ImportError, TypeError):    # Python's own, and may change
        text = "".join(trace.format())
    for folder in sorted({p for p in sys.path if len(p) > 1}, key=len, reverse=True):
        text = text.replace(f'"{folder.rstrip("/")}/', '"')
    return text


def _part(path):
    """Where `path` is written until it is complete: hidden, same folder."""
    folder, name = os.path.split(path)
    root, extension = os.path.splitext(name)
    return os.path.join(folder, f".{root}.part{extension}")


# ── GIF ──────────────────────────────────────────────────────────────


def _gif_rate(fps):
    fps = float(fps or 0) or 15.0
    step = 1
    while fps / step > GIF_MAX_FPS:
        step += 1
    return fps / step


def _gif_size(width, height):
    longest = max(width, height, 1)
    scale = min(1.0, GIF_MAX_SIDE / longest)
    return max(int(round(width * scale)), 1), max(int(round(height * scale)), 1)


def _gif_frames(path, rate, check_cancel):
    """(frame, seconds) for each picture the GIF shows, in order.

    At most one frame per 1/rate seconds. The video's last frame is always
    the last one returned, so the GIF ends on the finished picture.
    """
    import av

    with av.open(path) as source:
        stream = source.streams.video[0]
        start = None
        slot = -1
        held = None
        later = None
        for frame in source.decode(stream):
            check_cancel()
            if frame.pts is None:
                continue
            at = float(frame.pts * frame.time_base)
            if start is None:
                start = at
            at -= start
            this_slot = int(at * rate + 1e-6)
            if this_slot > slot:
                if held is not None:
                    yield held
                held, later, slot = (frame, at), None, this_slot
            else:
                later = frame
        if held is not None:
            yield (later if later is not None else held[0]), held[1]


def _video_facts(path):
    """(width, height, frames a second, seconds) of a video file."""
    import av

    with av.open(path) as source:
        stream = source.streams.video[0]
        rate = stream.average_rate or stream.guessed_rate or stream.base_rate
        # A held picture is written as two frames, which lowers the average.
        rate = max(float(rate or 0), float(stream.guessed_rate or 0),
                   float(stream.base_rate or 0) if (stream.base_rate or 0) <= 240 else 0)
        if stream.duration is not None and stream.time_base is not None:
            seconds = float(stream.duration * stream.time_base)
        else:
            seconds = float(source.duration or 0) / 1e6
        context = stream.codec_context
        return context.width, context.height, rate or 15.0, seconds


def make_gif(video, gif, *, fps=None, check_cancel=_nothing, on_progress=_nothing):
    """Write `video` as an animated GIF that loops. Returns (width, height, frames)."""
    import av

    width, height, own_rate, seconds = _video_facts(video)
    rate = _gif_rate(fps or own_rate)
    out_width, out_height = _gif_size(width, height)
    resize = f"{out_width}:{out_height}:flags=lanczos"

    def source_for(graph, frame):
        return graph.add_buffer(width=frame.width, height=frame.height,
                                format=frame.format, time_base=_CENTI)

    def stamped(frame, at):
        frame.pts = int(round(at * 100))
        frame.time_base = _CENTI
        return frame

    # First reading: the 256 colours that suit the whole animation.
    graph = source = sink = None
    count = 0
    last_at = 0.0
    for frame, at in _gif_frames(video, rate, check_cancel):
        if graph is None:
            graph = av.filter.Graph()
            source = source_for(graph, frame)
            scale = graph.add("scale", resize)
            colours = graph.add("palettegen", "stats_mode=diff")
            sink = graph.add("buffersink")
            source.link_to(scale)
            scale.link_to(colours)
            colours.link_to(sink)
            graph.configure()
        source.push(stamped(frame, at))
        # Asking for the result is what makes the filters take the picture
        # in; without this every one would wait in memory until the end.
        try:
            sink.pull()
        except BlockingIOError:
            pass
        count += 1
        last_at = at
        if count % 10 == 0:
            on_progress(count)
    if graph is None:
        raise RuntimeError("the video has no frames")
    source.push(None)
    palette = sink.pull()
    palette.pts = 0
    palette.time_base = _CENTI

    # Second reading: draw with them. The palette is complete before the
    # first picture goes in, so nothing piles up inside the filter.
    last_delay = min(max(int(round((seconds - last_at) * 100)), 2), 65535)
    part = _part(gif)
    output = av.open(part, mode="w", format="gif",
                     options={"loop": "0", "final_delay": str(last_delay)})
    try:
        stream = output.add_stream("gif", rate=100)
        stream.width, stream.height, stream.pix_fmt = out_width, out_height, "pal8"
        graph = source = sink = None
        drawn = 0

        def write_ready():
            nonlocal drawn
            while True:
                try:
                    picture = sink.pull()
                except (BlockingIOError, EOFError):
                    return
                picture.time_base = _CENTI
                for packet in stream.encode(picture):
                    output.mux(packet)
                drawn += 1

        for frame, at in _gif_frames(video, rate, check_cancel):
            if graph is None:
                graph = av.filter.Graph()
                source = source_for(graph, frame)
                scale = graph.add("scale", resize)
                paints = graph.add_buffer(width=palette.width, height=palette.height,
                                          format=palette.format, time_base=_CENTI)
                draw = graph.add("paletteuse",
                                 "dither=bayer:bayer_scale=5:diff_mode=rectangle")
                sink = graph.add("buffersink")
                source.link_to(scale)
                scale.link_to(draw, 0, 0)
                paints.link_to(draw, 0, 1)
                draw.link_to(sink)
                graph.configure()
                paints.push(palette)
                paints.push(None)
            source.push(stamped(frame, at))
            write_ready()
            if drawn % 10 == 0:
                on_progress(count + drawn)
        source.push(None)
        write_ready()
        for packet in stream.encode():
            output.mux(packet)
        output.close()
        if not drawn:
            raise RuntimeError("no picture came out")
        os.replace(part, gif)
    except BaseException:
        try:
            output.close()
        except Exception:
            pass
        _remove(part)
        raise
    return out_width, out_height, drawn


# ── Web page ─────────────────────────────────────────────────────────


def make_html(video, page, title, *, check_cancel=_nothing):
    """Write one .html file that plays `video`, which is stored inside it.

    The video goes in a few megabytes at a time, so a big render doesn't
    need its whole size in memory. The page is best kept next to the video:
    the app's preview plays that file instead of the much bigger page.
    """
    import base64

    part = _part(page)
    try:
        with open(part, "w", encoding="utf-8") as out:
            out.write(
                "<!DOCTYPE html><html><head><meta charset='utf-8'>"
                "<meta name='viewport' content='width=device-width,initial-scale=1'>"
                f"<title>{html.escape(title)}</title>"
                "<style>html,body{margin:0;height:100%;background:#000;"
                "display:flex;align-items:center;justify-content:center}"
                "video{max-width:100%;max-height:100%}</style></head><body>"
                '<video controls autoplay loop muted playsinline '
                'src="data:video/mp4;base64,')
            with open(video, "rb") as source:
                while True:
                    check_cancel()
                    # A multiple of 3, so the pieces join into one base64 text.
                    piece = source.read(3 * 1024 * 1024)
                    if not piece:
                        break
                    out.write(base64.b64encode(piece).decode("ascii"))
            out.write('"></video></body></html>')
        os.replace(part, page)
    except BaseException:
        _remove(part)
        raise
    return page


# ── Transparent video ────────────────────────────────────────────────


def make_playable(video, *, rate, options=None, check_cancel=_nothing, on_progress=_nothing):
    """Encode a transparent .mov again, in place, as HEVC with alpha.

    manim writes transparent video as QuickTime Animation. Neither iOS nor
    the players on a current Mac can decode that. HEVC with alpha plays on
    both with its transparency, and Keynote, Final Cut Pro and LumaFusion
    take it. manim's colours are already multiplied by their alpha, which is
    what the encoder expects, so soft edges stay clean on any background.

    `options` are the hardware encoder's. Raises, with the file as it was, when
    this device has no hardware encoder for the size.
    """
    import av

    part = _part(video)
    try:
        with av.open(video) as source, av.open(part, mode="w") as output:
            pictures = source.streams.video[0]
            sound = source.streams.audio[0] if source.streams.audio else None
            stream = output.add_stream("hevc_videotoolbox", rate=rate, options={
                **(options or {}), "alpha_quality": "1"})
            stream.width, stream.height = pictures.width, pictures.height
            stream.pix_fmt = "bgra"
            stream.codec_context.color_range = 2      # full; RGB has no other
            stream.codec_tag = "hvc1"
            stream.codec_context.open()
            sound_copy = output.add_stream_from_template(sound) if sound else None
            count = 0
            for packet in source.demux(*([pictures, sound] if sound else [pictures])):
                check_cancel()
                if packet.stream.type == "audio":
                    if packet.dts is not None:
                        packet.stream = sound_copy
                        output.mux(packet)
                    continue
                for frame in packet.decode():
                    frame.pict_type = 0
                    for piece in stream.encode(frame):
                        output.mux(piece)
                    count += 1
                    if count % 30 == 0:
                        on_progress(count)
            for piece in stream.encode():
                output.mux(piece)
        if not count:
            raise RuntimeError("the video has no frames")
        os.replace(part, video)
    except BaseException:
        _remove(part)
        raise


# ── Several scenes in one video ──────────────────────────────────────


class _Clip:
    """One scene's video: how it is encoded, how long it is, its sound."""

    def __init__(self, path):
        import av

        self.path = path
        with av.open(path) as source:
            stream = source.streams.video[0]
            context = stream.codec_context
            # Clips can be joined packet for packet only if all of this is
            # the same, including the parameter sets: the joined file takes
            # those from its first clip.
            self.encoding = (context.name, context.width, context.height,
                             context.format.name if context.format else "",
                             bytes(context.extradata or b""))
            end = 0.0
            step = 0.0
            for packet in source.demux(stream):
                if packet.pts is None or not packet.size:
                    continue
                step = float((packet.duration or 0) * packet.time_base) or step
                end = max(end, float(packet.pts * packet.time_base) + step)
            self.seconds = end
            sounds = source.streams.audio
            self.sound_rate = (sounds[0].codec_context.sample_rate or 44100) if sounds else 0


def _copy_pictures(clips, output, stream, check_cancel):
    """Copy each clip's packets into `stream`, one clip after another."""
    import av

    begins = 0.0
    for clip in clips:
        with av.open(clip.path) as source:
            pictures = source.streams.video[0]
            shift = int(round(begins / float(pictures.time_base)))
            for packet in source.demux(pictures):
                if packet.dts is None:
                    continue
                check_cancel()
                packet.stream = stream
                packet.pts += shift
                packet.dts += shift
                output.mux(packet)
        begins += clip.seconds
        yield begins


def _sound_blocks(path, rate):
    """A clip's sound as 16-bit stereo blocks, (2, samples) each."""
    import av

    with av.open(path) as source:
        convert = av.AudioResampler(format="s16p", layout="stereo", rate=rate)
        for frame in source.decode(source.streams.audio[0]):
            for piece in convert.resample(frame):
                yield piece.to_ndarray()
        for piece in convert.resample(None):
            yield piece.to_ndarray()


class _SoundTrack:
    """One sound track for all the clips, silent where a clip has none."""

    def __init__(self, output, stream, rate):
        self.output, self.stream, self.rate = output, stream, rate
        self.written = 0

    def _write(self, block):
        import av
        import numpy as np

        frame = av.AudioFrame.from_ndarray(np.ascontiguousarray(block),
                                           format="s16p", layout="stereo")
        frame.sample_rate = self.rate
        frame.pts = self.written
        frame.time_base = Fraction(1, self.rate)
        for packet in self.stream.encode(frame):
            self.output.mux(packet)
        self.written += block.shape[1]

    def add(self, clip, ends):
        """`clip`'s sound, cut or filled with silence to end at `ends` seconds."""
        import numpy as np

        until = int(round(ends * self.rate))
        if clip.sound_rate:
            for block in _sound_blocks(clip.path, self.rate):
                block = block[:, :until - self.written]
                if not block.shape[1]:
                    break
                self._write(block)
        while self.written < until:
            count = min(until - self.written, self.rate)
            self._write(np.zeros((2, count), dtype=np.int16))

    def finish(self):
        for packet in self.stream.encode():
            self.output.mux(packet)


def combine(paths, out_path, *, encode_again=None, check_cancel=_nothing):
    """Put the videos in `paths` one after another into `out_path`.

    encode_again(paths) -> path of one silent video with all their pictures,
    used when the clips don't share one encoding: a scene that iOS's
    background rules pushed to the software encoder, next to one the hardware
    encoded.

    Returns "copied" or "encoded again".
    """
    import av

    clips = [_Clip(path) for path in paths]
    pictures = clips
    encoded = None
    how = "copied"
    if len({clip.encoding for clip in clips}) > 1:
        if encode_again is None:
            raise RuntimeError("the scenes' videos are encoded differently")
        encoded = encode_again([clip.path for clip in clips])
        pictures = [_Clip(encoded)]
        how = "encoded again"

    sound_rate = next((clip.sound_rate for clip in clips if clip.sound_rate), 0)
    extension = os.path.splitext(out_path)[1].lower()
    part = _part(out_path)
    try:
        with av.open(part, mode="w") as output:
            with av.open(pictures[0].path) as first:
                stream = output.add_stream_from_template(first.streams.video[0])
                # The copy forgets the hvc1 tag, and Apple's players refuse
                # HEVC without it. The name is that of the encoder FFmpeg
                # would use for a copy, libx265.
                name = (stream.codec_context.name or "").lower()
                if "hevc" in name or "265" in name:
                    try:
                        stream.codec_tag = "hvc1"
                    except Exception:
                        pass
            track = None
            if sound_rate:
                codec = "pcm_s16le" if extension == ".mov" else "aac"
                track = _SoundTrack(output, output.add_stream(codec, rate=sound_rate),
                                    sound_rate)
            ends = 0.0
            if how == "copied":
                for clip, ends in zip(clips, _copy_pictures(clips, output, stream, check_cancel)):
                    if track:
                        track.add(clip, ends)
            else:
                for _ in _copy_pictures(pictures, output, stream, check_cancel):
                    pass
                if track:
                    for clip in clips:
                        ends += clip.seconds
                        track.add(clip, ends)
            if track:
                track.finish()
        os.replace(part, out_path)
    finally:
        _remove(part)
        if encoded and encoded not in paths:
            _remove(encoded)
    return how


# ── One script's settings, kept out of the next script ───────────────


def _first_init(init):
    """The __init__ under any number of set_default() calls."""
    while True:
        if isinstance(init, functools.partialmethod):
            init = init.func
        elif hasattr(init, "__partialmethod__"):      # Python 3.13 and later
            init = init.__partialmethod__
        elif hasattr(init, "_partialmethod"):
            init = init._partialmethod
        else:
            return init


def _all_subclasses(root):
    seen = set()
    waiting = [root]
    while waiting:
        cls = waiting.pop()
        if cls in seen:
            continue
        seen.add(cls)
        waiting.extend(cls.__subclasses__())
    return seen


def _fonts_from_assets(manim):
    """Lets register_font("MyFont.ttf") find a font in Assets by its name, as
    ImageMobject and add_sound find their files there."""
    from pathlib import Path

    from manim.mobject.text import text_mobject

    register = text_mobject.register_font

    @functools.wraps(register)
    def register_font(font_file):
        asset = Path(manim.config.get_dir("assets_dir")) / font_file
        return register(asset if asset.is_file() and not Path(font_file).exists() else font_file)

    text_mobject.register_font = manim.register_font = register_font


class Session:
    """manim's settings as they were before any script ran."""

    def __init__(self, manim):
        import logging

        # It warns about the dates inside a font file.
        logging.getLogger("fontTools").setLevel(logging.ERROR)
        # The time and the place in manim's code leave its messages a narrow
        # column, on a phone none at all.
        for name in ("manim", None):
            for handler in logging.getLogger(name).handlers:
                columns = getattr(handler, "_log_render", None)
                if columns is not None:
                    columns.show_time = columns.show_path = False
        import manimstudio_text
        manimstudio_text.install(manim)
        _fonts_from_assets(manim)
        self._manim = manim
        self._config = manim.config.copy()
        #: Who is using manim now: "app", "terminal" or None. Both share its
        #: settings, so they take turns.
        self.user = None

    def restore(self):
        """Undo what the last script did to manim's config and defaults."""
        import logging

        import manimstudio_text

        self._manim.config.update(self._config.copy())
        logging.getLogger("manim").setLevel(self._manim.config.verbosity)
        manimstudio_text.new_render()
        self._restore_defaults()

    def _restore_defaults(self):
        # X.set_default(...) replaces X.__init__ with one that fills in the
        # new defaults. manim keeps the original as _original__init__, but
        # that is the one from before any patch of the app's or the
        # library's, so the replaced __init__ is unwrapped instead.
        import sys

        roots = [self._manim.Mobject, self._manim.Animation]
        opengl = sys.modules.get("manim.mobject.opengl.opengl_mobject")
        if opengl is not None:
            roots.append(opengl.OpenGLMobject)
        for root in roots:
            for cls in _all_subclasses(root):
                own = cls.__dict__.get("__init__")
                if not isinstance(own, functools.partialmethod):
                    continue
                first = _first_init(own)
                inherited = next((base.__dict__["__init__"] for base in cls.__mro__[1:]
                                  if "__init__" in base.__dict__), None)
                if inherited is not None and _first_init(inherited) is first:
                    del cls.__init__
                else:
                    cls.__init__ = first
