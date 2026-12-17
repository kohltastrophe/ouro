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
            "luau_version": "0.750",
            "ouro_version": "0.3.0",
            "finu_ref": "7ff8432",
            "luauception_version": "0.654",
            "cpu": "AMD Ryzen 7 5800X 8-Core Processor",
            "footprint": {
                "ouro": {"files": 38, "bytes": 920000},
                "finu": {"files": 1, "bytes": 153919},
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
                        "luauception": {"status": "ok", "p50Ms": 40.0},
                    },
                    {
                        "name": "pcall-2k",
                        "ouro": {"status": "ok", "p50Ms": 4.0},
                        "ouro_guarded": {"status": "ok", "p50Ms": 4.5},
                        "finu": {"status": "ok", "p50Ms": 5.2},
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
                    "luauception": {"status": "ok", "p50Ms": 4.0},
                },
                "cold_require": {
                    "ouro_root_ms": 0.4,
                    "ouro_vm_ms": 18.0,
                    "finu_ms": 2.1,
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
            self.assertIn("Ouro vs Finu vs LuauCeption", small_svg)
            self.assertNotIn("Fiu", small_svg)
            self.assertNotIn("Fiu", full_svg)
            self.assertIn("2/2 fastest", small_svg)
            self.assertIn("Finu VM (150 KiB)", full_svg)
            self.assertIn("Finu runs v9 bytecode lowered from Ouro O2", full_svg)
            self.assertIn("cold-require (root)", full_svg)
            self.assertIn("cold-require (vm)", full_svg)
            self.assertIn("@media (prefers-color-scheme:dark)", full_svg)
            self.assertIn("DNF (error)", full_svg)
            for hex_fill in ("#B13065", "#A25100", "#008016", "#6851C3"):
                self.assertIn(f'fill="{hex_fill}"', small_svg)
            self.assertNotIn("#8F6000", small_svg)
            if opaque:
                self.assertIn(".bg{fill:#fff}", small_svg)
            else:
                self.assertIn(".bg{fill:none}", small_svg)

    def test_standalone_footer_omits_luauception_and_finu_notes(self) -> None:
        standalone = {
            "meta": {
                "luau_version": "0.750",
                "ouro_version": "0.3.0",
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
        import io
        import tarfile
        import tempfile
        from unittest import mock

        downloads: list[tuple[str, pathlib.Path]] = []
        tar_urls: list[str] = []

        def fake_download_bytes(url: str) -> bytes:
            tar_urls.append(url)
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w:gz") as tf:
                for rel in ("Source/init.luau", "Source/BakedVM/init.luau"):
                    data = b"-- stub\n"
                    ti = tarfile.TarInfo(name=f"LuauCompila-{bench.PINNED_LUAUCOMPILA_SHA}/{rel}")
                    ti.size = len(data)
                    tf.addfile(ti, io.BytesIO(data))
            return buf.getvalue()

        def fake_download(url: str, dest: pathlib.Path) -> None:
            downloads.append((url, dest))
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text("-- stub\n", encoding="utf-8")

        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = pathlib.Path(tmp)
            with (
                mock.patch.object(bench, "_download_bytes", side_effect=fake_download_bytes),
                mock.patch.object(bench, "_download_file", side_effect=fake_download),
            ):
                compila_src, finu_path, lc_dir = bench.fetch_pinned_deps(cache_dir)

            self.assertEqual(compila_src, cache_dir / "luaucompila" / "Source")
            self.assertTrue((compila_src / "init.luau").is_file())
            self.assertTrue((compila_src / "BakedVM" / "init.luau").is_file())
            self.assertEqual(finu_path, cache_dir / "fin" / "Finu" / "Source.luau")
            self.assertEqual(lc_dir, cache_dir / "luauception")

            self.assertEqual(
                tar_urls,
                [f"https://codeload.github.com/vantoanvh/LuauCompila/tar.gz/{bench.PINNED_LUAUCOMPILA_SHA}"],
            )
            expected_urls = [
                f"https://raw.githubusercontent.com/SovereignSatellite/Fin/{bench.PINNED_FIN_SHA}/Finu/Source.luau",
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
            return mock.Mock(returncode=0, stdout='{"status":"ok","checked":{"vm":186}}\n', stderr="")

        with (
            mock.patch.object(bench, "_stage_bench_inputs"),
            mock.patch.object(bench.subprocess, "run", side_effect=fake_run),
        ):
            bench.verify_suite(None, None, None)

        self.assertEqual(seen_cwds, [bench.ROOT, bench.ROOT])

    def test_category_rollups_luaucompila_and_anti_game_cliff_validator(self) -> None:
        rows = []
        for cat in ("calls", "tables", "loops"):
            for i in range(8):
                rows.append(
                    {
                        "name": f"{cat}/w{i}",
                        "category": cat,
                        "host": {"status": "ok", "p50Ms": 0.1},
                        "ouro": {"status": "ok", "p50Ms": 0.8},
                        "luaucompila_vm": {"status": "ok", "p50Ms": 0.9},
                        "luaucompila_baked": {"status": "ok", "p50Ms": 0.6},
                    }
                )
        sample = {
            "meta": {
                "luau_version": "0.750",
                "ouro_version": "0.3.0",
                "luaucompila_ref": "7bdfafc",
                "cpu": "Test CPU",
                "footprint": {
                    "ouro": {"files": 41, "bytes": 1100000},
                    "luaucompila_vm": {"files": 19, "bytes": 576481},
                    "luaucompila_baked": {"files": 138, "bytes": 10698795},
                },
            },
            "modes": {
                "interp": {
                    "categories": ["calls", "tables", "loops"],
                    "vm": rows,
                    "compile": [
                        {
                            "name": "src/Internal/Parser.luau",
                            "ouro": {"status": "ok", "p50Ms": 8.0},
                            "luaucompila": {"status": "ok", "p50Ms": 7.0},
                        }
                    ],
                    "cold_load_run": {
                        "name": "cold-load-run",
                        "ouro": {"status": "ok", "p50Ms": 0.08},
                        "luaucompila_vm": {"status": "ok", "p50Ms": 0.12},
                    },
                }
            },
        }
        full_svg, small_svg, _, _ = chart.render_mode_svgs(sample, mode="interp")
        self.assertTrue(ET.fromstring(full_svg).tag.endswith("svg"))
        self.assertTrue(ET.fromstring(small_svg).tag.endswith("svg"))
        self.assertIn("VM execution (by category)", full_svg)
        self.assertIn("Ouro vs LuauCompila", small_svg)
        self.assertIn("Headless Luau 0.750", small_svg)
        self.assertIn("10.20 MiB", full_svg)
        self.assertNotIn("—", full_svg)
        self.assertNotIn("—", small_svg)
        for text_el in ET.fromstring(full_svg).iter():
            if text_el.tag.endswith("text") and text_el.attrib.get("class") == "tm s95":
                self.assertLessEqual(len("".join(text_el.itertext())), 150)
        self.assertGreaterEqual(_contrast_against_white(chart.PARTICIPANT_COLORS["luaucompila_baked"]), 4.5)

        valid_pairs = [{"id": f"perturb/p{i}", "ratio": 1.4} for i in range(18)]
        valid_guarded = [{"id": f"perturb/p{i}", "ratio": 1.9} for i in range(18)]
        bench.check_anti_game_payload(
            {"status": "ok", "expectedCount": 18, "pairs": valid_pairs, "guardedPairs": valid_guarded}
        )
        # Empty / incomplete payloads must fail (BENCH-02)
        with self.assertRaises(RuntimeError):
            bench.check_anti_game_payload({"status": "ok", "pairs": [], "guardedPairs": []})
        with self.assertRaises(RuntimeError):
            bench.check_anti_game_payload(
                {
                    "status": "ok",
                    "expectedCount": 18,
                    "pairs": valid_pairs,
                    "guardedPairs": [{"id": "perturb/cliff", "ratio": 3.1}] + valid_guarded[1:],
                }
            )
        # _aggregate_rounds joins by ID, preserves failures, and takes min of minMs (BENCH-01)
        agg = bench._aggregate_rounds(
            [
                {
                    "categories": ["calls"],
                    "vm": [
                        {"name": "b", "category": "calls", "ouro": {"status": "ok", "p50Ms": 2.0, "minMs": 1.8}},
                        {"name": "a", "category": "calls", "ouro": {"status": "error", "error": "boom"}},
                    ],
                },
                {
                    "categories": ["calls"],
                    "vm": [
                        {"name": "a", "category": "calls", "ouro": {"status": "ok", "p50Ms": 1.0, "minMs": 0.9}},
                        {"name": "b", "category": "calls", "ouro": {"status": "ok", "p50Ms": 3.0, "minMs": 2.5}},
                    ],
                },
            ]
        )
        by_name = {row["name"]: row for row in agg["vm"]}
        self.assertEqual(by_name["b"]["ouro"]["minMs"], 1.8)
        self.assertNotEqual(by_name["a"]["ouro"]["status"], "ok")

        # F21: REAL_COMPILE_CORPORA compiles internal src/Internal/Compiler.luau (not thin facade)
        self.assertIn("src/Internal/Compiler.luau", [rel for rel, _ in bench.REAL_COMPILE_CORPORA])
        # F22: _aggregate_rounds aggregates cold_load_run, deserialize, and sandbox_cold + format_comparison tolerates DNF
        agg_all = bench._aggregate_rounds(
            [
                {
                    "categories": [],
                    "vm": [{"name": "x", "ouro": {"status": "error", "error": "fail"}, "ouro_guarded": {"status": "ok", "p50Ms": 2.0}}],
                    "deserialize": [{"name": "r10", "deserialize": {"status": "ok", "p50Ms": 4.0, "minMs": 3.5}}],
                    "cold_load_run": {"ouro": {"status": "ok", "p50Ms": 1.0, "minMs": 0.9}},
                    "sandbox_cold": {"ouro_run_source": {"status": "ok", "p50Ms": 2.0, "minMs": 1.8}},
                },
                {
                    "categories": [],
                    "vm": [{"name": "x", "ouro": {"status": "ok", "p50Ms": 1.0}, "ouro_guarded": {"status": "ok", "p50Ms": 4.0}}],
                    "deserialize": [{"name": "r10", "deserialize": {"status": "ok", "p50Ms": 6.0, "minMs": 3.2}}],
                    "cold_load_run": {"ouro": {"status": "ok", "p50Ms": 3.0, "minMs": 0.7}},
                    "sandbox_cold": {"ouro_run_source": {"status": "ok", "p50Ms": 4.0, "minMs": 1.5}},
                },
            ]
        )
        self.assertAlmostEqual(agg_all["deserialize"][0]["deserialize"]["p50Ms"], 5.0)
        self.assertAlmostEqual(agg_all["deserialize"][0]["deserialize"]["minMs"], 3.2)
        self.assertAlmostEqual(agg_all["cold_load_run"]["ouro"]["p50Ms"], 2.0)
        self.assertAlmostEqual(agg_all["cold_load_run"]["ouro"]["minMs"], 0.7)
        self.assertAlmostEqual(agg_all["sandbox_cold"]["ouro_run_source"]["p50Ms"], 3.0)
        dnf_report = bench.format_comparison(
            {"modes": {"interp": {"vm": [{"name": "x", "ouro": {"status": "error", "error": "e"}, "ouro_guarded": {"status": "ok", "p50Ms": 2.0}}]}}},
            {"modes": {"interp": {"vm": [{"name": "x", "ouro": {"status": "ok", "p50Ms": 1.0}, "ouro_guarded": {"status": "ok", "p50Ms": 2.0}}]}}},
        )
        self.assertIn("DNF", dnf_report)
        # Q03: check_anti_game_payload enforces host-normalized normRatio <= 2.0x
        with self.assertRaises(RuntimeError):
            bench.check_anti_game_payload(
                {
                    "status": "ok",
                    "expectedCount": 18,
                    "pairs": [{"id": "perturb/norm_cliff", "ratio": 2.1, "normRatio": 2.2}] + valid_pairs[1:],
                    "guardedPairs": valid_guarded,
                }
            )


if __name__ == "__main__":
    unittest.main()
