# Incremental evaluation

*Adapton-style change propagation over a thunk-level dependency graph:
reverse dependency edges, early cutoff, and nominal in-place update of
re-executed computations (fixpoints included), with Salsa-style verification
as the fallback; the whole state persists across processes as a heap image.*

`fix eval --incremental` resumes the image a previous run of the same
evaluation saved, verifies it against the files, evaluates, and saves again.
`fix eval --watch` and the REPL's `:reload` run the same machinery inside one
long-lived engine. Library embedders call `Engine.enableIncremental()` before
the first evaluation, `Engine.beginRevision()` between evaluations, and
`Engine.loadImage`/`saveImage` to persist.

## Mental model

- **Inputs.** Every evaluator read of host state goes through the engine's
  `FileCache`: `import`, `readFile`, `readDir`, `pathExists`, `readFileType`,
  path-to-store copies, and so on. Each read reports what it observed
  (existence, kind, bytes, listing, link target, executable bit) to the
  engine's input table. Paths under the store are immutable and never inputs.
- **Footprints.** Every computation (a thunk body, an import) accumulates a
  64-bit set of the inputs it read, directly or through anything it forced; a
  thunk is also born with what its creator had read when it created it (its
  captures may be built from that). Footprints flag what a revision may have
  invalidated: a settled thunk or import whose footprint misses every changed
  input is valid as it stands.
- **Dependency edges.** Each computation also records what it read, in order:
  input reads, import entries, and the thunks it forced (by slot and slot
  generation, so a collected thunk's recycled slot is never mistaken for it).
  Edges keep their targets alive (the graph is the memo table). A thunk with a
  footprint keeps a copy of its evaluation target (the *retained target*) so
  it can be re-armed and recomputed, and its *level*: one more than the
  highest level of anything it read.
- **Revisions.** `beginRevision` re-reads every observed aspect of every input
  (content hashes: a save with identical bytes is not a change), flags every
  settled thunk and import whose footprint intersects the change as
  *suspect*, and builds the reverse dependency graph. Nothing is recomputed
  yet.

## Change propagation (eval/verify.zig)

On the revision's first demand, changes are pushed (Adapton's propagation):

- the readers of each changed input are queued, by level;
- a queued node is re-armed from its retained target and recomputed. If the
  new value is intensionally equal to the old one (`same`: scalars by value,
  lists and attrsets element-wise, closures by code and captures, a thunk that
  read an input by its computation, bounded), the old value graph is kept and
  its readers are untouched (early cutoff); otherwise its readers are queued;
- a thunk a re-execution updates in place (below) is queued too.

When the queue is empty every suspect still flagged read nothing that
changed, and is kept without being looked at: the cost of a revision follows
what changed, not what was evaluated. The flags are the safety net while it
runs: a recompute that reads a suspect not yet reached keeps it at once when
its level shows it cannot depend on anything still queued or being
recomputed, and otherwise verifies it Salsa style (green when every edge it
recorded is unchanged, checked depth first by an explicit stack). A
dependency cycle between previous-revision edges and a recompute (a fixpoint
re-reading a node mid-verification) recomputes that node on the spot.

Demand stays on one fiber until the revision is settled (no fan-out), and
only that fiber settles; speculative helpers back off any suspect. Suspects
nothing demanded are re-armed when the revision ends.

## Nominal reuse and in-place update (runtime/incremental.zig `Naming`)

A re-executed computation would otherwise build all-new objects, and so would
everything that captures them. Instead each computation names what it
creates after itself: a child's name hashes its creator's name (an import's
top level is named by its path), the code being instantiated, and an
occurrence count. Compiled code has stable ids across processes (chunk
deduplication covers chunks loaded from an image), so names are stable too.

- An object whose name and content signature (kind, code, contents *by
  identity*) both match an object of the previous revision *is* that object;
  the old one is returned, settled value included.
