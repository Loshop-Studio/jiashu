from __future__ import annotations

import functools
import io
import shutil
import subprocess
from datetime import datetime, timezone
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from .zhongyu import CHINA_TZ, display_signature

CANVAS_WIDTH = 1920
CANVAS_HEIGHT = 2184
BG_COLOR = (255, 253, 246)  # #FFFDF6 (matches Android Jiashu)
TEXT_COLOR = (36, 63, 52)  # #243F34 (matches Android Jiashu)
MUTED_COLOR = (100, 122, 112)

BUNDLED_FONTS_DIR = Path(__file__).resolve().parent / "fonts"

CANDIDATE_FONTS = (
    # Linux / Docker (WenQuanYi / Noto CJK / Source Han / ARPHIC / Droid)
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
    "/usr/share/fonts/wqy-zenhei/wqy-zenhei.ttc",
    "/usr/share/fonts/wqy-microhei/wqy-microhei.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Medium.ttc",
    "/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
    "/usr/share/fonts/truetype/arphic/uming.ttc",
    # Windows
    "C:/Windows/Fonts/msyh.ttc",
    "C:/Windows/Fonts/simhei.ttf",
    "C:/Windows/Fonts/simsun.ttc",
    # macOS
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
)

LINUX_FONT_SCAN_DIRS = (
    Path("/usr/share/fonts"),
    Path("/usr/local/share/fonts"),
)

CJK_FONT_HINTS = (
    "cjk",
    "wqy",
    "zenhei",
    "microhei",
    "sourcehan",
    "pingfang",
    "msyh",
    "simhei",
    "simsun",
    "heiti",
    "songti",
    "kaiti",
    "yahei",
    "hans",
    "sc",
    "zh",
    "cn",
    "droidsansfallback",
    "uming",
    "ukai",
)


class FontNotFoundError(RuntimeError):
    """Raised when no Chinese-capable TrueType/OpenType font is available."""


def _glyph_bitmap(font: ImageFont.FreeTypeFont, ch: str) -> bytes:
    canvas = Image.new("L", (48, 48), 0)
    draw = ImageDraw.Draw(canvas)
    draw.text((4, 4), ch, fill=255, font=font)
    return canvas.tobytes()


def _font_supports_cjk(font: ImageFont.FreeTypeFont) -> bool:
    """Verify the font actually renders distinct Chinese glyphs (not tofu boxes)."""
    try:
        bm_jia = _glyph_bitmap(font, "家")
        bm_shu = _glyph_bitmap(font, "书")
        bm_de = _glyph_bitmap(font, "的")
        bm_missing = _glyph_bitmap(font, "\ue000")
    except Exception:
        return False
    # If all glyphs are empty or identical to each other / missing glyph, it lacks CJK support.
    if not any(bm_jia) or not any(bm_shu):
        return False
    if bm_jia == bm_shu or bm_jia == bm_de or bm_shu == bm_de:
        return False
    if bm_jia == bm_missing and bm_shu == bm_missing:
        return False
    return True


def _pick_ttc_index(path: str) -> int:
    """For .ttc font collections (like NotoSansCJK), prefer the Simplified Chinese face."""
    if not path.lower().endswith(".ttc"):
        return 0
    best_index = 0
    for idx in range(12):
        try:
            font = ImageFont.truetype(path, size=32, index=idx)
        except OSError:
            break
        family, style = font.getname()
        full = f"{family} {style}".lower()
        if any(tag in full for tag in (" sc", "hans", "简体", "cn", "zh")):
            if "bold" not in full and "light" not in full:
                return idx
            best_index = idx
    return best_index


