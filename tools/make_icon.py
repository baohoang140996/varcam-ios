"""Vẽ icon app VAR Cam (1024×1024, không trong suốt — iOS tự bo góc).

    python tools/make_icon.py
Ra file: VarCam/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
"""
import os

from PIL import Image, ImageDraw, ImageFilter, ImageFont

S = 1024
HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "VarCam", "Assets.xcassets", "AppIcon.appiconset", "AppIcon-1024.png")
FONT_BOLD = r"C:\Windows\Fonts\segoeuib.ttf"
FONT_SEMI = r"C:\Windows\Fonts\seguisb.ttf"

GOLD = (244, 183, 64)
GOLD_DARK = (26, 19, 0)
RED = (255, 51, 71)
WHITE = (233, 238, 244)


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def main():
    img = Image.new("RGB", (S, S))
    px = img.load()
    # Nền than chì xanh, sáng nhẹ ở giữa trên
    c0, c1 = (30, 40, 54), (6, 8, 12)
    for y in range(S):
        for x in range(S):
            d = ((x - S * 0.5) ** 2 + (y - S * 0.38) ** 2) ** 0.5 / (S * 0.78)
            px[x, y] = lerp(c0, c1, min(1.0, d))
    d = ImageDraw.Draw(img)

    # Khung ngắm 4 góc (biểu tượng camera)
    m, L, w = 150, 150, 26
    for (cx, cy, sx, sy) in [(m, m, 1, 1), (S - m, m, -1, 1), (m, S - m, 1, -1), (S - m, S - m, -1, -1)]:
        d.rounded_rectangle([min(cx, cx + sx * L), min(cy, cy + sy * w) - (0 if sy > 0 else 0),
                             max(cx, cx + sx * L), max(cy, cy + sy * w)], radius=w // 2, fill=GOLD)
        d.rounded_rectangle([min(cx, cx + sx * w), min(cy, cy + sy * L),
                             max(cx, cx + sx * w), max(cy, cy + sy * L)], radius=w // 2, fill=GOLD)

    # Bóng mờ dưới khối VAR
    shadow = Image.new("L", (S, S), 0)
    sd = ImageDraw.Draw(shadow)
    bx0, by0, bx1, by1 = 230, 370, 794, 650
    sd.rounded_rectangle([bx0 + 6, by0 + 26, bx1 + 6, by1 + 26], radius=70, fill=170)
    shadow = shadow.filter(ImageFilter.GaussianBlur(28))
    img.paste((0, 0, 0), mask=shadow)
    d = ImageDraw.Draw(img)

    # Khối vàng "VAR"
    d.rounded_rectangle([bx0, by0, bx1, by1], radius=70, fill=GOLD)
    f = ImageFont.truetype(FONT_BOLD, 250)
    tw = d.textlength("VAR", font=f)
    asc, desc = f.getmetrics()
    d.text(((S - tw) / 2, (by0 + by1) / 2 - (asc + desc) / 2 + 6), "VAR", font=f, fill=GOLD_DARK)

    # Chấm REC đỏ + "CAM"
    f2 = ImageFont.truetype(FONT_SEMI, 118)
    label = "CAM"
    spacing = 26
    widths = [d.textlength(ch, font=f2) for ch in label]
    total = sum(widths) + spacing * (len(label) - 1)
    dot_r, gap = 30, 34
    x = (S - (total + dot_r * 2 + gap)) / 2
    y = 700
    d.ellipse([x, y + 46, x + dot_r * 2, y + 46 + dot_r * 2], fill=RED)
    x += dot_r * 2 + gap
    for ch, cw in zip(label, widths):
        d.text((x, y), ch, font=f2, fill=WHITE)
        x += cw + spacing

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    img.save(OUT, "PNG")
    print("saved", os.path.abspath(OUT))


if __name__ == "__main__":
    main()
