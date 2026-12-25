"""Makes PunkTest.woff2, the font of the [fonts] fixture (#366): every
letter and digit is the same wide box, so a test can tell it from any
other font by the width of a word. Needs fontTools and brotli
(`pip install fonttools brotli`); the font is checked in, so the tests
don't run this."""

import os
import string

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen

chars = string.ascii_letters + string.digits
names = [".notdef", "space"] + [f"g{ord(c)}" for c in chars]


def box(width):
    pen = TTGlyphPen(None)
    if width:
        pen.moveTo((50, 0))
        pen.lineTo((50, 700))
        pen.lineTo((width - 50, 700))
        pen.lineTo((width - 50, 0))
        pen.closePath()
    return pen.glyph()


fb = FontBuilder(1000, isTTF=True)
fb.setupGlyphOrder(names)
fb.setupCharacterMap({32: "space", **{ord(c): f"g{ord(c)}" for c in chars}})
fb.setupGlyf({".notdef": box(1000), "space": box(0), **{f"g{ord(c)}": box(1000) for c in chars}})
fb.setupHorizontalMetrics({n: (500 if n == "space" else 1000, 0) for n in names})
fb.setupHorizontalHeader(ascent=800, descent=-200)
fb.setupNameTable({"familyName": "Punk Test", "styleName": "Regular"})
fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
fb.setupPost()
fb.font.flavor = "woff2"
fb.save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "PunkTest.woff2"))
