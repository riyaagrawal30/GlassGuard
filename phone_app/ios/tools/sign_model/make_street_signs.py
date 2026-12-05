"""Step 3b of training the sign model: add made-up street-name signs to the training photos. Owner: Aryan.

In plain words: the real photos have only ~100 street-name signs, too few to learn from. But US
street-name signs all look alike (green, white letters, white border, a name and "ST"/"AVE"/"RD"),
so this script draws thousands of them with the Mac's road-sign fonts (DIN, Arial Narrow) and
pastes them into the TRAINING photos: different names, colours, sizes, angles (looked at from
below or the side), light, blur, on poles, in pairs at a corner. Each gets a street_sign box.

It also draws look-alikes that must stay CLEAR (ONE WAY, STOP, SPEED LIMIT, NO PARKING,
DO NOT ENTER, YIELD) with no box, so the finder learns they aren't street signs, and adds them
to the checker's "other" folder.

Only the training half gets these. The test photos and the slides stay 100% real, so the
scores measure real signs. Run it right after make_training_sets.py (which wipes data/signs/yolo):

    .venv-signs/bin/python phone_app/ios/tools/sign_model/make_street_signs.py [how_many_photos]
"""

import math
import pathlib
import random
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageEnhance, ImageFilter, ImageFont

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
YOLO_DIR = SIGNS / "yolo"
CROPS = SIGNS / "crops" / "train"
STREET = 1                      # class number of street_sign in data.yaml
MAX_STREET_CROPS = 1200         # made-up street signs given to the checker
MAX_OTHER_CROPS = 700           # made-up look-alikes given to the checker

FONTS = ["/System/Library/Fonts/Supplemental/DIN Alternate Bold.ttf",
         "/System/Library/Fonts/Supplemental/DIN Condensed Bold.ttf",
         "/System/Library/Fonts/Supplemental/Arial Narrow Bold.ttf",
         "/System/Library/Fonts/Supplemental/Arial Bold.ttf"]
NAMES = """MAIN ELM OAK PINE MAPLE CEDAR WALNUT CHESTNUT SPRUCE BIRCH ASH WILLOW HICKORY LOCUST
WASHINGTON LINCOLN JEFFERSON MADISON MONROE ADAMS JACKSON FRANKLIN HAMILTON PRESIDENT UTICA
THATCHER RANSOM BROADWAY MARKET CHURCH SCHOOL MILL PARK LAKE RIVER HILL VALLEY SPRING
HIGHLAND RIDGE FOREST MEADOW SUNSET CENTER UNION LIBERTY CHARLES BALTIMORE REGENTS CAMPUS
KNOX COLLEGE GREENWICH HUDSON BLEECKER CANAL MERCER WARREN FULTON NASSAU BEDFORD DEKALB
FLATBUSH ATLANTIC PACIFIC DEAN BERGEN HOYT SMITH COURT CLINTON HENRY HICKS ORANGE PEARL
WATER FRONT STATE KING QUEEN PRINCE DUKE YORK ALBANY TROY SALEM DOVER NEWARK TRENTON
FAIRFAX ARLINGTON COLUMBIA GEORGIA VIRGINIA FLORIDA OHIO KENTUCKY RHODE ISLAND EUCLID
WOODWARD MICHIGAN WABASH HALSTED ASHLAND WESTERN PULASKI CICERO HARLEM DAMEN ROSCOE
ADDISON BELMONT FULLERTON DIVISION GRAND OGDEN ROOSEVELT CERMAK ARCHER KEDZIE PULLMAN
MISSION VALENCIA GUERRERO DOLORES CASTRO NOE SANCHEZ CHURCH FOLSOM HOWARD MINNA NATOMA
LAGUNA OCTAVIA GOUGH FRANKLIN POLK LARKIN HYDE LEAVENWORTH JONES TAYLOR MASON POWELL
STOCKTON KEARNY MONTGOMERY SANSOME BATTERY DAVIS DRUMM EMBARCADERO VALLEJO GREEN UNION
FILBERT LOMBARD CHESTNUT BAY NORTH POINT BEACH JEFFERSON PALM MAGNOLIA DOGWOOD LAUREL
JUNIPER POPLAR SYCAMORE COTTONWOOD MULBERRY CHERRY PEACH APPLE PLUM VINE HOLLY IVY ROSE
LILAC VIOLET DAISY ORCHARD HARVEST PRAIRIE CANYON MESA SIERRA VISTA ALTA LOMA CAMINO
PASEO RANCHO VALLE MONTE CREST SUMMIT GLEN DALE VIEW POINT HARBOR BAYSHORE OCEAN SHORE""".split()
SUFFIXES = ["ST", "ST", "ST", "AVE", "AVE", "RD", "BLVD", "DR", "LN", "PL", "CT", "WAY", "PKWY",
            "TER", "CIR", "HWY", "PIKE", "SQ", "ALY"]
