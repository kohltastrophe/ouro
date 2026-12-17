#!/usr/bin/env python3
"""Render Ouro comparative benchmark results to adaptive light/dark transparent SVGs.

Writes `chart-small.svg` (default `-O2` interpreter geometric-mean card, falling back
to codegen if interpreter data is absent), `chart-interp.svg` (full `-O2` interpreter
breakdown), `chart.svg` (full `--codegen -O2` breakdown), and `chart-small-codegen.svg`
into `--out-dir` (default: `docs/benchmarks`).
"""

from __future__ import annotations

import argparse
from collections.abc import Sequence
from dataclasses import dataclass, field
import html
import json
import math
from pathlib import Path
import re
from typing import Any

BENCH_DIR = Path(__file__).resolve().parent
DEFAULT_RESULTS = BENCH_DIR / "results.json"

W = 960
M_T_TRANS = 10
M_L_TRANS = 0
M_R_TRANS = 10
M_T_OPAQUE = 24
M_L_OPAQUE = 24
M_R_OPAQUE = 24
GUTTER = 256

# Piecewise x-axis: expand the competitive 0-3x zone across 70% of plot width
# so 1.00x bars hold inline labels cleanly and 1x-2.5x deltas stay legible,
# while compressing the 3x-10x+ outlier tail into the remaining 30%.
BREAK_REL = 3.0
BREAK_FRAC = 0.70
MAX_REL = 10.0
TICKS: tuple[float, ...] = (1.0, 1.5, 2.0, 3.0, 6.0, 10.0)

BAR_H = 15
BAR_GAP = 4
GROUP_PAD = 11
SECTION_HEAD = 30
HERO_BAR_H = 23
HERO_GAP = 7

PARTICIPANT_ORDER = (
    "ouro",
    "ouro_guarded",
    "luaucompila_vm",
    "luaucompila_baked",
    "finu",
    "luauception",
)
COMPILE_ORDER = ("ouro", "luaucompila", "luauception")
ALL_ORDER = PARTICIPANT_ORDER + ("luaucompila",)


@dataclass(frozen=True)
class Layout:
    opaque: bool
    m_t: int
    m_l: int
    m_r: int
    x0: int
    x1: int
    plot_w: int

    def xrel(self, v: float) -> float:
        clamped = min(max(v, 0.0), MAX_REL)
        if clamped <= BREAK_REL:
            frac = (clamped / BREAK_REL) * BREAK_FRAC
        else:
            frac = BREAK_FRAC + ((clamped - BREAK_REL) / (MAX_REL - BREAK_REL)) * (1.0 - BREAK_FRAC)
        return self.x0 + frac * self.plot_w


@dataclass(frozen=True)
class ParticipantMeta:
    key: str
    short_name: str
    scope: str
    repo_name: str
    tag: str
    url: str | None


@dataclass
class Canvas:
    behind: list[str] = field(default_factory=list)
    front: list[str] = field(default_factory=list)
    group_index: int = 0


def make_layout(opaque: bool = False) -> Layout:
    m_t = M_T_OPAQUE if opaque else M_T_TRANS
    m_l = M_L_OPAQUE if opaque else M_L_TRANS
    m_r = M_R_OPAQUE if opaque else M_R_TRANS
    x0 = m_l + GUTTER
    x1 = W - m_r
    return Layout(opaque=opaque, m_t=m_t, m_l=m_l, m_r=m_r, x0=x0, x1=x1, plot_w=x1 - x0)


def _oklch_to_hex(L: float, C: float, H: float) -> str:
    h = math.radians(H)
    a, b = C * math.cos(h), C * math.sin(h)

    l_ = L + 0.3963377774 * a + 0.2158037573 * b
    m_ = L - 0.1055613458 * a - 0.0638541728 * b
    s_ = L - 0.0894841775 * a - 1.2914855480 * b
    l, m, s = l_**3, m_**3, s_**3

    r = +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    bl = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s

    def to_srgb(u: float) -> int:
        u = max(0.0, min(1.0, u))
        u = 1.055 * u ** (1 / 2.4) - 0.055 if u > 0.0031308 else 12.92 * u
        return round(max(0.0, min(1.0, u)) * 255)

    return f"#{to_srgb(r):02X}{to_srgb(g):02X}{to_srgb(bl):02X}"


def rainbow(n: int, L: float = 0.52, C: float = 0.17) -> list[str]:
    """Generate `n` perceptual Oklch bar colors matching luau-reactivity-benchmark (WCAG AA vs white)."""
    if n <= 0:
        return []
    denom = max(n, 5)
    return [_oklch_to_hex(L, C, 360.0 * (i / denom)) for i in range(n)]


_BASE_PALETTE = rainbow(5)
# Stable per-participant semantic colors: never flip between interpreter and codegen charts.
PARTICIPANT_COLORS: dict[str, str] = {
    "ouro": _BASE_PALETTE[0],                             # #B13065 crimson-magenta
    "ouro_guarded": _BASE_PALETTE[2],                     # #008016 emerald
    "luaucompila_vm": _BASE_PALETTE[3],                   # #007CA6 ocean blue
    "luaucompila": _BASE_PALETTE[3],                      # #007CA6 ocean blue
    "luaucompila_baked": _oklch_to_hex(0.49, 0.11, 200),  # deep slate-teal (WCAG AA >= 4.5)
    "finu": _BASE_PALETTE[1],                             # #A25100 amber
    "luauception": _BASE_PALETTE[4],                      # #6851C3 violet
}


