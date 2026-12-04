from __future__ import annotations

import io

from PIL import Image

from app.renderer import CANVAS_HEIGHT, CANVAS_WIDTH, render_image_note, render_text_note


def test_render_text_note_produces_exact_canvas_png() -> None:
    png = render_text_note("周六一起去公园散步，记得带水杯。\n晚上吃饺子！", role="mom")
    assert png.startswith(b"\x89PNG\r\n\x1a\n")
    with Image.open(io.BytesIO(png)) as img:
        assert img.size == (CANVAS_WIDTH, CANVAS_HEIGHT)


def test_render_image_note_scales_into_canvas() -> None:
    sample = Image.new("RGB", (800, 600), (80, 140, 200))
    buf = io.BytesIO()
    sample.save(buf, format="JPEG")

    png = render_image_note(buf.getvalue(), role="dad")
    assert png.startswith(b"\x89PNG\r\n\x1a\n")
    with Image.open(io.BytesIO(png)) as img:
        assert img.size == (CANVAS_WIDTH, CANVAS_HEIGHT)
