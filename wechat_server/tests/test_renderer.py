from __future__ import annotations

import io

import pytest
from PIL import Image, ImageFont

from app.renderer import (
    CANVAS_HEIGHT,
    CANVAS_WIDTH,
    FontNotFoundError,
    _font_supports_cjk,
    detect_cjk_font,
    render_image_note,
    render_text_note,
)


def test_default_pillow_font_is_rejected_as_non_cjk() -> None:
    default_font = ImageFont.load_default()
    assert _font_supports_cjk(default_font) is False  # type: ignore[arg-type]


def test_detect_cjk_font_finds_valid_chinese_font() -> None:
    found = detect_cjk_font()
    assert found is not None
    path, idx = found
    font = ImageFont.truetype(path, size=48, index=idx)
    assert _font_supports_cjk(font) is True


def test_render_text_note_produces_exact_canvas_png() -> None:
    png = render_text_note("周六一起去公园散步，记得带水杯。\n晚上吃饺子！", role="mom")
    assert png.startswith(b"\x89PNG\r\n\x1a\n")
    with Image.open(io.BytesIO(png)) as img:
        assert img.size == (CANVAS_WIDTH, CANVAS_HEIGHT)


def test_render_text_note_supports_custom_signature() -> None:
    png = render_text_note("记得多喝热水", role="爷爷")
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


def test_missing_cjk_font_raises_clear_error(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr("app.renderer.detect_cjk_font", lambda custom_path="": None)
    with pytest.raises(FontNotFoundError):
        render_text_note("测试消息", role="dad")
