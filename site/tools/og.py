#!/usr/bin/env python3
"""Social card (1200x630) for the site: public/img/og.jpg. Run from site/."""
from PIL import Image, ImageDraw, ImageFont

W, H = 1200, 630
ROUNDED = "/System/Library/Fonts/SFNSRounded.ttf"


def font(size, weight):
    f = ImageFont.truetype(ROUNDED, size)
    f.set_variation_by_axes([400, weight])  # GRAD, Weight
    return f


def rounded(im, r):
    mask = Image.new("L", im.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, im.width - 1, im.height - 1), r, fill=255)
    im = im.convert("RGBA")
    im.putalpha(mask)
    return im


bg = Image.new("RGB", (W, H))
px = bg.load()
for y in range(H):
    for x in range(W):
        t = min(1, (x / W) * 0.55 + (1 - y / H) * 0.45)
        px[x, y] = (int(11 + 28 * t), int(14 + 29 * t), int(36 + 68 * t))
d = ImageDraw.Draw(bg)
icon = Image.open("public/img/icon-180.png").convert("RGBA").resize((64, 64))
bg.paste(icon, (64, 56), icon)
d.text((142, 64), "TodayFlow", font=font(40, 800), fill="#EEF0FF")
y = 168
for line in ["Anything you copy,", "drop or share", "becomes a task", "for today."]:
    d.text((64, y), line, font=font(58, 860), fill="#FFFFFF")
    y += 68
d.text((64, y + 24), "Task manager for Mac and iPhone. Free.", font=font(27, 500), fill="#A9B0D6")

mac = Image.open("public/img/mac/today-1.png")
mac = rounded(mac.resize((int(mac.width * 520 / mac.height), 520)), 14)
phone = Image.open("public/shots/iphone-today-light.jpg")
phone = rounded(phone.resize((218, int(phone.height * 218 / phone.width))), 32)
frame = Image.new("RGBA", (phone.width + 18, phone.height + 18), (0, 0, 0, 0))
ImageDraw.Draw(frame).rounded_rectangle((0, 0, frame.width - 1, frame.height - 1), 40, fill="#05060F")
frame.paste(phone, (9, 9), phone)
bg.paste(mac, (690, 70), mac)
bg.paste(frame, (940, 150), frame)
bg.save("public/img/og.jpg", quality=88)
print("wrote public/img/og.jpg", bg.size)
