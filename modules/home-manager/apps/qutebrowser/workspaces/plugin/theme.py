# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# A Python port of Zen Browser's color math (https://github.com/zen-browser/desktop,
# src/zen/spaces/ZenGradientGenerator.mjs, and its color presets from
# src/browser/base/content/zen-panels/theme-picker.inc, MPL 2.0).

"""Space colors: a Zen space's theme turned into the colors the window paints.

Each space keeps its theme exactly as Zen keeps it, and as Zen's sync sends
it (ZenSpacesSyncModel: a space record carries `theme` as it is):

  {"type": "gradient",
   "gradientColors": [{"c": [r, g, b], "isCustom": false,
                       "algorithm": "float", "isPrimary": true,
                       "lightness": 85, "position": {"x": 182, "y": 182},
                       "type": "explicit-lightness"}, ...],
   "opacity": 0.5, "texture": 0}

A custom color has "isCustom": true and "c" a CSS color ("#336699"). The
colors are made the way Zen's ZenGradientGenerator.mjs makes them, in the
dark scheme without window transparency (Linux):
  - each color is laid over a dark underlay (#131313) at an alpha that grows
    with the opacity (0.25 to 0.8 gives 0.2 to 0.88); a custom one as it is;
  - two colors: a gradient from the primary one to the other along the
    window's diagonal, mixed in OKLab, reached at 75% of the way;
  - a third color: laid over that, from nothing at the top to 90% at the
    bottom;
  - no color: Zen's plain dark background (#131313, the sidebar #17171a);
  - the text is the primary color's tint of white (or of black, when dark
    text reads better on it), at 90%.

Pure Python (no Qt): tests/qutebrowser-workspaces/test_theme.py.
"""

import colorsys
import math
import re

# Zen's numbers (ZenGradientGenerator.mjs, theme-picker.inc on Linux).
MIN_OPACITY, MAX_OPACITY = 0.25, 0.8
MIN_LAYER_ALPHA, MAX_LAYER_ALPHA = 0.2, 0.88
TEXT_OPACITY = 0.9
TEXT_TINT = 0.12
GRADIENT_STOPS = 12
BASE_GRADIENT_END = 0.75
OVERLAY_MAX_ALPHA = 0.9
CUSTOM_GRADIENT_ANGLE = -30
UNDERLAY = (19, 19, 19)
BLANK_BACKGROUND = (19, 19, 19)       # "#131313": behind the page
BLANK_TOOLBAR = (23, 23, 26)          # the sidebar and bars, no theme
# The accent of a space with no color: Zen takes the desktop's accent; this
# stands in for it (blended as Zen blends "AccentColor").
DESKTOP_ACCENT = (53, 132, 228)
PICKER_SIZE = 364                     # calculateInitialPosition's circle

# Zen's color presets (theme-picker.inc): (r, g, b), lightness. The first
# nine are its first page; then the light ones, the dark ones.
PRESETS = [
    ((242, 234, 228), 95), ((242, 155, 187), 95), ((166, 114, 157), 65),
    ((242, 94, 107), 95), ((255, 133, 88), 100), ((248, 213, 88), 97),
    ((52, 232, 149), 91), ((108, 186, 217), 85), ((102, 103, 137), 54),
    ((254, 251, 250), 100), ((255, 233, 243), 100), ((241, 209, 236), 95),
    ((255, 203, 209), 100), ((255, 224, 211), 100), ((255, 249, 229), 100),
    ((222, 253, 235), 99), ((220, 243, 252), 99), ((197, 198, 229), 90),
    ((78, 58, 90), 35), ((105, 53, 88), 41), ((143, 64, 66), 56),
    ((177, 109, 64), 69), ((215, 179, 93), 84), ((205, 204, 164), 80),
    ((122, 169, 130), 66), ((34, 97, 73), 38), ((38, 69, 107), 42),
]
# Zen's color harmonies: hue turns (degrees) for the extra colors.
HARMONIES = {
    "complementary": [180],
    "singleAnalogous": [310],
    "splitComplementary": [150, 210],
    "analogous": [50, 310],
    "triadic": [120, 240],
}


