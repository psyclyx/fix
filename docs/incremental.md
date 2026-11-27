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
  (content hashes: a save with identical bytes is not a change), records the
  changed-input bitmask in `suspect_mask`, and clears `settled_bits` (a
  compact bitset — O(1) with no per-thunk scan or copy-on-write faults). A
  thunk or import is *suspect* iff its footprint intersects `suspect_mask` and
  its bit in `settled_bits` is unset. The reverse dependency graph
  (`base_reverse` plus an incremental `delta_readers` overlay for newly
  recorded edges) is already persisted in the image rather than rebuilt each
  revision. Nothing is recomputed yet.

## Change propagation (eval/verify.zig)

On the revision's first demand, changes are pushed (Adapton's propagation):

- the readers of each changed input are queued, by level, from `base_reverse`
  and `delta_readers`;
- a queued node is re-armed from its retained target and recomputed. If the
  new value is intensionally equal to the old one (`same`: scalars by value,
  lists and attrsets element-wise, closures by code and captures, a thunk that
  read an input by its computation, bounded), the old value graph is kept and
  its readers are untouched (early cutoff); otherwise its readers are queued;
- a thunk a re-execution updates in place (below) is queued too;
- an active-reader observation guard (`shouldSkipActiveReader`) avoids
  re-enqueuing an enclosing active recompute for a dependency that changed
  before that execution observed it, and a per-node recompute fuse
  (`max_node_recomputes`) guarantees termination even on pathological cycles.

When the queue is empty every suspect still unmarked in `settled_bits` read
nothing that changed, and is kept without being looked at: the cost of a
revision follows what changed, not what was evaluated. While propagation runs,
a recompute that reads an unsettled suspect first checks whether its level is
at or below the queue's minimum (fast-path clean without inspecting edges);
if lower-level work is still queued, it drains queued items below that level
(`drainBeforeClean`) before falling back to Salsa-style depth-first edge
verification, preventing upward verification cascades across stale levels. A
dependency cycle between previous-revision edges and a recompute (a fixpoint
re-reading a node mid-verification) recomputes that node on the spot.

Demand stays on one fiber until the revision is settled (no fan-out),
speculative traces and warnings are suppressed while verifying
(`vm.speculation.active`), and speculative helpers back off any suspect. On
resumed images, helper worker threads start lazily only if work actually
spawns onto the pool (`Scheduler.setLazyStart`). Suspects nothing demanded are
re-armed when the revision ends.

## Nominal reuse and in-place update (runtime/incremental.zig `Naming`)

