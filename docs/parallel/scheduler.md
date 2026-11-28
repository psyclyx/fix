# Scheduler

*Per-worker work-stealing queues with a demand/speculation priority split — the layer that decides who runs which [fiber](fibers.md) next, and when a thread sleeps.*

## Mental model

The scheduler owns, **per worker `i`**, a set of queues plus a wake word. Every worker owns the same set; worker 0 runs on the calling OS thread while helpers `1..N-1` are spawned **elastically on demand** after `start()` arms the pool (`active_workers` tracks live workers `0..active-1`).

| Structure | Contents | Discipline |
|---|---|---|
| `ready_queues[i]` | woken/blocked [fibers](fibers.md) ready to resume | drained **first**; stealable; deduped |
| `urgent_queues[i]` | demand tasks (fan-out of a strict consumer; the critical path) | drained next; not spec-rationed (fixed 4096-slot deque; demand handles rejected work) |
| `novel_queues[i]` | first-ever [speculative](speculation.md) force of each code region | drained before the bulk backlog; cap-exempt |
| `spec_queues[i]` | bulk [speculative](speculation.md) tasks (bets on future demand) | drained last of the eager lanes; **capped** |
| `wake_words[i]` | a futex word | parking / wake signalling |

Tasks and ready fibers are **pushed onto the submitter's own worker queues** — there is no MPMC contention on the submit hot path. Idle workers *steal* from other workers' queues. This is the standard work-stealing shape (cheap local push/pop, occasional contended steal) specialized with a priority split so that **demand always beats speculation**.

What fills these queues is the [speculation / fan-out policy](speculation.md); this doc is the transport and priority mechanism. The [worker drain loop](workers.md) is the consumer.

A `Task` is a tagged union — `force_thunk`, `force_list_range`, `force_attrs_sweep`, `force_attrs_range`, `import_prefetch`, `readdir_prefetch` — but the queue transport treats them uniformly; see [speculation](speculation.md) for what each does.

## Queue implementations

The lanes use two different structures, chosen per lane's access pattern.

### Chase-Lev deque — urgent

The `urgent` queue is a lock-free **Chase-Lev work-stealing deque** (the generic engine is `containers.Deque`):

- **Owner** pushes/pops at the **bottom** (LIFO). Push is a release store to the slot + a bottom bump; pop is an acquire-side bottom decrement. No CAS on the common path.
- **Stealers** take from the **top** (FIFO) via a seq_cst `top` CAS — multi-consumer.
- **Ordering:** bottom writes release / stealer reads acquire; the `top` CAS is seq_cst so the owner's last-element pop and a concurrent steal agree on who got it. A seq_cst fence in `pop` after the bottom write stops the owner "seeing past" a stealer.
- **Last-element race:** when one element remains, the owner's pop races the stealer via the same `top` CAS; the loser restores `bottom`.

LIFO-for-owner keeps freshly-spawned work hot in cache and deep-first (good for dependency chains); FIFO-for-stealer hands thieves the *oldest*, most-likely-independent work. A full push returns `false`, leaving the unqueued remainder to the caller's demand path.

### Mutexed ring — spec & novel

The `spec` and `novel` lanes are **`SpinMutex`-guarded bounded rings** (`SpecQueue`), not Chase-Lev. Bulk-spec owners pop newest, stealers take oldest, and a full push rejects. The novel lane instead overwrites its oldest entry and is consumed newest-first: the first speculative instance of a chunk (a potential subsystem/chain root) must not lose a pop/steal race against repeat-instance work, so it gets a cap-exempt, always-fresh-first lane of its own.

## Ready queues

