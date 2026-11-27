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
  (`base_reverse` minus `stale_base_readers` plus an exact `delta_readers`
  overlay for modified and post-base readers) is already persisted in the
  image rather than rebuilt each revision. Nothing is recomputed yet.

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

## Heap image (eval/image.zig, eval/image_delta.zig)

The base image (format v14) is the engine's whole evaluated state, id-exact:
32-byte objects (2 per cache line, 128 per 4 KB page, with free slots zeroed so
mixed pages stay self-describing), side stores, free lists, compiled chunks,
deferred bodies, the intern table, `NameTree`, import entries, incremental
tables (footprints, levels, names, signatures, retained targets, dependency
edges), and pre-built `memo`, `strings`, `base_reverse`, and `intern.base_lookup`
indexes. Thunks and objects use an extern-pinned 32-byte layout with index-based
spills (`spill_base`) rather than raw pointers, so object pages need zero
relocation at load. It is keyed by the binary's build id and by everything that
shapes the evaluation other than file contents (sources, selectors, arguments,
working directory, search path, store, language policy); a rebuild of `fix`
starts cold.

- **Load.** `load()` maps the base image file once with `MAP_PRIVATE` and
  verifies only the header, footer cookie, exact file size, and metadata
  directory checksum — bulk pages are never scanned or copied up front. Object
  slots, value/attr/byte stores, incremental tables, intern entries, and
  `NameTree` overlay `MAP_PRIVATE` slices directly from the file; `memo`,
  `strings`, `base_reverse`, `intern.base_lookup`, chunk records/blobs/dedup,
  deferred bodies, and free lists borrow slices inside the mapping and
  materialize lazily on demand. Untouched pages stay unmapped in RSS. If a
  matching `<image>.delta` sidecar (`FIXD`) is present and verified against
  the base image's cookie and evaluation key, `load()` reads it sequentially
  (serving straight from page cache / ARC with zero `mmap` faults) and patches
  only the modified 4 KB pages, appended tails, and post-base metadata; a
  corrupt, truncated, or stale sidecar is ignored cleanly.
- **Save (base + CoW page-delta).** The CLI prepares the heap (a collection,
  when enough has been allocated since the last one, counted across runs) and
  forks so the command exits immediately while a lock file serializes writers.
  - On a cold evaluation, after a GC, or once the consolidated delta exceeds
    its compaction threshold (64 MiB), the child writes a full page-aligned
    sparse base image (skipping zero/free pages as filesystem holes) and
    unlinks any old `.delta` sidecar.
  - On a resumed no-GC save, the child leaves the base image inode untouched
    — preserving warm working-set pages in the Linux VFS page cache across
    processes — and atomically writes a compact `<image>.delta` (~6–8 MB on
    NixOS, in **5–9 ms**). On Linux, `PAGEMAP_SCAN` (falling back to
    `/proc/self/pagemap`, `src/base/pagemap.zig`) identifies only the
    `MAP_PRIVATE` COW-dirtied 4 KB pages across the object, range, and
    incremental stores; `memo`/`strings` stay clean via the in-memory
    `delta_memo`/`delta_strings` overlay, and `base_reverse` stays clean via
    `stale_base_readers` + `delta_readers`.

## Measured

Desktop, 32 cores, Linux, ReleaseFast; every incremental result (CLI and
`--watch`) was verified for exact `.drv` parity and zero phantom warnings
against a plain evaluation. CLI runs are separate processes after the
background save completes; medians across `n=10` runs (best in parentheses).
Plain evaluation matches the pre-incremental-overhaul baseline within noise
(`-1.2%` to `+0.2%` interleaved A/B).

| Workload (filesystem) | plain median (best), RSS | `--incremental` cold (on-disk / sparse) | no-change median (best), RSS | hostname edit `e1` / steady-state `e2+` median (best), RSS | `bg_save` (`.delta`) | package edit (`+tree` / `+patch`), RSS | speedup (no-change / edit) |
|---|---|---|---|---|---|---|---|
| NixOS minimal, single file (OpenZFS `zstd-3`) | 606 ms (567 ms), 1.22 GB | 943 ms (324 MB / 2.06 GB) | **4.9 ms** (4.3 ms), **16 MB** | 41.6 ms / **23.3 ms** (22.4 ms), **60 MB** | **6 ms** (6.1 MB) | — | **124× / 26.0×** |
| NixOS minimal, split module (OpenZFS `zstd-3`) | 611 ms (572 ms), 1.22 GB | 957 ms (320 MB / 1.97 GB) | **5.0 ms** (4.3 ms), **16 MB** | 39.6 ms / **22.5 ms** (21.3 ms), **58 MB** | **5 ms** (5.8 MB) | — | **122× / 27.2×** |
| NixOS desktop, split module (OpenZFS `zstd-3`) | 818 ms (798 ms), 1.60 GB | 1,321 ms (506 MB / 2.70 GB) | **5.4 ms** (4.6 ms), **16 MB** | 147 ms / **28.0 ms** (27.1 ms), **75 MB** | **6 ms** (6.7 MB) | **135 ms** / **42.2 ms**, **104 / 103 MB** | **151× / 29.2×** |
| NixOS + Home Manager (OpenZFS `zstd-3`) | 1,038 ms (893 ms), 1.53 GB | 1,795 ms (471 MB / 2.92 GB) | **4.8 ms** (4.4 ms), **16 MB** | 152 ms / **32.9 ms** (30.8 ms), **84 MB** | **8 ms** (8.0 MB) | **86.5 ms**, **93 MB** | **216× / 31.6×** |
| NixOS desktop, split module (`tmpfs`) | 804 ms (779 ms), 1.60 GB | 1,212 ms (2.49 GB / 2.69 GB) | **5.3 ms** (5.2 ms), **16 MB** | 29.3 ms / **30.2 ms** (27.7 ms), **185 MB** | **8 ms** (7.3 MB) | **44.4 ms**, **347 MB** | **152× / 26.6×** |