# --- color spaces --------------------------------------------------------------

def _to_linear(c):
    a = abs(c)
    return math.copysign(a / 12.92 if a <= 0.04045
                         else ((a + 0.055) / 1.055) ** 2.4, c)


def _to_gamma(c):
    a = abs(c)
    return math.copysign(a * 12.92 if a <= 0.0031308
                         else 1.055 * a ** (1 / 2.4) - 0.055, c)


def srgb_to_linear(channel):
    return _to_linear(channel / 255)


def linear_to_srgb(c):
    return min(255.0, max(0.0, _to_gamma(c) * 255))


def _cbrt(x):
    return math.copysign(abs(x) ** (1 / 3), x)


def rgb_to_oklab(rgb):
    lr, lg, lb = (srgb_to_linear(v) for v in rgb)
    l_ = _cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
    m_ = _cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
    s_ = _cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
    return (0.2104542553 * l_ + 0.793617785 * m_ - 0.0040720468 * s_,
            1.9779984951 * l_ - 2.428592205 * m_ + 0.4505937099 * s_,
            0.0259040371 * l_ + 0.7827717662 * m_ - 0.808675766 * s_)


def oklab_to_rgb(lab):
    lab_l, lab_a, lab_b = lab
    l_ = (lab_l + 0.3963377774 * lab_a + 0.2158037573 * lab_b) ** 3
    m_ = (lab_l - 0.1055613458 * lab_a - 0.0638541728 * lab_b) ** 3
    s_ = (lab_l - 0.0894841775 * lab_a - 1.291485548 * lab_b) ** 3
    return (linear_to_srgb(4.0767416621 * l_ - 3.3077115913 * m_
                           + 0.2309699292 * s_),
            linear_to_srgb(-1.2684380046 * l_ + 2.6097574011 * m_
                           - 0.3413193965 * s_),
            linear_to_srgb(-0.0041960863 * l_ - 0.7034186147 * m_
                           + 1.707614701 * s_))


def mix_oklab(rgb1, rgb2, t):
    """Zen's mixBase (its chroma and hue easing are 0: a plain OKLab mix)."""
    lab1, lab2 = rgb_to_oklab(rgb1), rgb_to_oklab(rgb2)
    return oklab_to_rgb(tuple(a + (b - a) * t for a, b in zip(lab1, lab2)))


def mix_linear(rgb1, rgb2, t):
    return tuple(linear_to_srgb(srgb_to_linear(a)
                                + (srgb_to_linear(b) - srgb_to_linear(a)) * t)
                 for a, b in zip(rgb1, rgb2))


def _round(x):
    """JavaScript's Math.round (half up; Python's round() goes to even)."""
    return int(math.floor(x + 0.5))


def blend(rgb1, rgb2, percentage):
    """Zen's blendColors: percentage of rgb1, the rest of rgb2."""
    p = percentage / 100
    return tuple(_round(a * p + b * (1 - p)) for a, b in zip(rgb1, rgb2))


def luminance(rgb):
    def channel(v):
        v /= 255
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    r, g, b = (channel(v) for v in rgb)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(rgb1, rgb2):
    l1, l2 = luminance(rgb1), luminance(rgb2)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)


def parse_color(value):
    """(r, g, b) from Zen's [r, g, b] or a CSS color text; None if neither."""
    if isinstance(value, (list, tuple)) and len(value) >= 3:
        try:
            return tuple(max(0, min(255, int(round(float(v)))))
                         for v in value[:3])
        except (TypeError, ValueError):
            return None
    if not isinstance(value, str):
        return None
    text = value.strip().lower()
    match = re.fullmatch(r"#([0-9a-f]{3}|[0-9a-f]{6})", text)
    if match:
        digits = match.group(1)
        if len(digits) == 3:
            digits = "".join(d * 2 for d in digits)
        return tuple(int(digits[i:i + 2], 16) for i in (0, 2, 4))
    match = re.fullmatch(r"rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)"
                         r"(?:[\s,/]+[\d.]+%?)?\s*\)", text)
    if match:
        return tuple(max(0, min(255, int(round(float(v)))))
                     for v in match.groups())
    return None


