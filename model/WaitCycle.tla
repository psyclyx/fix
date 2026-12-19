------------------------------ MODULE WaitCycle -------------------------------
\* Cross-fiber wait-cycle detection (`Future.closesWaitCycle`, issue #41).
\*
\* Each fiber holds one claim and then forces another future. A busy force
\* enrolls a claim waiter and only then checks whether the wait closes a
\* cycle back to the fiber's own claim. On a cycle it unlinks its waiter and
\* unwinds (fails as for `.blackhole`), publishing its claim; otherwise it
\* parks until a publication drains its waiter.
\*
\* Scenario: A holds X and wants Y; B holds Y and wants X (the #41 cycle);
\* C holds Z and wants X, waiting on a cycle it is not part of. Its walk
\* X -> A -> Y -> B -> X -> ... must stay bounded and must not blame C.
\*
\* REFINEMENT OBLIGATIONS (below TLC's sequentially consistent semantics):
\*  - `Detect`/`Park` are one atomic step. The implementation earns that by
\*    confirming under `cycle_check_mu` plus the parking-bucket lock of every
\*    future on the chain: each member is enrolled under a lock we hold, so
\*    it cannot be drained or unlink itself, and cannot publish its claim.
\*    Under those locks the walk reads exact state, not a stale snapshot.
\*  - The lock-free pre-walk that gates confirmation must not miss a cycle:
\*    enrollment stores `parked_on` seq_cst, and the pre-walk loads it
\*    seq_cst (a Dekker pair). So the last member to enroll sees the others.
\*    In this model every check sees current state, which is that guarantee.
EXTENDS TLC, FiniteSets, Naturals

CONSTANTS A, B, C, X, Y, Z, None

Fibers == {A, B, C}
Futures == {X, Y, Z}
Holds == (A :> X) @@ (B :> Y) @@ (C :> Z)
Wants == (A :> Y) @@ (B :> X) @@ (C :> X)

VARIABLES state, claimer, pc, parked, detected, genuine

vars == <<state, claimer, pc, parked, detected, genuine>>

Init ==
    /\ state = [f \in Futures |-> "evaluating"]
    /\ claimer = [f \in Futures |-> CHOOSE g \in Fibers: Holds[g] = f]
    /\ pc = [f \in Fibers |-> "want"]
    /\ parked = [f \in Fibers |-> None]
    /\ detected = [f \in Fibers |-> FALSE]
    /\ genuine = [f \in Fibers |-> FALSE]

Holder(fu) == IF state[fu] = "evaluating" THEN claimer[fu] ELSE None

\* Follow future -> claimer -> the future that claimer is enrolled on, at most
\* one hop per fiber, and report whether the chain returns to `f`.
RECURSIVE ReachesSelf(_, _, _)
ReachesSelf(fu, f, n) ==
    LET g == Holder(fu) IN
    IF g = None THEN FALSE
    ELSE IF g = f THEN TRUE
    ELSE IF n = 0 \/ parked[g] = None THEN FALSE
    ELSE ReachesSelf(parked[g], f, n - 1)

\* `f`'s enrolled wait closes a cycle of enrolled waits back to its own claim:
\* every member is waiting on a claim another member holds, a real deadlock.
Closes(f) == parked[f] # None /\ ReachesSelf(parked[f], f, Cardinality(Fibers))

\* Force the wanted future. Busy: enroll (under the bucket lock, while still
\* `.evaluating`). Otherwise the result is in hand.
Want(f) ==
    /\ pc[f] = "want"
    /\ LET w == Wants[f] IN
       IF state[w] = "evaluating" /\ claimer[w] # f
       THEN /\ parked' = [parked EXCEPT ![f] = w]
            /\ pc' = [pc EXCEPT ![f] = "check"]
       ELSE /\ pc' = [pc EXCEPT ![f] = "unwind"]
            /\ UNCHANGED parked
    /\ UNCHANGED <<state, claimer, detected, genuine>>

\* The confirmed walk finds a cycle: unlink our waiter (so no publication can
\* later wake a fiber that never parked) and fail. `genuine` records, in the
\* pre-state, whether a real deadlock existed at the moment of detection.
Detect(f) ==
    /\ pc[f] = "check"
    /\ Closes(f) \* MUTATION_CONFIRM
    /\ genuine' = [genuine EXCEPT ![f] = Closes(f)]
    /\ detected' = [detected EXCEPT ![f] = TRUE]
    /\ parked' = [parked EXCEPT ![f] = None] \* MUTATION_UNLINK
    /\ pc' = [pc EXCEPT ![f] = "unwind"]
    /\ UNCHANGED <<state, claimer>>

\* No cycle: yield. A waiter drained before the yield resumes at once.
Park(f) ==
    /\ pc[f] = "check"
    /\ ~Closes(f)
    /\ pc' = [pc EXCEPT ![f] = "parked"]
    /\ UNCHANGED <<state, claimer, parked, detected, genuine>>

Resume(f) ==
    /\ pc[f] = "parked"
    /\ parked[f] = None
    /\ pc' = [pc EXCEPT ![f] = "want"]
    /\ UNCHANGED <<state, claimer, parked, detected, genuine>>

\* Leave the held claim's evaluation (with a value or the propagated error):
\* publish it and drain every waiter enrolled on it.
Unwind(f) ==
    /\ pc[f] = "unwind"
    /\ LET h == Holds[f] IN
       /\ state' = [state EXCEPT ![h] = "resolved"]
       /\ claimer' = [claimer EXCEPT ![h] = None]
       /\ parked' = [g \in Fibers |-> IF parked[g] = h THEN None ELSE parked[g]]
    /\ pc' = [pc EXCEPT ![f] = "done"]
    /\ UNCHANGED <<detected, genuine>>

Step(f) == Want(f) \/ Detect(f) \/ Park(f) \/ Resume(f) \/ Unwind(f)

\* Every fiber finished; the explicit stutter keeps TLC's deadlock check on.
Done ==
    /\ \A f \in Fibers: pc[f] = "done"
    /\ UNCHANGED vars

Next == (\E f \in Fibers: Step(f)) \/ Done

Spec == Init /\ [][Next]_vars /\ \A f \in Fibers: WF_vars(Step(f))

TypeOK ==
    /\ state \in [Futures -> {"evaluating", "resolved"}]
    /\ claimer \in [Futures -> Fibers \cup {None}]
    /\ pc \in [Fibers -> {"want", "check", "parked", "unwind", "done"}]
    /\ parked \in [Fibers -> Futures \cup {None}]
    /\ detected \in [Fibers -> BOOLEAN]
    /\ genuine \in [Fibers -> BOOLEAN]

\* No false positives: a fiber fails with infinite recursion only when its
\* wait really closes a deadlocked cycle.
NoFalseCycle == \A f \in Fibers: detected[f] => genuine[f]

\* C waits on the cycle but is not part of it.
BystanderNeverBlamed == ~detected[C]

\* A waiter stays linked only while its fiber is checking or parked. A
\* detector that left its waiter linked would later be "woken" while running.
ParkedOnlyWhileWaiting ==
    \A f \in Fibers: parked[f] # None => pc[f] \in {"check", "parked"}

\* Each cycle is broken exactly once.
OneDetector == ~(detected[A] /\ detected[B])

\* No deadlock: everyone finishes, the bystander included.
AllFinish == <>(\A f \in Fibers: pc[f] = "done")

=============================================================================
