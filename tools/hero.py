"""Builds the README / Modrinth / CurseForge hero image (Pure Metal vs Vulkan vs OpenGL, with Sodium) from a screenshot and measured FPS.

Usage: python3 tools/hero.py <background.png> <out.png> <pmAvg> <pmLow> <vkAvg> <vkLow> <glAvg> <glLow> [footer]
  *Avg: average FPS, *Low: 1% low FPS, from the player benchmark (docs/BENCHMARKING.md).
Writes a 1920x1080 PNG; all bars are drawn to scale from zero."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gallery import (W, H, S, TEXT, TEXT2, BLUE, GREY, Image, ImageChops, ImageDraw, ICON, cover, shade, glass,
                     shadow, mask, px, rrect, text, text_mid, text_width, finish)

DIM = (168, 168, 178)
LOW_BAR = (110, 190, 255)


def hero(bg, out, pm, vk, gl, foot):
    img = cover(Image.open(bg).convert("RGB"), px(W), px(H))
    img = shade(img, [(0, 150), (300, 70), (700, 110), (H, 200)])

    # Header: icon + title, centred.
    d = ImageDraw.Draw(img, "RGBA")
    title = "Pure Metal"
    tw = text_width(d, title, 64, "Bold")
    x0 = (W - (96 + 24 + tw)) / 2
    icon = Image.open(ICON).convert("RGBA").resize((px(96), px(96)), Image.LANCZOS)
    shadow(img, (x0, 54, x0 + 96, 150), 22, blur=12, dy=5, alpha=140)
    img.paste(icon, (px(x0), px(54)), ImageChops.multiply(icon.getchannel("A"), mask(icon.size, 22)))
    d = ImageDraw.Draw(img, "RGBA")
    text_mid(d, x0 + 96 + 24, 102, title, 64, "Bold", TEXT)
    text_mid(d, W / 2, 186, "Native Metal renderer for Minecraft  ·  All three with Sodium", 28, "Regular", (225, 225, 232), "m")

    # Panel with three columns: Pure Metal wide and bright, then Vulkan, then OpenGL dimmest.
    top, bot = 250, 810
    d = glass(img, (150, top, W - 150, bot), 36, opacity=0.55)
    # (label, values, label colour, number colour, left, right, number size, avg bar, low bar)
    cols = [("PURE METAL", pm, BLUE, TEXT, 150, 900, 190, BLUE, LOW_BAR),
            ("VULKAN", vk, (210, 210, 218), (222, 222, 230), 900, 1335, 120, (185, 185, 195), (150, 150, 162)),
            ("OPENGL", gl, (166, 166, 175), (166, 166, 175), 1335, W - 150, 120, (118, 118, 128), (95, 95, 106))]
    rrect(d, (900, top + 60, 901, bot - 60), 0, fill=(255, 255, 255, 40))
    rrect(d, (1335, top + 60, 1336, bot - 60), 0, fill=(255, 255, 255, 40))
    scale_max = max(pm[0], vk[0], gl[0])
    for label, (avg, low), lc, nc, a, b, size, ca, cl in cols:
        main = size > 150
        cx = (a + b) / 2
        text_mid(d, cx, top + 100, label, 26 if main else 22, "Semibold", lc, "m")
        num = f"{avg:.0f}"
        nw = text_width(d, num, size, "Bold")
        unit = 40 if main else 28
        uw = text_width(d, "FPS", unit, "Semibold")
        nx = cx - (nw + 14 + uw) / 2
        base = top + 330 if main else top + 300
        text(d, (nx, base), num, size, "Bold", nc)
        text(d, (nx + nw + 14, base), "FPS", unit, "Semibold", nc)

        # Two bars to scale (zero based): average and 1% low.
        bw = (b - a) - (140 if main else 90)
        bx = cx - bw / 2
        for i, (val, name, col) in enumerate(((avg, "average", ca), (low, "1% low", cl))):
            y = top + 420 + i * 70
            rrect(d, (bx, y, bx + bw, y + 14), 7, fill=(255, 255, 255, 28))
            rrect(d, (bx, y, bx + max(14, bw * val / scale_max), y + 14), 7, fill=col)
            text(d, (bx, y - 10), name, 20, "Regular", TEXT2 if label != "OPENGL" else (166, 166, 175))
            text(d, (bx + bw, y - 10), f"{val:.0f} FPS", 20, "Semibold", nc, "rs")

    # Gains in one line, the largest first.
    # Callout: white text, only the multipliers in blue; centred between the card and the footer.
    white, blue = (240, 240, 245), (110, 185, 255)
    parts = [(f"{pm[1] / vk[1]:.1f}×", blue), (" the 1% low FPS of Vulkan", white), ("   ·   ", (150, 150, 160)),
             (f"{pm[0] / gl[0]:.1f}×", blue), (" the average FPS of OpenGL", white)]
    x = W / 2 - sum(text_width(d, s, 34, "Semibold") for s, _ in parts) / 2
    for s, c in parts:
        text_mid(d, x, 905, s, 34, "Semibold", c)
        x += text_width(d, s, 34, "Semibold")
    # Footer: test conditions, with "Higher is better" set apart above them.
    text_mid(d, W / 2, H - 72, "Higher is better", 20, "Semibold", (205, 205, 212), "m")
    text_mid(d, W / 2, H - 40, foot, 20, "Regular", (205, 205, 212), "m")
    finish(img).save(out)


if __name__ == "__main__":
    a = sys.argv
    f = [float(v) for v in a[3:9]]
    foot = a[9] if len(a) > 9 else ("MacBook Air M5  ·  2940×1846  ·  Minecraft 26.4  ·  Render distance 16  ·  "
                                    "VSync off  ·  Default settings  ·  Same flight route")
    hero(a[1], a[2], (f[0], f[1]), (f[2], f[3]), (f[4], f[5]), foot)
