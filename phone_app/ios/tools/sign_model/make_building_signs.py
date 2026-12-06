"""Step 3c of training the sign model: add made-up building-name signs to the training photos. Owner: Aryan.

In plain words: building names were the finder's weakest kind (14% found), because the real photos
have few of them and they come in every style. So, like make_street_signs.py does for street signs,
this script draws thousands of made-up ones and pastes them into the TRAINING photos, each with a
building_sign box. Five styles, the ones on our slides and on any street:
  - inscription: spaced capitals cut into the stone or brick above a door ("WESTBROOK HALL");
  - letters:     separate metal or painted letters fixed to a wall ("Linden Public Library");
  - panel:       a shop's name board ("Carver's Bakery", "Blue Lantern Cafe");
  - plaque:      a small metal plate by a door with a name on it;
  - awning:      a shop name printed on a coloured canopy.
Names are made up from lists (people's surnames, places, shop words), never the slides' real names
(the slides are the home test), so the finder learns what a name on a building LOOKS like.

It also draws look-alikes that must stay CLEAR, in the same styles: door notices and opening hours
("HOURS MON-FRI 9AM-5PM", "PLEASE USE OTHER DOOR"), EXIT and ENTRANCE, OPEN and SALE signs. They get
no box, so the finder learns they aren't names, and they go to the checker's "other" folder.

Only the training half gets these; the test photos and slides stay 100% real. Run it after
make_training_sets.py and make_street_signs.py:

    .venv-signs/bin/python phone_app/ios/tools/sign_model/make_building_signs.py [how_many_photos]
"""

import math
import pathlib
import random
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from make_street_signs import CROPS, YOLO_DIR, light, place, save_crop, tilt  # noqa: E402  (shared helpers)

BUILDING = 2                    # class number of building_sign in data.yaml
MAX_BUILDING_CROPS = 1500       # made-up building names given to the checker
MAX_OTHER_CROPS = 900           # made-up look-alikes given to the checker

SUP = "/System/Library/Fonts/Supplemental/"
SYS = "/System/Library/Fonts/"
SERIF_CAPS = [SUP + "Copperplate.ttc", SUP + "Baskerville.ttc", SUP + "Times New Roman.ttf", SUP + "Didot.ttc",
              SUP + "Bodoni 72.ttc", SUP + "Georgia.ttf", SYS + "Optima.ttc", SUP + "Hoefler Text.ttc",
              SUP + "Times New Roman Bold.ttf", SUP + "Georgia Bold.ttf", SUP + "Cochin.ttc"]
SANS = [SYS + "Helvetica.ttc", SYS + "HelveticaNeue.ttc", SYS + "Avenir Next.ttc", SUP + "Futura.ttc",
        SUP + "GillSans.ttc", SUP + "Arial Black.ttf", SUP + "Verdana Bold.ttf", SUP + "Trebuchet MS Bold.ttf",
        SUP + "Tahoma Bold.ttf", SUP + "Impact.ttf", SUP + "Rockwell.ttc", SYS + "Avenir Next Condensed.ttc"]
FANCY = [SUP + "SnellRoundhand.ttc", SUP + "Brush Script.ttf", SUP + "AmericanTypewriter.ttc",
         SUP + "Apple Chancery.ttf", SUP + "Bradley Hand Bold.ttf", SUP + "Rockwell.ttc", SYS + "Palatino.ttc"]

