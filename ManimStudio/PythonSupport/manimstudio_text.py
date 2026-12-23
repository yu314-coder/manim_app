"""Draws the letters of Text and MarkupText.

Elsewhere manim leaves that to Pango, which doesn't run on iOS. The manimpango
of python-ios-lib stands in for it with outlines from font files, but at three
quarters of the size, without bold and italics, and MarkupText without its
tags and on one line. This module does the drawing instead, to the measures of
Pango itself (read from its code and from what manim 0.22.1 draws on a Mac):
the same sizes, line distances, underlines and order of parts.

Lines in one of iOS's own fonts, or with characters only those have (Arabic,
Hindi, Thai and so on), are set by CoreText: see SystemText.swift.

ManimStudio's code, installed by manimstudio_output when manim is imported.
"""

import ctypes
import dataclasses
import functools
import json
import os
import re
import unicodedata
import zlib

__all__ = ["install", "new_render"]

#: Pango counts font sizes in points and draws at 96 pixels an inch.
PX = 96 / 72
#: Part of the names of the drawings manim keeps in media/texts. A new number
#: makes it draw them again.
VERSION = 1


# ── Fonts ─────────────────────────────────────────────────────────────

#: What a script may call a font, and the font the app has for it: the names
#: Pango knows on every system, and what common fonts are nearest to.
_ALIASES = {
    "": "katex_main", "serif": "katex_main", "cmu serif": "katex_main", "computer modern": "katex_main",
    "latin modern roman": "katex_main", "latin modern math": "latin modern math",
    "cmu sans serif": "katex_sansserif", "latin modern sans": "katex_sansserif",
    "cmu typewriter text": "katex_typewriter", "latin modern mono": "katex_typewriter",
    "monospace": "dejavu sans mono", "menlo": "dejavu sans mono", "monaco": "dejavu sans mono",
    "consolas": "dejavu sans mono", "courier": "dejavu sans mono", "source code pro": "dejavu sans mono",
    "fira code": "dejavu sans mono", "fira mono": "dejavu sans mono", "jetbrains mono": "dejavu sans mono",
    "sf mono": "dejavu sans mono", "ubuntu mono": "dejavu sans mono", "cascadia code": "dejavu sans mono",
    "noto sans cjk sc": "noto sans sc", "source han sans sc": "noto sans sc", "microsoft yahei": "noto sans sc",
    "simhei": "noto sans sc", "noto sans cjk jp": "noto sans jp", "noto sans cjk kr": "noto sans kr",
}

#: The app's own fonts: file, family, weight, slanted.
_OWN = (
    ("KaTeX_Main-Regular.ttf", "KaTeX_Main", 400, False),
    ("KaTeX_Main-Bold.ttf", "KaTeX_Main", 700, False),
    ("KaTeX_Main-Italic.ttf", "KaTeX_Main", 400, True),
    ("KaTeX_Main-BoldItalic.ttf", "KaTeX_Main", 700, True),
    ("KaTeX_SansSerif-Regular.ttf", "KaTeX_SansSerif", 400, False),
    ("KaTeX_SansSerif-Bold.ttf", "KaTeX_SansSerif", 700, False),
    ("KaTeX_SansSerif-Italic.ttf", "KaTeX_SansSerif", 400, True),
    ("KaTeX_Typewriter-Regular.ttf", "KaTeX_Typewriter", 400, False),
    ("latinmodern-math.otf", "Latin Modern Math", 400, False),
    ("NotoSansSC-Regular.otf", "Noto Sans SC", 400, False),
    ("NotoSansJP-Regular.otf", "Noto Sans JP", 400, False),
    ("NotoSansKR-Regular.otf", "Noto Sans KR", 400, False),
    ("NotoSans-Regular.ttf", "Noto Sans", 400, False),
    ("NotoSansMath-Regular.ttf", "Noto Sans Math", 400, False),
    ("DejaVuSans.ttf", "DejaVu Sans", 400, False),
    ("DejaVuSans-Bold.ttf", "DejaVu Sans", 700, False),
    ("DejaVuSans-Oblique.ttf", "DejaVu Sans", 400, True),
    ("DejaVuSans-BoldOblique.ttf", "DejaVu Sans", 700, True),
    ("DejaVuSansMono.ttf", "DejaVu Sans Mono", 400, False),
    ("DejaVuSansMono-Bold.ttf", "DejaVu Sans Mono", 700, False),
    ("DejaVuSansMono-Oblique.ttf", "DejaVu Sans Mono", 400, True),
    ("DejaVuSansMono-BoldOblique.ttf", "DejaVu Sans Mono", 700, True),
    ("DejaVuSerif.ttf", "DejaVu Serif", 400, False),
    ("DejaVuSerif-Bold.ttf", "DejaVu Serif", 700, False),
    ("DejaVuSerif-Italic.ttf", "DejaVu Serif", 400, True),
    ("DejaVuSerif-BoldItalic.ttf", "DejaVu Serif", 700, True),
)

#: Where a character is looked for that the chosen font hasn't got. Latin
#: Modern is the same design as KaTeX_Main and has the rest of its letters.
_OTHERS = ("katex_main", "latin modern math", "noto sans sc", "noto sans jp", "noto sans kr",
           "noto sans", "dejavu sans", "noto sans math")

#: TeX's kerning of the letters KaTeX's fonts take from it; they don't carry
#: it themselves. In steps, "first letters:second letters".
_KERNS = {
    "roman": {-4: "ALR:VW FVW:A", -3: "ALR:TY FTVWY:aeoru PTY:A Py:,.", -2: "kv:a",
              -1: "AFKRVWX:CGOQ AR:U ARhmn:t DO:AVWXY Pkvwy:eo Pwy:a Tabhmnopt:y abhmnop:v abhmnoptu:w "
                  "bop:x c:hk hmn:bu kvw:c",
              1: "I:I bop:cdeoq g:j", 2: "abop:j", "f": "f:!')?]"},
    "italic": {-4: "ALR:VW FV:A n:'", -3: "ALR:TY FTVY:aeoru PTWY:A T:y", -2: "ALRbceopr:acdegoq",
               -1: "AFKRVX:CGOQ AR:Ubhiklmnrtuvw DO:AVWXY", 2: "dlw:l", "f": "f:!')?]"},
    "sans": {-4: "AL:VW", -3: "AL:TY FPTVWY:A Py:,. T:y TY:aeoru",
             -1: "A:Ut AFKVWX:CGOQ DO:AVWXY FPVWkwy:aeo FVW:u FVWabop:r abopt:y aboptu:w bop:x kw:c",
             1: "I:I bop:cdeoq g:j", "f": "f:!')?]"},
}
#: Which of them a font takes, the size of a step, and the room after an f.
_KERNED = {
    "KaTeX_Main-Regular.ttf": ("roman", 27.8, 77.8), "KaTeX_Main-Bold.ttf": ("roman", 31.9, 109),
    "KaTeX_Main-Italic.ttf": ("italic", 25.6, 104), "KaTeX_Main-BoldItalic.ttf": ("italic", 29.5, 107),
    "KaTeX_SansSerif-Regular.ttf": ("sans", 27.8, 69), "KaTeX_SansSerif-Bold.ttf": ("sans", 30.6, 76),
    "KaTeX_SansSerif-Italic.ttf": ("sans", 27.8, 69),
}

