"""Benchmark SVG chart rendering, piecewise scale, stable palette, and CLI tests. MIT."""

from __future__ import annotations

import pathlib
import sys
import unittest
import xml.etree.ElementTree as ET

BENCH_DIR = pathlib.Path(__file__).resolve().parents[2] / "docs" / "benchmarks"
sys.path.insert(0, str(BENCH_DIR))
import bench  # noqa: E402
import chart  # noqa: E402


def _relative_luminance(hex_color: str) -> float:
    rgb = [int(hex_color[i : i + 2], 16) / 255.0 for i in (1, 3, 5)]
    linear = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]


def _contrast_against_white(hex_color: str) -> float:
    return 1.05 / (_relative_luminance(hex_color) + 0.05)


def _sample_results() -> dict:
    return {
        "meta": {
            "luau_version": "0.749",
            "ouro_version": "0.1.1",
            "finu_ref": "7ff8432",
            "fiu_label": "fast",
            "luauception_version": "0.654",
            "cpu": "AMD Ryzen 7 5800X 8-Core Processor",
            "footprint": {
                "ouro": {"files": 38, "bytes": 920000},
                "finu": {"files": 1, "bytes": 153919},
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
                        "finu": {"status": "ok", "p50Ms": 1.9},
                        "fiu_fast": {"status": "ok", "p50Ms": 2.8},
                        "luauception": {"status": "ok", "p50Ms": 40.0},
                    },
                    {
                        "name": "pcall-2k",
                        "ouro": {"status": "ok", "p50Ms": 4.0},
                        "ouro_guarded": {"status": "ok", "p50Ms": 4.5},
                        "finu": {"status": "ok", "p50Ms": 5.2},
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
                    "finu": {"status": "ok", "p50Ms": 0.09},
                    "fiu_fast": {"status": "ok", "p50Ms": 0.12},
                    "luauception": {"status": "ok", "p50Ms": 4.0},
                },
                "cold_require": {
                    "ouro_root_ms": 0.4,
                    "ouro_vm_ms": 18.0,
                    "finu_ms": 2.1,
                    "fiu_ms": 1.2,
                    "luauception_full_ms": 400.0,
                    "luauception_vm_ms": 180.0,
                },
            },
            "interp": {
                "vm": [
                    {
                        "name": "arith-100k",
                        "ouro": {"status": "ok", "p50Ms": 2.0},
                        "ouro_guarded": {"status": "ok", "p50Ms": 2.6},
                        "finu": {"status": "ok", "p50Ms": 1.0},
                        "fiu_fast": {"status": "ok", "p50Ms": 5.0},
                        "luauception": {"status": "ok", "p50Ms": 40.0},
                    },
                ],
                "compile": [
                    {
                        "name": "runtime-50KiB",
                        "ouro": {"status": "ok", "p50Ms": 40.0},
                        "luauception": {"status": "ok", "p50Ms": 300.0},
                    }
                ],
                "cold_load_run": {
                    "name": "cold-load-run",
                    "ouro": {"status": "ok", "p50Ms": 0.15},
                    "finu": {"status": "ok", "p50Ms": 0.10},
                },
            },
        },
    }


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

    def test_piecewise_scale_expands_competitive_zone(self) -> None:
        layout = chart.make_layout(opaque=False)
        x0 = layout.x0
        x1 = layout.xrel(1.0)
        x3 = layout.xrel(3.0)
        x10 = layout.xrel(10.0)
        self.assertAlmostEqual((x3 - x0) / layout.plot_w, chart.BREAK_FRAC, places=4)
        self.assertGreater(x1 - x0, 150.0)
        self.assertAlmostEqual(x10, layout.x1, places=4)
        self.assertEqual(layout.xrel(50.0), x10)

    def test_stable_colors_across_codegen_and_interp(self) -> None:
        sample = _sample_results()
        _, small_cg, _, _ = chart.render_mode_svgs(sample, mode="codegen")
        full_interp, _, _, _ = chart.render_mode_svgs(sample, mode="interp")
        # Ouro stays #B13065 and Finu stays #A25100 even when Finu ranks #1 in interp mode.
        self.assertEqual(chart.PARTICIPANT_COLORS["ouro"], "#B13065")
        self.assertEqual(chart.PARTICIPANT_COLORS["finu"], "#A25100")
        self.assertIn('fill="#B13065"', small_cg)
        self.assertIn('fill="#B13065"', full_interp)
        self.assertIn('fill="#A25100"', full_interp)

    def test_render_mode_svgs_valid_xml_dark_mode_dnf_dual_cold_require_and_footer(self) -> None:
        sample_results = _sample_results()

        for opaque in (False, True):
            full_svg, small_svg, full_h, small_h = chart.render_mode_svgs(
                sample_results, mode="codegen", opaque=opaque
            )
            self.assertGreater(full_h, small_h)
            full_root = ET.fromstring(full_svg)
            small_root = ET.fromstring(small_svg)
            self.assertTrue(full_root.tag.endswith("svg"))
            self.assertTrue(small_root.tag.endswith("svg"))
            self.assertIn("Ouro vs Finu vs Fiu vs LuauCeption", small_svg)
            self.assertIn("2/2 fastest", small_svg)
            self.assertIn("Finu VM (150 KiB)", full_svg)
            self.assertIn("Finu runs v9 bytecode lowered from Ouro O2", full_svg)
            self.assertIn("cold-require (root)", full_svg)
            self.assertIn("cold-require (vm)", full_svg)
            self.assertIn("@media (prefers-color-scheme:dark)", full_svg)
            self.assertIn("DNF (error)", full_svg)
            for hex_fill in ("#B13065", "#A25100", "#008016", "#007CA6", "#6851C3"):
                self.assertIn(f'fill="{hex_fill}"', small_svg)
            self.assertNotIn("#8F6000", small_svg)
            if opaque:
                self.assertIn(".bg{fill:#fff}", small_svg)
            else:
                self.assertIn(".bg{fill:none}", small_svg)

    def test_standalone_footer_omits_luauception_and_finu_notes(self) -> None:
        standalone = {
            "meta": {
                "luau_version": "0.749",
                "ouro_version": "0.1.1",
                "cpu": "Test CPU",
                "footprint": {"ouro": {"files": 38, "bytes": 920000}},
            },
            "modes": {
                "codegen": {
                    "vm": [
                        {
                            "name": "arith-100k",
                            "ouro": {"status": "ok", "p50Ms": 1.0},
                            "ouro_guarded": {"status": "ok", "p50Ms": 1.2},
                        }
                    ],
                    "compile": [{"name": "tiny-120B", "ouro": {"status": "ok", "p50Ms": 0.05}}],
                    "cold_load_run": {"name": "cold-load-run", "ouro": {"status": "ok", "p50Ms": 0.04}},
                }
            },
        }
        full_svg, small_svg, _, _ = chart.render_mode_svgs(standalone, mode="codegen")
        self.assertNotIn("LuauCeption errors on pcall-2k", small_svg)
        self.assertNotIn("LuauCeption errors on pcall-2k", full_svg)
        self.assertNotIn("Finu runs v9", small_svg)
        self.assertNotIn("Finu runs v9", full_svg)

    def test_dynamic_ouro_version_and_compare_formatter(self) -> None:
        import tomllib

        expected = tomllib.loads((bench.ROOT / "wally.toml").read_text(encoding="utf-8"))["package"]["version"]
        self.assertEqual(bench._ouro_version(), expected)
        base = _sample_results()
        curr = _sample_results()
        curr["modes"]["codegen"]["vm"][0]["ouro"]["p50Ms"] = 0.8
        report = bench.format_comparison(base, curr)
        self.assertIn("CODEGEN DELTA", report)
        self.assertIn("-20.0%", report)

    def test_fetch_pinned_deps_downloads_exact_urls(self) -> None:
        import tempfile
        from unittest import mock

        downloads: list[tuple[str, pathlib.Path]] = []

        def fake_download(url: str, dest: pathlib.Path) -> None:
            downloads.append((url, dest))
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text("-- stub\n", encoding="utf-8")

        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = pathlib.Path(tmp)
            with mock.patch.object(bench, "_download_file", side_effect=fake_download):
                finu_path, fiu_path, lc_dir = bench.fetch_pinned_deps(cache_dir)

            self.assertEqual(finu_path, cache_dir / "fin" / "Finu" / "Source.luau")
            self.assertEqual(fiu_path, cache_dir / "fiu" / "Source.lua")
            self.assertEqual(lc_dir, cache_dir / "luauception")
            self.assertEqual(bench.PINNED_FIU_SHA, "fa1983d39f11f2b650b871d7a2d4e3b4c3e4ef2b")

            expected_urls = [
                f"https://raw.githubusercontent.com/SovereignSatellite/Fin/{bench.PINNED_FIN_SHA}/Finu/Source.luau",
                "https://raw.githubusercontent.com/rce-incorporated/Fiu/fa1983d39f11f2b650b871d7a2d4e3b4c3e4ef2b/Source.lua",
                f"https://github.com/RadiatedExodus/LuauCeption/releases/download/{bench.PINNED_LC_VERSION}/Luau.LuauCeption.Full.{bench.PINNED_LC_VERSION}.luau",
                f"https://github.com/RadiatedExodus/LuauCeption/releases/download/{bench.PINNED_LC_VERSION}/Luau.LuauCeption.Compiler.{bench.PINNED_LC_VERSION}.luau",
                f"https://github.com/RadiatedExodus/LuauCeption/releases/download/{bench.PINNED_LC_VERSION}/Luau.LuauCeption.VM.{bench.PINNED_LC_VERSION}.luau",
            ]
            self.assertEqual([url for url, _ in downloads], expected_urls)
            for _, dest in downloads:
                self.assertTrue(dest.is_file())

    def test_run_luau_defaults_cwd_to_repo_root(self) -> None:
        from unittest import mock

        seen_cwds: list[pathlib.Path | None] = []

        def fake_run(cmd, *, cwd=None, **_kwargs):
            seen_cwds.append(cwd)
            return mock.Mock(returncode=0, stdout='{"status":"ok","checked":{"vm":13}}\n', stderr="")

        with mock.patch.object(bench.subprocess, "run", side_effect=fake_run):
            bench.verify_suite(None, None)

        self.assertEqual(seen_cwds, [bench.ROOT, bench.ROOT])


if __name__ == "__main__":
    unittest.main()
