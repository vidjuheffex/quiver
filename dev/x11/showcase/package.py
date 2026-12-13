"""Frame and sequence actual captured pixels; do not redraw the arrows."""
from pathlib import Path
import json
import sys
from PIL import Image, ImageDraw, ImageFont

output = Path(sys.argv[1])
raw = output / "raw"
shots = json.loads((raw / "shots.json").read_text())
font = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
bold = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
cards = {}
for shot in shots:
    image = Image.open(raw / f"{shot['name']}.png").convert("RGB")
    x1, y1, x2, y2 = shot["bounds"]
    image = image.crop((max(0, x1), max(0, y1),
                        min(image.width, x2), min(image.height, y2)))
    image.thumbnail((1344, 840), Image.Resampling.LANCZOS)
    card = Image.new("RGB", (1440, 1024), "#0c111c")
    draw = ImageDraw.Draw(card)
    draw.text((48, 30), "QUIVER  /  0.6.0", font=ImageFont.truetype(bold, 20), fill="#60f3dd")
    draw.text((48, 65), shot["title"], font=ImageFont.truetype(bold, 37), fill="#edf3fb")
    draw.text((48, 116), shot["subtitle"], font=ImageFont.truetype(font, 22), fill="#a7b5c9")
    x = (card.width - image.width) // 2
    y = 157 + (840 - image.height) // 2
    draw.rectangle((x-1, y-1, x+image.width, y+image.height), outline="#35465d")
    card.paste(image, (x, y))
    draw.text((48, 992), "ACTUAL EMACS  /  NATIVE X11  /  REAL EGLOT + PYLSP",
              font=ImageFont.truetype(font, 15), fill="#91a3ba")
    card.save(output / f"{shot['name']}.png")
    cards[shot["name"]] = card

def gif(name, names, timings):
    images = [cards[n] for n in names]
    images[0].save(output / name, save_all=True, append_images=images[1:],
                   duration=timings, loop=0, disposal=2, optimize=True)

gif("semantic-bindings.gif", ["01-local-binding", "02-shadow-binding"], [2200, 2200])
gif("connections-and-routing.gif", ["03-window-scope", "04-cross-file", "05-obstacle-aware"],
    [1600, 2400, 2400])
gif("independent-frames.gif", ["06-independent-frames", "07-focus-handoff"], [2200, 2200])
(output / "README.txt").write_text(
    "Quiver v0.6.0 showcase. Actual native X11 captures using Emacs, Eglot and pylsp.\n"
    "Images are cropped and framed; GIFs are timed sequences of captured states.\n"
    "No rendered arrows have been added in post-production. See raw/ for original evidence.\n"
)
