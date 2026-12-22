"""Tests for the space colors (plugin/theme.py): no Qt needed.

The expected colors were computed by Zen's own functions
(src/zen/spaces/ZenGradientGenerator.mjs: compositeOverUnderlay, mixBase,
shouldBeDarkMode, titleColors), run in Node on these themes.

Run: python3 -m unittest discover -s tests/qutebrowser-workspaces -p 'test_*.py'
"""

import os
import sys
import unittest

PLUGIN = os.path.join(os.path.dirname(__file__), "..", "..", "modules",
                      "home-manager", "apps", "qutebrowser", "workspaces",
                      "plugin")
sys.path.insert(0, os.path.abspath(PLUGIN))

import theme  # noqa: E402


def colors(*entries, opacity=0.5):
    return {"type": "gradient", "opacity": opacity, "texture": 0,
            "gradientColors": [dict(c=list(rgb), isPrimary=primary)
                               for rgb, primary in entries]}


# (theme, single color or gradient stops, dark text?, titles light/dark)
ZEN = [
    (colors(((108, 186, 217), True)),
     (49, 76, 86), True, ((13, 22, 26), (237, 247, 250))),
    (colors(((242, 234, 228), True), opacity=0.8),
     (215, 208, 203), False, ((29, 28, 27), (253, 252, 252))),
    (colors(((255, 203, 209), True), ((52, 232, 149), False), opacity=0.6),
     [(131, 106, 109), (123, 109, 106), (115, 111, 103), (107, 113, 99),
      (98, 114, 96), (88, 116, 92), (76, 118, 89), (62, 119, 85),
      (42, 120, 82), (35, 120, 81), (35, 120, 81), (35, 120, 81)],
     True, ((31, 24, 25), (255, 249, 249))),
    (colors(((78, 58, 90), False), ((143, 64, 66), True), ((34, 97, 73), False),
            opacity=0.35),
     [(47, 29, 29), (45, 29, 30), (43, 29, 31), (41, 29, 32), (40, 29, 32),
      (38, 29, 33), (36, 28, 34), (34, 28, 34), (33, 28, 35), (32, 28, 35),
      (32, 28, 35), (32, 28, 35)],
     True, ((17, 8, 8), (242, 232, 232))),
]


class ZenColorTests(unittest.TestCase):

    def test_same_colors_as_zen(self):
        for th, expected, dark, titles in ZEN:
            paint = theme.background(th)
            if isinstance(expected, tuple):
                self.assertEqual(paint, {"kind": "solid", "color": expected})
            else:
                self.assertEqual([rgb for _pos, rgb in paint["stops"]], expected)
                self.assertEqual(paint["stops"][0][0], 0)
                self.assertEqual(paint["stops"][-1][0], 1)
            accent, default = theme.dominant(th)
            self.assertFalse(default)
            self.assertEqual(theme.should_be_dark(accent, theme.opacity_of(th)),
                             dark)
            t = theme.title_colors(accent)
            self.assertEqual((t["light"], t["dark"]), titles)

    def test_third_color_is_the_overlay(self):
        paint = theme.background(ZEN[3][0])
        self.assertEqual(paint["line"], "base")
        self.assertEqual(paint["overlay"],
                         theme.composite((34, 97, 73), theme.layer_alpha(0.35)))

    def test_no_color_is_zens_plain_dark(self):
        for th in (None, {}, theme.make_theme([]),
                   {"gradientColors": [{"c": "not a color"}]}):
            self.assertEqual(theme.background(th),
                             {"kind": "solid", "color": (23, 23, 26)})
            self.assertEqual(theme.background(th, toolbar=False),
                             {"kind": "solid", "color": (19, 19, 19)})
            p = theme.palette(th)
            self.assertTrue(p["dark"])

    def test_custom_colors_are_painted_as_they_are(self):
        th = theme.make_theme(["#336699"])
        self.assertEqual(th["gradientColors"][0]["c"], "#336699")
        self.assertTrue(th["gradientColors"][0]["isCustom"])
        self.assertEqual(theme.background(th)["color"], (0x33, 0x66, 0x99))
        two = theme.make_theme(["#336699", "rgb(10, 20, 30)"])
        paint = theme.background(two)
        self.assertEqual((paint["kind"], paint["line"]), ("linear", "custom"))
        self.assertEqual(paint["stops"], [(0.0, (0x33, 0x66, 0x99)),
                                          (1.0, (10, 20, 30))])

    def test_layer_alpha_follows_zens_slider(self):
        self.assertAlmostEqual(theme.layer_alpha(0.25), 0.2)
        self.assertAlmostEqual(theme.layer_alpha(0.8), 0.88)
        self.assertAlmostEqual(theme.layer_alpha(0.1), 0.2)
        self.assertAlmostEqual(theme.layer_alpha(1.0), 0.88)

    def test_light_color_gets_dark_text(self):
        p = theme.palette(ZEN[1][0])
        self.assertFalse(p["dark"])
        self.assertEqual(p["text"], (29, 28, 27))


class MakeThemeTests(unittest.TestCase):

    def test_zen_layout(self):
        th = theme.make_theme([(108, 186, 217)], opacity=0.6, lightness=85)
        self.assertEqual(set(th), {"type", "gradientColors", "opacity",
                                   "texture"})
        self.assertEqual((th["type"], th["opacity"], th["texture"]),
                         ("gradient", 0.6, 0))
        entry, = th["gradientColors"]
        self.assertEqual(entry["c"], [108, 186, 217])
        self.assertEqual(entry["lightness"], 85)
        self.assertEqual((entry["isPrimary"], entry["isCustom"],
                          entry["algorithm"], entry["type"]),
                         (True, False, "floating", "explicit-lightness"))
        # Zen's calculateInitialPosition puts the dot near the middle.
        self.assertTrue(180 <= entry["position"]["x"] <= 186)
        self.assertTrue(180 <= entry["position"]["y"] <= 186)

    def test_harmony_and_limits(self):
        extra = theme.harmony((255, 0, 0), "analogous")
        self.assertEqual(len(extra), 2)
        th = theme.make_theme([(255, 0, 0)] + extra + [(0, 0, 0)],
                              opacity=2, algorithm="analogous")
        self.assertEqual(len(th["gradientColors"]), 3)
        self.assertEqual(th["opacity"], 0.8)
        self.assertEqual([c["isPrimary"] for c in th["gradientColors"]],
                         [True, False, False])
        with self.assertRaises(ValueError):
            theme.make_theme(["nope"])

    def test_opacity_and_words(self):
        th = theme.with_opacity(theme.make_theme([(10, 20, 30)]), 0.1)
        self.assertEqual(th["opacity"], 0.25)
        self.assertIn("#0a141e", theme.describe(th))
        self.assertEqual(theme.describe(None), "no color")

    def test_parse_color(self):
        self.assertEqual(theme.parse_color("#abc"), (0xaa, 0xbb, 0xcc))
        self.assertEqual(theme.parse_color("rgba(1, 2, 3, 0.5)"), (1, 2, 3))
        self.assertEqual(theme.parse_color([300, -4, 7.6]), (255, 0, 8))
        self.assertIsNone(theme.parse_color("blue"))

    def test_gradient_line_runs_left_to_right(self):
        (x0, y0), (x1, y1) = theme.base_line(1600, 1000)
        self.assertAlmostEqual(x0, 0)
        self.assertAlmostEqual(y0, 187.5)
        self.assertGreater(x1, 1500)
        self.assertGreater(y1, y0)


if __name__ == "__main__":
    unittest.main()