SURNAMES = """ADLER ALDEN ASHFORD BAILEY BARRETT BECKER BELL BISHOP BRADLEY BRENNAN BROOKS BURKE CALDWELL
CARVER CHANDLER CHEN COLEMAN CONWAY CRAWFORD DALTON DAVENPORT DELANEY DIAZ DOYLE DUNCAN ELLIOTT ELLIS
EMERSON FARRELL FLEMING FLETCHER FOSTER GALLAGHER GARCIA GILBERT GRAHAM GRANT HALE HARDING HARPER HAYES
HOLLAND HOLT HOPKINS HUANG HUDSON HUGHES JENSEN KAPLAN KELLER KENDALL KIM LAMBERT LANGLEY LAWSON LIN
LOWELL MADDEN MARSH MAXWELL MCCORMICK MERCER MILLER MORENO MORRISON NAKAMURA NASH NEWMAN NOLAN OKAFOR
OSBORNE PARKER PATEL PAYNE PEARSON PORTER PRESCOTT QUINN RAMSEY REYES RICHTER ROWAN SALAZAR SAWYER
SCHAEFER SHAH SHEPHERD SINCLAIR SLATER SPENCER STANTON STERLING SULLIVAN SUTTON TANAKA THORNTON TUCKER
VANCE VAUGHN WALSH WARD WEBSTER WELLS WESTBROOK WHITMAN WINSLOW WOODWARD WRIGHT YATES ZHANG""".split()
PLACES = """ALLEGANY ARCADIA ASHLAND BRIGHTON CAMDEN CEDARVILLE CLAYTON CLIFTON DAYTON EASTON ELMWOOD
FAIRVIEW GLENDALE GREENFIELD HARRISON HILLSBORO KINGSTON LAKEWOOD LANCASTER LINDEN MARION MILFORD
NEWPORT OAKDALE PINEHURST RIVERSIDE ROCKFORD SPRINGDALE STRATFORD SUMMIT TRENTON WAVERLY WESTFIELD
WILLOWBROOK WINCHESTER""".split()
INSTITUTION = ["HALL", "HALL", "LIBRARY", "MEMORIAL LIBRARY", "PUBLIC LIBRARY", "CENTER", "BUILDING",
               "TOWER", "HOUSE", "AUDITORIUM", "GYMNASIUM", "MUSEUM", "ELEMENTARY SCHOOL", "HIGH SCHOOL",
               "MEDICAL CENTER", "ARTS CENTER", "COMMUNITY CENTER", "CHAPEL", "THEATRE", "PAVILION"]
TOWN_PLACE = ["COUNTY LIBRARY", "PUBLIC LIBRARY", "CITY HALL", "POST OFFICE", "COUNTY COURTHOUSE",
              "FIRE STATION", "HIGH SCHOOL", "TOWN HALL", "STATION", "RECREATION CENTER"]
SHOP = ["BAKERY", "HARDWARE", "PHARMACY", "DINER", "DELI", "BARBERSHOP", "BOOKS", "TAVERN", "PIZZA",
        "TAILORS", "FLORIST", "MARKET", "CAFE", "COFFEE", "BISTRO", "KITCHEN", "BAR & GRILL", "BOUTIQUE",
        "CLEANERS", "OPTICAL", "JEWELERS", "NOODLE HOUSE", "TAQUERIA", "SALON", "OUTFITTERS"]
ADJ = """BLUE GOLDEN RED SILVER LITTLE OLD GREEN COPPER IRON NORTHERN BRIGHT HAPPY WILD QUIET LUCKY
HIDDEN ROYAL SUNNY URBAN RUSTIC""".split()
NOUN = """LANTERN ANCHOR SPARROW OAK FOX BEAR ROSE CROWN BRIDGE HARBOR MILL KETTLE CORNER LEAF STAR
RABBIT FEATHER STONE COMPASS ORCHARD""".split()
FIRMS = ["BANK", "INSURANCE", "REALTY", "DENTAL", "LAW OFFICES", "ARCHITECTS", "& SONS", "& CO."]
LOOKALIKE_TEXT = [
    ["HOURS", "MON-FRI 9AM-5PM", "SAT 10AM-4PM", "SUN CLOSED"], ["OPEN", "7 DAYS A WEEK"],
    ["PLEASE USE", "OTHER DOOR"], ["NO FOOD", "OR DRINK"], ["ENTRANCE"], ["EXIT"], ["PUSH"], ["PULL"],
    ["OPEN"], ["CLOSED"], ["SALE", "50% OFF"], ["WELCOME"], ["NO SMOKING"], ["AUTHORIZED", "PERSONNEL ONLY"],
    ["DELIVERIES", "REAR ENTRANCE"], ["CAUTION", "WET FLOOR"], ["FOR LEASE"], ["NOW HIRING"],
    ["EMERGENCY EXIT", "ALARM WILL SOUND"], ["NO PARKING", "FIRE LANE"], ["BOOK DROP"], ["RESTROOMS"],
    ["LIBRARY HOURS", "MON-THU 8AM-10PM", "FRI 8AM-6PM"], ["ATM"], ["WE ARE OPEN"], ["COMING SOON"]]