#: The accents a letter can be put together with, as signs of their own.
_ACCENTS = {"\u0300": "\u02cb`", "\u0301": "\u02ca\u00b4", "\u0302": "\u02c6", "\u0303": "\u02dc",
            "\u0304": "\u02c9\u00af", "\u0306": "\u02d8", "\u0307": "\u02d9", "\u0308": "\u00a8",
            "\u030a": "\u02da", "\u030b": "\u02dd", "\u030c": "\u02c7", "\u0327": "\u00b8"}
_BELOW = "\u0327"
_DOTLESS = {"i": "\u0131", "j": "\u0237"}


class _Face:
    """One font file, read when something is drawn with it. Everything it
    gives is in ems."""

    def __init__(self, path, family=None, weight=None, slanted=None, font=None):
        self.path = path
        if font is not None:
            self.font = font
        self.family = family or (self.names[0] if self.names else os.path.splitext(os.path.basename(path))[0])
        style = "" if weight else " ".join(self._name(i) for i in (17, 2, 4)).lower()
        table = None if weight else self.font.get("OS/2")
        self.weight = weight or (700 if "bold" in style else getattr(table, "usWeightClass", 400))
        self.slanted = bool(slanted if slanted is not None else "italic" in style or "oblique" in style
                            or getattr(table, "fsSelection", 0) & 0x201)
        self._glyphs = {}
        self._sets = {}

    # What the file says about itself.

    @functools.cached_property
    def font(self):
        from fontTools.ttLib import TTFont
        return TTFont(self.path, fontNumber=0, lazy=True, recalcBBoxes=False, recalcTimestamp=False)

    def _name(self, number):
        table = self.font.get("name")
        return (table.getDebugName(number) or "") if table is not None else ""

    @functools.cached_property
    def names(self):
        """Family, full and PostScript name."""
        return [n for n in dict.fromkeys(self._name(i) for i in (16, 1, 4, 6)) if n]

    @functools.cached_property
    def em(self):
        return self.font["head"].unitsPerEm or 1000

    @functools.cached_property
    def ascent(self):
        return self.font["hhea"].ascent / self.em

    @functools.cached_property
    def descent(self):
        return -self.font["hhea"].descent / self.em

    @functools.cached_property
    def underline(self):
        """How far below the baseline a line under the words is, and how thick."""
        table = self.font.get("post")
        thick = getattr(table, "underlineThickness", 0) / self.em
        return -getattr(table, "underlinePosition", 0) / self.em or 0.1, thick or 0.05

    def shifted(self, up):
        """Size and distance of superscripts, or of subscripts."""
        table = self.font.get("OS/2")
        kind = "ySuperscript" if up else "ySubscript"
        size = getattr(table, kind + "YSize", 0) / self.em
        offset = getattr(table, kind + "YOffset", 0) / self.em
        return size or 0.65, (offset or 0.4) if up else -(offset or 0.14)

    @functools.cached_property
    def cmap(self):
        return self.font.getBestCmap() or {}

    # Bold and italics.

    def _place(self, weight, slanted):
        """Where in a variable font this weight and slant are."""
        if "fvar" not in self.font:
            return ()
        axes = {a.axisTag: a for a in self.font["fvar"].axes}
        place = {}
        if "wght" in axes:
            place["wght"] = min(max(weight, axes["wght"].minValue), axes["wght"].maxValue)
        if slanted and "ital" in axes:
            place["ital"] = axes["ital"].maxValue
        elif slanted and "slnt" in axes:
            place["slnt"] = axes["slnt"].minValue
        return tuple(sorted(place.items()))

    def _outlines(self, place):
        if place not in self._sets:
            self._sets[place] = self.font.getGlyphSet(location=dict(place)) if place else self.font.getGlyphSet()
        return self._sets[place]

    # Characters.

    def glyph(self, ch, weight=400, slanted=False):
        """The outline of a character as an SVG path with y going up, in units
        of the font, and its width in ems. None if it isn't in the font."""
        key = ch, weight, slanted
        if key not in self._glyphs:
            self._glyphs[key] = self._draw(ch, weight, slanted)
        return self._glyphs[key]

    def _draw(self, ch, weight, slanted):
        from fontTools.pens.recordingPen import RecordingPen
        from fontTools.pens.svgPathPen import SVGPathPen

        place = self._place(weight, slanted)
        glyphs = self._outlines(place)
        try:
            drawn = self._outline(ch, glyphs) or self._accented(ch, glyphs)
        except Exception:
            drawn = None
        if drawn is None:
            return None
        outline, width = drawn
        # Without a face of its own for it, bold is the outline moved
        # outwards and italics are the outline leaning over.
        axes = dict(place)
        if weight >= 600 and self.weight < 600 and "wght" not in axes and outline:
            by = self.em / 24
            outline = _emboldened(outline, by)
            if not self.fixed and not _wide(ch):
                width += by
        if slanted and not self.slanted and not {"ital", "slnt"} & set(axes):
            outline = _moved(outline, lean=0.2)
        pen = SVGPathPen(None)
        recording = RecordingPen()
        recording.value = outline
        recording.replay(pen)
        return pen.getCommands(), width / self.em

    @functools.cached_property
    def fixed(self):
        """Whether all its letters are equally wide."""
        widths = {self.font["hmtx"].metrics[self.cmap[ord(c)]][0] for c in "iMw" if ord(c) in self.cmap}
        return len(widths) == 1

    def _outline(self, ch, glyphs):
        from fontTools.pens.recordingPen import DecomposingRecordingPen

        name = self.cmap.get(ord(ch))
        if name is None:
            return None
        pen = DecomposingRecordingPen(glyphs)
        glyphs[name].draw(pen)
        return pen.value, glyphs[name].width

    def _accented(self, ch, glyphs):
        """A letter and its accent put together as TeX does: centred, and
        higher above a capital."""
        if ch == "\u0111":  # Vietnamese and Croatian: a d with a bar
            base, bar = self._outline("d", glyphs), self._outline("\u02c9", glyphs)
            if base is None or bar is None:
                return None
            return base[0] + _moved(bar[0], base[1] - 0.86 * bar[1], 0), base[1]
        parts = unicodedata.normalize("NFD", ch)
        if len(parts) != 2 or parts[1] not in _ACCENTS or ch in "\u010f\u013d\u013e\u0165":
            return None  # (the caron of these four is written like an apostrophe)
        letter, accent = parts
        if accent != _BELOW and ord(_DOTLESS.get(letter, letter)) in self.cmap:
            letter = _DOTLESS.get(letter, letter)
        base = self._outline(letter, glyphs)
        sign = next((s for s in map(functools.partial(self._outline, glyphs=glyphs), _ACCENTS[accent]) if s), None)
        if base is None or sign is None:
            return None
        x, y = self._accent_at(base, sign, accent, glyphs)
        return base[0] + _moved(sign[0], x, y), base[1]

    def _accent_at(self, base, sign, accent, glyphs):
        x_height = _top(self._outline("x", glyphs)[0])
        raised = 0 if accent == _BELOW else _top(base[0]) - x_height
        if abs(raised) < 0.03 * self.em:  # round letters are a little taller
            raised = 0
        lean = 0.25 if self.slanted else 0
        return (base[1] - sign[1]) / 2 + lean * raised, raised

    def accent_over(self, ch, accent, weight, slanted):
        """A combining accent that has no letter in common with the character
        before it: the sign, and how far from that character's start."""
        glyphs = self._outlines(self._place(weight, slanted))
        base = self._outline(ch, glyphs)
        for sign in _ACCENTS.get(accent, ""):
            drawn = self.glyph(sign, weight, slanted)
            if base and drawn:
                x, y = self._accent_at(base, self._outline(sign, glyphs), accent, glyphs)
                return drawn[0], x / self.em, y / self.em
        return None

    # Kerning.

    def kern(self, first, second):
        """What two characters are moved together by (or apart)."""
        own = _KERNED.get(os.path.basename(self.path))
        if own:
            kind, step, after_f = own
            steps = _kerns(kind).get((_letter(first), _letter(second)), 0)
            return (after_f if steps == "f" else steps * step) / 1000
        first, second = self.cmap.get(ord(first)), self.cmap.get(ord(second))
        if first is None or second is None:
            return 0
        total = 0
        for lookup in self._pairs:
            for find in lookup:
                value = find(first, second)
                if value is not None:
                    total += value
                    break
        return total / self.em

    @functools.cached_property
    def _pairs(self):
        """The font's kerning: lists of functions that know a pair or not."""
        try:
            table = self.font["GPOS"].table
            wanted = {i for f in table.FeatureList.FeatureRecord if f.FeatureTag == "kern"
                      for i in f.Feature.LookupListIndex}
            lookups = []
            for i in sorted(wanted):
                tables = [getattr(t, "ExtSubTable", t) for t in table.LookupList.Lookup[i].SubTable]
                lookups.append([_pair_finder(t) for t in tables if t.LookupType == 2])
            return lookups
        except Exception:
            pass
        try:
            return [[lambda a, b, t=t.kernTable: t.get((a, b))] for t in self.font["kern"].kernTables]
        except Exception:
            return []