COLOURS = [((0, 110, 75), 0.55), ((0, 92, 60), 0.12), ((10, 70, 150), 0.12), ((105, 60, 30), 0.05),
           ((245, 245, 245), 0.08), ((20, 20, 20), 0.08)]


def made_up_name(rng):
    """A street name that isn't in the list, so the finder learns the look, not the words."""
    parts = ["AN", "BER", "CAR", "DEL", "ELM", "FAR", "GLEN", "HAR", "IN", "KEN", "LAN", "MOR",
             "NOR", "OR", "PEN", "RAD", "SHER", "TON", "VER", "WIN", "WOOD", "FIELD", "BROOK", "LEY"]
    return "".join(rng.choice(parts) for _ in range(rng.randint(2, 3)))


def font(rng, size):
    return ImageFont.truetype(rng.choice(FONTS), size)


def street_sign(rng):
    """One street-name sign as an RGBA picture (transparent outside its rounded corners)."""
    colour = rng.choices([c for c, _ in COLOURS], weights=[w for _, w in COLOURS])[0]
    colour = tuple(max(0, min(255, v + rng.randint(-15, 15))) for v in colour)
    ink = (20, 20, 20) if sum(colour) > 600 else (250, 250, 250)
    name = rng.choice(NAMES) if rng.random() < 0.75 else made_up_name(rng)
    if rng.random() < 0.15:
        name = rng.choice("NSEW") + " " + name
    suffix = rng.choice(SUFFIXES) if rng.random() < 0.85 else ""
    mixed = rng.random() < 0.35            # newer signs: "Walnut St"
    if mixed:
        name, suffix = name.title(), suffix.title()
    h = 100
    big, small = font(rng, rng.randint(58, 70)), None
    small = ImageFont.truetype(big.path, int(big.size * rng.uniform(0.5, 0.65)))
    probe = ImageDraw.Draw(Image.new("L", (1, 1)))
    nw = probe.textlength(name, font=big)
    sw = probe.textlength(suffix, font=small) if suffix else 0
    pad = rng.randint(14, 26)
    w = int(nw + sw + (12 if suffix else 0) + 2 * pad)
    block = rng.random() < 0.2              # small block numbers above the name: "1800 W   1700"
    if block:
        h = 130
    sign = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(sign)
    radius = rng.randint(4, 14)
    d.rounded_rectangle([0, 0, w - 1, h - 1], radius, fill=colour + (255,))
    if rng.random() < 0.85:
        inset = rng.randint(3, 6)
        d.rounded_rectangle([inset, inset, w - 1 - inset, h - 1 - inset], max(1, radius - 2),
                            outline=ink + (255,), width=rng.randint(2, 4))
    top = 30 if block else 0
    if block:
        tiny = ImageFont.truetype(big.path, 22)
        d.text((pad, 10), f"{rng.randint(1, 49) * 100} {rng.choice('NSEW')}", font=tiny, fill=ink)
        d.text((w - pad - 60, 10), f"{rng.randint(1, 49) * 100}", font=tiny, fill=ink)
    d.text((pad, top + 50), name, font=big, fill=ink, anchor="lm")
    if suffix:
        d.text((pad + nw + 12, top + 50 - (0 if rng.random() < 0.5 else 8)), suffix, font=small, fill=ink, anchor="lm")
    return sign