- A NixOS hostname edit recomputes ~250–400 thunks (with only 3–27 pull-path
  verifications after nested level-order draining) and leaves millions of
  untouched thunks unmapped in RSS: **58–84 MB** on OpenZFS vs **1.2–1.6 GB**
  for plain evaluation (and 3.5 GB before zero-copy mapping).
- Keeping the base image inode immutable across edits preserves warm
  working-set pages in the Linux VFS page cache even on OpenZFS with
  `compression=zstd-3`: only the first edit (`e1`) after a cold save or
  compaction faults the working set from ARC (~40–144 ms); every subsequent
  edit (`e2+`) pays **10–40 major faults** instead of 11,000–17,000 and
  finishes in **22.5–32.9 ms** (**26–32× faster** than plain, matching `tmpfs`)
  with a **5–8 ms** background `.delta` save (down from 3–4.6 s for a full
  rewrite). Across 60 cold→e1→e2 stress trials (30 minimal + 30 Home Manager)
  there were 0 latency spikes (`e2` max 27.8 ms / 49.9 ms).
- In one process (`--watch`), steady-state edits complete in ~10–15 ms of
  evaluation time (~161 ms wall including the file watcher's 150 ms poll
  window).

## Limits and next steps

- **First edit after cold save / compaction on OpenZFS.** On OpenZFS, writes
  populate ZFS ARC rather than the Linux VFS page cache, so the first edit
  (`e1`) after writing a new base image faults its working set through
  `zpl_fault` (~50–137 ms on NixOS). Subsequent edits (`e2+`) reuse the warm
  base inode in the Linux page cache (~24–31 ms) until GC or the 64 MiB delta
  cap triggers compaction.
- **Image size** scales with the id space (in sparse logical bytes; empty
  pages stay filesystem holes), not just the live set: live objects
  interleaved with garbage keep their ids. Compaction would need renumbering.
- **Equality** is bounded (4096 pairs per check); past it, "differs".
- **Environment variables** are fixed for an engine's life and are not inputs.
  Unlocked fetches (`fetchTarball` without a hash) are reused within a session.
- **REPL bindings** hold evaluated values, so `:reload` re-runs every `name =
  expr` definition after the `:l` loads.
- The debugger (`--debugger`) keeps whole re-evaluation.

Code: `src/base/pagemap.zig` (Linux `PAGEMAP_SCAN` / `/proc/self/pagemap` dirty
page scanner), `src/runtime/incremental.zig` (footprints, levels, retained
targets, edges, the reverse graph with `stale_base_readers` / `delta_readers`,
names, signatures, the reuse memo and `delta_memo` / `delta_strings` overlays),
`src/expr/eval/incremental.zig` (inputs, fingerprints, refresh),
`src/expr/eval/verify.zig` (propagation, verification and equality),
`src/expr/eval/image.zig` (base heap image), `src/expr/eval/image_delta.zig`
(CoW page-delta sidecar persistence), `Engine.beginRevision`/`settleRevision`
in `src/expr/evaluator.zig`, the force hooks (`IncFrame`, `incPublish`, the
suspect hook) in `src/expr/vm/force.zig`, in-place update (`installUpdate`,
`reclaimCell`, `rebindCell`) in `src/runtime/heap.zig`, and the GC's dependency
and retained-target tracing (`heap/edges.zig`) and release (`heap/collector.zig`).
Tests: `src/expr/eval/tests/incremental.zig` (randomized differentials against
fresh engines, including a module-system-shaped fixpoint, in-process and across
base/delta image round-trips, with collections; `FIX_FUZZ_SEEDS` widens them)
and `test/e2e/incremental.sh`.