- A thunk whose name matches but whose content differs is updated in place
  (Adapton's nominal update): it keeps its identity and value, takes the new
  target, and is queued for propagation. Everything that captured it, and is
  otherwise unchanged, matches by identity and is reused as is.
- A recursive `let` cell is taken back by name when it is created (before its
  value exists, as its siblings capture it), and compared once bound.

That is what carries a fixpoint across revisions: the module system's
`config` keeps its identity, so every module that captures it is reused, and
an edit re-executes the module system's spine without rebuilding its
millions of option thunks. Names are unique per creation and signatures
compare identity, so the object graph, sharing included (which printing and
`==` can observe), is exactly the one a fresh evaluation builds. Heap strings
are content-addressed instead (Nix cannot observe a string's identity).

Caches that would hand a computation a value without its reads are off in
incremental mode (the lazy-derivation and source-ingest memos, the thunk
result memo, single-worker capture write-back), and an in-place update
invalidates the token-keyed caches.

## Heap image (eval/image.zig)

The image is the engine's whole evaluated state, id-exact: objects, side
stores, free lists, compiled chunks, the intern table, import entries, and
the incremental tables (footprints, levels, names, signatures, retained
targets, dependency edges) as dense arrays. It is keyed by the binary's
build id and by everything that shapes the evaluation other than file
contents (sources, selectors, arguments, working directory, search path,
store, language policy); a rebuild of `fix` starts cold.

- **Save.** The CLI prepares the heap (a collection, when enough has been
  allocated since the last one, counted across runs) and forks: the child
  writes the image while the command exits. A lock file makes the next run
  wait for a write still in progress.
- **Load.** The file is read in parallel slices and checksummed per block in
  parallel; the large arrays are copied in parallel; the memo index and the
  reverse graph are built in parallel.

## Measured

Desktop, 32 cores, ReleaseFast, warm page cache; every incremental result
(CLI and watch) was checked against a plain evaluation. CLI runs are separate
processes a few seconds apart (the image is written in the background);
`--watch` is one process.

| Workload | plain | `--incremental` cold | edit | no change | `--watch` edit |
|---|---|---|---|---|---|
| Minimal NixOS system, hostname edit | 0.60–0.69 s, 1.4 GB | 1.3 s | 0.96–0.97 s, 3.5 GB | 0.68 s | 0.23–0.28 s |
| Heavy unrelated fold (30M) beside an edited import (`--strict`) | 4.2 s, 4.2 GB | 8.4 s | 1.10–1.14 s, 4.0 GB | 0.79 s | 0.52 s |

- A NixOS hostname edit recomputes about 250–400 thunks (most of them to an
  equal value) and keeps 3.2M without looking at them; about 25 thunks are
  updated in place, the module system's fixpoint among them.
- In one process (`--watch`, `:reload`) that is the whole cost: a NixOS edit
  takes a third of a plain evaluation. Across processes the edit is
  dominated by loading the image (1.5 GB for the NixOS system: the dependency
  graph keeps everything the evaluation forced): about 0.7 s of reading,
  copying and rebuilding indexes, for 0.1 s of propagation. Plain
  evaluation of that system is fast enough (32 cores) that a separate
  process does not win it back; the heavy workload does.

## Limits and next steps

- **Image size and load.** The image is the whole retained graph, copied in
  at load. Mapping it instead (no copy; pages faulted on demand) would make
  a resumed edit cost what it touches, but needs id-stable stores that can be
  file-backed and no per-object passes at load (spill relocation, suspect
  flags).
- **Image cost** scales with the id space, not just the live set: live
  objects interleaved with garbage keep their ids (long free gaps are
  skipped). Compaction would need renumbering.
- **Memory.** Retaining the graph costs RSS: 3.5 GB for the NixOS edit
  against 1.4 GB for a plain evaluation.
- **Equality** is bounded (4096 pairs per check); past it, "differs".
- **Environment variables** are fixed for an engine's life and are not inputs.
  Unlocked fetches (`fetchTarball` without a hash) are reused within a session.
- **REPL bindings** hold evaluated values, so `:reload` re-runs every `name =
  expr` definition after the `:l` loads.
- The debugger (`--debugger`) keeps whole re-evaluation.

Code: `src/runtime/incremental.zig` (footprints, levels, retained targets,
edges, the reverse graph, names, signatures, the reuse memo),
`src/expr/eval/incremental.zig` (inputs, fingerprints, refresh),
`src/expr/eval/verify.zig` (propagation, verification and equality),
`src/expr/eval/image.zig` (heap image), `Engine.beginRevision`/
`settleRevision` in `src/expr/evaluator.zig`, the force hooks (`IncFrame`,
`incPublish`, the suspect hook) in `src/expr/vm/force.zig`, in-place update
(`installUpdate`, `reclaimCell`, `rebindCell`) in `src/runtime/heap.zig`, and
the GC's dependency and retained-target tracing (`heap/edges.zig`) and
release (`heap/collector.zig`). Tests: `src/expr/eval/tests/incremental.zig`
(randomized differentials against fresh engines, including a
module-system-shaped fixpoint, in-process and across image round-trips, with
collections; `FIX_FUZZ_SEEDS` widens them) and `test/e2e/incremental.sh`.