def participant_colors(keys: Sequence[str]) -> dict[str, str]:
    """Return stable per-participant colors across all modes and sections."""
    out: dict[str, str] = {}
    fallback = rainbow(max(len(keys), 5))
    for i, k in enumerate(keys):
        out[k] = PARTICIPANT_COLORS.get(k, fallback[i % len(fallback)])
    return out


def build_participants(meta: dict[str, Any]) -> dict[str, ParticipantMeta]:
    ouro_ver = str(meta.get("ouro_version") or "0.3.0")
    compila_ref = str(meta.get("luaucompila_ref") or "7bdfafc")
    finu_ref = str(meta.get("finu_ref") or "7ff8432")
    lc_ver = str(meta.get("luauception_version") or "0.654")
    return {
        "ouro": ParticipantMeta(
            key="ouro",
            short_name="ouro",
            scope="kohltastrophe/",
            repo_name="ouro",
            tag=ouro_ver,
            url="https://github.com/kohltastrophe/ouro",
        ),
        "ouro_guarded": ParticipantMeta(
            key="ouro_guarded",
            short_name="ouro (guarded)",
            scope="kohltastrophe/",
            repo_name="ouro (guarded)",
            tag="50M cap",
            url="https://ouro.kohl.gg/guide/pipeline/vm#execution-guards",
        ),
        "luaucompila_vm": ParticipantMeta(
            key="luaucompila_vm",
            short_name="LuauCompila VM",
            scope="vantoanvh/",
            repo_name="LuauCompila",
            tag=compila_ref,
            url="https://github.com/vantoanvh/LuauCompila",
        ),
        "luaucompila": ParticipantMeta(
            key="luaucompila",
            short_name="LuauCompila",
            scope="vantoanvh/",
            repo_name="LuauCompila",
            tag=compila_ref,
            url="https://github.com/vantoanvh/LuauCompila",
        ),
        "luaucompila_baked": ParticipantMeta(
            key="luaucompila_baked",
            short_name="BakedVM (9.7 MiB)",
            scope="vantoanvh/",
            repo_name="BakedVM",
            tag="9.7 MiB",
            url="https://github.com/vantoanvh/LuauCompila",
        ),
        "finu": ParticipantMeta(
            key="finu",
            short_name="Finu",
            scope="SovereignSatellite/",
            repo_name="Finu",
            tag=finu_ref,
            url="https://github.com/SovereignSatellite/Fin",
        ),
        "luauception": ParticipantMeta(
            key="luauception",
            short_name="LuauCeption",
            scope="RadiatedExodus/",
            repo_name="LuauCeption",
            tag=lc_ver,
            url="https://github.com/RadiatedExodus/LuauCeption",
        ),
    }


def esc(val: object) -> str:
    return html.escape(str(val), quote=True)


def fmt_tick(t: float) -> str:
    return f"{int(t)}×" if float(t).is_integer() else f"{t:g}×"


def fmt_mult(v: float) -> str:
    if v >= 10:
        return f"{v:.1f}×" if v < 20 else f"{v:.0f}×"
    return f"{v:.2f}×" if v < 2 else f"{v:.1f}×"


def fmt_hero_mult(v: float) -> str:
    if v >= 10:
        return f"{v:.1f}×"
    return f"{v:.2f}×"


def fmt_ms(ms: float) -> str:
    if ms >= 1000:
        return f"{ms:.0f} ms"
    if ms >= 100:
        return f"{ms:.1f} ms"
    if ms >= 1:
        return f"{ms:.2f} ms"
    return f"{ms:.3f} ms"


def fmt_size_bytes(n: int) -> str:
    if n >= 1048576:
        return f"{n / 1048576:.2f} MiB"
    return f"{n / 1024:.0f} KiB"


def format_cpu(raw: str) -> str:
    cpu = raw.replace("(R)", "").replace("(TM)", "")
    cpu = re.sub(r"\b\d+-Core Processor\b", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\bProcessor\b", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\bCPU\s*@.*$", "", cpu)
    cpu = re.sub(r"\s+", " ", cpu).strip()
    if len(cpu) > 34:
        cpu = cpu[:34].rstrip()
    return cpu


def _order_idx(k: str) -> int:
    return ALL_ORDER.index(k) if k in ALL_ORDER else len(ALL_ORDER)