def name(rng):
    """A made-up building or business name, in UPPER or Title case."""
    r = rng.random()
    if r < 0.30:
        text = f"{rng.choice(SURNAMES)} {rng.choice(INSTITUTION)}"
    elif r < 0.45:
        text = f"{rng.choice(PLACES)} {rng.choice(TOWN_PLACE)}"
    elif r < 0.62:
        text = f"{rng.choice(SURNAMES)}'S {rng.choice(SHOP)}"
    elif r < 0.78:
        text = f"{'THE ' if rng.random() < 0.3 else ''}{rng.choice(ADJ)} {rng.choice(NOUN)} {rng.choice(SHOP)}"
    elif r < 0.90:
        text = f"{rng.choice(SURNAMES)} {rng.choice(FIRMS)}" if rng.random() < 0.6 else \
               f"{rng.choice(SURNAMES)} & {rng.choice(SURNAMES)}"
    else:
        text = f"THE {rng.choice(SURNAMES)}" if rng.random() < 0.5 else f"{rng.choice(NOUN)} APARTMENTS"
    return text if rng.random() < 0.55 else text.title().replace("'S", "'s")


def lines_of(text, rng):
    """One line, or two for long names ("Westbrook / Memorial Library")."""
    words = text.split()
    if len(words) >= 3 and rng.random() < 0.4:
        cut = rng.randint(1, len(words) - 1)
        return [" ".join(words[:cut]), " ".join(words[cut:])]
    return [text]


def text_block(lines, font, ink, spacing=1.0, tracking=0):
    """The lines drawn on a transparent picture, centred, with optional letter spacing."""
    probe = ImageDraw.Draw(Image.new("L", (1, 1)))

    def width(s):
        return probe.textlength(s, font=font) + tracking * max(0, len(s) - 1)
    ascent, descent = font.getmetrics()
    lh = int((ascent + descent) * spacing)
    w = int(max(width(s) for s in lines)) + 8
    h = lh * len(lines) + 8
    out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(out)
    for i, s in enumerate(lines):
        x = (w - width(s)) / 2
        y = 4 + i * lh
        if tracking == 0:
            d.text((x, y), s, font=font, fill=ink)
        else:
            for ch in s:
                d.text((x, y), ch, font=font, fill=ink)
                x += probe.textlength(ch, font=font) + tracking
    return out


def shade(colour, by):
    return tuple(max(0, min(255, int(c * by))) for c in colour)