A re-executed computation would otherwise build all-new objects, and so would
everything that captures them. Instead each computation names what it
creates after itself: a child's name hashes its creator's name (an import's
top level is named by its path), the code being instantiated, and an
occurrence count tracked in a collision-isolated 32-slot open-addressed
`(tag40, count24)` per-scope table (with overflow buckets) so new `ChunkId`s
from an edited file cannot perturb the occurrence counts of unchanged sibling
creations. Compiled code has stable ids across processes (chunk deduplication
covers chunks loaded from an image), compile-time allocations suspend active
`incNaming` so cached and freshly compiled code yield identical runtime names,
and stride-4 memo placement groups creations from the same `(creator, code)`
onto nearby pages.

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
are content-addressed instead (Nix cannot observe a string's identity). Both
the reuse memo (`memo`) and string index (`strings`) are persisted in the
image and maintained incrementally (`syncMemoForSave` avoids rebuilding them on
resumed saves when no GC ran).

Caches that would hand a computation a value without its reads are off in
incremental mode (the lazy-derivation and source-ingest memos, the thunk
result memo, single-worker capture write-back), and an in-place update
invalidates the token-keyed caches.

## Heap image (eval/image.zig)

The image (format v12) is the engine's whole evaluated state, id-exact:
objects, side stores, free lists, compiled chunks, deferred bodies, the intern
table, `NameTree`, import entries, incremental tables (footprints, levels,
names, signatures, retained targets, dependency edges), and pre-built `memo`,
`strings`, `base_reverse`, and `intern.base_lookup` indexes. Thunks use an
extern-pinned layout with index-based spills (`spill_base`) rather than raw
pointers, so object pages need zero relocation at load. It is keyed by the
binary's build id and by everything that shapes the evaluation other than file
contents (sources, selectors, arguments, working directory, search path,
store, language policy); a rebuild of `fix` starts cold.

- **Save.** The CLI prepares the heap (a collection, when enough has been
  allocated since the last one, counted across runs) and forks: the child
  lays each bulk store out at 4 KB page-aligned offsets using run-buffered
  sparse writes (skipping zero/free pages as filesystem holes) and reuses
  immutable chunk bytes while the command exits. A lock file makes the next
  run wait for a write still in progress.
- **Load.** `load()` maps the image file once with `MAP_PRIVATE` and verifies
  only the header, footer cookie, exact file size, and metadata directory
  checksum — bulk pages are never scanned or copied up front. Object slots,
  value/attr/byte stores, incremental tables, intern entries, and `NameTree`
  overlay `MAP_PRIVATE` slices directly from the file; `memo`, `strings`,
  `base_reverse`, `intern.base_lookup`, chunk records/blobs/dedup, deferred
  bodies, and free lists borrow slices inside the mapping and materialize
  lazily on demand. Untouched pages stay unmapped in RSS.

## Measured

Desktop, 32 cores, Linux, ReleaseFast; every incremental result (CLI and
`--watch`) was verified for exact `.drv` parity and zero phantom warnings
against a plain evaluation. CLI runs are separate processes after the
background save completes; medians across `n=10` runs (best in parentheses).
Plain evaluation itself is 4.8–11.1% faster than before the zero-copy layout
changes (interleaved A/B).

| Workload (filesystem) | plain median (best), RSS | `--incremental` cold (on-disk / sparse) | no-change median (best), RSS | hostname edit median (best), RSS | package edit (`+tree`), RSS | speedup (no-change / edit) |
|---|---|---|---|---|---|---|
| NixOS minimal, single file (OpenZFS) | 654 ms (590 ms), 1.42 GB | 942 ms (375 MB / 2.4 GB) | **5.0 ms** (4.6 ms), **16 MB** | **125 ms** (76 ms), **63 MB** | — | **132× / 5.2×** |
| NixOS minimal, split module (OpenZFS) | 662 ms (620 ms), 1.44 GB | 1,141 ms (336 MB / 2.1 GB) | **5.0 ms** (4.3 ms), **16 MB** | **122 ms** (62 ms), **57 MB** | — | **133× / 5.4×** |
| NixOS desktop, split module (OpenZFS) | 902 ms (852 ms), 1.72 GB | 1,522 ms (446 MB / 2.9 GB) | **5.1 ms** (4.6 ms), **16 MB** | **222 ms** (185 ms), **76 MB** | **499 ms**, **101 MB** | **177× / 4.1×** |
| NixOS + Home Manager (OpenZFS) | 1,186 ms (1,038 ms), 1.73 GB | 1,595 ms (471 MB / 3.0 GB) | **5.0 ms** (4.5 ms), **16 MB** | **207 ms** (137 ms), **82 MB** | **227 ms**, **86 MB** | **237× / 5.7×** |
| NixOS desktop, split module (`tmpfs`) | 902 ms\* (852 ms), 1.72 GB | 2,687 ms | **5.0 ms** (4.5 ms), **16 MB** | **28.9 ms** (25.9 ms), **213 MB** | **43.0 ms**, **366 MB** | **180× / 31.2×** |

\*`tmpfs` speedup is compared against the warm-cache plain baseline on OpenZFS
(902 ms) rather than a cold-cache `tmpfs` run.

- A NixOS hostname edit recomputes ~250–400 thunks (with only 3–27 pull-path
  verifications after nested level-order draining) and leaves millions of
  untouched thunks unmapped in RSS: **57–86 MB** on OpenZFS vs **1.4–1.7 GB**
  for plain evaluation (and 3.5 GB before zero-copy mapping).
- User CPU for a resumed NixOS/Home-Manager hostname edit is only **10–17 ms**.
  On OpenZFS (`write()` lands in ARC rather than the Linux VFS page cache),
  faulting freshly written image pages accounts for ~110–200 ms of kernel
  `sys` time (`zpl_fault`); on a page-cache-coherent filesystem (`tmpfs`,
  matching ext4/btrfs/xfs), `sys` drops to **15.6 ms** and a full NixOS
  desktop hostname edit across separate processes finishes in **28.9 ms**
  (**31× faster** than plain).
- In one process (`--watch`), steady-state edits complete in ~15–20 ms of
  evaluation time (~159–162 ms wall including the file watcher's 150 ms poll
  window).

## Limits and next steps

- **OpenZFS page-fault latency.** On OpenZFS, writes populate ZFS ARC rather
  than the Linux VFS page cache, so the first `MAP_PRIVATE` run after a
  background save pays `zpl_fault` kernel time (~110–200 ms on NixOS) even
  though user CPU is ~10–17 ms. Filesystems with a unified page cache do not
  pay this penalty.
- **Image size** scales with the id space (in sparse logical bytes; empty
  pages stay filesystem holes), not just the live set: live objects
  interleaved with garbage keep their ids. Compaction would need renumbering.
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
