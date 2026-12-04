from __future__ import annotations

import io
from datetime import datetime, timezone
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from .zhongyu import CHINA_TZ

CANVAS_WIDTH = 1920
CANVAS_HEIGHT = 2184
BG_COLOR = (255, 253, 246)  # #FFFDF6 (matches Android Jiashu)
TEXT_COLOR = (36, 63, 52)  # #243F34 (matches Android Jiashu)
MUTED_COLOR = (100, 122, 112)

CANDIDATE_FONTS = (
    # Linux / Docker (fonts-noto-cjk / wqy)
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
    # Windows
    "C:/Windows/Fonts/msyh.ttc",
    "C:/Windows/Fonts/simhei.ttf",
    "C:/Windows/Fonts/simsun.ttc",
    # macOS
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
)


def _load_font(size: int, custom_path: str = "") -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    paths = ([custom_path] if custom_path else []) + list(CANDIDATE_FONTS)
    for path in paths:
        if path and Path(path).is_file():
            try:
                return ImageFont.truetype(path, size=size)
            except OSError:
                continue
    return ImageFont.load_default()


def _wrap_text(
    draw: ImageDraw.ImageDraw,
    text: str,
    font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    max_width: int,
) -> list[str]:
    lines: list[str] = []
    for paragraph in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if not paragraph:
            lines.append("")
            continue
        current = ""
        for ch in paragraph:
            candidate = current + ch
            bbox = draw.textbbox((0, 0), candidate, font=font)
            if bbox[2] - bbox[0] <= max_width or not current:
                current = candidate
            else:
                lines.append(current)
                current = ch
        if current:
            lines.append(current)
    return lines


def render_text_note(
    text: str,
    *,
    role: str = "dad",
    instant: datetime | None = None,
    font_path: str = "",
) -> bytes:
    """Render a text message into a 1920x2184 PNG matching Android Jiashu layout."""
    now = (instant or datetime.now(timezone.utc)).astimezone(CHINA_TZ)
    who = "妈妈" if role == "mom" else "爸爸"

    img = Image.new("RGB", (CANVAS_WIDTH, CANVAS_HEIGHT), BG_COLOR)
    draw = ImageDraw.Draw(img)

    header_font = _load_font(76, font_path)
    footer_font = _load_font(34, font_path)

    draw.text((140, 140), f"家书 · 来自{who}", fill=TEXT_COLOR, font=header_font)

    # Adapt body font size so both short notes and longer WeChat messages fit cleanly
    body_top = 360
    body_bottom = 1750
    max_width = 1640
    chosen_font = _load_font(70, font_path)
    chosen_lines: list[str] = []
    chosen_line_height = 112

    for size in (70, 58, 48, 40, 34):
        font = _load_font(size, font_path)
        line_height = int(size * 1.6)
        lines = _wrap_text(draw, text.strip(), font, max_width)
        if len(lines) * line_height <= (body_bottom - body_top) or size == 34:
            chosen_font = font
            chosen_lines = lines
            chosen_line_height = line_height
            break

    y = body_top
    for line in chosen_lines:
        if y + chosen_line_height > body_bottom:
            draw.text((140, y), "……（消息较长，已截断显示）", fill=MUTED_COLOR, font=footer_font)
            break
        draw.text((140, y), line, fill=TEXT_COLOR, font=chosen_font)
        y += chosen_line_height

    stamp = now.strftime("%Y-%m-%d %H:%M")
    draw.text((140, 1810), f"{stamp}（北京时间）", fill=TEXT_COLOR, font=footer_font)
    draw.text(
        (140, 1930),
        "可在本笔记续写，或在同一话题新建笔记；保存并同步。",
        fill=TEXT_COLOR,
        font=footer_font,
    )

    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def render_image_note(
    image_bytes: bytes,
    *,
    role: str = "dad",
    instant: datetime | None = None,
    font_path: str = "",
) -> bytes:
    """Render a WeChat image message onto a 1920x2184 PNG canvas."""
    now = (instant or datetime.now(timezone.utc)).astimezone(CHINA_TZ)
    who = "妈妈" if role == "mom" else "爸爸"

    canvas = Image.new("RGB", (CANVAS_WIDTH, CANVAS_HEIGHT), BG_COLOR)
    draw = ImageDraw.Draw(canvas)

    header_font = _load_font(64, font_path)
    footer_font = _load_font(34, font_path)

    draw.text((140, 100), f"家书 · 来自{who}", fill=TEXT_COLOR, font=header_font)

    with Image.open(io.BytesIO(image_bytes)) as src:
        src = src.convert("RGB")
        box_left, box_top = 100, 220
        box_w, box_h = CANVAS_WIDTH - 200, 1580
        scale = min(box_w / src.width, box_h / src.height, 1.0)
        new_w = max(1, int(src.width * scale))
        new_h = max(1, int(src.height * scale))
        resized = src.resize((new_w, new_h), Image.Resampling.LANCZOS)
        paste_x = box_left + (box_w - new_w) // 2
        paste_y = box_top + (box_h - new_h) // 2
        canvas.paste(resized, (paste_x, paste_y))

    stamp = now.strftime("%Y-%m-%d %H:%M")
    draw.text((140, 1860), f"{stamp}（北京时间）", fill=TEXT_COLOR, font=footer_font)
    draw.text(
        (140, 1960),
        "可在本笔记续写，或在同一话题新建笔记；保存并同步。",
        fill=TEXT_COLOR,
        font=footer_font,
    )

    buf = io.BytesIO()
    canvas.save(buf, format="PNG")
    return buf.getvalue()