def sign_picture(lines, style, rng):
    """One building sign (or look-alike) as an RGBA picture, in the given style."""
    size = rng.randint(54, 72)
    if style == "inscription":   # carved into stone: wall-coloured band, darker letters, light edge below
        f = ImageFont.truetype(rng.choice(SERIF_CAPS), size)
        lines = [s.upper() for s in lines]
        stone = rng.choice([(200, 190, 170), (175, 165, 150), (150, 80, 60), (215, 210, 200), (120, 115, 110)])
        stone = tuple(max(0, min(255, c + rng.randint(-15, 15))) for c in stone)
        cut = text_block(lines, f, shade(stone, 0.45) + (255,), tracking=int(size * rng.uniform(0.1, 0.35)))
        edge = text_block(lines, f, shade(stone, 1.25) + (255,), tracking=int(size * rng.uniform(0.1, 0.35)))
        pad = rng.randint(12, 40)
        out = Image.new("RGBA", (cut.width + 2 * pad, cut.height + pad), stone + (255 if rng.random() < 0.6 else 0,))
        out.alpha_composite(edge.resize(cut.size), (pad + 2, pad // 2 + 2))
        out.alpha_composite(cut, (pad, pad // 2))
        return out
    if style == "letters":       # separate letters on the wall, with a small shadow
        f = ImageFont.truetype(rng.choice(SERIF_CAPS + SANS), size)
        ink = rng.choice([(230, 230, 225), (25, 25, 25), (190, 150, 60), (170, 170, 175), (150, 30, 30), (30, 60, 120)])
        txt = text_block(lines, f, ink + (255,), tracking=int(size * rng.uniform(0, 0.2)))
        shadow = text_block(lines, f, (0, 0, 0, 120), tracking=0).resize(txt.size).filter(ImageFilter.GaussianBlur(2))
        out = Image.new("RGBA", (txt.width + 6, txt.height + 6), (0, 0, 0, 0))
        out.alpha_composite(shadow, (5, 5))
        out.alpha_composite(txt, (0, 0))
        return out
    if style == "plaque":        # small metal plate
        f = ImageFont.truetype(rng.choice(SERIF_CAPS), int(size * 0.7))
        metal = rng.choice([(180, 140, 60), (120, 90, 50), (30, 30, 30), (170, 170, 170), (20, 60, 40)])
        ink = (240, 235, 220) if sum(metal) < 330 else (35, 30, 25)
        txt = text_block(lines, f, ink + (255,))
        pad = rng.randint(14, 24)
        out = Image.new("RGBA", (txt.width + 2 * pad, txt.height + 2 * pad), (0, 0, 0, 0))
        d = ImageDraw.Draw(out)
        d.rounded_rectangle([0, 0, out.width - 1, out.height - 1], rng.randint(0, 12), fill=metal + (255,),
                            outline=shade(metal, 0.6) + (255,), width=3)
        out.alpha_composite(txt, (pad, pad))
        return out
    # panel (shop name board) or awning (canopy with the name printed on its front)
    f = ImageFont.truetype(rng.choice(SANS + FANCY + SERIF_CAPS), size)
    board = rng.choice([(20, 20, 20), (240, 240, 235), (120, 20, 30), (20, 50, 100), (30, 80, 50),
                        (200, 160, 40), (90, 60, 40), (230, 120, 30), (60, 60, 65)])
    board = tuple(max(0, min(255, c + rng.randint(-20, 20))) for c in board)
    ink = rng.choice([(250, 250, 250), (240, 210, 120)]) if sum(board) < 380 else rng.choice([(20, 20, 20), (150, 20, 30)])
    txt = text_block(lines, f, ink + (255,), tracking=int(size * rng.uniform(0, 0.12)))
    padx, pady = rng.randint(20, 60), rng.randint(10, 28)
    w, h = txt.width + 2 * padx, txt.height + 2 * pady
    out = Image.new("RGBA", (w, h + (30 if style == "awning" else 0)), (0, 0, 0, 0))
    d = ImageDraw.Draw(out)
    d.rectangle([0, 0, w - 1, h - 1], fill=board + (255,))
    if style == "awning":        # stripes and a scalloped edge
        if rng.random() < 0.5:
            for x in range(0, w, 40):
                d.rectangle([x, 0, x + 19, h - 1], fill=shade(board, 1.25) + (255,))
        for x in range(0, w, 30):
            d.pieslice([x, h - 15, x + 30, h + 15], 0, 180, fill=board + (255,))
    elif rng.random() < 0.6:
        d.rectangle([3, 3, w - 4, h - 4], outline=shade(ink, 0.9) + (255,), width=rng.randint(2, 5))
    out.alpha_composite(txt, (padx, pady))
    return out


def notice(lines, rng):
    """Look-alike notices in their usual look: paper or printed door signs, EXIT boxes, neon OPEN."""
    kind = rng.random()
    if lines in (["EXIT"], ["ENTRANCE"]) and kind < 0.6:
        f = ImageFont.truetype(rng.choice(SANS), 64)
        bg, ink = rng.choice([((20, 20, 20), (220, 30, 30)), ((20, 120, 60), (250, 250, 250)), ((250, 250, 250), (200, 20, 20))])
        txt = text_block(lines, f, ink + (255,))
        out = Image.new("RGBA", (txt.width + 30, txt.height + 20), bg + (255,))
        out.alpha_composite(txt, (15, 10))
        return out
    if lines in (["OPEN"], ["WE ARE OPEN"]) and kind < 0.5:   # neon: glowing letters on dark glass
        f = ImageFont.truetype(rng.choice(FANCY + SANS), 70)
        glow = rng.choice([(255, 60, 60), (60, 160, 255), (255, 80, 200)])
        txt = text_block(lines, f, glow + (255,))
        out = Image.new("RGBA", (txt.width + 30, txt.height + 30), (15, 15, 20, 230))
        out.alpha_composite(txt.filter(ImageFilter.GaussianBlur(6)), (15, 15))
        out.alpha_composite(txt, (15, 15))
        return out
    if kind < 0.75:              # paper / printed door notice, black on white, maybe a red heading
        f = ImageFont.truetype(rng.choice(SANS + SERIF_CAPS), rng.randint(34, 52))
        heading = (200, 20, 30) if rng.random() < 0.3 else (20, 20, 20)
        blocks = [text_block([lines[0]], f, heading + (255,))] + [text_block([s], f, (25, 25, 25, 255)) for s in lines[1:]]
        w = max(b.width for b in blocks) + 40
        h = sum(b.height for b in blocks) + 40
        out = Image.new("RGBA", (w, h), (245, 245, 240, 255))
        y = 20
        for b in blocks:
            out.alpha_composite(b, ((w - b.width) // 2, y)); y += b.height
        return out
    return sign_picture(lines, rng.choice(["panel", "letters", "plaque", "panel"]), rng)   # same styles as names


def main():
    how_many = int(sys.argv[1]) if len(sys.argv) > 1 else 3000
    rng = random.Random(13)
    backgrounds = sorted(p for p in (YOLO_DIR / "images" / "train").glob("*.jpg")
                         if not p.name.startswith(("syn_", "bsyn_")))
    styles = ["inscription", "letters", "letters", "panel", "panel", "plaque", "awning"]
    building_crops = other_crops = 0
    names_made = lookalikes_made = 0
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
        plan = ["name"] if rng.random() < 0.9 else []
        if plan and rng.random() < 0.15:
            plan.append("name")
        if rng.random() < 0.5 or not plan:
            plan.append("other")
        for what in plan:
            style = rng.choice(styles)
            # Width: from far away (5% of the photo) to a whole shop front (75%); plaques stay small.
            width = W * math.exp(rng.uniform(math.log(0.05), math.log(0.75)))
            if style == "plaque" or what == "other":
                width *= rng.uniform(0.3, 0.7)
            blur = rng.choice([0, 0, 0.5, 1.0, 1.5]) * (width / 300 + 0.3)
            if what == "name":
                picture = sign_picture(lines_of(name(rng), rng), style, rng)
            else:
                picture = notice(rng.choice(LOOKALIKE_TEXT), rng)
            sign = light(tilt(picture, width, rng), photo, rng, blur)
            spot = place(photo, sign, taken, rng)
            if not spot:
                continue
            photo.paste(sign, spot, sign)
            b = sign.getchannel("A").point(lambda a: 255 if a > 100 else 0).getbbox()
            if not b:
                continue
            box = (spot[0] + b[0], spot[1] + b[1], spot[0] + b[2], spot[1] + b[3])
            (new_boxes if what == "name" else new_others).append(box)
            taken.append(box)
        if not new_boxes and not new_others:
            continue

        out = f"bsyn_{n:05d}"
        photo.save(YOLO_DIR / "images" / "train" / f"{out}.jpg", quality=rng.randint(65, 92))
        with open(YOLO_DIR / "labels" / "train" / f"{out}.txt", "w") as f:
            for line in lines:
                f.write(line + "\n")
            for x1, y1, x2, y2 in new_boxes:
                f.write(f"{BUILDING} {(x1 + x2) / 2 / W:.6f} {(y1 + y2) / 2 / H:.6f} {(x2 - x1) / W:.6f} {(y2 - y1) / H:.6f}\n")
        names_made += len(new_boxes); lookalikes_made += len(new_others)
        for i, box in enumerate(new_boxes):
            if building_crops < MAX_BUILDING_CROPS and box[2] - box[0] >= 12:
                save_crop(photo, box, CROPS / "building_sign", f"{out}_{i}.jpg"); building_crops += 1
        for i, box in enumerate(new_others):
            if other_crops < MAX_OTHER_CROPS and box[2] - box[0] >= 12:
                save_crop(photo, box, CROPS / "other", f"{out}_o{i}.jpg"); other_crops += 1
        if (n + 1) % 500 == 0:
            print(f"  {n + 1}/{how_many} photos")
    print(f"added {names_made} made-up building names and {lookalikes_made} look-alikes to the training photos;"
          f" checker gets {building_crops} building names and {other_crops} look-alikes")


if __name__ == "__main__":
    main()
