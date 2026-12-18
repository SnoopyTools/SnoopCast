"""Draws the SnoopCast app icon: a TV with cast waves and a play symbol.
Run: python3 Support/make_icon.py Support/Assets.xcassets/AppIcon.appiconset/AppIcon.png"""
import math, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

S = 2048
y, x = np.mgrid[0:S, 0:S].astype(np.float32) / S
# Sunset gradient: amber top-left -> coral -> deep magenta bottom-right
t = np.clip((x * 0.45 + y * 0.85) / 1.3, 0, 1)
stops = [(0.0, (255, 176, 58)), (0.45, (246, 92, 86)), (1.0, (140, 36, 120))]
img = np.zeros((S, S, 3), np.float32)
for (a, ca), (b, cb) in zip(stops, stops[1:]):
    m = (t >= a) & (t <= b)
    k = ((t - a) / (b - a))[..., None]
    img[m] = (np.array(ca) * (1 - k) + np.array(cb) * k)[m]
glow = np.clip(1 - np.sqrt((x - .25) ** 2 + (y - .2) ** 2) / .55, 0, 1) ** 2
img += glow[..., None] * np.array([30, 30, 20])
base = Image.fromarray(np.clip(img, 0, 255).astype(np.uint8))

def mask():
    m = Image.new("L", (S, S), 0)
    return m, ImageDraw.Draw(m)

def paste(color, m):
    global base
    base = Image.composite(Image.new("RGB", (S, S), color), base, m)

# TV body with soft shadow
x0, y0, x1, y1 = S * .14, S * .2, S * .86, S * .7
sh, d = mask(); d.rounded_rectangle([x0, y0 + S * .025, x1, y1 + S * .025], radius=S * .07, fill=130)
paste((60, 10, 40), sh.filter(ImageFilter.GaussianBlur(S * .025)))
body, d = mask(); d.rounded_rectangle([x0, y0, x1, y1], radius=S * .07, fill=255)
paste((252, 248, 245), body)
# Screen
p = S * .04
scr, d = mask(); d.rounded_rectangle([x0 + p, y0 + p, x1 - p, y1 - p], radius=S * .04, fill=255)
yy = np.mgrid[0:S, 0:S][0].astype(np.float32)
k = np.clip((yy - y0) / (y1 - y0), 0, 1)[..., None]
grad = Image.fromarray((np.array([40, 34, 70]) * (1 - k) + np.array([22, 18, 44]) * k).astype(np.uint8))
base = Image.composite(grad, base, scr)
# Stand
st, d = mask()
d.rounded_rectangle([S * .44, y1 - S * .005, S * .56, y1 + S * .07], radius=S * .015, fill=255)
d.rounded_rectangle([S * .32, y1 + S * .06, S * .68, y1 + S * .1], radius=S * .02, fill=255)
paste((252, 248, 245), st)
# Cast waves from the bottom-left corner of the screen
cx, cy = x0 + p + S * .06, y1 - p - S * .06
waves, d = mask()
d.ellipse([cx - S * .03, cy - S * .03, cx + S * .03, cy + S * .03], fill=255)
for i, r in enumerate([.12, .2, .28]):
    R = S * r; w = int(S * .032)
    d.arc([cx - R, cy - R, cx + R, cy + R], start=270, end=360, fill=255, width=w)
paste((255, 186, 70), waves)
# Play triangle, upper right of the screen
tri, d = mask()
tx, ty, tr = S * .6, S * .4, S * .1
d.polygon([(tx - tr * .7, ty - tr), (tx - tr * .7, ty + tr), (tx + tr * .95, ty)], fill=255)
paste((255, 255, 255), tri.filter(ImageFilter.GaussianBlur(1.5)))

base.resize((1024, 1024), Image.LANCZOS).save(sys.argv[1])