def _pair_finder(table):
    covered = {name: i for i, name in enumerate(table.Coverage.glyphs)}

    def value(record):
        return getattr(record, "XAdvance", 0) or 0

    if table.Format == 1:
        sets = [{r.SecondGlyph: value(r.Value1) for r in s.PairValueRecord} for s in table.PairSet]
        return lambda a, b: sets[covered[a]].get(b) if a in covered else None
    first, second = table.ClassDef1.classDefs, table.ClassDef2.classDefs
    return lambda a, b: (value(table.Class1Record[first.get(a, 0)].Class2Record[second.get(b, 0)].Value1)
                         if a in covered else None)


@functools.lru_cache(maxsize=None)
def _kerns(kind):
    pairs = {}
    for steps, groups in _KERNS[kind].items():
        for group in groups.split():
            first, second = group.split(":", 1)
            pairs.update({(a, b): steps for a in first for b in second})
    return pairs


@functools.lru_cache(maxsize=2048)
def _letter(ch):
    return unicodedata.normalize("NFD", ch)[0]


# ── Outlines ──────────────────────────────────────────────────────────

def _moved(outline, x=0.0, y=0.0, lean=0.0):
    return [(op, tuple(p and (p[0] + x + lean * p[1], p[1] + y) for p in points)) for op, points in outline]


def _top(outline):
    return max((p[1] for _op, points in outline for p in points if p), default=0)


def _emboldened(outline, by):
    """Every point moved outwards, as FreeType makes a font bold that has no
    bold face (FT_Outline_EmboldenXY)."""
    contours, area = [], 0.0
    for op, points in outline:
        if op == "moveTo":
            contours.append([])
        if contours:
            contours[-1].extend(p for p in points if p)
    for c in contours:
        area += sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(c, c[1:] + c[:1]))
    turn = 1 if area > 0 else -1  # PostScript outlines run the other way round
    half = by / 2
    moved = []
    for c in contours:
        out = []
        n = len(c)
        for i, p in enumerate(c):
            before = next((c[(i - k) % n] for k in range(1, n) if c[(i - k) % n] != p), p)
            after = next((c[(i + k) % n] for k in range(1, n) if c[(i + k) % n] != p), p)
            ax, ay, bx, by_ = p[0] - before[0], p[1] - before[1], after[0] - p[0], after[1] - p[1]
            la, lb = (ax * ax + ay * ay) ** 0.5, (bx * bx + by_ * by_) ** 0.5
            sx = sy = 0.0
            if la and lb:
                ax, ay, bx, by_ = ax / la, ay / la, bx / lb, by_ / lb
                along = ax * bx + ay * by_
                if along > -0.9375:  # not where the outline turns back
                    along += 1
                    sx, sy = (ay + by_) * turn, -(ax + bx) * turn
                    across = -(bx * ay - by_ * ax) * turn
                    shorter = min(la, lb)
                    scale = half / along if half * across <= shorter * along else shorter / across
                    sx, sy = sx * scale, sy * scale
            out.append((p[0] + half + sx, p[1] + half + sy))
        moved.append(iter(out))
    result, number = [], -1
    for op, points in outline:
        if op == "moveTo":
            number += 1
        result.append((op, tuple(p and next(moved[number]) for p in points) if number >= 0 else points))
    return result


# ── Which font a character comes from ─────────────────────────────────

