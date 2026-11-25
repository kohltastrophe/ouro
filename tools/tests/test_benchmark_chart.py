"""Benchmark SVG chart rendering and OKLCH palette tests. MIT."""

from __future__ import annotations

import pathlib
import sys
import unittest
import xml.etree.ElementTree as ET

BENCH_DIR = pathlib.Path(__file__).resolve().parents[2] / "docs" / "benchmarks"
sys.path.insert(0, str(BENCH_DIR))
import chart  # noqa: E402


def _relative_luminance(hex_color: str) -> float:
    rgb = [int(hex_color[i : i + 2], 16) / 255.0 for i in (1, 3, 5)]
    linear = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]


def _contrast_against_white(hex_color: str) -> float:
    return 1.05 / (_relative_luminance(hex_color) + 0.05)


class BenchmarkChartTests(unittest.TestCase):
    def test_rainbow_matches_reactivity_oklch_palette_and_wcag_aa(self) -> None:
        expected_5 = ["#B13065", "#A25100", "#008016", "#007CA6", "#6851C3"]
        self.assertEqual(chart.rainbow(0), [])
        self.assertEqual(chart.rainbow(4), expected_5[:4])
        self.assertEqual(chart.rainbow(5), expected_5)

        for n in range(1, 11):
            palette = chart.rainbow(n)
            self.assertEqual(len(palette), n)
            for color in palette:
                ratio = _contrast_against_white(color)
                self.assertGreaterEqual(
                    ratio,
                    4.5,
                    msg=f"color {color} (n={n}) contrast {ratio:.2f} < 4.5 vs #FFFFFF",
                )

    def test_render_mode_svgs_valid_xml_dark_mode_dnf_and_oklch_fills(self) -> None:
        sample_results = {
            "meta": {
                "luau_version": "0.748",
                "ouro_version": "0.1.0",
                "fiu_label": "fast",
                "luauception_version": "0.654",
                "cpu": "AMD Ryzen 7 5800X 8-Core Processor",
                "footprint": {
                    "ouro": {"files": 38, "bytes": 920000},
                    "fiu": {"files": 2, "bytes": 46000},
                    "luauception": {"full_bytes": 5670000},
                },
            },
            "modes": {
                "codegen": {
                    "vm": [
                        {
                            "name": "arith-100k",
                            "ouro": {"status": "ok", "p50Ms": 1.0},
                            "ouro_guarded": {"status": "ok", "p50Ms": 1.3},
                            "fiu_fast": {"status": "ok", "p50Ms": 2.8},
                            "luauception": {"status": "ok", "p50Ms": 40.0},
                        },
                        {
                            "name": "pcall-2k",
                            "ouro": {"status": "ok", "p50Ms": 4.0},
                            "ouro_guarded": {"status": "ok", "p50Ms": 4.5},
                            "fiu_fast": {"status": "ok", "p50Ms": 6.0},
                            "luauception": {"status": "error"},
                        },
                    ],
                    "compile": [
                        {
                            "name": "runtime-50KiB",
                            "ouro": {"status": "ok", "p50Ms": 20.0},
                            "luauception": {"status": "ok", "p50Ms": 300.0},
                        }
                    ],
                    "cold_load_run": {
                        "name": "cold-load-run",
                        "ouro": {"status": "ok", "p50Ms": 0.04},
                        "fiu_fast": {"status": "ok", "p50Ms": 0.12},
                        "luauception": {"status": "ok", "p50Ms": 4.0},
                    },
                    "cold_require": {
                        "ouro_root_ms": 0.4,
                        "fiu_ms": 1.2,
                        "luauception_full_ms": 400.0,
                    },
                }
            },
        }

        for opaque in (False, True):
            full_svg, small_svg, full_h, small_h = chart.render_mode_svgs(
                sample_results, mode="codegen", opaque=opaque
            )
            self.assertGreater(full_h, small_h)
            full_root = ET.fromstring(full_svg)
            small_root = ET.fromstring(small_svg)
            self.assertTrue(full_root.tag.endswith("svg"))
            self.assertTrue(small_root.tag.endswith("svg"))
            self.assertIn("@media (prefers-color-scheme:dark)", full_svg)
            self.assertIn("DNF (error)", full_svg)
            for hex_fill in ("#B13065", "#A25100", "#008016", "#007CA6"):
                self.assertIn(f'fill="{hex_fill}"', small_svg)
            self.assertNotIn("#8F6000", small_svg)
            if opaque:
                self.assertIn(".bg{fill:#fff}", small_svg)
            else:
                self.assertIn(".bg{fill:none}", small_svg)


if __name__ == "__main__":
    unittest.main()