def lookalike(rng):
    """A sign that must stay clear: generic traffic rules, the same on every street."""
    kind = rng.choice(["one way", "one way", "stop", "speed", "no parking", "do not enter", "yield"])
    if kind == "one way":
        w, h = 300, 100
        s = Image.new("RGBA", (w, h), (15, 15, 15, 255))
        d = ImageDraw.Draw(s)
        left = rng.random() < 0.5
        tip = [(12, 50), (70, 12), (70, 30), (288, 30), (288, 70), (70, 70), (70, 88)]
        if not left:
            tip = [(w - x, y) for x, y in tip]
        d.polygon(tip, fill=(245, 245, 245))
        d.text((175 if left else 125, 50), "ONE WAY", font=font(rng, 34), fill=(15, 15, 15), anchor="mm")
        return s
    if kind == "stop":
        s = Image.new("RGBA", (200, 200), (0, 0, 0, 0))
        d = ImageDraw.Draw(s)
        pts = [(100 + 98 * math.cos(math.radians(22.5 + 45 * i)), 100 + 98 * math.sin(math.radians(22.5 + 45 * i)))
               for i in range(8)]
        d.polygon(pts, fill=(200, 20, 30))
        d.text((100, 100), "STOP", font=font(rng, 64), fill=(250, 250, 250), anchor="mm")
        return s
    if kind == "yield":
        s = Image.new("RGBA", (220, 190), (0, 0, 0, 0))
        d = ImageDraw.Draw(s)
        d.polygon([(0, 0), (220, 0), (110, 190)], fill=(200, 20, 30))
        d.polygon([(40, 22), (180, 22), (110, 145)], fill=(250, 250, 250))
        d.text((110, 55), "YIELD", font=font(rng, 30), fill=(200, 20, 30), anchor="mm")
        return s
    if kind == "do not enter":
        s = Image.new("RGBA", (200, 200), (245, 245, 245, 255))
        d = ImageDraw.Draw(s)
        d.ellipse([10, 10, 190, 190], fill=(200, 20, 30))
        d.rectangle([30, 88, 170, 112], fill=(250, 250, 250))
        d.text((100, 55), "DO NOT", font=font(rng, 26), fill=(250, 250, 250), anchor="mm")
        d.text((100, 145), "ENTER", font=font(rng, 26), fill=(250, 250, 250), anchor="mm")
        return s
    s = Image.new("RGBA", (160, 220), (245, 245, 245, 255))
    d = ImageDraw.Draw(s)
    d.rounded_rectangle([5, 5, 154, 214], 10, outline=(20, 20, 20), width=4)
    if kind == "speed":
        d.text((80, 40), "SPEED", font=font(rng, 34), fill=(20, 20, 20), anchor="mm")
        d.text((80, 80), "LIMIT", font=font(rng, 34), fill=(20, 20, 20), anchor="mm")
        d.text((80, 155), str(rng.choice([15, 20, 25, 30, 35, 40, 45, 55])), font=font(rng, 80), fill=(20, 20, 20), anchor="mm")
    else:
        d.text((80, 50), "NO", font=font(rng, 44), fill=(200, 20, 30), anchor="mm")
        d.text((80, 100), "PARKING", font=font(rng, 30), fill=(200, 20, 30), anchor="mm")
        d.text((80, 150), rng.choice(["ANY TIME", "7AM-9AM", "TOW AWAY", "THIS SIDE"]), font=font(rng, 24),
               fill=(20, 20, 20), anchor="mm")
    return s


def warp_coeffs(dst, src):
    """Pillow's perspective transform: the 8 numbers that map output corners back to input corners."""
    rows = []
    for (x, y), (u, v) in zip(dst, src):
        rows.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
        rows.append([0, 0, 0, x, y, 1, -v * x, -v * y])
    return np.linalg.solve(np.array(rows, float), np.array(src, float).reshape(8)).tolist()