def make_defs(opaque: bool) -> str:
    bg_light = ".bg{fill:#fff}" if opaque else ".bg{fill:none}"
    bg_dark = ".bg{fill:#0d1117}" if opaque else ""
    style = (
        "<style>"
        "text{font-family:'Inter','Segoe UI',system-ui,-apple-system,sans-serif;"
        "-webkit-font-smoothing:antialiased;font-variant-numeric:tabular-nums}"
        ".mono{font-family:ui-monospace,'SF Mono',Menlo,Consolas,monospace}"
        f"{bg_light}"
        ".tt{fill:#11181c}.tm{fill:#646d75}.tl{fill:#3a4248}.tw{fill:#fff}"
        ".grid{stroke:#e6e9ed;stroke-width:1;stroke-dasharray:2 4}"
        ".gridkey{stroke:#b8c2cc;stroke-width:1.1}"
        ".gridbrk{stroke:#cfd7df;stroke-width:1.1;stroke-dasharray:4 3}"
        ".secrule{stroke:#e4e8ec;stroke-width:1}"
        ".tailbg{fill:#11181c;opacity:.018}"
        ".zebra{fill:#11181c;opacity:.022}"
        ".b{font-weight:700}.b6{font-weight:600}"
        ".e{text-anchor:end}.m{text-anchor:middle}"
        ".o9{opacity:.92}.o7{opacity:.78}"
        ".lnk{text-decoration:none;text-decoration-thickness:.6px}"
        ".lnk:hover{fill:#11181c}"
        ".s95{font-size:9.5px}.s93{font-size:9.3px}.s85{font-size:8.5px}"
        ".s83{font-size:8.3px}.s10{font-size:10px}.s11{font-size:11px}"
        ".s12{font-size:12px}.s125{font-size:12.5px}.s13{font-size:13px}"
        ".dnfbg{fill:#f6e4e3}.dnfln{stroke:#d99b98;stroke-width:2}"
        ".dnfr{fill:url(#dnf);stroke:#d99b98;stroke-width:.8px}"
        ".dnf{fill:#9b1c1c;font-weight:700;paint-order:stroke;stroke:#f6e4e3;"
        "stroke-width:2.6px;stroke-linejoin:round}"
        "@media (prefers-color-scheme:dark){"
        ".tt{fill:#e6edf3}.tm{fill:#8b949e}.tl{fill:#c3cbd6}"
        ".grid{stroke:#21262d}.gridkey{stroke:#3e4854}.gridbrk{stroke:#36404a}"
        ".secrule{stroke:#21262d}.tailbg{fill:#ffffff;opacity:.022}"
        ".zebra{fill:#ffffff;opacity:.025}"
        ".lnk:hover{fill:#e6edf3}"
        ".dnfbg{fill:#2b1517}.dnfln{stroke:#6e2c30}"
        ".dnfr{stroke:#6e2c30}.dnf{fill:#ff8e88;stroke:#2b1517}"
        f"{bg_dark}"
        "}"
        "</style>"
    )
    return (
        "<defs>"
        f"{style}"
        '<linearGradient id="capgrad" x1="0" y1="0" x2="1" y2="0">'
        '<stop offset="0" stop-color="#fff"/>'
        '<stop offset="0.86" stop-color="#fff"/>'
        '<stop offset="1" stop-color="#fff" stop-opacity="0.18"/>'
        "</linearGradient>"
        '<mask id="capfade" maskContentUnits="objectBoundingBox">'
        '<rect width="1" height="1" fill="url(#capgrad)"/></mask>'
        '<pattern id="dnf" width="6" height="6" patternUnits="userSpaceOnUse" '
        'patternTransform="rotate(45)"><rect width="6" height="6" class="dnfbg"/>'
        '<line x1="0" y1="0" x2="0" y2="6" class="dnfln"/>'
        "</pattern></defs>"
    )


def document(body: str, h: int, opaque: bool, aria_label: str) -> str:
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{h}" '
        f'viewBox="0 0 {W} {h}" role="img" aria-label="{esc(aria_label)}">'
        + make_defs(opaque)
        + f'<rect x="0" y="0" width="{W}" height="{h}" class="bg"/>'
        + body
        + "</svg>\n"
    )


def compute_geomeans(
    rows: Sequence[dict[str, Any]],
    keys: Sequence[str],
) -> tuple[dict[str, float | None], dict[str, int], dict[str, int], dict[str, int]]:
    """Compute geometric mean of per-row relative time plus per-participant win counts."""
    logs: dict[str, list[float]] = {k: [] for k in keys}
    completed: dict[str, int] = {k: 0 for k in keys}
    dnfs: dict[str, int] = {k: 0 for k in keys}
    wins: dict[str, int] = {k: 0 for k in keys}

    for row in rows:
        ok_pairs = [
            (k, float(row[k]["p50Ms"]))
            for k in keys
            if isinstance(row.get(k), dict) and row[k].get("status") == "ok"
        ]
        if not ok_pairs:
            continue
        best = min(v for _, v in ok_pairs)
        winner_key = min(ok_pairs, key=lambda kv: (kv[1], _order_idx(kv[0])))[0]
        wins[winner_key] += 1
        for k in keys:
            cell = row.get(k)
            if not isinstance(cell, dict):
                continue
            if cell.get("status") == "ok":
                val = max(float(cell["p50Ms"]), 1e-9)
                logs[k].append(math.log(val / max(best, 1e-9)))
                completed[k] += 1
            else:
                dnfs[k] += 1

    geos = {k: math.exp(sum(xs) / len(xs)) if xs else None for k, xs in logs.items()}
    return geos, completed, dnfs, wins


def compute_category_rollups(
    rows: Sequence[dict[str, Any]],
    keys: Sequence[str],
    category_order: Sequence[str] | None = None,
) -> list[dict[str, Any]]:
    """Roll up categorized VM workloads into one geometric-mean row per category."""
    grouped: dict[str, list[dict[str, Any]]] = {}
    for row in rows:
        cat = str(row.get("category") or "general")
        grouped.setdefault(cat, []).append(row)

    ordered_cats: list[str] = []
    if category_order:
        for c in category_order:
            if c in grouped and c not in ordered_cats:
                ordered_cats.append(c)
    for c in grouped:
        if c not in ordered_cats:
            ordered_cats.append(c)

    out: list[dict[str, Any]] = []
    for cat in ordered_cats:
        cat_rows = grouped[cat]
        geos, done, dnfs, _ = compute_geomeans(cat_rows, keys)
        entry: dict[str, Any] = {
            "name": cat,
            "is_rollup": True,
            "workload_count": len(cat_rows),
        }
        # Also compute vs-host geomean when host timings are present for intuitive labels
        for k in keys:
            g = geos.get(k)
            if g is not None:
                host_logs = [
                    math.log(max(float(r[k]["p50Ms"]), 1e-9) / max(float(r["host"]["p50Ms"]), 1e-9))
                    for r in cat_rows
                    if isinstance(r.get(k), dict)
                    and r[k].get("status") == "ok"
                    and isinstance(r.get("host"), dict)
                    and r["host"].get("status") == "ok"
                ]
                vs_host = math.exp(sum(host_logs) / len(host_logs)) if host_logs else None
                entry[k] = {
                    "status": "ok",
                    "p50Ms": g,
                    "vsHost": vs_host,
                    "done": done.get(k, 0),
                    "dnf": dnfs.get(k, 0),
                }
            elif dnfs.get(k, 0) > 0:
                entry[k] = {"status": "error"}
        out.append(entry)
    return out


