# Concurrency models

These bounded TLA+ models specify the evaluator's concurrency protocols at
their state-machine joints. They deliberately do not model CPU registers,
inline assembly, or C/Zig atomic lowering; sanitizer and architecture stress
tests cover those layers.

- `FutureWait`: claim, enroll-under-lock, terminal publication, transient
  reset, and waiter draining. Each waiter is a small state machine that may
  re-enroll after a reset wake (the `reset()` retry path), so multi-cycle
  behaviors are in the state space. It checks that enrollment only happens
  under an active claim, that every enrolled waiter is eventually woken, and
  that evaluation eventually leaves its busy state.
- `FutureWaitTSO`: the same enroll-versus-publish race at the memory-ordering
  level. Store buffers and the no-op waiter-word RMW model the fence that keeps
  an enroller from observing stale `.evaluating` state after a resolver saw an
  empty list.
- `WaitCycle`: cross-fiber wait-cycle detection (`Future.closesWaitCycle`).
  Two fibers each hold one claim and wait on the other's (the #41 deadlock),
  and a third fiber waits on that cycle without being part of it. A claim
  wait enrolls first and checks second. A detector unlinks its waiter and
  unwinds; everyone else parks. It checks that every fiber finishes, that a
  fiber is blamed only when a real deadlocked cycle exists at detection time
  (`NoFalseCycle`, `BystanderNeverBlamed`), that each cycle is broken exactly
  once, and that no waiter stays linked after its fiber stops waiting.
  Mutations: trusting the unconfirmed walk, and a detector that leaves its
  waiter linked.
- `DequeTSO`: Chase-Lev owner pop and thief steal under TSO store buffers. It
  checks that the last item cannot be lost or returned twice, including the
  last-item CAS race and the full fence between the owner's bottom update and
  top load.
- `FiberDispatch`: lifecycle publication, ready tokens, popped contenders,
  run ownership, suspension, wake-before-yield, finish, and recycle. Queue
  membership and run ownership are separate because a wake may be queued
  while another worker is still returning from `runFiber`. Ownership is
  modeled as a set per fiber so `ExclusiveRunOwner` can state — not assume —
  that no two workers ever run the same fiber, and `ClaimedTokenRuns` checks
  that a popped wake token always converts back into a run.
- `Shutdown`: helper quiescence plus external callbacks that retain pointers
  into suspended fiber stacks. No worker or scheduler resource may be
  destroyed until those callbacks have published and returned, and
  `ShutdownCompletes` checks teardown actually finishes even while new
  callbacks keep arriving.
- `GcBarrier`: collecting, parallel mark, releasing, and the peer-flag drain
  that prevents generation overlap. `CollectionCompletes` checks every begun
  generation releases back to idle — the livelock class safety invariants
  cannot see.
- `BlockingMutex`: the tri-state futex mutex (`sync.zig`), which since the
  TSan SpinMutex alias also stands in for every SpinMutex site in sanitizer
  builds. Fast/spin CAS, the swap(2) slow loop, the futex's atomic value
  recheck, and the swapped-state-2 wake on unlock. Weak-CAS failure is
  modeled (unguarded slow-path entry); spurious futex wakeups deliberately
  are not — they could mask a lost wake. Checks mutual exclusion, that a
  free word implies no holder, that no parked thread outlives its last
  potential waker (`ParkedHasSuccessor` — the lost-wakeup bug as a safety
  violation), and that every locker terminates.

TLC runs with deadlock detection enabled: models whose protocols terminate
(`FutureWait`, `Shutdown`) carry an explicit `Done` stutter step so a
*finished* system is distinguishable from a *stuck* one, and any other state
with no successor is an error. Liveness properties state their fairness
assumptions in each `Spec`; fairness is deliberately withheld from workload
actions (job arrival, fiber starts) so progress may not depend on the
workload behaving nicely.

Run all models with:

```console
zig build check-models
```

The check also applies deliberate mutations at each load-bearing joint—the
Future enrollment recheck and wake fence; wait-cycle confirmation and
detector unlink; deque pop fence and owner/thief
CASes; fiber run-ownership exclusivity; external-job drain; and GC releasing
phase—and requires TLC to reject every weakened model.