class _Fonts:
    """The app's fonts and those a script or the user added."""

    def __init__(self):
        self.families = {}   # name in small letters: its faces
        self.added = {}      # path: faces, of register_font()
        self.dates = {}      # path: when that file was changed

    def add(self, face):
        self.families.setdefault(face.family.lower(), []).append(face)

    def add_own(self):
        folders = _font_folders()
        for name, family, weight, slanted in _OWN:
            for folder in folders:
                path = os.path.join(folder, name)
                if os.path.exists(path):
                    self.add(_Face(path, family, weight, slanted))
                    break

    def find(self, name):
        """The faces a script means by this name. For a font of iOS the name
        of its family."""
        name = (name or "").strip().lower()
        if name in self.families:
            return self.families[name]
        # "Noto Sans SC Regular": one face, by its full name.
        for faces in self.added.values():
            for face in faces:
                if name in (n.lower() for n in face.names):
                    return [face]
        system = _system().families if _system() else {}
        if name in system:
            return system[name]
        if _ALIASES.get(name) in self.families:
            return self.families[_ALIASES[name]]
        for family, faces in self.families.items():
            if name and (name in family or family in name):
                return faces
        # A font there isn't: one of the same kind.
        if re.search(r"mono|code|consol|courier|typewriter", name):
            return self.families.get("dejavu sans mono") or self.usual()
        if re.search(r"roman|times|garamond|(?<!sans)[ -]serif|^serif", name):
            return self.usual()
        return system.get("helvetica neue") or self.families.get("dejavu sans") or self.usual()

    def usual(self):
        return self.families.get("katex_main") or next(iter(self.families.values()), [])

    def names(self):
        own = [faces[0].family for faces in self.families.values()]
        system = _system().families.values() if _system() else ()
        return sorted({*own, *system, "Monospace", "Sans", "Serif"}, key=str.lower)

    def mark(self):
        """Stands for the fonts there are, in the names of drawings."""
        return f"{zlib.crc32(repr((VERSION, sorted(self.dates.items()))).encode()):08x}"


_fonts = _Fonts()


def _font_folders():
    folders = []
    here = os.path.dirname(os.path.abspath(__file__))
    app = here[:here.rindex(".app/") + 4] if ".app/" in here else os.environ.get("MS_FONTS", here)
    for inside in ("", "katex/fonts", "KaTeX/fonts", "Frameworks/katex/fonts", "mathFonts.bundle"):
        folders.append(os.path.join(app, inside))
    # matplotlib brings the DejaVu fonts. Finding it doesn't import it.
    import importlib.util
    spec = importlib.util.find_spec("matplotlib")
    for place in getattr(spec, "submodule_search_locations", None) or ():
        folders.append(os.path.join(place, "mpl-data", "fonts", "ttf"))
    return folders


def _pick(faces, weight, slanted):
    """The nearest face. A real bold one leaning over looks better than an
    italic one made bold."""
    return min(faces, key=lambda f: (abs(f.weight - weight), f.slanted != slanted))


def _own(family):
    """The faces of a family, the usual ones if it is one of iOS."""
    faces = _fonts.find(family)
    return _fonts.usual() if isinstance(faces, str) else faces


def _wide(ch):
    """Chinese, Japanese and Korean, which are set without spaces."""
    return unicodedata.east_asian_width(ch) in "WF"


def _unseen(ch):
    """Joiners, direction marks and the like, and accents."""
    return unicodedata.category(ch) in ("Cf", "Cc", "Mn", "Me")


def _shaped(ch):
    """Read from the right, or of a script whose letters join, stack or change
    places. Only CoreText can set these, whichever font they are in."""
    code = ord(ch)
    return (unicodedata.bidirectional(ch) in ("R", "AL", "AN")
            or 0x0900 <= code <= 0x109F or 0x1780 <= code <= 0x18AF)


#: Signs that Chinese and Latin text share. Between Chinese characters they
#: are as wide as those.
_SHARED = "\u2018\u2019\u201c\u201d\u2026\u2014\u00b7"


def _east_asian_first(text):
    """The order for the characters China, Japan and Korea share, which each
    writes a little differently."""
    if any("\u3040" <= c <= "\u30ff" for c in text):
        return "noto sans jp"
    if any("\uac00" <= c <= "\ud7a3" for c in text):
        return "noto sans kr"
    return "noto sans sc"


@functools.lru_cache(maxsize=8192)
def _face_for(ch, family, weight, slanted, east_asian, wide):
    """The face a character is drawn with, None if no font of the app's has
    it."""
    order = [_own(family)]
    others = [n for n in _OTHERS if n != east_asian]
    others[2:2] = [east_asian]
    if wide:
        order.insert(0, _fonts.families.get(east_asian) or [])
    # DejaVu has bare Arabic and Hebrew letters: iOS has better ones.
    if not (_shaped(ch) and _system()):
        order += [_fonts.families.get(n) or [] for n in others]
    order += list(_fonts.added.values())
    for faces in order:
        if faces:
            face = _pick(faces, weight, slanted)
            if face.glyph(ch, weight, slanted):
                return face
    return None


# ── Setting ───────────────────────────────────────────────────────────

@dataclasses.dataclass(frozen=True)
class _Style:
    """How a piece of text looks. Lengths are in pixels, sizes in ems."""

    family: str = ""
    weight: int = 400
    slanted: bool = False
    color: str = "#ffffff"
    opacity: float = 1.0
    size: float = 1.0
    rise: float = 0.0        # in pixels
    raised: float = 0.0      # in ems of the whole text
    spacing: float = 0.0
    under: str = ""
    under_color: str = ""
    over: str = ""
    over_color: str = ""
    struck: bool = False
    struck_color: str = ""
    back: str = ""
    back_opacity: float = 1.0


class _Item:
    """One character in its place: a path, how much to scale it, how far it
    is from the one before, its width, its face."""

    __slots__ = ("ch", "path", "scale", "kern", "width", "face", "style", "dx", "dy")

    def __init__(self, ch, path, scale, kern, width, face, style, dx=0.0, dy=0.0):
        self.ch, self.path, self.scale, self.kern, self.width = ch, path, scale, kern, width
        self.face, self.style, self.dx, self.dy = face, style, dx, dy


#: A box for what no font has, so that the parts of the Text keep their order.
_BOX = "M60 0V700H540V0ZM110 50H490V650H110Z"
#: Characters no font had in this render, and those already told about.
_missing, _told = set(), set()
#: Spaces a font may lack, in ems.
_SPACES = {"\u2000": 0.5, "\u2001": 1, "\u2002": 0.5, "\u2003": 1, "\u2004": 1 / 3, "\u2005": 0.25, "\u2006": 1 / 6,
           "\u2009": 0.2, "\u200a": 0.1, "\u202f": 0.2, "\u205f": 0.22, "\u3000": 1}