def _format_hero_label(meta: ParticipantMeta) -> str:
    if meta.scope:
        name_svg = f'<tspan class="tm">{esc(meta.scope)}</tspan>{esc(meta.repo_name)}'
    else:
        name_svg = esc(meta.repo_name)
    if meta.url:
        name_svg = f'<a href="{esc(meta.url)}" class="lnk" target="_blank">{name_svg}</a>'
    tag_svg = f'<tspan class="tm s85" font-weight="500" dx="5">{esc(meta.tag)}</tspan>' if meta.tag else ""
    return f"{name_svg}{tag_svg}"


def _draw_bar(
    canvas: Canvas,
    layout: Layout,
    by: float,
    color: str,
    rel: float,
    h: int = BAR_H,
    rx: int = 3,
) -> float:
    w = max(2.5, layout.xrel(rel) - layout.x0)
    mask = ' mask="url(#capfade)"' if rel > MAX_REL else ""
    canvas.front.append(
        f'<rect x="{layout.x0}" y="{by:.1f}" width="{w:.1f}" height="{h}" rx="{rx}" fill="{color}"{mask}/>'
    )
    return w


def _draw_bar_label(
    canvas: Canvas,
    layout: Layout,
    by: float,
    name: str,
    mult: str,
    amount: str,
    w: float,
    extra: str = "",
) -> None:
    cy = by + BAR_H / 2 + 3.4
    full = f"{name} {mult} {amount}{extra}"
    inside = w > 18 + 5.6 * len(full)
    if inside:
        canvas.front.append(
            f'<text x="{layout.x0 + 9}" y="{cy:.1f}" class="tw s93">'
            f'<tspan class="o9">{esc(name)}</tspan>'
            f'<tspan class="b" dx="5">{esc(mult)}</tspan>'
            f'<tspan class="o7 s83" dx="5">{esc(amount)}{esc(extra)}</tspan></text>'
        )
    else:
        canvas.front.append(
            f'<text x="{layout.x0 + w + 7:.1f}" y="{cy:.1f}" class="tl s93">'
            f"<tspan>{esc(name)}</tspan>"
            f'<tspan class="tt b" dx="5">{esc(mult)}</tspan>'
            f'<tspan class="tm s83" dx="5">{esc(amount)}{esc(extra)}</tspan></text>'
        )


def _render_header(canvas: Canvas, layout: Layout, title: str, meta: dict[str, Any], flag_label: str) -> float:
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{18 + layout.m_t}" font-size="22" font-weight="800" class="tt">{esc(title)}</text>'
    )
    cpu = format_cpu(str(meta.get("cpu", "")))
    luau_ver = meta.get("luau_version", "0.750")
    cpu_seg = f"  |  {esc(cpu)}" if cpu else ""
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{38 + layout.m_t}" class="tm s12">Headless Luau {esc(luau_ver)} '
        f'<tspan class="mono tl">{esc(flag_label)}</tspan>'
        f"{cpu_seg}  |  Normalized per row to fastest (lower is faster)</text>"
    )
    y = 62 + layout.m_t
    for t in TICKS:
        anchor = "e" if t == MAX_REL else "m"
        x_pos = layout.xrel(t)
        canvas.front.append(f'<text x="{x_pos:.1f}" y="{y}" class="tm mono {anchor} s95">{fmt_tick(t)}</text>')
    brk_x = layout.xrel(BREAK_REL)
    canvas.front.append(
        f'<text x="{(brk_x + layout.x1) / 2:.1f}" y="{y - 11}" class="tm m s83">compressed 3×–10×+</text>'
    )
    canvas.front.append(
        f'<text x="{layout.x0 - 14}" y="{y}" class="tm e s95">relative time (piecewise axis)</text>'
    )
    return y + 8


