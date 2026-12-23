#!/usr/bin/env python3
"""Turn the emoji CSV, fonts and icons into the binary tables emote.S embeds.

Everything slow happens here, once, at build time: shaping and scaling emoji,
rasterising text, and building the search index. The picker only copies bytes.

Usage: build_assets.py OUTPUT_DIR
"""

import csv
import struct
import sys
import unicodedata
from pathlib import Path

import gi

gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf
from PIL import Image, ImageChops, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
STATIC = ROOT / "static"
TEXT_FONTS = Path("/usr/share/fonts/truetype/noto")

# Size of one emoji in the grid. Noto's bitmaps are 136x128, so this is exactly 1/4.
EMOJI_W, EMOJI_H = 34, 32

# Must match the layout constants in emote.S.
ENTRY_SIZE = (491, 36)
CELL_SIZE = (49, 42)
NAV_SIZE = 36
ICON_SIZE = 20

BLOCKLIST = {"component", "extras-openmoji", "extras-unicode"}
CATEGORIES = [
    ("recent", "Recently Used"),
    ("smileys-people", "Smileys & People"),
    ("animals-nature", "Animals & Nature"),
    ("food-drink", "Food & Drink"),
    ("activities", "Activities"),
    ("travel-places", "Travel & Places"),
    ("objects", "Objects"),
    ("symbols", "Symbols"),
    ("flags", "Flags"),
]
DEFAULT_RECENT = ["🙂", "😄", "❤️", "👍", "🤞", "🔥", "🤣", "😍", "😭"]
PALETTE = ["bg", "entry", "accent", "navsel", "line", "sel", "hover", "dim", "text", "border", "thumb"]
LIGHT = "ffffff ebebeb 77a5d4 ebebeb e4e4e4 dae8fa f1f1f2 6c6c70 2e3436 c4c4c6 c4c4c6".split()
DARK = "2b2b2e 3c3c40 5a8fc8 3f3f44 3d3d41 35485f 38383c a4a4aa f2f2f2 505056 66666c".split()


def load_emojis():
    """Return base emojis in display order, each with its five skin tones if it has them."""
    order = {name: i for i, (name, _title) in enumerate(CATEGORIES)}
    emojis, by_char = [], {}
    with open(STATIC / "emojis.csv", newline="") as source:
        for row in csv.DictReader(source):
            group = row["group"]
            if group in BLOCKLIST:
                continue
            if group in ("smileys-emotion", "people-body"):
                group = "smileys-people"
            if row["skintone"]:
                base = by_char.get(row["skintone_base_emoji"])
                if base is not None and row["skintone"] in "12345":
                    base["tones"][int(row["skintone"])] = row["emoji"]
                continue
            tags = [t for f in (row["tags"], row["openmoji_tags"]) for t in f.split(", ") if t]
            name = row["annotation"]
            emoji = {
                "char": row["emoji"],
                "name": name[:1].upper() + name[1:],
                "tags": tags,
                "category": order[group],
                "tones": {},
            }
            emojis.append(emoji)
            by_char[row["emoji"]] = emoji
    emojis.sort(key=lambda e: e["category"])
    for emoji in emojis:
        if len(emoji["tones"]) != 5:
            emoji["tones"] = {}
    return emojis


def make_charset(names):
    """Map every character to one byte. ASCII stays put, the rest gets codes from 128."""
    extra = sorted({c for n in names for c in n if ord(c) > 126} | set("“”"))
    charset = {chr(c): c for c in range(32, 127)}
    charset.update({c: 128 + i for i, c in enumerate(extra)})
    return charset


def fold(text):
    text = text.replace("’", "'").replace("“", '"').replace("”", '"').lower()
    text = unicodedata.normalize("NFKD", text)
    return text.encode("ascii", "ignore")


