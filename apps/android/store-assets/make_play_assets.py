import os
from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "..", "..", "shared", "assets", "brand", "logo.png")
OUT = HERE
logo = Image.open(SRC).convert("RGBA")


def fit(img, size):
    return img.resize((size, size), Image.LANCZOS)


# 1) App icon 512x512, opaque white background (launcher_background #FFFFFF)
icon = Image.new("RGB", (512, 512), (255, 255, 255))
mark = fit(logo, 400)
icon.paste(mark, (56, 56), mark)
icon.save(f"{OUT}/app-icon-512.png", optimize=True)

# 2) Feature graphic 1024x500
W, H = 1024, 500
bg = Image.new("RGB", (W, H), (244, 245, 241))  # app_background #F4F5F1
m = fit(logo, 300)
bg.paste(m, (110, 100), m)
d = ImageDraw.Draw(bg)
FONT = "/System/Library/Fonts/Hiragino Sans GB.ttc"
title = ImageFont.truetype(FONT, 96, index=0)
sub = ImageFont.truetype(FONT, 40, index=0)
GREEN = (47, 90, 69)  # brand_green #2F5A45
SUB = (60, 70, 65)
d.text((470, 130), "Remo", font=title, fill=GREEN)
d.text((474, 262), "ひとつの時間軸で、", font=sub, fill=SUB)
d.text((474, 314), "日々の記録を振り返る", font=sub, fill=SUB)
bg.save(f"{OUT}/feature-graphic-1024x500.png", optimize=True)
print("ok")