Woken fibers land on `ready_queues[i]` — a **`SpinMutex`-guarded intrusive FIFO of `*ReadyNode`** (a small MPMC list, since any worker can wake a fiber onto any queue). Dedup is the [fiber's](fibers.md) `ReadyNode.queued` 0→1 CAS: `enqueueReady` pushes only on a winning CAS, `pop` resets it. **A fiber is on the ready queues at most once**, no matter how many wakers fire. `pop` reads the head lock-free before taking the mutex, so the common case — every idle worker's steal scan probing a peer's empty ready queue — costs a relaxed load, not a line-owning CAS.

## The two-tier cap

Urgent admission does not consult the speculative cap; speculation is *rationed* so a burst of bad bets cannot bury the real work or exhaust memory.

- **Urgent: not spec-rationed.** Demand fan-out never consults the speculative backlog cap. The lane is still a fixed 4096-slot Chase-Lev deque (`urgent_queue_capacity = 4096` per worker); a full push returns `false`, and the caller's authoritative demand walk handles the unqueued remainder.
- **Spec: capped** at `spec_backlog_per_helper × min(N−1, spec_helper_cap)` (default **128 × min(N−1, 9)**), gated by a shared `pending_tasks` counter. Bounding by `spec_helper_cap` rather than `N−1` prevents wide hosts from inflating speculative backlog beyond what the speculative crew can drain. `FIX_SPEC_BACKLOG` sweeps the per-helper figure — it is the primary peak-RSS↔wall knob.
- **Spec drain is also capped by crew size** (`spec_helper_cap`, default **9**; `FIX_SPEC_HELPERS` overrides): workers above the cap (Tier-2 demand workers) never pop or steal bulk-spec or novel-spec tasks, and steal urgent work strictly from worker 0's demand queue (`urgent_queues[0]`) plus woken fibers (`ready_queues`). Their pre-park probe (`takableWork`) tracks only worker 0's demand queue so they stay asleep when only speculation or helper cascades exist.
- **Elastic two-tier spawning:** `start()` creates zero helper threads. Tier-1 ramps on demand up to `min(N, spec_helper_cap + 1)` via helper-cascade binary doubling (with `booting_helpers` backpressure so bursts do not over-spawn before freshly created threads boot). Tier-2 expands past `spec_helper_cap + 1` all the way to `N` (default `min(64, cpu_count)`) only on sustained demand-originated urgent saturation (`wide_saturation_ns = 4 ms`, reusing `Worker.busy_ns` with zero extra hot-path bookkeeping) while worker 0's demand queue still holds `>= active` unclaimed tasks. Multi-entry `runTopLevels` calls `ensureActiveWorkers` up front.
- **Over-cap spec submit returns `false`** → that pre-force is skipped. The thunk remains lazy and ordinary demand computes it if needed.
- **Novel: cap-exempt.** `submitNovel` does not test the backlog cap — its total volume is bounded structurally at one task per chunk. (A novel task still increments `pending_tasks` for pop/wake bookkeeping; it just is not *gated* by it.)

This asymmetry encodes the cost model: at high worker counts cores are mostly idle, but speculative work still adds scheduling and allocation pressure, so it is rationed and cooperatively bails at checkpoints.

## Submit & wake path

```
submit / submitNovel / submitUrgent(task):
    push task onto own lane's queue[submitter_id]   # own queue, no contention
    (spec only) if over cap → return false   # thunk remains lazy
    burst-wake / periodic re-wake a parked worker

enqueueReady(fiber):
    if ready_node.queued CAS 0→1:                    # dedup
        push onto ready_queues[target_id]
        wake target
```

**Burst wake + periodic re-wake.** Fan-out arrives in waves (one strict consumer spawns many children at once). Waking one worker per submit would trickle; waking *all* would thundering-herd. So the ramp at the *start* of a burst wakes **up to `burst_wake_budget` = 4** parked workers, and thereafter — under a standing backlog — **every 64th submit** re-nudges one worker. The periodic re-wake matters: without it a helper whose pre-park spin expired during a lull would stay parked for the rest of the eval no matter how much stealable work piles up. Both decisions read the pre-increment `pending_tasks` value (`prev`): the wake fires only when `prev < wake_budget` (the ramp) or `(prev & 63) == 0` (the re-wake), so a standing backlog issues no `futex_wake` per submit. `wakeWorker` then elides even that syscall when the target's wake word is already `1` (a prior wake is still in flight).

## Parking

A worker with nothing to do calls **`parkWorker(wake_word)`**, but only after a bounded pre-park spin driven by the [worker](workers.md):

```
pre-park spin (bounded):
    poll pending task summaries                                # cheap shared loads
    if any → return to the drain loop

parkWorker(i):
    if wake word already set → consume it, return   # lost-wakeup guard
    if shutdown → return
    futex WAIT on wake_words[i]                      # Linux; else spin/yield
```

**Spin-before-park** is the architectural lever (see [perf notes](../perf/model.md)): at these fan-out rates work usually materializes within the spin window, so most parks avoid the syscall pair entirely. The spin polls **shared counters** (a single relaxed load each), never per-queue CAS probes, whose contention would destroy cache coherence across dozens of cores.

**Spinner cap & lowest-ID packing.** The number of helpers concurrently in the spin-rescan loop is capped at `min(7, active - 1)` (`maxSpinners`), tracked in a 64-bit `spinning_mask`. Parked helpers publish their bit in `parked_mask` (`seq_cst`) before re-checking work and sleeping on `wake_words[i]`. Submit-side `nudgeHelper` runs only on burst start (`prev < 4`) or periodic intervals (`(prev & 63) == 0`, or `(urgent_prev & 15) == 0` for demand fan-out), skips futex wakes whenever warm spinners in `spinning_mask` already cover the backlog, and otherwise wakes `@ctz(parked_mask)` (lowest ID first) so active work stays packed on warm low-ID cores while excess helpers stay parked at zero CPU cost. Worker 0 is exempt from the spinner cap because it carries demand.

**Lost-wakeup guard.** `parkWorker` checks the wake word (a submit/wake sets it to 1) immediately before the futex `WAIT`, using the futex "expected value" so a wake landing between "decided to park" and "actually parked" returns from the syscall at once. `wakeWorker` swaps the word to 1 and skips the syscall if it was already 1 (a prior wake is still in flight).

## Scheduling discipline

- **Demand lanes win admission order.** A worker drains ready fibers and urgent tasks before touching the novel or spec lanes. Both `pop` (own queues) and the steal scan walk lanes in priority order: urgent → novel → spec.
- **No scheduler preemption.** Once a spec task starts, only its cooperative [bail checkpoints](speculation.md) can stop it early.
- **Priority inheritance is off by default.** Normally a demand fiber blocking on a spec-owned thunk parks on the [`Future`](../runtime/thunks.md). `FIX_RESCUE=1` enables advisory promotion: the owner stops bailing and routes its sub-forces urgently until the task boundary.

[Imports](imports.md) submit and park through this same machinery (an `ImportEntry` wraps a `Future`; a helper compiling an import is just another claim/wait).

## False-sharing isolation

The scheduler's globally write-hot atomics — `next_fiber_id`, `pending_tasks`, `spinning_mask`, `ready_pending`, `urgent_pending`, `parked_mask`, `ready_mask`, `urgent_mask`, `novel_mask`, and `spec_mask` — each sit alone in a 128-byte destructive-interference block via `containers.Isolated`. Steal-victim rotation uses a thread-local cursor rather than a shared atomic counter. A **comptime assertion** at the end of `Scheduler` proves no two of them (and no other, read-mostly or cold, field) share a block: packed together, each atomic write would invalidate its neighbors' lines across all workers. The per-worker `ReadyQueue`, `SpecQueue`, `WakeWord`, and activity-`Counters` structs are each `align(cache_line)` for the same reason, so adjacent workers never share a line even though the packed structs are smaller than one.

The per-worker activity counters are **single-writer** (a worker touches only its own slot), so updates are plain non-atomic adds. They are summed after quiescence.

The steal scan is further short-circuited by **per-lane victim bitmasks** (`ready_mask`, `urgent_mask`, `novel_mask`, `spec_mask`) paired with `ready_pending` / `urgent_pending`: stealers jump straight to non-empty victims via `@ctz` in O(non-empty queues) rather than probing every peer O(N). `urgent_mask` is set lazily on `pushOwn` (zero RMWs during bursts) and cleared lazily by stealers with a `seq_cst` double-check against `taskQueueHasItems`.

## Garbage collection

The scheduler hosts the collector's **stop-the-world barrier**: `gcTryBeginCollection` serializes against elastic helper spawning via `spawn_mu` so `active_workers` stays frozen for the entire collection cycle. The collector wakes and waits only for the live `0..active_workers-1` peers, then (when `active_workers > 1`) opens a parallel-mark gate so parked peers drain the mark graph through an installed hook instead of spinning idle. The evaluator-owned `GcCoordinator` installs that hook together with the heap's collection callback as one lifecycle operation. It is a full two-phase barrier — the collector waits for all live peers to *clear* their parked flag before returning — so a slow peer can never carry stale state into the next collection. The scheduler also exposes `gcMarkPendingTasks`, marking every heap object referenced by a queued task.

---

Code: `src/expr/eval/workers/scheduler.zig`, `src/expr/eval/workers/worker.zig`
