# Thunks & the `Future` primitive

*The lazily-computed value that doubles as a concurrent claim/wait cell.*

A **thunk** is a suspended computation that yields a Nix [value](values.md) when forced. `fix` evaluates to weak head normal form (WHNF): forcing a thunk drives it far enough to expose the outermost constructor (an int, a list *spine*, an attrset *keyset*, a lambda) — element/field bodies stay thunked until forced in turn. Successful results and deterministic errors are memoized; explicitly transient failures leave the computation available for another attempt.

In parallel mode the same object is also a **`Future`**. One fiber at a time
claims an unresolved thunk; another fiber that reaches that in-flight attempt
can wait for it without holding a lock across evaluation. A successful result
or deterministic error is memoized. Resource failures and
`SpeculativeBail` are explicitly transient: they reset the thunk, so a later
force may run another attempt. The same claim/wait/publish protocol is reused
by [imports](../parallel/imports.md).

Speculation and fan-out use this protocol to change when eligible work runs.
They are required to preserve the value produced by ordinary demand.

## Representation

Large evaluations can keep millions of thunks live, so `Future`, `Thunk`, and the containing `Object` are packed to **exact 32 bytes** (2 objects per 64-byte cache line, 128 objects per 4 KB page, zero cache-line or page straddling, `id << 5` indexing) across every non-prof build mode (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`) — pinned by comptime assertions in `heap.zig` and `thunk.zig`. Three ideas make this fit without reducing `BytecodeThunk.inline_capacity` (still 2) or `InlineStringObject.capacity` (still 30):

- **Single-word 8-byte `Future` + striped parking table.** `Future` is an 8-byte `extern struct { raw: u64 }` packing the immutable embedder tag byte (`0..7`, `ObjectTag.thunk = 5` inside `Object`), `FutureState` (`8..11`), thunk flags (`12..17`: `demanded`, 3-bit `TargetKind`, `has_effects`, `footprint`), `flag_waiters` (`18`), and the 32-bit `ClaimerId` (`32..63`). Parked waiters live out-of-line in a 256-bucket, 64-byte-padded global striped parking table (`parking_buckets`), touched only when `flag_waiters` is set.
- **Zero-sized profiling hook.** `-Dprof-main` fields live in `ThunkProf`, which collapses to a zero-sized `extern struct {}` in normal builds.
- **`target` XOR `result` overlap.** The `Payload` is a bare 24-byte `extern union`: `.target` (what to evaluate) is the live arm while unresolved/evaluating; `.result` (the resolved `Value`, or a `FailureRef`'s bits) is live once terminal. They are *never both live* — the body reads `target`, then the resolver overwrites the same bytes with `result`. `future.stateField()` is the discriminant that says which arm is live.

```
Thunk (32 bytes, align 8 — 2 per 64-byte cache line)
  future: Future (8 bytes)
    raw: u64
      bits  0..7   embedder tag (ObjectTag.thunk = 5 in heap Object)
      bits  8..11  FutureState FSM (the discriminant; 0xD = GC poison)
      bits 12..17  flags: demanded | target_kind (3b) | has_effects | footprint
      bit  18      flag_waiters (any waiter parked in parking_buckets)
      bits 32..63  ClaimerId of the evaluating fiber (0 otherwise)
  payload: extern union (24 bytes, bare — state selects the arm)
    target: ThunkTarget        // live while unresolved/evaluating
    result: Value              // live once resolved/errored
  prof: ThunkProf              // zero-sized unless -Dprof-main is enabled
```

`FailureRef` is a one-word handle into the engine-owned immutable failure
store. An origin retains the error, message, and compact frame identities;
context records share that origin rather than copying it. If retaining those
diagnostics runs out of memory, the same word carries an inline error code, so
the deterministic failure remains terminal instead of being recomputed. The
handle occupies the `result` slot only in the errored state, so uncommon
failures do not widen every thunk.

## `ThunkTarget` kinds

| Kind | Body | Notes |
|---|---|---|
| `closure` | Call a `Value` (user closure → run its chunk; builtin/builtin-closure → apply) | The general case. |
| `bytecode` | Run `chunk_id` with captured upvalues | Up to `inline_capacity` = 2 upvalues live **inline** in the thunk (one alloc, one cache line on the force path); wider captures spill to a slice in the [heap's `values` store](heap.md). `upvalue_count` *is* the discriminant — no tag word, struct stays 24B. |
| `pass_through` | Force a wrapped `Value`, memoize its result | How the compiler models recursive let cells; also `deepSeq`-style memo. |
| `attr_access` | `getAttrValue(base, name)` directly | **Frameless**: no frame push and no bytecode dispatch. It serves the common `someUpvalue.attr` shape (`config.foo`, `lib.bar`, attrset-pattern params) without running a tiny `up_get_attr; ret` chunk. |
| `deferred` | Compile an AST node on first force, then run like `bytecode` | Lazy per-attr compilation of huge generated attrsets (e.g. nixpkgs hackage-packages). The compiled `ChunkId` is cached on the shared `DeferredTable` entry; see [lazy-compile](../compiler/lazy-compile.md). |

Inline-vs-spill storage is mirrored in `deferred` so that arm doesn't widen the union either.

## State machine

```
                    tryClaim (CAS unresolved→evaluating)
  unresolved ─────────────────────────────────────────► evaluating (claimed by ClaimerId)
      ▲                                                        │
      │ reset()  (transient failure only)                      │ run the target …
      │                                                        ├─ resolve()         ─► resolved   (terminal)
      └────────────────────────────────────────────────────── ├─ markErrored()     ─► errored    (terminal, sticky)
                                                               └─ blackhole()       ─► blackhole  (terminal)
```

`tryClaim(claimer)` is the one method every caller enters through. It loops on an acquire-load of `state`:

- **unresolved** → CAS to `evaluating`. Win → store claimer (release) → `.claimed` (you run the body). Lose → retry the loop.
- **evaluating**, claimer == *mine* → `.blackhole`. Same fiber re-entered its own in-flight evaluation = genuine infinite recursion (`let x = x`).
- **evaluating**, claimer == *other* → `.busy`. A different fiber is running it; enroll and park — unless that wait closes a cross-fiber cycle (below).
- **resolved / errored** → `.already_resolved` / `.errored`; read the embedder's `result` slot.

**`ClaimerId` is allocated per fiber and does *not* encode the worker.** A
fiber that migrates across workers keeps its id, so blackhole detection follows
the computation rather than the OS thread.

## Waiter list & wake

A `.busy` caller enrolls a `Waiter` and yields its worker (so the worker runs other fibers meanwhile). `enrollWaiter` hashes the `Future` address into `parking_buckets` (256 cache-line-padded spin-locked buckets), takes the bucket lock, and atomically checks `state == .evaluating` and sets `flag_waiters` via CAS on `Future.raw`: if the future already left `.evaluating`, it unlocks and returns `false` so the caller re-loops `tryClaim` instead of parking. Otherwise it prepends the waiter (tagged with `parked_on = @intFromPtr(self)`) to the bucket list and unlocks.

The resolver (`publish` / `publishWithFlags` / `publishErrored` / `reset` / `blackhole`) writes the result and executes a **single `acq_rel` CAS** on `Future.raw` that simultaneously writes the new state, clears the claimer and `flag_waiters`, optionally folds in `flag_demanded`, and reads whether `flag_waiters` was set. On the uncontended path (`flag_waiters == 0`), it touches **zero bucket locks** and performs **one** atomic RMW total — because state and `flag_waiters` live in the same 64-bit word, there is no store-buffer reordering seam between them. When `flag_waiters` was set, the cold path locks the bucket, unlinks every waiter matching `@intFromPtr(self)` to a local list, unlocks, and calls each `wake_fn` **outside** the lock. Each `wake_fn` recovers its fiber via `@fieldParentPtr` and enqueues it on its home-worker ready queue (ready fibers are then stealable by any worker — see [workers](../parallel/workers.md)).

```
memory model
  resolver:  store result (plain)                          // payload write
             CAS raw: (evaluating, claimer, w?) → (terminal, 0, 0) [acq_rel]
             if w == 1: lock bucket, unlink self's waiters, unlock, wake_fn each
  claimer:   raw = load(acquire); state == terminal        // observes result write
             read payload.result
  blackhole: claimer packed in the same raw word as state  // atomic acquire read
```

The result store *happens-before* the `acq_rel` CAS on `raw`; a reader that acquire-loads `raw` and sees a terminal state is guaranteed to see the published payload. In single-worker (`--workers=1`) mode, `tryClaimSolo`, `publishSoloWithFlags`, and `markDemandedSolo` use plain monotonic loads/stores on `raw` with zero atomic RMWs.

## Forcing — the hot path

`forceValue(v)` is inlined at every call site and handles the common cases without a call frame:

1. **not a thunk** → return `v` unchanged.
2. **thunk, `resolved`** → mark demanded, return `payload.result` (the steady-state case — workers/fan-out tend to resolve hot thunks early).
3. **anything else** → cold `forceThunkImpl`.

`forceThunkImpl`: hit the [GC](../gc.md) safepoint, `tryClaim`, then on `.claimed` check the [memo](#thread-local-thunk-result-memo) and `evalThunkTarget`:

- `bytecode` / `deferred` → `runBytecodeChunk`, which runs the chunk on a fresh interpreter frame (`runIsolatedFrame`)
- `closure` → `evalThunkClosure`: run a user closure's chunk on a fresh frame, or `applyBuiltin` for a builtin/builtin-closure
- `attr_access` → frameless `getAttrValue`
- `pass_through` → recurse `forceValueImpl` on the wrapped value

The safepoint sits at this force boundary, never mid-allocation. The fiber that wins collection coordination may request a collection at any native builtin depth; soundness rests on the precise-root discipline (operand stack, call/arg rooting, the in-flight force chain, and container temp-roots). At multiple workers, peers park only at native-depth-zero boundaries, then assist the minor mark and sweep before resuming.

On `.busy`, spin a bounded `busy_spin_before_enroll` (1024) times in case the owner is about to publish, then enroll + yield, and retry the loop on resume. On `.blackhole` → `error.RecursiveThunk`; on `.errored` → replay the cached error.

**Cross-fiber cycles.** Same-claimer re-entry catches recursion within one
fiber. Fan-out can split a cycle instead: fiber A holds `x` and forces `y`
while fiber B holds `y` and forces `x`. Both see `.busy`, and without help
both would park forever. A busy force therefore enrolls with
`enrollClaimWaiter`, which tags the waiter's `parked_on` as a wait-for edge,
and then calls `Future.closesWaitCycle` before yielding. That walks
future → claimer (the claimer word) → that fiber's tagged `parked_on`, using
the scheduler's `ClaimerDirectory` (claimer id → fiber waiter). If the walk
returns to one of our own claims, the force unlinks its waiter and fails with
`error.RecursiveThunk`, exactly like `.blackhole`. Unwinding publishes our
claims, which spreads the error around the cycle. A lock-free pre-walk gates
an exact confirmation under every parking-bucket lock on the chain. While
those locks are held each member is frozen, so a detection is a real
deadlock, never a stale snapshot. The claim and publish paths are unchanged;
only a fiber that actually parks pays for the walk. The protocol and its race
analysis are in `src/runtime/future.zig` ("Wait-cycle detection"), and the
model is `model/WaitCycle.tla`. Imports use the same walk and report
`error.ImportCycle`.

**In-place forcing.** Ops force operands with `forceAt(depth)` / `forceTop` — the value is forced *while it stays in its stack slot* and written back, never popped first. This keeps the operand stack a precise GC root across the (possibly collecting) force. The in-flight thunk itself is rooted by pushing its id onto `vm.gc_roots.force_chain` for the duration of its body (it's `.evaluating` and off the stack). See [gc](../gc.md).

## Thread-local thunk-result memo

nixpkgs can re-evaluate pure `lib` helpers with identical arguments across many modules, producing distinct thunk objects that per-object memoization cannot share.

The memo is a bounded **per-worker, zero-contention** table (`memo_size = 1 << 14` = 16384 slots) keyed by `(heap_token, chunk_id, upvalue count, ≤2 upvalue Value-bits) → Value`:

- Only `bytecode` thunks with ≤2 upvalues (the inline-storage majority) — the key compares exactly with no allocation.
- **Sound for pure executions** — same chunk + same upvalues ⇒ same value. A
  per-VM effect epoch detects `trace`/`warn`, debugger callbacks, and effects
  returned through nested imports; such executions are not inserted into the
  memo.
- Keyed by `heap_token`, which **bumps on every GC collection**, auto-invalidating stale entries across heap generations / `Engine` instances (same trick as the attr inline cache).
- **Does not cross workers** (thread-local). Each worker publishes its memo's address into a registry so the STW collector can mark current-token entries (a memo slot can be the momentary sole reference to a shared result). The heap token is bumped after collection, invalidating those old slots before ObjectIds can be reused.

Checked on the freshly-claimed path before running the body; a hit resolves the thunk to the cached value and skips execution.

## Special thunks

- **Lazy shell** (`initLazyShell`): born **`.resolved`** with `demanded = 0` and `result` already live. Forces in O(1) (resolved fast path). Used when the compiler has an eager-buildable shape (list/attrset/lambda) sitting in an observably-lazy position — it wraps the already-built shell instead of registering a chunk and dispatching bytecode. Lazy renderers (XML lazy mode) see *resolved but undemanded* and print `<unevaluated />` until a real consumer marks it demanded — this is how speculation stays invisible.
- **Binding cell** (`initBindingCell`): created for recursive `let` bindings *before* the RHS is computed, born **`.evaluating` claimed** by the creating fiber. A concurrent force therefore sees `.busy` and parks, rather than CAS-claiming a placeholder. The creator later calls `publishCellBinding(val)`, which writes `target = pass_through(val)` and transitions back to **`.unresolved`** (keeping laziness — the cell forces `val` only when actually forced). Without the born-claimed guard, a racing fiber could claim the cell while it still wrapped the placeholder null and freeze the binding to null before the creator published — a real race that this fixes.
- **Demand-effect group** (`effect_group`): a claiming speculative fiber freezes
  its effect-journal suffix before release-publishing `.resolved` or `.errored`.
  Acquire readers either propagate that immutable group while speculating or
  atomically emit it on genuine demand. The raw group id fits the thunk's
  existing alignment hole; records themselves are evaluator-owned.

## Invariants & gotchas

- **`reset()` is transient-only.** It drops to `.unresolved` and wakes waiters to retry — used *only* for `error.OutOfMemory`, `error.StackOverflow`, and `error.SpeculativeBail` (the target arm is untouched; a transient failure never wrote a result). It is not a general retry mechanism; deterministic failures instead go **sticky** via `.errored`, replaying the cached `FailureRef` on every later force.
- **Terminal states never revert** — except the binding-cell's deliberate `.evaluating → .unresolved` publish.
- **Claim is per-fiber**, not per-worker. Never key blackhole/claim decisions on the OS thread.
- **Thunks are GC-rooted through the in-flight force chain** (`vm.gc_roots.force_chain` roots the `.evaluating` thunk's target closure / upvalues / attr-access base). See [gc](../gc.md).
- **Speculative forcing** (`forceValueSpeculative`) resolves without setting `demanded` and raises `speculation.active`, which (a) stops new thunks from cascading further speculation and (b) lets big builtin loops `error.SpeculativeBail` (a transient reset) once the demanded result is already in hand — bounding one wrong guess. See [speculation](../parallel/speculation.md).
- **Single-owner ranges.** Every `ValueRange` / `AttrRange` a thunk's upvalues spill into is single-owner (a structural invariant), so the GC marks objects not ranges.

Code: `src/runtime/thunk.zig`, `src/expr/vm/force.zig`