def tilt(sign, width, rng):
    """Resize to `width` px and look at it from a random angle (below, the side, a slight turn)."""
    w, h = sign.size
    th = max(4, int(h * width / w))
    sign = sign.resize((max(4, int(width)), th), Image.LANCZOS)
    w, h = sign.size
    j = rng.uniform(0, 0.22)
    corners = [(0, 0), (w, 0), (w, h), (0, h)]
    dst = [(x + rng.uniform(-j, j) * w, y + rng.uniform(-j, j) * h * 1.5) for x, y in corners]
    angle = math.radians(rng.gauss(0, 7) if rng.random() < 0.8 else rng.uniform(-30, 30))
    cx, cy = w / 2, h / 2
    dst = [(cx + (x - cx) * math.cos(angle) - (y - cy) * math.sin(angle),
            cy + (x - cx) * math.sin(angle) + (y - cy) * math.cos(angle)) for x, y in dst]
    mx, my = min(x for x, _ in dst), min(y for _, y in dst)
    dst = [(x - mx, y - my) for x, y in dst]
    size = (int(max(x for x, _ in dst)) + 1, int(max(y for _, y in dst)) + 1)
    return sign.transform(size, Image.PERSPECTIVE, warp_coeffs(dst, corners), Image.BICUBIC)


def light(sign, background, rng, blur):
    """Match the scene: brightness, contrast, colour, a little blur."""
    rgb, alpha = sign.convert("RGB"), sign.getchannel("A")
    scene = np.asarray(background.convert("L")).mean() / 255
    rgb = ImageEnhance.Brightness(rgb).enhance(rng.uniform(0.55, 1.15) * (0.75 + 0.4 * scene))
    rgb = ImageEnhance.Contrast(rgb).enhance(rng.uniform(0.6, 1.1))
    rgb = ImageEnhance.Color(rgb).enhance(rng.uniform(0.6, 1.2))
    if blur > 0:
        rgb = rgb.filter(ImageFilter.GaussianBlur(blur))
        alpha = alpha.filter(ImageFilter.GaussianBlur(min(blur, 1)))
    out = rgb.convert("RGBA")
    out.putalpha(alpha)
    return out