def _render_hero_block(
    canvas: Canvas,
    layout: Layout,
    y: float,
    heading: str,
    sublabel: str,
    keys: Sequence[str],
    geos: dict[str, float | None],
    dnfs: dict[str, int],
    colors: dict[str, str],
    participants: dict[str, ParticipantMeta],
    notes: dict[str, str] | None = None,
) -> float:
    present = [k for k in keys if geos.get(k) is not None]
    ordered = sorted(present, key=lambda k: (geos[k] or 0.0, _order_idx(k)))

    y += 14
    canvas.front.append(f'<text x="{layout.m_l}" y="{y:.1f}" class="tt b s12">{esc(heading)}</text>')
    canvas.front.append(f'<text x="{layout.x1}" y="{y:.1f}" class="tm e s10">{esc(sublabel)}</text>')
    y += 12

    for k in ordered:
        g = geos[k]
        assert g is not None
        pmeta = participants[k]
        cy = y + HERO_BAR_H / 2 + 4.4
        canvas.front.append(
            f'<text x="{layout.x0 - 12}" y="{cy:.1f}" class="tt b e s125">{_format_hero_label(pmeta)}</text>'
        )
        w = _draw_bar(canvas, layout, y, colors[k], g, HERO_BAR_H, 4)
        label = fmt_hero_mult(g)
        suffix = notes.get(k, "") if notes else ""
        if dnfs.get(k, 0) > 0:
            dnf_text = f"{dnfs[k]} DNF"
            suffix = f"{dnf_text}, {suffix}" if suffix else dnf_text
        if suffix and w > 24 + 7.2 * len(label) + 5.6 * len(suffix):
            canvas.front.append(
                f'<text x="{layout.x0 + 10}" y="{cy:.1f}" class="tw b s125">{esc(label)}'
                f'<tspan class="o7 s95" font-weight="500" dx="7">{esc(suffix)}</tspan></text>'
            )
        elif w > 18 + 7.2 * len(label):
            canvas.front.append(f'<text x="{layout.x0 + 10}" y="{cy:.1f}" class="tw b s125">{esc(label)}</text>')
            if suffix:
                canvas.front.append(
                    f'<text x="{layout.x0 + w + 8:.1f}" y="{cy:.1f}" class="tm s95">{esc(suffix)}</text>'
                )
        else:
            canvas.front.append(
                f'<text x="{layout.x0 + w + 8:.1f}" y="{cy:.1f}" class="tt b s125">{esc(label)}'
                + (
                    f'<tspan class="tm s95" font-weight="500" dx="7">{esc(suffix)}</tspan>'
                    if suffix
                    else ""
                )
                + "</text>"
            )
        y += HERO_BAR_H + HERO_GAP

    return y


def _render_grid(layout: Layout, y_top: float, y_bottom: float) -> list[str]:
    brk_x = layout.xrel(BREAK_REL)
    elems = [
        f'<rect x="{brk_x:.1f}" y="{y_top:.1f}" width="{layout.x1 - brk_x:.1f}" '
        f'height="{max(0.0, y_bottom - y_top):.1f}" class="tailbg"/>'
    ]
    for t in TICKS:
        cls = "gridkey" if t == 1.0 else ("gridbrk" if t == BREAK_REL else "grid")
        elems.append(
            f'<line x1="{layout.xrel(t):.1f}" y1="{y_top:.1f}" x2="{layout.xrel(t):.1f}" y2="{y_bottom:.1f}" '
            f'class="{cls}"/>'
        )
    return elems


def _render_group(
    canvas: Canvas,
    layout: Layout,
    y: float,
    row: dict[str, Any],
    keys: Sequence[str],
    colors: dict[str, str],
    participants: dict[str, ParticipantMeta],
    extra_label: str = "",
) -> float:
    present = [k for k in keys if isinstance(row.get(k), dict)]
    if not present:
        return y

    ok_vals = [float(row[k]["p50Ms"]) for k in present if row[k].get("status") == "ok"]
    best = min(ok_vals) if ok_vals else None
    is_rollup = bool(row.get("is_rollup"))

    gh = len(present) * BAR_H + max(0, len(present) - 1) * BAR_GAP
    if canvas.group_index % 2 == 1:
        canvas.behind.append(
            f'<rect x="{layout.m_l}" y="{y - 4:.1f}" width="{W - layout.m_l - layout.m_r}" '
            f'height="{gh + 8:.1f}" rx="4" class="zebra"/>'
        )
    canvas.group_index += 1

    label = row.get("name", "")
    if is_rollup:
        sub = f"{row.get('workload_count', 0)} workloads"
    else:
        sub = fmt_ms(best) if best is not None else ""
    if extra_label:
        sub = f"{extra_label}, {sub}" if sub else extra_label
    canvas.front.append(
        f'<text x="{layout.x0 - 14}" y="{y + gh / 2 + 1:.1f}" class="tl mono e b6 s11">{esc(label)}</text>'
    )
    if sub:
        canvas.front.append(
            f'<text x="{layout.x0 - 14}" y="{y + gh / 2 + 13:.1f}" class="tm mono e s85">{esc(sub)}</text>'
        )

    ordered = sorted(
        present,
        key=lambda k: (
            0 if row[k].get("status") == "ok" else 1,
            float(row[k]["p50Ms"]) if row[k].get("status") == "ok" else float("inf"),
            _order_idx(k),
        ),
    )

    by = y
    for k in ordered:
        cell = row[k]
        pmeta = participants[k]
        if cell.get("status") != "ok" or best is None:
            canvas.front.append(
                f'<rect x="{layout.x0}" y="{by:.1f}" width="{layout.plot_w}" height="{BAR_H}" rx="3" class="dnfr"/>'
                f'<text x="{layout.x0 + 9}" y="{by + BAR_H - 4.0:.1f}" class="dnf s93">'
                f"{esc(pmeta.short_name)}: DNF (error)</text>"
            )
        else:
            val = float(cell["p50Ms"])
            rel = val / max(best, 1e-9)
            w = _draw_bar(canvas, layout, by, colors[k], rel)
            if is_rollup:
                vs_host = cell.get("vsHost")
                amount = f"{vs_host:.1f}× host" if isinstance(vs_host, (int, float)) else ""
                dnf_c = int(cell.get("dnf") or 0)
                extra = f" ({dnf_c} DNF)" if dnf_c > 0 else ""
                _draw_bar_label(canvas, layout, by, pmeta.short_name, fmt_mult(rel), amount, w, extra)
            else:
                _draw_bar_label(canvas, layout, by, pmeta.short_name, fmt_mult(rel), fmt_ms(val), w)
        by += BAR_H + BAR_GAP

    return y + gh + GROUP_PAD