def parse_colors(text):
    """The colors of :ws-color and the menu: Zen preset numbers (with their
    lightness), #rrggbb or rgb(...) texts; "none" for no color. A list of
    (rgb, lightness or None); ValueError for a word that is no color."""
    words = [w for w in text.replace(",", " ").split() if w]
    joined = []
    for word in words:   # "rgb(1 2 3)" split into pieces: put them together
        if joined and joined[-1].startswith("rgb") and ")" not in joined[-1]:
            joined[-1] += " " + word
        else:
            joined.append(word)
    if [w.lower() for w in joined] in ([], ["none"], ["default"]):
        return []
    out = []
    for word in joined:
        if word.isdigit():
            number = int(word)
            if not 1 <= number <= len(PRESETS):
                raise ValueError(f"Zen's colors go from 1 to {len(PRESETS)}.")
            out.append(PRESETS[number - 1])
            continue
        rgb = parse_color(word)
        if rgb is None:
            raise ValueError(f"Not a color: {word!r} (a number, #rrggbb or "
                             "rgb(r, g, b)).")
        out.append((rgb, None))
    if len(out) > 3:
        raise ValueError("A space has three colors at most, as in Zen.")
    return out


def hex_color(rgb):
    return "#%02x%02x%02x" % tuple(_round(v) for v in rgb)


# --- a theme -------------------------------------------------------------------

def colors_of(theme):
    """The usable color entries of a theme (dicts with a color)."""
    if not isinstance(theme, dict):
        return []
    out = []
    for entry in theme.get("gradientColors") or []:
        if isinstance(entry, dict) and parse_color(entry.get("c")):
            out.append(entry)
    return out


def opacity_of(theme):
    try:
        value = float((theme or {}).get("opacity", 0.5))
    except (TypeError, ValueError):
        value = 0.5
    return value if math.isfinite(value) else 0.5


def layer_alpha(opacity):
    """How much of a color covers the dark underlay at this opacity."""
    span = MAX_OPACITY - MIN_OPACITY
    intensity = min(1.0, max(0.0, (opacity - MIN_OPACITY) / span))
    return MIN_LAYER_ALPHA + (MAX_LAYER_ALPHA - MIN_LAYER_ALPHA) * intensity ** 2


def composite(rgb, alpha, underlay=UNDERLAY):
    return tuple(_round(c * alpha + u * (1 - alpha))
                 for c, u in zip(rgb, underlay))


def painted(entry, opacity):
    """The color a theme entry paints (a custom one exactly as picked)."""
    rgb = parse_color(entry.get("c"))
    if entry.get("isCustom"):
        return rgb
    return composite(rgb, layer_alpha(opacity))


