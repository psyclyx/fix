#!/usr/bin/env python3
"""Render Hyperfine JSON as small-multiples benchmark charts (wall time & RSS).

One panel per workload, one horizontal bar per evaluator in fixed order.
Bar length is linear from zero, so per-workload ranking is read directly
from geometry; each bar carries its rank, relative multiple, and absolute
value. Incremental rows (re-evaluating with a warm persistent
dependency/tracing cache) sit above a hairline rule and rank against each
other, while fresh-evaluation rows below the rule rank against each other
and anchor the panel's linear scale so incremental slivers do not push
every fresh bar off-scale. An off-scale bar tears: the shaft rips off at a
jagged edge and a torn stub marks its far end. fix wears the logo purples
(incremental darkest, warm, no-gc, cold lightest — an ordinal ramp);
competitors get muted hues, with row labels carrying identity so color is
never alone.

Emits transparent-background light and dark renders for wall time
(summary.png/.svg, summary-dark.png/.svg) and, when Hyperfine records
memory_peak_resident, peak RSS (memory.png/.svg, memory-dark.png/.svg).
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import math
from pathlib import Path
from typing import Callable

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.patches import Polygon

# Transparent-background renders for the GitHub README: each theme's inks
# and series colors are validated against the surface GitHub actually
# renders on (#ffffff light, #0d1117 dark), but nothing is painted behind
# the marks. fix wears the logo's purples (incremental darkest through cold
# lightest — an ordinal ramp); competitors get muted hues stepped for CVD
# separation, with row labels carrying identity so color is never alone.
THEMES = {
    "light": {
        "suffix": "",
        "ink": "#1f2328",
        "ink2": "#424a53",
        "muted": "#6e7781",
        "hairline": "#d0d7de",
        "series": {
            "fix (inc)": "#342b8c",
            "fix (warm)": "#534AB7",
            "fix (no-gc)": "#6c5fd0",
            "fix (cold)": "#8577DC",
            "iets (inc)": "#1b5449",
            "iets (warm)": "#2c7a6b",
            "iets (cold)": "#68ad9f",
            "nix": "#3a5f80",
            "lix": "#d3a3c8",
            "detsys": "#8a6a38",
        },
        "fallback": "#a5a8ad",
    },
    "dark": {
        "suffix": "-dark",
        "ink": "#e6edf3",
        "ink2": "#a8b3bd",
        "muted": "#8b949e",
        "hairline": "#30363d",
        "series": {
            "fix (inc)": "#6556cc",
            "fix (warm)": "#8577DC",
            "fix (no-gc)": "#988be8",
            "fix (cold)": "#ab9ff0",
            "iets (inc)": "#2f8072",
            "iets (warm)": "#4ca696",
            "iets (cold)": "#84c7ba",
            "nix": "#5d87ad",
            "lix": "#c795bb",
            "detsys": "#a1854f",
        },
        "fallback": "#6a7076",
    },
}

# Fixed row order — identity by position across every panel. Incremental rows
# sit together at the top above a hairline rule, followed by fresh-evaluation
# rows. Unknown tool names (explicit TOOLS selections) append after, in
# first-seen order.
TOOL_ORDER = [
    "fix (inc)",
    "iets (inc)",
    "fix (warm)",
    "fix (no-gc)",
    "fix (cold)",
    "iets (warm)",
    "iets (cold)",
    "nix",
    "lix",
    "detsys",
]

SUITE_BLURBS = {
    "torture": "synthetic evaluator hot paths",
    "realworld": "NixOS + Home Manager configurations",
    "json": "wide value trees, evaluated and serialized as JSON",
}

PANELS_PER_ROW = 4
# Bars past this multiple of the best fresh run are clipped at the panel
# edge and labeled with their true multiple — the panel scale stays readable.
CLIP_RATIO = 3.0
TIER_GAP = 0.45


@dataclass(frozen=True)
class Metric:
    mean_key: str
    stddev_key: str
    title_noun: str
    unit_desc: str
    winner_noun: str
    clip_noun: str
    formatter: Callable[[float], str]


def ordinal_label(rank: int) -> str:
    n = rank + 1
    if 11 <= n % 100 <= 13:
        suffix = "th"
    else:
        suffix = {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")
    return f"{n}{suffix}"


def is_incremental(name: str) -> bool:
    return name.endswith("(inc)")


def tier_split_index(names: list[str]) -> int | None:
    """Index where fresh rows start after contiguous incremental rows, or None."""
    inc_flags = [is_incremental(name) for name in names]
    if not any(inc_flags) or all(inc_flags):
        return None
    split = inc_flags.index(False)
    if any(inc_flags[split:]):
        return None
    return split


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--suite", required=True)
    parser.add_argument("--unified", action="store_true", help="title as the cross-suite summary")
    parser.add_argument("--stem", default="summary", help="wall-time output filename stem (default: summary)")
    parser.add_argument("--memory-stem", default="memory", help="peak RSS output filename stem (default: memory)")
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("json_files", nargs="+", type=Path)
    return parser.parse_args()


def load_result(path: Path) -> dict:
    payload = json.loads(path.read_text())
    rows = []
    for result in payload["results"]:
        if "summary" in result and "time_wall_clock" in result["summary"]:
            summary = result["summary"]
            wall = summary["time_wall_clock"]
            stddev = wall.get("stddev")
            rss = summary.get("memory_peak_resident")
            rss_stddev = None if rss is None else rss.get("stddev")
            rows.append(
                {
                    "name": result.get("name") or result["command"],
                    "mean": float(wall["mean"]),
                    "stddev": 0.0 if stddev is None else float(stddev),
                    "rss_mean": None if rss is None else float(rss["mean"]),
                    "rss_stddev": 0.0 if rss_stddev is None else float(rss_stddev),
                    "runs": int(wall.get("count", len(result.get("measurements", [])))),
                }
            )
        else:
            stddev = result.get("stddev")
            rows.append(
                {
                    "name": result["command"],
                    "mean": float(result["mean"]),
                    "stddev": 0.0 if stddev is None else float(stddev),
                    "rss_mean": None,
                    "rss_stddev": 0.0,
                    "runs": len(result.get("times", [])),
                }
            )
    return {"name": path.stem, "suite": path.parent.name, "rows": rows}


def time_label(seconds: float) -> str:
    if seconds >= 10:
        return f"{seconds:.1f} s"
    if seconds >= 1:
        return f"{seconds:.2f} s"
    if seconds >= 0.001:
        return f"{seconds * 1000:.0f} ms"
    return f"{seconds * 1_000_000:.0f} µs"


def memory_label(num_bytes: float) -> str:
    mib = num_bytes / (1024 * 1024)
    if mib >= 1024:
        gib = mib / 1024
        return f"{gib:.1f} GiB" if gib >= 9.95 else f"{gib:.2f} GiB"
    if mib >= 9.95:
        return f"{mib:.0f} MiB"
    return f"{mib:.1f} MiB"


WALL_TIME = Metric(
    mean_key="mean",
    stddev_key="stddev",
    title_noun="benchmark",
    unit_desc="mean wall time, shorter is faster",
    winner_noun="fastest",
    clip_noun="fastest",
    formatter=time_label,
)

PEAK_RSS = Metric(
    mean_key="rss_mean",
    stddev_key="rss_stddev",
    title_noun="peak memory (RSS)",
    unit_desc="mean peak RSS, shorter is less memory",
    winner_noun="lowest RSS",
    clip_noun="lowest",
    formatter=memory_label,
)


def ratio_label(ratio: float) -> str:
    return f"{ratio:.2f}×" if ratio < 10 else f"{ratio:.0f}×"


def tool_names(workloads: list[dict]) -> list[str]:
    names = list(TOOL_ORDER)
    for workload in workloads:
        for row in workload["rows"]:
            if row["name"] not in names:
                names.append(row["name"])
    seen = {row["name"] for workload in workloads for row in workload["rows"]}
    return [name for name in names if name in seen]


def bar_color(name: str, theme: dict) -> str:
    return theme["series"].get(name, theme["fallback"])


def label_on(color: str) -> str:
    """Ink for text sitting ON a bar: dark on light fills, light on dark."""
    r, g, b = (int(color[i : i + 2], 16) / 255 for i in (1, 3, 5))
    luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
    return "#1f2328" if luminance > 0.55 else "#ffffff"


def jagged_edge(x: float, amplitude: float, y0: float, y1: float, teeth: int = 3) -> list[tuple[float, float]]:
    """Points of a torn vertical edge from y0 to y1, zigzagging around x."""
    stops = teeth * 2
    return [
        (x + (amplitude if step % 2 else -amplitude), y0 + (y1 - y0) * step / stops)
        for step in range(stops + 1)
    ]


def draw_torn_bar(ax: plt.Axes, position: float, limit: float, color: str) -> None:
    """An off-scale bar: the shaft tears off, and after a gap a short
    torn-edged stub marks the far end at the panel edge."""
    y0, y1 = position + 0.31, position - 0.31
    amplitude = limit * 0.008
    tear = limit * 0.86
    stub_start = limit * 0.91
    shaft = [(0, y0)] + jagged_edge(tear, amplitude, y0, y1) + [(0, y1)]
    stub = [(limit, y0), (limit, y1)] + list(reversed(jagged_edge(stub_start, amplitude, y0, y1)))
    ax.add_patch(Polygon(shaft, closed=True, facecolor=color, linewidth=0))
    ax.add_patch(Polygon(stub, closed=True, facecolor=color, linewidth=0))


def draw_panel(ax: plt.Axes, workload: dict, names: list[str], theme: dict, metric: Metric, label_rows: bool) -> None:
    rows = {row["name"]: row for row in workload["rows"]}
    present = [name for name in names if name in rows and rows[name][metric.mean_key] is not None]
    split = tier_split_index(names)
    inc_present = [name for name in present if is_incremental(name)]
    fresh_present = [name for name in present if not is_incremental(name)]
    split_ranks = split is not None and bool(inc_present) and bool(fresh_present)

    groups = [inc_present, fresh_present] if split_ranks else [present]
    ranks: dict[str, int] = {}
    best_of: dict[str, float] = {}
    for group in groups:
        if not group:
            continue
        group_best = min(rows[name][metric.mean_key] for name in group)
        for rank, name in enumerate(sorted(group, key=lambda n: rows[n][metric.mean_key])):
            ranks[name] = rank
            best_of[name] = group_best

    # Stretch bars across the panel anchored to the best fresh run when
    # present, so tiny incremental runs draw as crisp slivers without
    # clipping every fresh evaluator at 3× the incremental value.
    scale_base = min(rows[name][metric.mean_key] for name in (fresh_present or present))
    worst = max(rows[name][metric.mean_key] for name in present) / scale_base
    limit = scale_base * min(CLIP_RATIO, max(1.35, worst * 1.06))

    positions = [
        float(index) + (TIER_GAP if split is not None and index >= split else 0.0)
        for index in range(len(names))
    ]

    ax.set_xlim(0, limit * 1.02)
    ax.set_ylim(positions[-1] + 0.5, -0.5)
    for spine in ax.spines.values():
        spine.set_visible(False)
    ax.set_xticks([])
    ax.set_yticks([])

    if split is not None:
        rule_y = positions[split - 1] + 0.5 + TIER_GAP / 2
        ax.axhline(y=rule_y, color=theme["hairline"], linewidth=0.7, linestyle=(0, (2, 2)))

    for position, name in zip(positions, names):
        row = rows.get(name)
        mean = None if row is None else row[metric.mean_key]
        if row is None or mean is None:
            ax.text(0, position, "—", ha="left", va="center", fontsize=7, color=theme["muted"])
            continue
        stddev = row[metric.stddev_key]
        ratio = mean / best_of[name]
        clipped = mean > limit
        color = bar_color(name, theme)
        if clipped:
            draw_torn_bar(ax, position, limit, color)
            length = limit * 0.86
        else:
            length = mean
            ax.barh(position, length, height=0.62, color=color, linewidth=0)
            if stddev > 0:
                lo = max(0.0, mean - stddev)
                hi = min(limit, mean + stddev)
                ax.plot([lo, hi], [position, position], color=theme["ink2"], linewidth=1.5, solid_capstyle="butt")
                for x in (lo, hi):
                    ax.plot([x, x], [position - 0.13, position + 0.13], color=theme["ink2"], linewidth=1.2)
        winner = ranks[name] == 0
        ordinal = ordinal_label(ranks[name])
        value_text = metric.formatter(mean)
        if winner:
            text = f"{ordinal} · {value_text}"
        else:
            text = f"{ordinal} · {ratio_label(ratio)} · {value_text}"
        inside = length > limit * 0.55
        outside_x = min(limit, (mean + stddev) if not clipped else length) + limit * 0.03
        ax.text(
            length - limit * (0.045 if clipped else 0.03) if inside else outside_x,
            position,
            text,
            ha="right" if inside else "left",
            va="center",
            fontsize=6.6,
            color=label_on(color) if inside else (theme["ink"] if winner else theme["ink2"]),
            fontweight="bold" if winner else "normal",
        )

    if label_rows:
        for position, name in zip(positions, names):
            ax.text(
                -limit * 0.045,
                position,
                name,
                ha="right",
                va="center",
                fontsize=7.2,
                color=theme["ink"] if name.startswith("fix") else theme["ink2"],
                fontweight="bold" if name.startswith("fix") else "normal",
            )

    ax.set_title(
        workload["name"].replace("-", " "),
        loc="left",
        fontsize=9,
        fontweight="bold",
        color=theme["ink"],
        pad=4,
    )


def wins_summary(workloads: list[dict], subset: list[str], metric: Metric) -> tuple[str, int]:
    wins: dict[str, int] = {name: 0 for name in subset}
    counted = 0
    for workload in workloads:
        rows = {row["name"]: row for row in workload["rows"]}
        present = [name for name in subset if name in rows and rows[name][metric.mean_key] is not None]
        if not present:
            continue
        counted += 1
        winner = min(present, key=lambda n: rows[n][metric.mean_key])
        wins[winner] += 1
    parts = [f"{name} {count}" for name, count in wins.items() if count]
    return " · ".join(parts), counted


def wins_line(workloads: list[dict], names: list[str], metric: Metric) -> str:
    split = tier_split_index(names)
    if split is not None:
        inc_text, inc_n = wins_summary(workloads, names[:split], metric)
        fresh_text, fresh_n = wins_summary(workloads, names[split:], metric)
        return f"{metric.winner_noun} fresh:  {fresh_text}  (of {fresh_n})    |    {metric.winner_noun} incremental:  {inc_text}  (of {inc_n})"
    text, total = wins_summary(workloads, names, metric)
    return f"{metric.winner_noun} per workload:  {text}  (of {total})"


def render(
    workloads: list[dict],
    output_dir: Path,
    suite: str,
    theme: dict,
    metric: Metric,
    stem_name: str,
) -> None:
    names = tool_names(workloads)
    has_split = tier_split_index(names) is not None

    sections: list[tuple[str, list[dict]]] = []
    for workload in workloads:
        if sections and sections[-1][0] == workload["suite"]:
            sections[-1][1].append(workload)
        else:
            sections.append((workload["suite"], [workload]))

    panel_rows = [(suite_name, math.ceil(len(items) / PANELS_PER_ROW)) for suite_name, items in sections]
    effective_rows = len(names) + (TIER_GAP if has_split else 0.0)
    header_h, row_h, title_h = 0.34, 0.24 + 0.215 * effective_rows, 0.78
    fig_h = title_h + sum(header_h + rows * row_h for _name, rows in panel_rows) + 0.25
    fig_w = 12.6
    fig = plt.figure(figsize=(fig_w, fig_h))

    outer = fig.add_gridspec(
        len(sections) * 2,
        1,
        height_ratios=[r for _name, rows in panel_rows for r in (header_h, rows * row_h)],
        top=1 - title_h / fig_h,
        bottom=0.25 / fig_h,
        left=0.075,
        right=0.99,
        hspace=0.28,
    )

    for section_index, (suite_name, items) in enumerate(sections):
        header = fig.add_subplot(outer[section_index * 2])
        header.set_axis_off()
        blurb = SUITE_BLURBS.get(suite_name, "")
        header.text(0, 0.1, suite_name.upper(), ha="left", va="bottom", fontsize=10.5, fontweight="bold", color=theme["ink"])
        if blurb:
            header.text(0.995, 0.1, blurb, ha="right", va="bottom", fontsize=8, color=theme["muted"], transform=header.transAxes)
        header.axhline(y=0.0, color=theme["hairline"], linewidth=0.8)

        rows_here = panel_rows[section_index][1]
        inner = outer[section_index * 2 + 1].subgridspec(rows_here, PANELS_PER_ROW, hspace=0.62, wspace=0.26)
        for index, workload in enumerate(items):
            ax = fig.add_subplot(inner[index // PANELS_PER_ROW, index % PANELS_PER_ROW])
            draw_panel(ax, workload, names, theme, metric, label_rows=index % PANELS_PER_ROW == 0)

    runs = max((row["runs"] for workload in workloads for row in workload["rows"]), default=0)
    fig.text(
        0.075,
        1 - 0.24 / fig_h,
        f"fix evaluator {metric.title_noun} · {suite}",
        ha="left",
        va="center",
        fontsize=15,
        fontweight="bold",
        color=theme["ink"],
    )
    scale_note = (
        f"torn past {CLIP_RATIO:.0f}× {metric.clip_noun} fresh · ranks split inc vs fresh"
        if has_split
        else f"a torn bar runs past {CLIP_RATIO:.0f}× the {metric.clip_noun}"
    )
    fig.text(
        0.075,
        1 - 0.46 / fig_h,
        f"{metric.unit_desc} · linear scale from zero; {scale_note} · "
        f"{runs} measured run{'s' if runs != 1 else ''} · provenance.md records machine & pins",
        ha="left",
        va="center",
        fontsize=8,
        color=theme["muted"],
    )
    fig.text(
        0.075,
        1 - 0.63 / fig_h,
        wins_line(workloads, names, metric),
        ha="left",
        va="center",
        fontsize=8.5,
        color=theme["ink2"],
        fontweight="bold",
    )
    stem = output_dir / f"{stem_name}{theme['suffix']}"
    fig.savefig(stem.with_suffix(".svg"), format="svg", transparent=True)
    fig.savefig(stem.with_suffix(".png"), format="png", dpi=200, transparent=True)
    plt.close(fig)


def main() -> None:
    args = parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    workloads = [load_result(path) for path in args.json_files]
    has_rss = any(row["rss_mean"] is not None for workload in workloads for row in workload["rows"])
    for theme in THEMES.values():
        render(workloads, args.output_dir, args.suite, theme, WALL_TIME, stem_name=args.stem)
        if has_rss:
            render(workloads, args.output_dir, args.suite, theme, PEAK_RSS, stem_name=args.memory_stem)


if __name__ == "__main__":
    main()