def _iter_candidate_font_paths(custom_path: str = "") -> list[str]:
    seen: set[str] = set()
    result: list[str] = []

    def add(p: str) -> None:
        if p and p not in seen and Path(p).is_file():
            seen.add(p)
            result.append(p)

    # 1. Explicit user FONT_PATH
    if custom_path:
        add(custom_path)

    # 2. Bundled fonts inside app/fonts/
    if BUNDLED_FONTS_DIR.is_dir():
        for ext in ("*.ttf", "*.otf", "*.ttc"):
            for p in sorted(BUNDLED_FONTS_DIR.glob(ext)):
                add(str(p))

    # 3. Well-known static paths
    for p in CANDIDATE_FONTS:
        add(p)

    # 4. Ask fontconfig (Linux/Docker) for Chinese fonts
    if shutil.which("fc-list"):
        try:
            proc = subprocess.run(
                ["fc-list", ":lang=zh", "-f", "%{file}\n"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    add(line.strip())
        except Exception:
            pass

    # 5. Recursive scan of standard Linux font directories
    for root in LINUX_FONT_SCAN_DIRS:
        if not root.is_dir():
            continue
        matched: list[Path] = []
        others: list[Path] = []
        for ext in ("*.ttc", "*.ttf", "*.otf"):
            for p in root.rglob(ext):
                name_low = str(p).lower()
                if any(hint in name_low for hint in CJK_FONT_HINTS):
                    matched.append(p)
                else:
                    others.append(p)
        for p in sorted(matched) + sorted(others):
            add(str(p))

    return result


@functools.lru_cache(maxsize=8)
def detect_cjk_font(custom_path: str = "") -> tuple[str, int] | None:
    """Locate and validate a Chinese-capable font. Returns (path, face_index) or None."""
    for path in _iter_candidate_font_paths(custom_path):
        idx = _pick_ttc_index(path)
        try:
            probe = ImageFont.truetype(path, size=36, index=idx)
        except OSError:
            continue
        if _font_supports_cjk(probe):
            return (path, idx)
    return None


def require_cjk_font(custom_path: str = "") -> tuple[str, int]:
    found = detect_cjk_font(custom_path)
    if found is None:
        raise FontNotFoundError(
            "服务器缺少中文字体，无法生成清晰笔记正文。"
            "请在服务器执行 `apt-get update && apt-get install -y fonts-wqy-zenhei fontconfig` "
            "或在 .env 中设置 FONT_PATH 指向中文字体文件（.ttf/.ttc/.otf）。"
        )
    return found


def _load_font(size: int, custom_path: str = "") -> ImageFont.FreeTypeFont:
    path, idx = require_cjk_font(custom_path)
    return ImageFont.truetype(path, size=size, index=idx)


def _wrap_text(
    draw: ImageDraw.ImageDraw,
    text: str,
    font: ImageFont.FreeTypeFont,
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


def _ensure_signed_body(who: str, text: str) -> str:
    clean = text.strip()
    if not clean:
        return f"{who}："
    for sep in ("：", ":"):
        if clean.startswith(f"{who}{sep}"):
            return clean
    return f"{who}：{clean}"


def render_text_note(
    text: str,
    *,
    role: str = "dad",
    instant: datetime | None = None,
    font_path: str = "",
) -> bytes:
    """Render a text message into a 1920x2184 PNG matching Android Jiashu layout."""
    now = (instant or datetime.now(timezone.utc)).astimezone(CHINA_TZ)
    who = display_signature(role)
    signed_body = _ensure_signed_body(who, text)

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
        lines = _wrap_text(draw, signed_body, font, max_width)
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
    draw.text((140, 1810), f"{stamp}（北京时间） · 署名：{who}", fill=TEXT_COLOR, font=footer_font)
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
    who = display_signature(role)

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
    draw.text((140, 1860), f"{stamp}（北京时间） · 署名：{who}", fill=TEXT_COLOR, font=footer_font)
    draw.text(
        (140, 1960),
        "可在本笔记续写，或在同一话题新建笔记；保存并同步。",
        fill=TEXT_COLOR,
        font=footer_font,
    )

    buf = io.BytesIO()
    canvas.save(buf, format="PNG")
    return buf.getvalue()
