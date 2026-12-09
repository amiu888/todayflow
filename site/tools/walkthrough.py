#!/usr/bin/env python3
"""Build a step-by-step walkthrough video from real app screenshots.

    python3 site/tools/walkthrough.py spec.json

spec.json: {"out": "public/clips/x.mp4", "shots": "<folder>", "steps": [
  {"shot": "a.png", "caption": "…", "ring": [x, y, w, h], "masks": [{"box": [x,y,w,h], "text": "…", "align": "right"}]},
  {"text": "lines of a file or terminal", "title": "Terminal", "caption": "…"} ]}
Each step is held for a few seconds and cross-faded into the next. The poster
(<out>.jpg) is the last step. Screens are never upscaled past 2x.
"""
import json, subprocess, sys, tempfile
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter, ImageFont

W, H = 1280, 800
NIGHT, INK2, PAPER, MUTED, BLUE, VIOLET = "#0B0E24", "#171B3D", "#F6F7FB", "#A9B0D6", "#5B7CFA", "#8B6CF7"
HOLD, FADE = 3.6, 0.45


def font(size, weight=500, rounded=False, mono=False):
    if mono:
        return ImageFont.truetype("/System/Library/Fonts/SFNSMono.ttf", size)
    f = ImageFont.truetype("/System/Library/Fonts/SFNSRounded.ttf" if rounded else "/System/Library/Fonts/SFNS.ttf", size)
    try:
        axes = f.get_variation_axes()
        vals = []
        for a in axes:
            name = a["name"] if isinstance(a["name"], str) else a["name"].decode()
            vals.append(weight if name.lower().startswith("weight") else a["default"])
        f.set_variation_by_axes(vals)
    except Exception:
        pass
    return f


def backdrop():
    im = Image.new("RGB", (W, H), NIGHT)
    glow = Image.new("RGB", (W, H), NIGHT)
    d = ImageDraw.Draw(glow)
    d.ellipse([-200, -380, 760, 420], fill="#1B2260")
    d.ellipse([760, 380, 1560, 1100], fill="#241A55")
    return Image.blend(im, glow.filter(ImageFilter.GaussianBlur(160)), 0.9)


def wrap(draw, text, f, width):
    lines, cur = [], ""
    for word in text.split():
        trial = (cur + " " + word).strip()
        if draw.textlength(trial, font=f) <= width:
            cur = trial
        else:
            lines.append(cur)
            cur = word
    lines.append(cur)
    return lines