def paste(photo, sign, x, y, rng):
    """Paste `sign` with its top-left at (x, y); maybe with a pole under it. Returns its box in pixels."""
    if rng.random() < 0.5:
        d = ImageDraw.Draw(photo)
        g = rng.randint(60, 150)
        pw = max(2, sign.width // rng.randint(18, 35))
        px = x + sign.width // 2 + rng.randint(-sign.width // 6, sign.width // 6)
        d.rectangle([px - pw // 2, y + sign.height // 2, px + pw // 2, photo.height], fill=(g, g, g + 5))
    photo.paste(sign, (x, y), sign)
    bx = sign.getchannel("A").point(lambda a: 255 if a > 100 else 0).getbbox()
    return (x + bx[0], y + bx[1], x + bx[2], y + bx[3]) if bx else None


def overlaps(box, others):
    x1, y1, x2, y2 = box
    return any(not (x2 < a1 or a2 < x1 or y2 < b1 or b2 < y1) for a1, b1, a2, b2 in others)


def place(photo, sign, taken, rng):
    """A spot for `sign` that doesn't cover another sign; mostly in the upper part of the photo."""
    W, H = photo.size
    if sign.width >= W - 4 or sign.height >= H - 4:
        return None
    for _ in range(15):
        x = rng.randint(0, W - sign.width - 1)
        y = int(rng.betavariate(1.6, 2.6) * (H - sign.height - 1))
        if not overlaps((x, y, x + sign.width, y + sign.height), taken):
            return x, y
    return None


def save_crop(photo, box, folder, name):
    W, H = photo.size
    x1, y1, x2, y2 = box
    pw, ph = (x2 - x1) * 0.15, (y2 - y1) * 0.15
    crop = photo.crop((max(0, x1 - pw), max(0, y1 - ph), min(W, x2 + pw), min(H, y2 + ph)))
    crop.thumbnail((160, 160))
    crop.save(folder / name, quality=90)


def main():
    how_many = int(sys.argv[1]) if len(sys.argv) > 1 else 2500
    rng = random.Random(7)
    backgrounds = sorted(p for p in (YOLO_DIR / "images" / "train").glob("*.jpg") if not p.name.startswith("syn_"))
    street_crops = other_crops = 0
    signs_made = lookalikes_made = 0
    for n in range(how_many):
        bg = rng.choice(backgrounds)
        photo = Image.open(bg).convert("RGB")
        W, H = photo.size
        label_file = YOLO_DIR / "labels" / "train" / f"{bg.stem}.txt"
        lines = label_file.read_text().splitlines() if label_file.exists() else []
        taken = []
        for line in lines:
            _, cx, cy, bw, bh = map(float, line.split())
            taken.append(((cx - bw / 2) * W, (cy - bh / 2) * H, (cx + bw / 2) * W, (cy + bh / 2) * H))
        new_boxes, new_others = [], []

        plan = ["street"] if rng.random() < 0.9 else []
        if plan and rng.random() < 0.2:
            plan.append("street")
        if rng.random() < 0.45 or not plan:
            plan.append("other")
        for what in plan:
            # Width: from far away (4% of the photo) to close up (70%), more often small.
            width = W * math.exp(rng.uniform(math.log(0.04), math.log(0.7)))
            if what == "other":
                width *= rng.uniform(0.35, 0.8)
            blur = rng.choice([0, 0, 0.5, 1.0, 1.5]) * (width / 300 + 0.3)
            if what == "street":
                pair = rng.random() < 0.25       # two signs at a corner, one on top of the other
                first = light(tilt(street_sign(rng), width, rng), photo, rng, blur)
                spot = place(photo, first, taken, rng)
                if not spot:
                    continue
                box = paste(photo, first, *spot, rng)
                if box:
                    new_boxes.append(box); taken.append(box)
                if pair and box:
                    second = light(tilt(street_sign(rng), width * rng.uniform(0.8, 1.1), rng), photo, rng, blur)
                    x = spot[0] + rng.randint(-first.width // 5, first.width // 5)
                    y = spot[1] - second.height + rng.randint(0, max(1, first.height // 4))
                    if 0 <= x < W - second.width and 0 <= y:
                        photo.paste(second, (x, y), second)
                        b = second.getchannel("A").point(lambda a: 255 if a > 100 else 0).getbbox()
                        if b:
                            box2 = (x + b[0], y + b[1], x + b[2], y + b[3])
                            new_boxes.append(box2); taken.append(box2)
            else:
                sign = light(tilt(lookalike(rng), width, rng), photo, rng, blur)
                spot = place(photo, sign, taken, rng)
                if spot:
                    box = paste(photo, sign, *spot, rng)
                    if box:
                        new_others.append(box); taken.append(box)
        if not new_boxes and not new_others:
            continue

        name = f"syn_{n:05d}"
        photo.save(YOLO_DIR / "images" / "train" / f"{name}.jpg", quality=rng.randint(65, 92))
        with open(YOLO_DIR / "labels" / "train" / f"{name}.txt", "w") as f:
            for line in lines:
                f.write(line + "\n")
            for x1, y1, x2, y2 in new_boxes:
                f.write(f"{STREET} {(x1 + x2) / 2 / W:.6f} {(y1 + y2) / 2 / H:.6f} {(x2 - x1) / W:.6f} {(y2 - y1) / H:.6f}\n")
        signs_made += len(new_boxes); lookalikes_made += len(new_others)
        for i, box in enumerate(new_boxes):
            if street_crops < MAX_STREET_CROPS and box[2] - box[0] >= 12:
                save_crop(photo, box, CROPS / "street_sign", f"{name}_{i}.jpg"); street_crops += 1
        for i, box in enumerate(new_others):
            if other_crops < MAX_OTHER_CROPS and box[2] - box[0] >= 12:
                save_crop(photo, box, CROPS / "other", f"{name}_o{i}.jpg"); other_crops += 1
        if (n + 1) % 500 == 0:
            print(f"  {n + 1}/{how_many} photos")
    print(f"added {signs_made} made-up street signs and {lookalikes_made} look-alikes to the training photos;"
          f" checker gets {street_crops} street signs and {other_crops} look-alikes")


if __name__ == "__main__":
    main()