def primary_entry(entries):
    for entry in entries:
        if entry.get("isPrimary"):
            return entry
    return entries[len(entries) // 2] if entries else None


def desktop_accent():
    """Zen's native accent in the dark scheme ("AccentColor")."""
    rgb = blend(DESKTOP_ACCENT, BLANK_TOOLBAR, 80)
    return blend(rgb, (0, 0, 0), 40)


def dominant(theme):
    """The color the text and the accents follow (Zen's most dominant one),
    and whether the theme is the default one (no color)."""
    entry = primary_entry(colors_of(theme))
    if entry is None:
        return desktop_accent(), True
    if entry.get("isCustom"):
        # Zen takes the desktop's accent for a custom primary color.
        return desktop_accent(), False
    return parse_color(entry["c"]), False


def should_be_dark(accent, opacity):
    """Zen's shouldBeDarkMode: light text when it reads better on the color."""
    bg = composite(accent, layer_alpha(opacity))
    titles = title_colors(accent)
    dark_text = blend(titles["dark"], bg, TEXT_OPACITY * 100)
    light_text = blend(titles["light"], bg, TEXT_OPACITY * 100)
    return contrast(bg, dark_text) > contrast(bg, light_text)


def title_colors(accent):
    # "light" is the text of a light theme (dark), "dark" of a dark one.
    return {"light": blend(accent, (0, 0, 0), TEXT_TINT * 100),
            "dark": blend(accent, (255, 255, 255), TEXT_TINT * 100)}


def accent_for_ui(accent, dark):
    """Zen's getAccentColorForUI: as it is for light text; for dark text
    more saturated, its lightness drawn to 62% (the desktop is dark)."""
    r, g, b = accent
    if dark or r == g == b:
        return tuple(accent)
    h, light, s = colorsys.rgb_to_hls(r / 255, g / 255, b / 255)
    saturation = min(1.0, s + 0.3)
    light = light * 0.4 + 0.62 * 0.6
    return tuple(_round(v * 255)
                 for v in colorsys.hls_to_rgb(h, light, saturation))


def base_line(width, height):
    """Where Zen's gradient runs in a width x height window: its start and
    end points (it runs left to right, a little down; zen-browser-ui.css)."""
    width, height = max(1.0, float(width)), max(1.0, float(height))
    tan = height / width
    dx = min(width, width / tan)
    dy = min(height, height * tan)
    slope = math.atan2(dy, dx)
    x0, y0 = (width - dx) / 2, (height - dy) / 2
    span = dx * math.cos(slope) + dy * math.sin(slope)
    return ((x0, y0),
            (x0 + span * math.cos(slope), y0 + span * math.sin(slope)))


def custom_line(width, height):
    """The line of a gradient with custom colors (CSS -30deg): from the
    bottom right to the top left, through the middle."""
    angle = math.radians(CUSTOM_GRADIENT_ANGLE)
    sin, cos = math.sin(angle), math.cos(angle)
    length = abs(width * sin) + abs(height * cos)
    cx, cy = width / 2, height / 2
    dx, dy = sin * length / 2, -cos * length / 2
    return (cx - dx, cy - dy), (cx + dx, cy + dy)


def background(theme, toolbar=True):
    """What to paint, as data for the Qt side:

      {"kind": "solid", "color": rgb}
      {"kind": "linear", "line": "base" | "custom",
       "stops": [(position, rgb), ...], "overlay": rgb or None}

    toolbar: the sidebar and bars (else: behind the page; the same unless
    the theme has no color).
    """
    entries = colors_of(theme)
    opacity = opacity_of(theme)
    if not entries:
        return {"kind": "solid",
                "color": BLANK_TOOLBAR if toolbar else BLANK_BACKGROUND}
    if len(entries) == 1:
        return {"kind": "solid", "color": painted(entries[0], opacity)}
    if any(e.get("isCustom") for e in entries):
        last = len(entries) - 1
        return {"kind": "linear", "line": "custom", "overlay": None,
                "stops": [(i / last, painted(e, opacity))
                          for i, e in enumerate(entries)]}
    ordered = sorted(entries, key=lambda e: 0 if e.get("isPrimary") else 1)
    rgbs = [parse_color(e["c"]) for e in ordered]
    alpha = layer_alpha(opacity)
    stops = []
    for i in range(GRADIENT_STOPS):
        position = i / (GRADIENT_STOPS - 1)
        t = min(1.0, max(0.0, position / BASE_GRADIENT_END))
        stops.append((position, composite(mix_oklab(rgbs[0], rgbs[1], t),
                                          alpha)))
    overlay = composite(rgbs[2], alpha) if len(rgbs) > 2 else None
    return {"kind": "linear", "line": "base", "stops": stops,
            "overlay": overlay}


def average(paint):
    """One color standing for a background (for the bars and menus)."""
    if paint["kind"] == "solid":
        return paint["color"]
    colors = [rgb for _pos, rgb in paint["stops"]]
    mean = tuple(sum(c[i] for c in colors) / len(colors) for i in range(3))
    if paint.get("overlay"):
        mean = tuple(m * 0.7 + o * 0.3 for m, o in zip(mean, paint["overlay"]))
    return tuple(_round(v) for v in mean)


def mix(rgb1, alpha1, weight1, rgb2, alpha2=1.0):
    """CSS color-mix(in srgb, rgb1/alpha1 weight1, rgb2/alpha2): (rgb, alpha),
    premultiplied as CSS mixes colors with transparency."""
    weight2 = 1 - weight1
    alpha = alpha1 * weight1 + alpha2 * weight2
    if alpha <= 0:
        return (0, 0, 0), 0.0
    rgb = tuple(_round((a * alpha1 * weight1 + b * alpha2 * weight2) / alpha)
                for a, b in zip(rgb1, rgb2))
    return rgb, alpha


def palette(theme):
    """The colors of the window for a theme, with Zen's values for the
    sidebar's parts (zen-theme.css, zen-workspaces.css, vertical-tabs.css,
    zen-folders.css), each (rgb, alpha) over the background."""
    accent, default = dominant(theme)
    opacity = opacity_of(theme)
    dark = True if default else should_be_dark(accent, opacity)
    titles = title_colors(accent)
    text = titles["dark"] if dark else titles["light"]
    primary = accent_for_ui(accent, dark)        # --zen-primary-color
    toolbar = background(theme, toolbar=True)
    base = average(toolbar)
    white, black = (255, 255, 255), (0, 0, 0)
    # --zen-branding-bg-reverse: #e2e2e2 (dark scheme), #101010 (light).
    reverse = (226, 226, 226) if dark else (16, 16, 16)
    colors_primary = mix(primary, 1, 0.2, (16, 16, 16))[0]
    if dark:
        selected = mix(white, 0.18, 0.95, primary)
        essential = ((68, 64, 64), 0.85) if default \
            else mix(primary, 1, 0.6, (132, 132, 132), 0.85)
        essential_hover = ((68, 64, 64), 0.75) if default \
            else mix(primary, 1, 0.7, (132, 132, 132), 0.85)
        folder_back = mix(primary, 1, 0.6, (193, 193, 193))[0]
        folder_front = mix(primary, 1, 0.6, black)[0]
        folder_stroke = mix(colors_primary, 1, 0.15, (235, 235, 235))[0]
    else:
        selected = mix(white, 0.8, 0.98, primary)
        essential = (white, 0.85)
        essential_hover = (white, 0.8)
        folder_back = mix(primary, 1, 0.6, (128, 128, 128))[0]
        folder_front = mix(primary, 1, 0.3, white)[0]
        folder_stroke = mix(primary, 1, 0.5, black)[0]
    ink = white if dark else black
    return {
        "dark": dark,
        "toolbar": toolbar,                       # the sidebar, the frame
        "page": background(theme, toolbar=False),
        "base": base,                             # one color for the bars
        "text": text,                             # --toolbox-textcolor
        "text_alpha": TEXT_OPACITY,
        "accent": primary,
        "hover": (reverse, 0.07),                 # rows and buttons
        "pressed": (reverse, 0.10),
        "selected": selected,                     # the selected tab
        "shadow": (black, 0.05 if dark else 0.15),
        "field": (text, TEXT_OPACITY * (0.15 if dark else 0.08)),
        "field_hover": (ink, 0.10 if dark else 0.06),
        "tile_hover": (ink, 0.2 if dark else 0.06),
        "essential": essential,                   # the selected Essential
        "essential_hover": essential_hover,
        "line": (ink, 0.1),
        "dot": (ink, 0.4),                        # a space without an icon
        "folder": {"back": folder_back, "front": folder_front,
                   "stroke": folder_stroke},
        "page_shadow": (black, 0.24),
        "menu": composite(base, 0.25, (30, 30, 33)) if dark
        else composite(base, 0.25, (250, 250, 252)),
    }


# --- making a theme ------------------------------------------------------------

def hsv_lightness(rgb):
    """Zen's "lightness" of an explicit-lightness color: its brightness."""
    return _round(max(rgb) / 255 * 100)


def initial_position(rgb):
    """Where Zen's picker puts a color's dot (calculateInitialPosition, as
    Zen computes it: its saturation is taken as a percentage, so the dots
    sit near the middle)."""
    r, g, b = (v / 255 for v in rgb)
    high, low = max(r, g, b), min(r, g, b)
    d = high - low
    if d == 0:
        hue = 0.0
    elif high == r:
        hue = ((g - b) / d) % 6
    elif high == g:
        hue = (b - r) / d + 2
    else:
        hue = (r - g) / d + 4
    light = (high + low) / 2
    saturation = 0 if d == 0 else d / (1 - abs(2 * light - 1))
    angle = hue * 60 / 360 * 2 * math.pi
    radius = PICKER_SIZE / 2
    x = PICKER_SIZE / 2 + radius * (saturation / 100) * math.cos(angle)
    y = PICKER_SIZE / 2 + radius * (saturation / 100) * math.sin(angle)
    return {"x": _round(x), "y": _round(y)}


def harmony(rgb, kind="analogous"):
    """The extra colors of a harmony: the color's hue turned, its saturation
    and brightness kept (as Zen turns the dots around its circle)."""
    h, s, v = colorsys.rgb_to_hsv(*(c / 255 for c in rgb))
    out = []
    for turn in HARMONIES.get(kind, []):
        hue = (h + turn / 360) % 1.0
        out.append(tuple(_round(c * 255)
                         for c in colorsys.hsv_to_rgb(hue, s, v)))
    return out


def make_theme(colors, opacity=0.5, algorithm="floating", lightness=None,
               texture=0):
    """A theme in Zen's layout from colors: (r, g, b) tuples (on Zen's
    circle) or CSS texts (custom colors, painted as they are). The first
    is the primary one; three at most, as in Zen. algorithm: Zen's harmony
    the colors came from ("floating": each where it was put)."""
    entries = []
    for i, color in enumerate(list(colors)[:3]):
        custom = isinstance(color, str)
        rgb = parse_color(color)
        if rgb is None:
            raise ValueError(f"Not a color: {color!r}")
        entries.append({
            "c": hex_color(rgb) if custom else list(rgb),
            "isCustom": custom,
            "algorithm": algorithm,
            "isPrimary": i == 0,
            "lightness": (lightness if lightness is not None and i == 0
                          else hsv_lightness(rgb)),
            "position": None if custom else initial_position(rgb),
            "type": "explicit-lightness",
        })
    opacity = min(MAX_OPACITY, max(MIN_OPACITY, float(opacity)))
    return {"type": "gradient", "gradientColors": entries,
            "opacity": round(opacity, 3), "texture": texture}


def with_opacity(theme, opacity):
    """The theme with another intensity (Zen's opacity slider)."""
    out = dict(theme or {})
    out.setdefault("type", "gradient")
    out.setdefault("gradientColors", [])
    out["opacity"] = round(min(MAX_OPACITY, max(MIN_OPACITY, float(opacity))), 3)
    return out


def describe(theme):
    """A theme in a few words (menus, the space's tooltip)."""
    entries = colors_of(theme)
    if not entries:
        return "no color"
    names = [hex_color(parse_color(e["c"])) for e in entries]
    return " → ".join(names) + f" ({int(round(opacity_of(theme) * 100))}%)"