def _render_section_head(canvas: Canvas, layout: Layout, y: float, title: str, sub: str) -> float:
    canvas.front.append(f'<line x1="{layout.m_l}" y1="{y:.1f}" x2="{layout.x1}" y2="{y:.1f}" class="secrule"/>')
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{y + 18:.1f}" class="tt b s13">{esc(title)}'
        f'<tspan class="tm s11" font-weight="500" dx="9">{esc(sub)}</tspan></text>'
    )
    return y + SECTION_HEAD


def _wrap_footer_segments(segments: Sequence[str], sep: str, prefix: str = "", suffix: str = "", max_chars: int = 148) -> list[str]:
    if not segments:
        return []
    out: list[str] = []
    cur = prefix + segments[0]
    for seg in segments[1:]:
        candidate = cur + sep + seg
        if len(candidate) + len(suffix) <= max_chars:
            cur = candidate
        else:
            out.append(cur + suffix)
            cur = seg
    out.append(cur + suffix)
    return out


def _build_footer_lines(
    meta: dict[str, Any],
    present_vm: Sequence[str],
    vm_dnf: dict[str, int],
    include_footprint: bool,
) -> list[str]:
    fp = meta.get("footprint", {})
    ouro_fp = fp.get("ouro", {})
    compila_vm_fp = fp.get("luaucompila_vm", {})
    compila_baked_fp = fp.get("luaucompila_baked", {})
    finu_fp = fp.get("finu", {})
    lc_fp = fp.get("luauception", {})

    rounds_n = int(meta.get("rounds") or 1)
    rounds_note = f"{rounds_n}-round median p50" if rounds_n > 1 else "median p50"
    interleave_note = "interleaved trials, " if meta.get("interleaved") else ""
    lines = [
        f"Normalized per row to fastest (1.0×, lower is faster); {interleave_note}{rounds_note} of warmed runs. Piecewise x-axis: 0–3× expanded, 3–10×+ compressed.",
        "Faded bars exceed 10× (true multiple labeled). Ouro uses default owned env; Ouro (guarded) sets instructionLimit = 50M. ±10% run-to-run noise.",
    ]

    disclosures: list[str] = []
    if "luaucompila_baked" in present_vm:
        total_files = compila_baked_fp.get("files")
        total_bytes = compila_baked_fp.get("bytes")
        baked_only_files = compila_baked_fp.get("baked_only_files")
        if total_files and total_bytes:
            wally_mult = total_bytes / (2 * 1024 * 1024)
            baked_note = f", {baked_only_files} baked-only" if baked_only_files else ""
            disclosures.append(
                f"LuauCompila BakedVM uses {total_files} files ({fmt_size_bytes(total_bytes)}{baked_note}, >{wally_mult:.1f}× Wally's 2 MiB limit)"
            )
        else:
            disclosures.append("LuauCompila BakedVM uses pre-baked instruction files (>4× Wally's 2 MiB limit)")
    if "finu" in present_vm:
        shared_cc = meta.get("shared_bytecode_compiler") or "Ouro O2"
        disclosures.append(f"Finu runs v9 bytecode lowered from {shared_cc}")
    for pid, label in (
        ("finu", "Finu"),
        ("luauception", "LuauCeption"),
        ("luaucompila_vm", "LuauCompila VM"),
        ("luaucompila_baked", "BakedVM"),
    ):
        dnf_n = vm_dnf.get(pid, 0)
        if pid in present_vm and dnf_n > 0:
            noun = "workload" if dnf_n == 1 else "workloads"
            disclosures.append(f"{label} has {dnf_n} DNF {noun} (excluded from geomean)")

    fp_parts: list[str] = []
    if include_footprint and ouro_fp:
        fp_parts.append(f"Ouro {ouro_fp['files']} files ({fmt_size_bytes(ouro_fp['bytes'])})")
        if compila_vm_fp:
            fp_parts.append(f"LuauCompila core ({fmt_size_bytes(compila_vm_fp['bytes'])})")
        if compila_baked_fp:
            fp_parts.append(f"BakedVM ({fmt_size_bytes(compila_baked_fp['bytes'])})")
        if finu_fp:
            fp_parts.append(f"Finu VM ({fmt_size_bytes(finu_fp['bytes'])})")
        if lc_fp.get("full_bytes"):
            fp_parts.append(f"LuauCeption Full ({fmt_size_bytes(lc_fp['full_bytes'])})")

    if disclosures:
        lines.extend(_wrap_footer_segments(disclosures, "; ", suffix="."))
    if len(fp_parts) > 1:
        lines.extend(_wrap_footer_segments(fp_parts, ", ", prefix="Footprint: ", suffix="."))
    return lines


def _render_footer(
    layout: Layout,
    total_h: int,
    lines: Sequence[str],
) -> str:
    out = []
    start_y = total_h - 11 - (len(lines) - 1) * 14
    for i, line in enumerate(lines):
        out.append(f'<text x="{layout.m_l}" y="{start_y + i * 14}" class="tm s95">{esc(line)}</text>')
    return "".join(out)


