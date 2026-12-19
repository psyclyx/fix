# Changelog

All notable changes to `fix` are documented in this file.

## [Unreleased]

### Added

- Incremental evaluation (`docs/incremental.md`). `fix eval --incremental`
  persists the evaluated heap as an image (keyed by the binary and the
  evaluation's inputs) and resumes it on the next run; `fix eval --watch` and
  the REPL's `:reload` do the same inside one process. Every computation
  records the mutable inputs it read and a thunk-level dependency graph
  (which keeps what it names alive: the graph is the memo table). A revision
  pushes changes Adapton-style over the reverse graph, in topological order:
  only what read a changed value is recomputed, a recompute to an equal
  value stops there (early cutoff), and everything else is kept without
  being looked at; Salsa-style verification by recorded edges is the
  fallback for what a recompute reads before propagation reaches it.
  Re-executed code gets back the previous revision's objects by nominal
  name and identity signature, and a thunk whose content changed is updated
  in place (recursive `let` cells included), keeping its identity, so a
  fixpoint such as the NixOS module system's `config` carries over and every
  module that captures it is reused; the object graph stays exactly a fresh
  evaluation's. The image is written by a forked child after the result is
  out. Store paths are never inputs. Results are checked against fresh
  engines by randomized differentials (including a module-system-shaped
  fixpoint), in process and across image round-trips, and every NixOS edit
  below against a plain evaluation. Measured (32 cores): a NixOS hostname
  edit takes 0.23–0.28 s under `--watch` and 0.96–0.97 s as a resumed
  `--incremental` run, against 0.60–0.69 s for a plain evaluation (the
  resumed run is dominated by loading its 1.5 GB image); an edit beside 4.2 s
  of unrelated work takes 0.52 s (watch) and 1.1 s (resumed). Off by default,
  at no measurable cost to a plain evaluation.

- A `flake.nix` (#51): `nix run github:psyclyx/fix`, `packages.default`,
  `overlays.default`, `devShells.default` and the NixOS, nix-darwin and Home
  Manager modules, for x86_64-linux, aarch64-linux and aarch64-darwin. It
  has no inputs: it imports `default.nix` on the npins nixpkgs pin, whose
  hash-locked fetches pure flake evaluation allows. The package now sets
  `meta.mainProgram`.

### Fixed

- `--option pure-eval true` (and `pure-eval` in nix.conf) only affected
  flake installables; `-E` and file sources kept `getEnv`, `currentSystem`
  and out-of-tree reads. It now applies to every source, and `--pure-eval`
  / `--no-pure-eval` are accepted, as in Nix.
- A flake registry `path` entry lost its `rev` and `lastModified` (and a
  forge entry its `narHash`), so `getFlake "nixpkgs"` through a NixOS system
  registry had no `rev` and NixOS's version suffix, `/etc/os-release` and
  toplevel drvPath differed from Nix (#76). Registry targets are now used as
  input attributes, as in Nix, and a path input reports the `rev`/`revCount`
  it is given.
- A `fetchGit` of a pinned rev already in the cache (or a ref within
  `tarball-ttl`) logged "fetched" instead of "cached" (#56).
- `pathExists` on an absent path under a hashed `fetchTarball` raised "No
  such file or directory" instead of returning false when it was the first
  read of the tree, and `readDir`/`pathExists` on a directory in it failed
  likewise (#45). nixpkgs' `lib.trivial.versionSuffix` is that probe. A
  deferred hashed tarball is now mounted whole when first demanded.
- With precise rooting (`FIX_GC_ROOTS=1`, and every incremental engine), the
  bootstrap boundary was the end of the first object chunk rather than of the
  bootstrap objects, so up to 8K objects the evaluation allocated next were
  pinned and rooted for the engine's life (here a 30M-element list and its
  element thunks, 1.6 GB). Release-build sweeps in that mode also counted the
  unfilled chunk tails retired at arming as allocated, freeing never-filled
  slots onto a free list that image saves extended with the same tails again
  (one slot handed to two objects after a resume).
- The repl's `:reload` re-read only `:l`-loaded files: edits to the files
  they imported were served from the import memo. It now starts an
  incremental revision (invalidating everything that read a changed file) and
  re-runs prompt `name = expr` definitions after the loads.
- Several engines in one process (an embedder, the test suites) shared the
  VM thread-cache registry by worker id, so one engine's workers overwrote
  another's entries and a collection could miss cache roots; registration is
  now per thread, under a lock. Also: the detector build's alloc bitmap and
  the bootstrap boundary were set up while import-prefetch helpers were
  already allocating (collection now arms before helpers start).
- Two data races reported by ThreadSanitizer once parallel majors and fresh
  multi-worker engines ran under it: a peer's work probe read a growing
  mark deque's new buffer header without acquire ordering, and import
  prefetch helpers read the GC arming threshold while the main thread
  installed it (now atomic).
- `builtins.match` and `builtins.split` capture groups followed POSIX's
  submatch rules; Nix reports whatever libstdc++'s depth-first executor finds
  first (`(a|ab)(c|bcd)` on `abcd` captures `a`, `bcd`; `(a*)*` on `aa`
  captures `""`). `split` also ended matches where libstdc++'s search does,
  which need not be the longest match (`(a*)(ab)*` on `aabab` matches `aa`),
  and after an empty match it now retries the same position for a non-empty
  one, as `std::regex_iterator` does. Captures and search ends now come from
  a memoized replay of that executor over libstdc++'s NFA shape; the DFAs
  still decide whether and where a match begins. Checked by a differential
  fuzzer against Lix (tens of thousands of random patterns and subjects).

### Changed

- GC collection is paced by the live set instead of by machine size. The
  old default — no collection until heap reservations reached half of
  `MemTotal` (up to 32 GiB), arming at a quarter of that and pinning
  everything before it — is gone, along with `FIX_GC_FLOOR`/`FIX_GC_CEILING`.
  Tracking now arms at a fixed 1 GiB; minors run after
  `max(512 MiB, live old generation)` of allocation and majors when the old
  generation doubles. `--gc-budget` is now a soft heap limit (`0` still
  disables collection). On a 1/3 nixpkgs-universe slice peak RSS drops from
  19.1 GB to 13.1 GB for +15% wall; workloads under 1 GiB are unchanged, and
  tight limits that previously thrashed for minutes (`--gc-budget=128m` on
  nixos-desktop) finish in ~1.5 s.
- The large-block reuse cache (`base/block_cache.zig`) is gone. It rounded
  every 64 KB–64 MB request up to a power of two and parked up to 8 freed
  blocks per class (~200 MB parked on a NixOS eval) without a measurable
  speed win on the bench suite. `base/large_alloc.zig` replaces it: requests
  under 1 MiB go to malloc, larger ones are mapped directly and returned to
  the kernel on free, and hugetlb backing and `--mem-report` attribution are
  unchanged. Peak RSS drops 1–4% on large evaluations at parity wall time;
  the post-evaluation `trim` hook it needed is removed with it.
- Reclaimed ranges are reused as bump chunks rather than split one length
  class at a time, removing a per-allocation hash/treap/malloc path (and
  ~137 MB of free-list vector growth on `math-heavy`) once collection arms.

### Added

- A persistent compiled-chunk cache: an unchanged source file (same source
  bytes, path, language policy, codegen flags) skips parse + compile
  entirely on later runs, loading its bytecode chunks and deferred entries
  from `~/.cache/fix/chunks` (or `$XDG_CACHE_HOME`; `--compile-cache-dir`
  overrides the root).
  Cache generations are keyed by the binary's GNU build-id — a rebuilt fix
  starts from an empty directory and sweeps stale siblings automatically.
  Every failure mode falls back to a fresh compile; debugger and
  name-capture sessions bypass the cache in both directions. Measured on a
  warm nixos-minimal evaluation at one worker: 1.740s vs 2.149s without the
  cache (1.23× faster). `--no-compile-cache` disables it, and
  `FIX_LET_FLOAT_STATS=1` prints a hits/misses/writes/rejects census at
  teardown. Cache-file IO runs on a background writer lane (drained before
  exit), so cold runs pay no measurable write tax; blobs carry a
  whole-payload checksum, so torn writes and bit rot reject as corrupt and
  self-heal on the recompile.
- Demand-driven `let` binding placement (`let-float`): a compile-time,
  semantics-preserving rewrite that flattens nested-let spines, drops dead
  binding chains, inlines literal/alias bindings, sinks single-use bindings
  to their consumer, and floats branch-exclusive bindings into the `if`-arm
  that uses them — before the residual `let` is classified and lowered.
  Evaluation order and sharing are unchanged; only thunk *creation* moves.
  `FIX_NO_LET_FLOAT=1` disables it for A/B comparison, and
  `FIX_LET_FLOAT_STATS=1` prints a per-rewrite census at teardown.
  - The analysis is now a single-walk cluster **registry** per compile
    unit: one pass over an outermost `let`'s subtree registers every nested
    `let`'s cluster at once (header-relative measurements make each
    cluster's graph invariant under an enclosing rewrite that merely moves
    its subtree), instead of re-walking on every nested level. An enclosing
    rewrite that changes a nested let's own contents rebuilds that node and
    falls back to one fresh walk of just that subtree. Nested-let spine
    merging now happens during this walk rather than as a separate
    pre-pass. Measured on the pinned nixpkgs full-universe evaluation
    (80,586 attrs): ~52.0s vs ~52.9s for the prior per-let-walk version,
    about 3% cumulative faster than pre-let-float HEAD.
  - Bindings whose RHS mentions a `with`-resolved (dynamic) name are no
    longer globally immobile: they may inline/sink/float to any destination
    whose window from the cluster header crosses no `with` body (identical
    `with`-chain ⇒ identical resolution). On the nixpkgs pin this raised
    single-use sinks from 3,235 to 4,078 and cut "blocked: dynamic free
    name" from ~7,000 to 485. Elided (never-parsed) RHSes remain globally
    immobile.
- Full laziness, on by default: `let` bindings and anonymous maximal free
  expressions inside a lambda that do not depend on the lambda's parameters
  float out of it, so every application shares one thunk (evaluated at most
  once) instead of re-creating — and possibly re-evaluating — it per call.
  On the pinned nixpkgs universe this floats 1,327 named bindings and 5,331
  anonymous subexpressions while staying wall- and RSS-neutral; workloads
  that actually repeat work collapse (a shared-subexpression fixture drops
  482ms → 5ms, a wide call tree 441ms → 10ms). `FIX_NO_FULL_LAZY=1`
  disables it for A/B comparison.
- Dynamically built strings are garbage-collected heap objects instead of
  permanent intern-table entries (short results live inline in the object
  slot; number formatting no longer interns at all). A string-churn fixture
  that previously grew the intern table by 141.8 MB now retains 1.8 KB and
  runs 1.21s → 0.37s. Strings carrying derivation context stay interned by
  design.
- A heap memory diet: attrset storage is structure-of-arrays (a names plane
  and a values plane, 16 → 12 bytes per entry, with name-only binary
  searches touching 4× more names per cache line) and every heap object
  shrank 56 → 48 bytes (thunk flags folded into the future's state word,
  rare speculative effect groups moved to a side table). Peak store bytes
  on the nixpkgs full-universe evaluation drop 38 GB → 34.1 GB.
- Per-thread intern-store TLABs: interning appends allocate from
  thread-local chunks, amortizing the store mutex to one acquisition per
  hundreds of inserts — removing the commit convoy that dominated
  string-heavy evaluation at high worker counts.
- The benchmark harness compares one row per evaluator, each in its best
  default configuration, with explicit warm- and cold-compile-cache lanes
  for fix (the cold lane's cache directory is wiped before every timed run,
  so the persistent cache is never silently flattering) and an
  `all-configs` realworld workload that passes every configuration on one
  command line. The summary is a light/dark small-multiples chart with
  per-workload rankings, and every result tree is stamped with
  `provenance.md`: the date, hardware, run settings, tool versions, pinned
  inputs, and measured commit behind the numbers. Everything lives under
  `bench/` now (`run`, `harness.nix`, `render.py`, `workloads/`), and one
  command — `./bench/run` — reruns the whole benchmark and rewrites the
  committed `bench/results/` tree that the README links to instead of
  inlining tables.
- Strict-prefix `let` elision (`strictness.demandPrefix`) generalizes the old
  single-binding eager-elision gate to an ordered, transitively-extended
  prefix of bindings the body provably forces before any other observable
  effect, evaluated straight into their slots with no thunk.
  - The prefix walk is now callee-aware: a saturated call to a statically-
    known sibling (or inline-literal) value lambda is no longer a demand
    barrier — the walk descends into the callee's body with its parameters
    bound to the call's argument expressions, so an argument the callee's
    body provably forces joins the caller's strict prefix too (depth-capped
    at 4). Effect order still follows body demand order, so which error
    surfaces first is unchanged.

### Fixed

- A `let` whose bindings had an eager-elision-eligible RHS chain could
  false-blackhole with `RecursiveThunk` when an earlier binding transitively
  forced a not-yet-initialized later one (`let l = r + 1; p = l + 2; r = 5 +
  5; in p` now evaluates to `13`, matching lazy semantics). The strict prefix
  is now validated so a member is only referenced by a *later* member.
- Non-strict list rendering matches Nix more closely for single-use `let`
  bindings: `let x = 1 + 1; in [ x ]` prints `[ <CODE> ]` (an unforced thunk)
  instead of eagerly printing `[ 2 ]`.

## [0.3.0] - 2026-08-02

### Added

- A whole-nixpkgs differential harness (`test/nixpkgs/`, `zig build
  test-nixpkgs`): evaluates the entire nixpkgs CI job universe (about 80,000
  derivations) with `fix` and a reference Nix and compares every `.drv` store
  path. The pinned universe currently evaluates to identical derivation paths
  (80,586 of 80,586 attributes, including agreement on which attributes fail
  to evaluate). CI runs it as a sharded chunk matrix.
- Channel resolution: when neither `-I` nor `$NIX_PATH` provides a lookup
  path, `<nixpkgs>` and friends resolve from the user and root channel
  profiles, as Nix does.
- GC detector builds: swept thunk state is poisoned so a stale reference
  traps at the point of use instead of silently reading recycled memory. CI
  runs a tight-budget detector lane on a nixpkgs chunk.

### Fixed

- `builtins.toXML` forces its argument strictly, as Nix does. A
  speculatively resolved but undemanded thunk could previously bake
  `<unevaluated />` into a cached string; the demand-sensitive rendering is
  now exclusive to the CLI's lazy `--xml` output.
- Two parallel-evaluation GC rooting bugs found by the detector: evaluation
  results are rooted across the native handoff, and a speculative force
  task's thunk is rooted for the task's whole duration.
- Merged dotted `let` groups (`let a.b = …; a.c = …;`) get their own binding
  cells instead of miscompiling.
- `fromTOML` handles escape sequences in multi-line strings.
- Type predicates (`isInt` and friends) recognize boxed integers.
- The strict attribute-literal merge carries attribute positions, so
  `unsafeGetAttrPos` and error messages keep their locations.
- Selecting a derivation output (`drv.out`) no longer computes the
  derivation eagerly.
- `FileCache` records lstat-accurate file kinds, fixing NAR hashes for
  symlinks.
- Discarded output dependencies (`builtins.unsafeDiscardOutputDependency`)
  are honored in derivation contexts.
- The VM value and frame stacks are sized so call chains that are legal
  under `max-call-depth` no longer overflow (deep nixpkgs
  `lib.recursiveUpdate` spines evaluate where Nix and Lix already did).

## [0.2.0] - 2026-08-02

### Added

- Local and modern Lix store selectors: `unix://` sockets with
  `protocol=legacy`, `any`, and `legacy-combined`, explicit `ssh-ng://` stores
  with `port`, `ssh-key`, and `compress` settings, and bare daemon-socket
  paths. CI now exercises live CppNix and Lix daemons.
- Retained failure diagnostics: cached evaluation failures keep their full
  message, origin, and deep stack trace across parallel evaluation and replay.
- Debugger: a garbage-collection command at the paused prompt, and paused
  sessions now root their heaps so exploration survives collection.
- A concurrency verification stack: TLA+ models of the future-wait,
  fiber-dispatch, shutdown, and GC-barrier protocols (checked for safety,
  deadlock freedom, and liveness, with a mutation check per model);
  ThreadSanitizer instrumentation with fiber-aware stack attribution;
  deterministic adversarial protocol tests; seeded stress lanes with
  serial/parallel differentials; and a nightly real-eval differential against
  reference Nix at eight workers, including a ThreadSanitizer lane.
- MIT license.

### Changed

- `fix` never delegates to an installed Nix or Lix: unsupported store
  selectors (`local`, `auto`, chroot roots, `lix-xp-1`) fail with specific
  diagnostics instead of falling back to a binary on `PATH`.
- The benchmark harness drops its snix timing row; the snix
  language-conformance suite remains.

### Fixed

- Data races found by the new verification lanes: growable-deque slot reuse,
  mutable state embedded in copied heap unions (the sibling-sweep mark and the
  merge-flatten memo), and the thunk speculation peek.
- Speculative failure propagation: failures computed on helper workers replay
  with the same error, message, and trace as serial evaluation.
- Contended future waiters park instead of spinning, and worker and scheduler
  teardown waits for in-flight external callbacks.
- SSH daemon invocation is hardened: validated destination, batch mode, and
  explicit rejection of unsupported settings.

## [0.1.0] - 2026-07-27

First public release.

### Added

- A from-scratch Nix parser, bytecode compiler, lazy evaluator, and command-line
  interface.
- Parallel evaluation with worker scheduling, fibers, speculative forcing, and
  a parallel garbage collector.
- Evaluation, instantiation, builds, flakes, development shells, program
  execution, configuration activation, and Nix daemon store operations.
- An interactive REPL, VM and heap explorer, source debugger, evaluation
  statistics, and Perfetto-compatible traces.
- Differential language, derivation, store-path, and benchmark-fixture
  compatibility tests.
- Nix packaging, shell completions, direnv integration, and modules for NixOS,
  nix-darwin, and Home Manager.
- Release builds for x86_64 Linux, aarch64 Linux, and aarch64 macOS.