def _set(text, style, em, before=None, east_asian="noto sans sc"):
    """The characters of a text in one style, `before` being the one that is
    in front of them on the line."""
    items = []
    size = em * style.size
    i = 0
    while i < len(text):
        ch = text[i]
        marks = ""
        while i + 1 < len(text) and unicodedata.combining(text[i + 1]):
            i += 1
            marks += text[i]
        i += 1
        if marks:
            one = unicodedata.normalize("NFC", ch + marks)
            if len(one) == 1:
                ch, marks = one, ""
        if _unseen(ch):
            continue
        wide = ch in _SHARED and (_wide(text[i:i + 1] or " ") or _wide(items[-1].ch if items else " "))
        face = _face_for(ch, style.family, style.weight, style.slanted, east_asian, wide)
        if face is not None:
            path, width = face.glyph(ch, style.weight, style.slanted)
            scale = size / face.em
        elif ch.isspace():
            space = _face_for(" ", style.family, style.weight, style.slanted, east_asian, False)
            path, scale, face = "", 0, space
            width = _SPACES.get(ch) or (space.glyph(" ")[1] if space else 0.25)
        else:
            _missing.add(ch)
            path, width, scale = _BOX, 0.6, size / 1000
            face = _face_for(" ", style.family, style.weight, style.slanted, east_asian, False)
        # Letter spacing is half before and half after a character.
        kern = style.spacing / 2 if before is not None else 0
        if (before is not None and face is not None and before.face is face and before.style.size == style.size
                and not _wide(ch) and not _wide(before.ch)):
            kern += face.kern(before.ch, ch) * size
        before = _Item(ch, path, scale, kern, width * size + style.spacing / 2, face, style)
        items.append(before)
        for mark in marks:
            over = face and face.accent_over(ch, mark, style.weight, style.slanted)
            if over:
                items.append(_Item(mark, over[0], scale, 0, 0, face, style,
                                   over[1] * size - before.width, over[2] * size))
    return items


def _line(pieces, em, east_asian):
    """The characters of a line, given as pieces of text and their styles."""
    items = []
    for text, style in pieces:
        items += _set(text, style, em, items[-1] if items else None, east_asian)
    return items


# ── Setting by iOS ────────────────────────────────────────────────────

#: Lengths are given to CoreText this much larger, for exact outlines.
_FINE = 100


class _SystemFace:
    """A font CoreText has used, at the size it was used in."""

    def __init__(self, name, size, ascent, descent, underline, thickness):
        self.family, self.em = name, size
        self.ascent, self.descent = ascent / size, descent / size
        self.underline = (underline / size or 0.1), (thickness / size or 0.05)

    def shifted(self, up):
        return 0.65, 0.35 if up else -0.15