def render_emoji(font, char):
    image = Image.new("RGBA", (136 * 3, 160), (0, 0, 0, 0))
    ImageDraw.Draw(image).text((0, 0), char, font=font, embedded_color=True)
    box = image.getbbox()
    if box is None:
        raise SystemExit(f"The emoji font has no glyph for {char!r}")
    advance = font.getlength(char)
    joined = advance <= 137
    if joined:
        # Bitmaps share one 136x128 frame. Keep it, so relative sizes and baselines survive.
        top = min(box[1], max(0, box[3] - 128))
        cell = image.crop((0, top, 136, top + 128))
    else:
        part = image.crop(box)
        part.thumbnail((136, 128), Image.LANCZOS)
        cell = Image.new("RGBA", (136, 128), (0, 0, 0, 0))
        cell.paste(part, ((136 - part.width) // 2, (128 - part.height) // 2))
    red, green, blue, alpha = cell.split()
    planes = [ImageChops.multiply(p, alpha) for p in (blue, green, red)] + [alpha]
    planes = [p.resize((EMOJI_W, EMOJI_H), Image.BOX) for p in planes]
    return Image.merge("RGBA", planes).tobytes(), joined


def glyph_payload(glyphs):
    """Body of a RENDER AddGlyphs request: count, ids, metrics, padded A8 rows."""
    ids, infos, data = b"", b"", b""
    for code, (mask, left, top, advance) in sorted(glyphs.items()):
        ids += struct.pack("<I", code)
        infos += struct.pack("<HHhhhh", mask.width, mask.height, left, top, advance, 0)
        stride = (mask.width + 3) & ~3
        raw = mask.tobytes()
        for y in range(mask.height):
            data += raw[y * mask.width : (y + 1) * mask.width].ljust(stride, b"\0")
    payload = struct.pack("<I", len(glyphs)) + ids + infos + data
    if len(payload) > 60000:
        raise SystemExit("A glyph set does not fit the picker's output buffer")
    return payload


def text_glyphs(file, size, charset):
    font = ImageFont.truetype(str(TEXT_FONTS / file), size)
    glyphs = {}
    for char, code in charset.items():
        left, top, right, bottom = font.getbbox(char, anchor="ls")
        width, height = max(1, right - left), max(1, bottom - top)
        mask = Image.new("L", (width, height), 0)
        ImageDraw.Draw(mask).text((-left, -top), char, font=font, fill=255, anchor="ls")
        glyphs[code] = (mask, -left, -top, round(font.getlength(char)))
    return glyphs


def rounded(size, radius, outline=0):
    scale = 8
    big = Image.new("L", (size[0] * scale, size[1] * scale), 0)
    box = (0, 0, big.width - 1, big.height - 1)
    if outline:
        ImageDraw.Draw(big).rounded_rectangle(box, radius * scale, outline=255, width=outline * scale)
    else:
        ImageDraw.Draw(big).rounded_rectangle(box, radius * scale, fill=255)
    return big.resize(size, Image.BOX)


def icon_mask(path):
    pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_size(str(path), ICON_SIZE, ICON_SIZE)
    mode = "RGBA" if pixbuf.get_has_alpha() else "RGB"
    size = (pixbuf.get_width(), pixbuf.get_height())
    image = Image.frombytes(mode, size, pixbuf.get_pixels(), "raw", mode, pixbuf.get_rowstride())
    return image.convert("RGBA").getchannel("A")


def search_icon():
    big = Image.new("L", (160, 160), 0)
    draw = ImageDraw.Draw(big)
    draw.ellipse((14, 14, 114, 114), outline=255, width=17)
    draw.line((100, 100, 140, 140), fill=255, width=20)
    return big.resize((16, 16), Image.BOX)


def offsets(chunks):
    table, position = [0], 0
    for chunk in chunks:
        position += len(chunk)
        table.append(position)
    return struct.pack(f"<{len(table)}I", *table), b"".join(chunks)


def palette(colours):
    return b"".join(struct.pack("<4H", *(int(c[i : i + 2], 16) * 257 for i in (0, 2, 4)), 0xFFFF) for c in colours)


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    emojis = load_emojis()
    count = len(emojis)
    charset = make_charset([e["name"] for e in emojis])

    def encode(text):
        return bytes(charset[c] for c in text)

    # Slots 0..count-1 are the base emojis; toned ones follow in groups of five.
    chars, tone_base = [e["char"] for e in emojis], []
    for emoji in emojis:
        tone_base.append(len(chars) if emoji["tones"] else 0xFFFF)
        chars += [emoji["tones"][tone] for tone in sorted(emoji["tones"])]

    font = ImageFont.truetype(
        str(STATIC / "fonts/NotoColorEmoji.ttf"), 109, layout_engine=ImageFont.Layout.RAQM
    )
    pixels, split = [], []
    for char in chars:
        data, joined = render_emoji(font, char)
        pixels.append(data)
        if not joined:
            split.append(char)
    (out / "pixels.bin").write_bytes(b"".join(pixels))

    names = [encode(e["name"]) for e in emojis]
    haystack = [b"\0" + b"\0".join(fold(t) for t in [e["name"], *e["tags"]]) + b"\0" for e in emojis]
    strings = [c.encode() for c in chars]
    for label, chunks in (("str", strings), ("name", names), ("hay", haystack)):
        table, blob = offsets(chunks)
        (out / f"{label}_off.bin").write_bytes(table)
        (out / f"{label}.bin").write_bytes(blob)

    (out / "tone_base.bin").write_bytes(struct.pack(f"<{count}H", *tone_base))
    starts = [sum(e["category"] < c for e in emojis) for c in range(len(CATEGORIES) + 1)]
    (out / "cat_start.bin").write_bytes(struct.pack(f"<{len(starts)}H", *starts))
    plain = [c.replace("\ufe0f", "") for c in chars]
    recent = [plain.index(c.replace("\ufe0f", "")) for c in DEFAULT_RECENT]
    (out / "default_recent.bin").write_bytes(struct.pack(f"<{len(recent)}H", *recent))

    body = text_glyphs("NotoSans-Regular.ttf", 14, charset)
    bold = text_glyphs("NotoSans-Bold.ttf", 15, charset)
    (out / "font0.bin").write_bytes(glyph_payload(body))
    (out / "font1.bin").write_bytes(glyph_payload(bold))
    (out / "width0.bin").write_bytes(bytes(body[c][3] if c in body else 0 for c in range(256)))
    widest = max(sum(bold[c][3] for c in name) for name in names)
    if widest > 430:
        raise SystemExit(f"The longest emoji name is {widest}px and does not fit the footer")

    icons = STATIC / "icons/hicolor/scalable/actions"
    shapes = [
        rounded(ENTRY_SIZE, 8),
        rounded(ENTRY_SIZE, 8, outline=2),
        rounded(CELL_SIZE, 6),
        rounded((NAV_SIZE, NAV_SIZE), NAV_SIZE // 2),
        search_icon(),
    ] + [icon_mask(icons / f"emote-category-{name}-symbolic.svg") for name, _title in CATEGORIES]
    (out / "font2.bin").write_bytes(glyph_payload({i: (m, 0, 0, 0) for i, m in enumerate(shapes)}))

    (out / "pal_light.bin").write_bytes(palette(LIGHT))
    (out / "pal_dark.bin").write_bytes(palette(DARK))

    constants = {
        "N_EMOJI": count,
        "N_SLOTS": len(chars),
        "EMOJI_W": EMOJI_W,
        "EMOJI_H": EMOJI_H,
        "N_CATS": len(CATEGORIES),
        "N_DEFAULT": len(recent),
        "N_COLOURS": len(PALETTE),
        "CH_LQUOTE": charset["“"],
        "CH_RQUOTE": charset["”"],
        "STR_MAX": max(map(len, strings)),
        **{f"C_{name.upper()}": i for i, name in enumerate(PALETTE)},
        **{f"S_{name}": i for i, name in enumerate(["ENTRY", "RING", "CELL", "NAV", "SEARCH", "ICONS"])},
    }
    header = "".join(f"#define {name} {value}\n" for name, value in constants.items())
    (out / "assets.h").write_text(header)
    titles = "".join(
        f"title{i}: .byte {', '.join(map(str, [len(t), *encode(t)]))}\n" for i, (_n, t) in enumerate(CATEGORIES)
    )
    (out / "titles.inc").write_text(titles)
    print(f"{count} emojis, {len(chars)} with skin tones, {len(split)} the font cannot join, longest name {widest}px")


if __name__ == "__main__":
    main()