def render_mode_svgs(
    results: dict[str, Any],
    mode: str = "interp",
    opaque: bool = False,
) -> tuple[str, str, int, int]:
    """Render `(full_svg, small_svg, full_h, small_h)` for `mode`."""
    layout = make_layout(opaque)
    meta = results["meta"]
    participants = build_participants(meta)
    mode_data = results["modes"][mode]
    flag_label = "--codegen -O2" if mode == "codegen" else "-O2"

    vm_rows = mode_data["vm"]
    compile_rows = mode_data["compile"]
    cold_row = mode_data["cold_load_run"]

    present_vm = [k for k in PARTICIPANT_ORDER if any(isinstance(r.get(k), dict) for r in vm_rows)]
    present_compile = [k for k in COMPILE_ORDER if any(isinstance(r.get(k), dict) for r in compile_rows)]

    vm_geo, vm_done, vm_dnf, vm_wins = compute_geomeans(vm_rows, present_vm)
    comp_geo, comp_done, comp_dnf, _ = compute_geomeans(compile_rows, present_compile)

    colors = participant_colors(ALL_ORDER)

    total_vm = len(vm_rows)
    vm_notes: dict[str, str] = {}
    for k in present_vm:
        parts: list[str] = []
        if len(present_vm) > 1 and vm_wins.get(k, 0) > 0:
            parts.append(f"{vm_wins[k]}/{total_vm} fastest")
        if vm_dnf.get(k, 0) > 0:
            parts.append(f"over {vm_done[k]} workloads")
        if parts:
            vm_notes[k] = ", ".join(parts)

    comp_notes = {"ouro": "VM-only Finu not included"} if "finu" in present_vm and len(present_compile) <= 2 else {}

    title_parts = ["Ouro"]
    if "luaucompila_vm" in present_vm or "luaucompila_baked" in present_vm:
        title_parts.append("LuauCompila")
    if "finu" in present_vm:
        title_parts.append("Finu")
    if "luauception" in present_vm:
        title_parts.append("LuauCeption")
    chart_title = " vs ".join(title_parts) if len(title_parts) > 1 else "Ouro Benchmark Suite"

    dnf_parts = [
        f"{participants[k].short_name}: {vm_done.get(k, 0)} + {vm_dnf.get(k, 0)} DNF"
        for k in present_vm
        if vm_dnf.get(k, 0) > 0
    ]
    vm_sub = f"{total_vm} workloads" + (f" ({'; '.join(dnf_parts)})" if dnf_parts else "")

    small_footer_lines = _build_footer_lines(meta, present_vm, vm_dnf, include_footprint=False)
    full_footer_lines = _build_footer_lines(meta, present_vm, vm_dnf, include_footprint=True)

    # ---- Compact hero SVG ----
    small = Canvas()
    s_axis_top = _render_header(small, layout, chart_title, meta, flag_label)
    sy = _render_hero_block(
        small,
        layout,
        s_axis_top + 6,
        "VM Execution: Geometric Mean",
        vm_sub,
        present_vm,
        vm_geo,
        vm_dnf,
        colors,
        participants,
        vm_notes,
    )
    sy = _render_hero_block(
        small,
        layout,
        sy + 10,
        "O2 Compilation: Geometric Mean",
        f"{len(compile_rows)} corpora, source to O2 bytecode",
        present_compile,
        comp_geo,
        comp_dnf,
        colors,
        participants,
        comp_notes,
    )
    small_h = int(math.ceil(sy + 24 + len(small_footer_lines) * 14))
    small_grid = _render_grid(layout, s_axis_top - 2, sy - 4)
    small_svg = document(
        "".join(small_grid) + "".join(small.front) + _render_footer(layout, small_h, small_footer_lines),
        small_h,
        layout.opaque,
        f"{chart_title} geometric-mean comparison benchmark, lower is faster",
    )

    # ---- Full breakdown SVG ----
    full = Canvas()
    f_axis_top = _render_header(full, layout, chart_title, meta, flag_label)
    fy = _render_hero_block(
        full,
        layout,
        f_axis_top + 6,
        "VM Execution: Geometric Mean",
        vm_sub,
        present_vm,
        vm_geo,
        vm_dnf,
        colors,
        participants,
        vm_notes,
    )
    fy = _render_hero_block(
        full,
        layout,
        fy + 10,
        "O2 Compilation: Geometric Mean",
        f"{len(compile_rows)} corpora, source to O2 bytecode",
        present_compile,
        comp_geo,
        comp_dnf,
        colors,
        participants,
        comp_notes,
    )

    fy += 14
    use_category_rollups = len(vm_rows) > 20 and any(isinstance(r.get("category"), str) for r in vm_rows)
    if use_category_rollups:
        display_vm_rows = compute_category_rollups(vm_rows, present_vm, mode_data.get("categories"))
        fy = _render_section_head(
            full,
            layout,
            fy,
            "VM execution (by category)",
            f"geometric mean across {total_vm} workloads in {len(display_vm_rows)} categories",
        )
    else:
        display_vm_rows = vm_rows
        fy = _render_section_head(full, layout, fy, "VM execution", "warm persistent state, O2 bytecode (p50 ms)")

    for row in display_vm_rows:
        fy = _render_group(full, layout, fy, row, present_vm, colors, participants)
    fy += 8

    fy = _render_section_head(full, layout, fy, "O2 compilation", "parse + O2 bytecode lowering (p50 ms)")
    for row in compile_rows:
        fy = _render_group(full, layout, fy, row, present_compile, colors, participants)
    fy += 8

    fy = _render_section_head(
        full,
        layout,
        fy,
        "Cold startup",
        "fresh env load + 1k loop, root require, and eager VM require (p50 ms)",
    )
    cold_keys = [k for k in ("ouro", "luaucompila_vm", "luaucompila_baked", "finu", "luauception") if k in present_vm]
    fy = _render_group(full, layout, fy, cold_row, cold_keys, colors, participants, extra_label="load + run")

    cold_req = mode_data.get("cold_require")
    if isinstance(cold_req, dict) and cold_req.get("ouro_root_ms") is not None:
        req_root_row: dict[str, Any] = {
            "name": "cold-require (root)",
            "ouro": {"status": "ok", "p50Ms": float(cold_req["ouro_root_ms"])},
        }
        if cold_req.get("luaucompila_ms") is not None:
            req_root_row["luaucompila_vm"] = {"status": "ok", "p50Ms": float(cold_req["luaucompila_ms"])}
        if cold_req.get("luaucompila_baked_ms") is not None:
            req_root_row["luaucompila_baked"] = {"status": "ok", "p50Ms": float(cold_req["luaucompila_baked_ms"])}
        if cold_req.get("finu_ms") is not None:
            req_root_row["finu"] = {"status": "ok", "p50Ms": float(cold_req["finu_ms"])}
        if cold_req.get("luauception_full_ms") is not None:
            req_root_row["luauception"] = {"status": "ok", "p50Ms": float(cold_req["luauception_full_ms"])}
        fy = _render_group(full, layout, fy, req_root_row, cold_keys, colors, participants, extra_label="lazy shell")

        if cold_req.get("ouro_vm_require_ms") is not None or cold_req.get("ouro_vm_ms") is not None:
            ouro_vm_total = (
                float(cold_req["ouro_vm_require_ms"])
                if cold_req.get("ouro_vm_require_ms") is not None
                else float(cold_req["ouro_root_ms"]) + float(cold_req["ouro_vm_ms"])
            )
            req_vm_row: dict[str, Any] = {
                "name": "cold-require (vm)",
                "ouro": {"status": "ok", "p50Ms": ouro_vm_total},
            }
            if cold_req.get("luaucompila_vm_ms") is not None:
                req_vm_row["luaucompila_vm"] = {"status": "ok", "p50Ms": float(cold_req["luaucompila_vm_ms"])}
            if cold_req.get("luaucompila_baked_ms") is not None:
                req_vm_row["luaucompila_baked"] = {"status": "ok", "p50Ms": float(cold_req["luaucompila_baked_ms"])}
            if cold_req.get("finu_ms") is not None:
                req_vm_row["finu"] = {"status": "ok", "p50Ms": float(cold_req["finu_ms"])}
            lc_vm = cold_req.get("luauception_vm_ms") or cold_req.get("luauception_full_ms")
            if lc_vm is not None:
                req_vm_row["luauception"] = {"status": "ok", "p50Ms": float(lc_vm)}
            fy = _render_group(full, layout, fy, req_vm_row, cold_keys, colors, participants, extra_label="eager VM")

    grid_bottom = fy - GROUP_PAD + 4
    full_h = int(math.ceil(fy + 24 + len(full_footer_lines) * 14))
    full_grid = _render_grid(layout, f_axis_top - 2, grid_bottom)
    full_svg = document(
        "".join(full.behind)
        + "".join(full_grid)
        + "".join(full.front)
        + _render_footer(layout, full_h, full_footer_lines),
        full_h,
        layout.opaque,
        f"{chart_title} full benchmark breakdown, lower is faster",
    )

    return full_svg, small_svg, full_h, small_h