class _System:
    """The fonts of iOS."""

    def __init__(self):
        app = ctypes.CDLL(None)
        self._set, self._families, self._free = app.ms_text_set, app.ms_text_families, app.free
        self._set.argtypes, self._set.restype = [ctypes.c_char_p], ctypes.c_void_p
        self._families.argtypes, self._families.restype = [ctypes.c_int32], ctypes.c_void_p
        self._free.argtypes, self._free.restype = [ctypes.c_void_p], None
        self.families = {name.lower(): name for name in self._read(self._families(1)) or ()}
        for sans in ("sans", "sans-serif", "system-ui"):
            if "helvetica neue" in self.families:
                self.families.setdefault(sans, "Helvetica Neue")
        self._known = {}

    def _read(self, answer):
        if not answer:
            return None
        try:
            return json.loads(ctypes.string_at(answer))
        finally:
            self._free(answer)

    def has(self, ch):
        """Whether iOS has an outline for a character. Its emoji are pictures."""
        if ch not in self._known:
            answer = self._ask(ch, [{"end": len(ch.encode("utf-16-le")) // 2, "size": 100}])
            self._known[ch] = any(g["path"] >= 0 for line in answer["lines"] for g in line["glyphs"])
        return self._known[ch]

    def _ask(self, text, pieces, width=0.0, justify=False):
        usual = {"weight": 400, "slanted": False, "spacing": 0}
        order = {"text": text, "pieces": [{**usual, **p} for p in pieces], "width": width, "justify": bool(justify)}
        answer = self._read(self._set(json.dumps(order).encode()))
        if answer is None:
            raise RuntimeError("iOS could not set this text")
        return answer

    def face(self, family, weight, slanted, em):
        answer = self._ask("x", [{"end": 1, "family": family, "weight": weight, "slanted": slanted, "size": em}])
        return _SystemFace(**answer["faces"][0])

    def lines(self, pieces, em, east_asian, width=0.0, justify=False):
        """The lines of a text, each with whether it is read from the right."""
        text = "".join(t for t, _style in pieces)
        styles, faces, order, places = [], [], [], []
        for piece, style in pieces:
            family = _fonts.find(style.family)
            family = family if isinstance(family, str) else None
            for ch in piece:
                face = faces[-1] if faces and (ch.isspace() or _unseen(ch)) else None
                if not family and not ch.isspace() and not _unseen(ch):
                    face = _face_for(ch, style.family, style.weight, style.slanted, east_asian, False)
                if family:
                    face = None
                places += [len(styles)] * (1 + (ord(ch) > 0xFFFF))
                styles.append(style)
                faces.append(face)
                looks = {"path": face.path if face else None, "family": family, "weight": style.weight,
                         "slanted": style.slanted and not (face and face.slanted),
                         "size": em * style.size * _FINE, "spacing": style.spacing * _FINE}
                if order and {**order[-1], "end": 0} == {**looks, "end": 0}:
                    order[-1]["end"] = len(places)
                else:
                    order.append({**looks, "end": len(places)})
        answer = self._ask(text, order, width * _FINE, justify)
        used = [_SystemFace(**face) for face in answer["faces"]]
        lines = []
        for line in answer["lines"]:
            items, x = [], 0.0
            for glyph in line["glyphs"]:
                at = places[min(glyph["at"], len(places) - 1)]
                ch, style, face = text[at], styles[at], faces[at]
                path, scale = "", 1 / _FINE
                if glyph["path"] >= 0:
                    path = answer["paths"][glyph["path"]]
                elif glyph["path"] == -2 and not ch.isspace() and not _unseen(ch):
                    _missing.add(ch)
                    path, scale = _BOX, em * style.size / 1000
                if face and ord(ch) not in face.cmap and face.glyph(ch, style.weight, style.slanted):
                    path = face.glyph(ch, style.weight, style.slanted)[0]  # its own accents
                    scale = em * style.size / face.em
                item = _Item(ch, path, scale, glyph["x"] / _FINE - x, glyph["width"] / _FINE, used[glyph["face"]],
                             style, 0.0, glyph["y"] / _FINE)
                x += item.kern + item.width
                items.append(item)
            lines.append((items, line["rightToLeft"]))
        return lines


@functools.lru_cache(maxsize=None)
def _system():
    """The fonts of iOS, None where the app's code isn't there."""
    try:
        return _System()
    except (OSError, AttributeError):
        return None


def _for_system(pieces, east_asian):
    """Whether iOS has to set a line: it is in one of its fonts, or has
    characters that only those have."""
    system = _system()
    if system is None:
        return False
    return any(isinstance(_fonts.find(style.family), str) and text.strip()
               or any(map(_shaped, text))
               or any(not ch.isspace() and not _unseen(ch) and system.has(ch) for ch in set(text)
                      if _face_for(ch, style.family, style.weight, style.slanted, east_asian, False) is None)
               for text, style in pieces)


def _base(family, weight, slanted, em):
    """The face that gives a text its height."""
    faces = _fonts.find(family)
    if isinstance(faces, str):
        return _system().face(faces, weight, slanted, em)
    return _pick(faces, weight, slanted) if faces else _NoFace()


# ── Drawing ───────────────────────────────────────────────────────────

def _number(value):
    return f"{value:.4f}".rstrip("0").rstrip(".")


class _Drawing:
    """An SVG file with one path for each character, as Pango's has."""

    def __init__(self, em):
        self.em = em
        self.parts = []

    def path(self, d, color, opacity=1.0, transform=""):
        move = f' transform="{transform}"' if transform else ""
        self.parts.append(f'<path d="{d}"{move} fill="{color}" fill-rule="nonzero" '
                          f'fill-opacity="{_number(opacity)}" stroke="none"/>')

    def box(self, x0, y0, x1, y1, color, opacity=1.0):
        n = _number
        self.path(f"M{n(x0)} {n(y0)}H{n(x1)}V{n(y1)}H{n(x0)}Z", color, opacity)

    def line(self, items, x, y, room=0.0, top=0.0, bottom=0.0):
        """Draws a line of characters from x on, with its baseline at y, and
        returns where it ends. `room` is added after each space."""
        rules = _Rules(self)
        if items:
            items[-1].width -= items[-1].style.spacing / 2
        position = 0
        while position < len(items):
            style = items[position].style
            end = position
            while end < len(items) and items[end].style is style:
                end += 1
            run = items[position:end]
            position = end
            start, places = x, []
            for item in run:
                x += item.kern
                places.append(x)
                x += item.width + (room if item.ch == " " or (room and _wide(item.ch)) else 0)
            up = y - style.rise
            if style.back:
                self.box(start, y - top, x, y + bottom, style.back, style.back_opacity)
            for item, place in zip(run, places):
                if item.path:
                    n = _number
                    self.path(item.path, style.color, style.opacity,
                              f"translate({n(place + item.dx)},{n(up - item.dy)}) "
                              f"scale({item.scale:.6f},{-item.scale:.6f})")
            rules.after(run, start, x, up)
        rules.finish()
        return x

    def save(self, file_name, width, height):
        folder = os.path.dirname(str(file_name))
        if folder:
            os.makedirs(folder, exist_ok=True)
        # manim uses a drawing it finds under this name again: half of one, of
        # a render that was stopped, mustn't get there.
        part = f"{file_name}.part"
        with open(part, "w", encoding="utf-8") as f:
            f.write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
                    f'viewBox="0 0 {width} {height}">{"".join(self.parts)}</svg>')
        os.replace(part, file_name)
        return str(file_name)


class _Rules:
    """The lines under, over and through the words. Pango draws them once the
    text after them is drawn, and manim counts the parts in that order."""

    KINDS = ("under", "over", "struck")

    def __init__(self, drawing):
        self.drawing = drawing
        self.open = {}  # kind: (what, x0, x1, y, thickness, color, opacity)

    def after(self, run, x0, x1, y):
        style, face = run[0].style, next((i.face for i in run if i.face), None)
        for kind in self.KINDS:
            what = getattr(style, kind)
            if not what or face is None:
                self.close(kind)
                continue
            size = self.drawing.em * style.size
            below, thick = face.underline
            if kind == "under":
                at = y + below * size
                if what == "low":
                    at = y + thick * size + max(-_bottom(i.path) * i.scale for i in run if i.path)
            elif kind == "over":
                at = y - face.ascent * size
            else:
                at = y - face.ascent / 3 * size
            color = getattr(style, kind + "_color") or style.color
            new = [what, x0, x1, at, thick * size, color, style.opacity]
            old = self.open.get(kind)
            if old and old[0] == what and abs(old[3] - at) < 1e-6 and old[4:] == new[4:]:
                old[2] = x1
            else:
                self.close(kind)
                self.open[kind] = new

    def close(self, kind):
        rule = self.open.pop(kind, None)
        if rule is None:
            return
        what, x0, x1, y, thick, color, opacity = rule
        if what == "error":
            self._wave(x0, x1, y, thick, color, opacity)
            return
        if what == "double":
            self.drawing.box(x0, y + 2 * thick, x1, y + 3 * thick, color, opacity)
        self.drawing.box(x0, y, x1, y + thick, color, opacity)

    def _wave(self, x0, x1, y, thick, color, opacity):
        step = 2 * thick
        count = max(int((x1 - x0) / step), 1)
        step = (x1 - x0) / count
        points = [(x0 + i * step, y + (i % 2) * 2 * thick) for i in range(count + 1)]
        points += [(px, py + thick) for px, py in reversed(points)]
        self.drawing.path("M" + "L".join(f"{_number(px)} {_number(py)}" for px, py in points) + "Z", color, opacity)

    def finish(self):
        for kind in self.KINDS:
            self.close(kind)


def _bottom(path):
    from fontTools.pens.boundsPen import BoundsPen
    from fontTools.svgLib.path import parse_path
    pen = BoundsPen(None)
    parse_path(path, pen)
    return pen.bounds[1] if pen.bounds else 0


# ── Text ──────────────────────────────────────────────────────────────

_WEIGHTS = {"thin": 100, "ultralight": 200, "extralight": 200, "light": 300, "semilight": 350, "demilight": 350,
            "book": 380, "normal": 400, "regular": 400, "medium": 500, "semibold": 600, "demibold": 600,
            "bold": 700, "ultrabold": 800, "extrabold": 800, "heavy": 900, "black": 900, "ultraheavy": 1000,
            "ultrablack": 1000, "extrablack": 1000}


def _weight(name, usual=400):
    name = str(name).strip().lower().replace("-", "").replace("_", "")
    return int(name) if name.isdigit() else _WEIGHTS.get(name, usual)


def _slanted(name):
    return str(name).strip().lower() in ("italic", "oblique")


def _color(name, usual="#ffffff"):
    name = str(name or "").strip()
    if re.fullmatch(r"#[0-9a-fA-F]{6}", name):
        return name
    if re.fullmatch(r"#[0-9a-fA-F]{8}", name):
        return name[:7]
    if re.fullmatch(r"#[0-9a-fA-F]{12}", name):  # X11 has four digits a colour
        return "#" + name[1:3] + name[5:7] + name[9:11]
    try:
        from PIL import ImageColor
        return "#%02x%02x%02x" % ImageColor.getrgb(name.lower().replace(" ", ""))[:3]
    except Exception:
        return usual


def text2svg(settings, size, line_spacing, disable_liga, file_name, START_X, START_Y, width, height, orig_text,
             pango_width=None):
    """Draws a Text: pieces that say which characters they are, their line and
    their looks."""
    em = float(size) * PX
    east_asian = _east_asian_first(orig_text)
    drawing = _Drawing(em)
    lines = {}
    for setting in settings:
        style = _Style(family=setting.font or "", weight=_weight(setting.weight), slanted=_slanted(setting.slant),
                       color=_color(setting.color))
        piece = orig_text[setting.start:setting.end].replace("\n", " ")
        lines.setdefault(setting.line_num, []).append((piece, style))
    # One baseline for all fonts on a line.
    ascent = _base(settings[0].font if settings else "", 400, False, em).ascent * em
    for number, pieces in lines.items():
        if _for_system(pieces, east_asian):
            items = _system().lines(pieces, em, east_asian)[0][0]
        else:
            items = _line(pieces, em, east_asian)
        drawing.line(items, START_X, START_Y + line_spacing * number + ascent)
    _tell_missing()
    return drawing.save(file_name, width, height)


# ── MarkupText ────────────────────────────────────────────────────────

_SIZES = {"xx-small": 1.2 ** -3, "x-small": 1.2 ** -2, "small": 1 / 1.2, "medium": 1.0, "large": 1.2,
          "x-large": 1.2 ** 2, "xx-large": 1.2 ** 3}


def _length(value, em):
    """A length of Pango's: in 1024ths of a pixel, or "5pt"."""
    try:
        return float(value[:-2]) if str(value).endswith("pt") else float(value) / 1024
    except ValueError:
        return 0.0


def _share(value):
    """An opacity: "50%", or a part of 65535."""
    try:
        share = float(value[:-1]) / 100 if str(value).endswith("%") else float(value) / 65535
    except ValueError:
        return 1.0
    return min(max(share, 0.0), 1.0)


def _sized(style, value, em):
    value = str(value).strip().lower()
    if value in _SIZES:
        return _SIZES[value]
    if value in ("larger", "smaller"):
        return style.size * (1.2 if value == "larger" else 1 / 1.2)
    try:
        if value.endswith("%"):
            return style.size * float(value[:-1]) / 100
        points = float(value[:-2]) if value.endswith("pt") else float(value) / 1024
        return points * PX / em
    except ValueError:
        return style.size


def _shift(style, up):
    size, offset = _base(style.family, style.weight, style.slanted, 1000).shifted(up)
    return dataclasses.replace(style, size=style.size * size, raised=style.raised + offset * style.size)


def _tagged(style, tag, given, em):
    """The style inside a tag."""
    new = functools.partial(dataclasses.replace, style)
    simple = {"b": {"weight": 700}, "i": {"slanted": True}, "u": {"under": "single"}, "s": {"struck": True},
              "tt": {"family": "monospace"}, "big": {"size": style.size * 1.2}, "small": {"size": style.size / 1.2}}
    if tag in simple:
        return new(**simple[tag])
    if tag in ("sup", "sub"):
        return _shift(style, tag == "sup")
    if tag != "span":
        raise ValueError(f"unknown tag <{tag}>")
    for name, value in given.items():
        new = functools.partial(dataclasses.replace, style)
        low = value.strip().lower()
        if name in ("font", "font_desc"):
            style = _described(style, value, em)
        elif name in ("font_family", "face"):
            style = new(family=value.split(",")[0])
        elif name in ("size", "font_size"):
            style = new(size=_sized(style, value, em))
        elif name in ("weight", "font_weight"):
            style = new(weight=_weight(value, style.weight))
        elif name in ("style", "font_style"):
            style = new(slanted=_slanted(value))
        elif name in ("foreground", "fgcolor", "color"):
            style = new(color=_color(value, style.color))
        elif name in ("background", "bgcolor"):
            style = new(back=_color(value))
        elif name in ("alpha", "fgalpha"):
            style = new(opacity=_share(value))
        elif name in ("background_alpha", "bgalpha"):
            style = new(back_opacity=_share(value))
        elif name == "underline":
            style = new(under="" if low == "none" else low.replace("-line", ""))
        elif name == "underline_color":
            style = new(under_color=_color(value))
        elif name == "overline":
            style = new(over="" if low == "none" else low)
        elif name == "overline_color":
            style = new(over_color=_color(value))
        elif name == "strikethrough":
            style = new(struck=low in ("true", "t", "yes", "y", "1"))
        elif name == "strikethrough_color":
            style = new(struck_color=_color(value))
        elif name == "letter_spacing":
            style = new(spacing=_length(value, em))
        elif name == "rise" or (name == "baseline_shift" and low not in ("superscript", "subscript", "none")):
            style = new(rise=_length(value, em))
        elif name in ("baseline_shift", "font_scale") and low in ("superscript", "subscript"):
            shifted = _shift(style, low == "superscript")
            style = new(raised=shifted.raised) if name == "baseline_shift" else new(size=shifted.size)
    return style


def _described(style, value, em):
    """A font in words: "KaTeX_Main Bold Italic 20"."""
    words = value.replace(",", " ").split()
    changes = {}
    if words and re.fullmatch(r"[\d.]+(px)?", words[-1]):
        last = words.pop()
        changes["size"] = (float(last[:-2]) if last.endswith("px") else float(last) * PX) / em
    while words:
        word = words[-1].lower()
        if word in ("italic", "oblique", "roman"):
            changes.setdefault("slanted", word != "roman")
        elif word.replace("-", "") in _WEIGHTS:
            changes.setdefault("weight", _weight(word))
        else:
            break
        words.pop()
    if words:
        changes["family"] = " ".join(words)
    return dataclasses.replace(style, **changes)


def _pieces(markup, style, em):
    """The text of a markup in pieces, each with its style."""
    from xml.parsers import expat

    pieces, styles = [], [style]
    parser = expat.ParserCreate()
    parser.buffer_text = True

    def start(tag, given):
        styles.append(styles[-1] if tag == "markup" else _tagged(styles[-1], tag, given, em))

    parser.StartElementHandler = start
    parser.EndElementHandler = lambda tag: styles.pop()
    parser.CharacterDataHandler = lambda text: pieces.append((text, styles[-1]))
    parser.Parse(f"<markup>{markup}</markup>", True)
    return pieces


def _paragraphs(pieces):
    """The pieces of each line of a text as it is written."""
    paragraphs = [[]]
    for text, style in pieces:
        first, *others = text.split("\n")
        paragraphs[-1].append((first, style))
        paragraphs += [[(other, style)] for other in others]
    return paragraphs


def _lines(items, width):
    """Breaks the characters into lines where one would get longer than
    `width`."""
    lines, line, x, last = [], [], 0.0, None  # last: how much of the line may stay

    for item in items:
        before = line[-1] if line else None
        if before and (before.ch == " " or before.ch == "-" or
                       ((_wide(item.ch) or _wide(before.ch)) and item.ch not in "，。、；：？！）》」』】〉…"
                        and before.ch not in "（《「『【〈" and item.ch != " ")):
            last = len(line)
        x += item.kern + item.width
        line.append(item)
        if x > width and item.ch != " " and last:
            lines.append(line[:last])
            line, last = line[last:], None
            line[0].kern = 0
            x = sum(i.kern + i.width for i in line)
    return [*lines, line]


def markup2svg(text, font=None, slant="NORMAL", weight="NORMAL", size=1, _=None, disable_liga=False, file_name="",
               START_X=0, START_Y=0, width=600, height=400, *, justify=None, indent=None, line_spacing=None,
               alignment=None, pango_width=None):
    """Draws a MarkupText."""
    em = float(size) * PX
    usual = _Style(family=font or "", weight=_weight(weight), slanted=_slanted(slant))
    try:
        pieces = _pieces(str(text), usual, em)
    except Exception as e:
        # On other systems manim stops here. The words are worth more than
        # their looks.
        import html
        _warn("This MarkupText is drawn without its tags, there is a mistake in them (%s). "
              "&, < and > have to be written &amp;, &lt; and &gt;.", str(e).split(":")[0])
        pieces = [(html.unescape(re.sub(r"<[^<>]+>", "", str(text))), usual)]
        color = re.match(r'<span foreground="([^"]+)">', str(text))
        if color:
            pieces = [(pieces[0][0], dataclasses.replace(usual, color=_color(color[1])))]

    east_asian = _east_asian_first("".join(p for p, _style in pieces))
    pieces = [(p, dataclasses.replace(style, rise=style.rise + style.raised * em)) for p, style in pieces]
    base = _base(font, usual.weight, usual.slanted, em)
    limit = float(pango_width if pango_width is not None else width)
    drawing = _Drawing(em)
    y = float(START_Y)
    for paragraph in _paragraphs(pieces):
        by_system = _for_system(paragraph, east_asian)
        if by_system:
            lines = _system().lines(paragraph, em, east_asian, limit, justify)
        else:
            lines = [(line, False) for line in _lines(_line(paragraph, em, east_asian), limit)]
        for number, (line, from_right) in enumerate(lines, 1):
            ends = number == len(lines)
            top = max((i.face.ascent * em * i.style.size + i.style.rise for i in line if i.face),
                      default=base.ascent * em)
            bottom = max((i.face.descent * em * i.style.size - i.style.rise for i in line if i.face),
                         default=base.descent * em)
            while line and line[-1].ch == " " and not ends and not from_right:
                line.pop()
            free = limit - sum(i.kern + i.width for i in line)
            room = 0.0
            if justify and not ends and not by_system:
                gaps = sum(i.ch == " " or _wide(i.ch) for i in line[:-1])
                room = max(free, 0) / gaps if gaps else 0.0
            aligned = int(alignment or 0)
            if from_right and aligned != 1:
                aligned = 2 - aligned
            x = START_X + {1: free / 2, 2: free}.get(aligned, 0) + (indent or 0)
            drawing.line(line, x, y + top, room, top, bottom)
            y += (top + bottom) * (line_spacing or 1)
    _tell_missing()
    return drawing.save(file_name, width, height)


class _NoFace:
    ascent, descent = 0.8, 0.2

    def shifted(self, up):
        return 0.7, 0.4 if up else -0.14


# ── In manim ──────────────────────────────────────────────────────────

def _warn(message, *args):
    from manim import logger
    logger.warning(message, *args)


def _tell_missing():
    """Says once in a render which characters no font has."""
    new = sorted(_missing - _told)
    _missing.clear()
    if new:
        _told.update(new)
        _warn("No font here has %s, so there is a box instead.", " ".join(new))


def new_render():
    _told.clear()


def register_font(font_path):
    """Makes the fonts in a file known. True if there are any."""
    path = str(font_path)
    if path in _fonts.added:
        return True
    try:
        with open(path, "rb") as f:
            collection = f.read(4) == b"ttcf"
        if collection:
            from fontTools.ttLib import TTCollection
            faces = [_Face(path, font=font) for font in TTCollection(path, lazy=True).fonts]
        else:
            faces = [_Face(path)]
        faces[0].ascent, faces[0].cmap  # is it a font at all
    except Exception:
        return False
    _fonts.added[path] = faces
    _fonts.dates[path] = os.stat(path).st_mtime_ns
    for face in faces:
        _fonts.add(face)
    _face_for.cache_clear()
    return True


def unregister_font(font_path):
    _fonts.dates.pop(str(font_path), None)
    for face in _fonts.added.pop(str(font_path), ()):
        family = _fonts.families.get(face.family.lower(), [])
        if face in family:
            family.remove(face)
        if not family:
            _fonts.families.pop(face.family.lower(), None)
    _face_for.cache_clear()
    return True


class _Names(list):
    """The fonts there are. manim prints them all when a script asks for
    another: that would be the whole render log."""

    def __format__(self, spec):
        return "the app's fonts (Text.font_list() names them)"


def list_fonts():
    return _Names(_fonts.names())


def install(manim):
    """Puts this in the place of manimpango's drawing. Does nothing where that
    is the real Pango."""
    import manimpango
    from manim.mobject.text import text_mobject

    if not hasattr(manimpango, "_FONT_REGISTRY") or getattr(manimpango, "_ms_text", False):
        return
    _fonts.add_own()
    manimpango.text2svg = text2svg
    manimpango.register_font = register_font
    manimpango.unregister_font = unregister_font
    manimpango.list_fonts = list_fonts
    manimpango.MarkupUtils.text2svg = staticmethod(markup2svg)

    # A drawing is kept under a name made of the text and its style. It also
    # depends on this module and on the fonts there are.
    def with_fonts(original):
        @functools.wraps(original)
        def _text2hash(self, color):
            return f"{original(self, color)}-{_fonts.mark()}"
        return _text2hash

    for cls in (text_mobject.Text, text_mobject.MarkupText):
        cls._text2hash = with_fonts(cls._text2hash)
    manimpango._ms_text = True
