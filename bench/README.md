# Engine benchmarks

The benchmark harness has three independent suites:

- `torture`: synthetic evaluator hot paths;
- `realworld`: NixOS and Home Manager scalar evaluations; and
- `json`: wide result trees evaluated and serialized as JSON.

Each suite compares one row per evaluator, each in its best default
configuration, with incremental, GC-off, and compile-cache regimes exposed
explicitly: `fix (inc)` (`--incremental` persistent heap image, seeded once
before timed runs), `iets (inc)` ([`iets`](https://github.com/numtide/iets)
with its default tracing cache enabled, seeded once before timed runs),
`fix (warm)` / `fix (no-gc)` / `fix (cold)` (automatic worker count, with the
persistent compile cache warm, warm + `--gc-budget 0`, or wiped before every
timed run), `iets (warm)` / `iets (cold)` (`--no-tracing-cache`, with its
compiled-file IR cache warm or wiped before every timed run), `nix`, `lix`, and
`detsys` (`--eval-cores 0`). The realworld suite adds two extra
lanes: `all-configs` — every configuration on one command line, where a
parallel evaluator can overlap independent evaluations (`iets` is omitted from
`all-configs` because `iets eval` accepts one file per invocation) — and
`nixos-edit` — a mutable copy of `nixos-minimal` whose `networking.hostName`
changes to a fresh value before every single run, measuring real edit
propagation rather than no-change re-evaluation.

These fixtures are also reused for a *correctness* check, separate from the
timing harness: `zig build test-bench-fixtures` evaluates every workload under
`fix` and a reference Nix (`--eval --strict --json`) and compares the results
structurally, so a divergence on any fixture is a visible failure. Filter with
e.g. `zig build test-bench-fixtures -- torture`.

Everything benchmark lives in this directory: `run` (the entry point),
`harness.nix` (the Nix-contained Hyperfine harness, `-A bench`), `render.py`
(the chart renderer), `workloads/`, and `results/` — the committed output
the top-level README links to.

One command reruns the whole benchmark and rewrites `results/` in place:

```console
$ ./bench/run
```

With no suite argument, all suites run (`./bench/run torture` etc. narrows).
The result tree contains `provenance.md` (date, CPU/memory/kernel, run
settings, tool versions, pinned inputs, and the measured commit — published
numbers should always cite it), transparent light/dark wall-time and peak-RSS
summary charts (`summary-<commit>.png` / `summary-<commit>-dark.png` and
`memory-<commit>.png` / `memory-<commit>-dark.png`, commit-stamped to bust
GitHub's image cache and updated in the README automatically by `./bench/run`),
and per-suite directories of Hyperfine Markdown and JSON. Useful
environment variables are:

- `RUNS` and `WARMUP` control Hyperfine sampling. They default to 5 measured
  runs and 1 warmup.
- `RECLAIM_MEMORY=0` disables the default per-run `sudo` preparation, which
  drops reclaimable caches and compacts normal memory before every measured
  run. The harness obtains credentials once with `sudo -v`; explicit hugetlb
  pages remain in the configured pool and are reused after each evaluator exits.
- `HUGETLB_MIN_AVAILABLE` sets the minimum number of unreserved free 2 MiB
  hugetlb pages required before each run when a pool is configured. It defaults
  to 1024 (2 GiB); set it to 0 to disable the capacity check. Other programs may
  use the pool as long as this much capacity remains available.
- With no `TOOLS` selector, all ten rows run. `TOOLS` selects rows by group
  (`fix`, `iets`, `detsys`), exact name (`TOOLS='fix (inc)','fix (warm)',iets`),
  or `/ERE/` regex; a leading `-` excludes (`TOOLS=-lix`). `./bench/run`
  recognizes fix-only selector lists and builds the lightweight `benchFix`
  harness, so unrelated evaluator packages are not realized before filtering.
  During focused development, set `TOOLS=fix` and a small `WORKLOADS`
  selection.
- `WORKLOADS=call-heavy,string-heavy` selects workloads by basename
  (`all-configs` and `nixos-edit` select the extra realworld lanes).
- `OUT=/path` redirects output for a scratch run; the default is
  `bench/results/` via `./bench/run` (a bare `fix-bench` uses a `/tmp`
  mktemp directory).
- `BENCH_NIX_PATH` overrides the harness's pinned source search path.

The summary charts are small multiples: one panel per workload, one bar per
evaluator in fixed order, each labeled with rank, relative multiple, and
absolute time on a shared per-panel linear scale from zero. Incremental rows
(`fix (inc)`, `iets (inc)`) sit above a dashed rule and rank against each
other; fresh-evaluation rows below the rule rank against each other and anchor
the bar scale (a bar past 3× the panel's fastest fresh run tears off, with its
true numbers in the label).

## Running workloads directly

Real-world and nixpkgs-backed JSON workloads resolve their sources through
`NIX_PATH`; no benchmark-specific string substitution is required:

```console
$ NIX_PATH="nixpkgs=/path/to/nixpkgs:home-manager=/path/to/home-manager" \
    nix-instantiate --eval --strict bench/workloads/realworld/nixos-minimal.nix
```

The development shell supplies both entries using the repository's pins.