def render_all(
    results_path: Path = DEFAULT_RESULTS,
    out_dir: Path = BENCH_DIR,
    opaque: bool = False,
) -> None:
    """Render `-O2`-first `chart-small.svg`, `chart-interp.svg`, and `--codegen -O2` `chart.svg`."""
    results = json.loads(results_path.read_text(encoding="utf-8"))
    out_dir.mkdir(parents=True, exist_ok=True)
    modes = results.get("modes", {})

    small_written = False
    if "interp" in modes:
        full_interp, small_interp, interp_h, sm_h = render_mode_svgs(results, mode="interp", opaque=opaque)
        interp_path = out_dir / "chart-interp.svg"
        interp_path.write_text(full_interp, encoding="utf-8")
        print(f"wrote {interp_path} ({W}x{interp_h}px)")
        small_path = out_dir / "chart-small.svg"
        small_path.write_text(small_interp, encoding="utf-8")
        print(f"wrote {small_path} ({W}x{sm_h}px)")
        small_written = True

    if "codegen" in modes:
        full_codegen, small_codegen, cg_h, sm_cg_h = render_mode_svgs(results, mode="codegen", opaque=opaque)
        full_path = out_dir / "chart.svg"
        full_path.write_text(full_codegen, encoding="utf-8")
        print(f"wrote {full_path} ({W}x{cg_h}px)")
        if not small_written:
            small_path = out_dir / "chart-small.svg"
            small_path.write_text(small_codegen, encoding="utf-8")
            print(f"wrote {small_path} ({W}x{sm_cg_h}px)")
        else:
            sm_cg_path = out_dir / "chart-small-codegen.svg"
            sm_cg_path.write_text(small_codegen, encoding="utf-8")
            print(f"wrote {sm_cg_path} ({W}x{sm_cg_h}px)")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--results", type=Path, default=DEFAULT_RESULTS, help="Input results.json path")
    ap.add_argument(
        "--out-dir",
        type=Path,
        default=BENCH_DIR,
        help="Directory for chart-small.svg, chart-interp.svg, and chart.svg",
    )
    ap.add_argument(
        "--opaque",
        action="store_true",
        help="Render opaque light/dark card background instead of transparent",
    )
    args = ap.parse_args()
    render_all(args.results, args.out_dir, opaque=args.opaque)


if __name__ == "__main__":
    main()