def text_panel(step):
    """A plain panel showing a file or terminal text (not a screenshot)."""
    lines = step["text"].split("\n")
    f = font(17, mono=True)
    pad, lh = 28, 26
    w = min(1000, max(520, int(max(ImageDraw.Draw(Image.new("RGB", (1, 1))).textlength(l, font=f) for l in lines)) + 2 * pad))
    h = 44 + len(lines) * lh + pad
    im = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.rounded_rectangle([0, 0, w - 1, h - 1], 12, fill="#10132E", outline="#2B3166")
    d.rounded_rectangle([0, 0, w - 1, 40], 12, fill="#1A1F47")
    d.rectangle([0, 28, w - 1, 40], fill="#1A1F47")
    d.text((w // 2, 20), step.get("title", ""), font=font(14, 600), fill=MUTED, anchor="mm")
    y = 52
    for l in lines:
        color = "#7FE3B0" if l.startswith("$ ") else ("#8FA2FF" if l.startswith("#") else "#E6E9FF")
        d.text((pad, y), l, font=f, fill=color)
        y += lh
    return im


def frame(step, index, total, shots):
    im = backdrop().convert("RGBA")
    d = ImageDraw.Draw(im)
    area_h = H - 170
    if "shot" in step:
        shot = Image.open(shots / step["shot"]).convert("RGBA")
        sd = ImageDraw.Draw(shot)
        for m in step.get("masks", []):
            x, y, w, h = m["box"]
            bg = shot.getpixel((max(x - 6, 0), y + h // 2))
            sd.rectangle([x - 2, y - 2, x + w + 2, y + h + 2], fill=bg)
            f = font(m.get("size", 13), 400)
            if m.get("align") == "right":
                sd.text((x + w, y + h // 2), m["text"], font=f, fill=m.get("color", "#DADADA"), anchor="rm")
            else:
                sd.text((x, y + h // 2), m["text"], font=f, fill=m.get("color", "#9A9A9A"), anchor="lm")
        scale = min(2.0, (area_h - 40) / shot.height, (W - 160) / shot.width)
        scale = step.get("scale", scale)
    else:
        shot = text_panel(step)
        scale = min(1.0, (area_h - 40) / shot.height, (W - 160) / shot.width)
    size = (round(shot.width * scale), round(shot.height * scale))
    big = shot.resize(size, Image.LANCZOS)
    x0, y0 = (W - size[0]) // 2, 30 + (area_h - size[1]) // 2
    shadow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([x0, y0 + 14, x0 + size[0], y0 + size[1] + 14], 16, fill=(0, 0, 0, 150))
    im.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(22)))
    im.alpha_composite(big, (x0, y0))
    d = ImageDraw.Draw(im)
    if "ring" in step:
        x, y, w, h = [v * scale for v in step["ring"]]
        pad = 7
        box = [x0 + x - pad, y0 + y - pad, x0 + x + w + pad, y0 + y + h + pad]
        d.rounded_rectangle(box, 10, outline="#FFD24A", width=4)
    # Caption band
    d.rectangle([0, H - 150, W, H], fill=(11, 14, 36, 255))
    d.line([0, H - 150, W, H - 150], fill="#262C5E", width=1)
    label = f"Step {index + 1} of {total}"
    d.text((64, H - 118), label, font=font(17, 600), fill="#8FA2FF")
    f = font(27, 600, rounded=True)
    lines = wrap(d, step["caption"], f, W - 128)
    assert len(lines) <= 2, f"caption too long: {step['caption']}"
    y = H - 90
    for l in lines:
        d.text((64, y), l, font=f, fill=PAPER)
        y += 36
    return im.convert("RGB")


def main():
    spec_path = Path(sys.argv[1])
    spec = json.loads(spec_path.read_text())
    root = Path(__file__).resolve().parent.parent
    shots = Path(spec["shots"]).expanduser()
    if not shots.is_absolute():
        shots = root / shots  # relative to site/
    out = root / spec["out"]
    out.parent.mkdir(parents=True, exist_ok=True)
    steps = spec["steps"]
    with tempfile.TemporaryDirectory() as tmp:
        files = []
        for i, s in enumerate(steps):
            p = Path(tmp) / f"s{i:02d}.png"
            frame(s, i, len(steps), shots).save(p)
            files.append(p)
        cmd = ["ffmpeg", "-v", "error", "-y"]
        for p, s in zip(files, steps):
            cmd += ["-loop", "1", "-t", str(s.get("hold", HOLD) + FADE), "-i", str(p)]
        chain, last, t = [], "[0:v]", 0.0
        for i in range(1, len(files)):
            t += steps[i - 1].get("hold", HOLD)
            chain.append(f"{last}[{i}:v]xfade=transition=fade:duration={FADE}:offset={t:.2f}[x{i}]")
            last = f"[x{i}]"
        chain.append(f"{last}format=yuv420p,fps=30[v]")
        cmd += ["-filter_complex", ";".join(chain), "-map", "[v]", "-c:v", "libx264", "-crf", "24", "-preset", "slow",
                "-movflags", "+faststart", "-an", str(out)]
        subprocess.run(cmd, check=True)
        Image.open(files[spec.get("poster", len(files) - 1)]).save(out.with_suffix(".jpg"), quality=86)
        sheet = Image.new("RGB", (W // 2 * min(4, len(files)), H // 2 * ((len(files) + 3) // 4)), "black")
        for i, p in enumerate(files):
            sheet.paste(Image.open(p).resize((W // 2, H // 2)), ((i % 4) * W // 2, (i // 4) * H // 2))
        sheet.save(Path(tempfile.gettempdir()) / (out.stem + "-sheet.jpg"), quality=80)
    dur = sum(s.get("hold", HOLD) for s in steps) + FADE
    print(f"{out.name}: {len(steps)} steps, {dur:.1f}s, {out.stat().st_size // 1024} KB")
    # timings for the page's step list
    t = 0.0
    for s in steps:
        print(f"  {t:5.1f}s  {s['caption']}")
        t += s.get("hold", HOLD)


if __name__ == "__main__":
    main()
