import HoiminOracle.ManagedEnvironmentSealed
import HoiminOracle.EnvironmentCleanupAdmission
import HoiminOracle.EnvironmentReachability

namespace HoiminOracle.ManagedEnvironment.Contention.Supervisor

open DispatchRegistration (Frame Ticket Gap Trace)
open EnvironmentHandoff (ids start)

-- The create has returned. Dropping the waiter, preparing the test
-- supervisor and returning before spawn leave just its destructor live.
def owner (held : Bool) : Ticket := .owned false (.finished held true true)

theorem cancelled (left right : List Ticket) :
    DispatchRegistration.Trace (left ++ .owned true .queued :: right) [] [.prepare, .finish]
      (left ++ owner true :: right) := by
  apply Trace.worker (left := left) (right := right) (op := .drop)
    (t := .owned false .queued) rfl
  apply Trace.worker (left := left) (right := right) (op := .inner .prepare)
    (t := .owned false .prepared) rfl
  exact Trace.worker (left := left) (right := right) (op := .inner .finish)
    (t := owner true) rfl (.nil _)

-- The Rust replay cannot interrupt the poll between prepare and finish.
-- Expose the intermediate count as well, with any number of peers.
theorem registration_counts (left right : List Ticket) :
    let other := (Drain.frame (left ++ right)).counts.tasks
    let live := fun t => (Drain.frame (left ++ t :: right)).counts.tasks
    live (.owned true .queued) = other + 1 ∧
    live (.owned false .queued) = other + 1 ∧
    live (.owned false .prepared) = other + 2 ∧
    live (owner true) = other + 1 ∧ live (owner false) = other := by
  simp [Drain.frame, Frame.counts, DrainAccounting.focus, DrainAccounting.merge,
    owner, Ticket.slot, DrainAccounting.Slot.cost, Nat.add_comm]

-- The same release is legal between any two consecutive loads.
theorem dispose (left right : List Ticket) :
    Gap (Drain.frame (left ++ owner true :: right)) (Drain.frame (left ++ owner false :: right)) := by
  refine ⟨[], [.dispose], ?_, ⟨rfl, .inr rfl⟩, rfl⟩
  exact Trace.worker (left := left) (right := right) (op := .inner .dispose)
    (s := owner true) (t := owner false) rfl (.nil _)

-- Job.ticket erases the destructor. Moving just that bit to the
-- extra tickets used by Coverage preserves all five counter fields.
theorem split_owner (left right : List Ticket) (held : Bool) :
    (Drain.frame (left ++ owner held :: right)).counts =
      (Drain.frame ((left ++ owner false :: right) ++ [owner held])).counts := by
  simp [Drain.frame, Frame.counts, DrainAccounting.total_append, DrainAccounting.total,
    DrainAccounting.merge, owner, Ticket.slot, DrainAccounting.Slot.cost,
    Nat.add_comm, Nat.add_left_comm]

variable {k n now deadline : Nat} {a : Fin k → Nat} {p q : State k}
  {cs ds : List (Command k)} {r : Drain.Reads} {extra : List Ticket}

-- Split the outer-guard projection from the registration retained by
-- BlockingOwner. The remaining tickets need not be quiet.
theorem count (p : State k) (held : Bool) (extra : List Ticket) :
    (Drain.frame ((frame p).tickets ++ owner held :: extra)).counts.tasks =
      active p + held.toNat + (Drain.frame extra).counts.tasks := by
  rw [← tasks]
  simp [Drain.frame, Frame.counts, DrainAccounting.total_append, DrainAccounting.total,
    DrainAccounting.merge, owner, Ticket.slot, DrainAccounting.Slot.cost, Nat.add_assoc]

-- No ordering assumption on later loads is needed for this direction.
theorem busy (pool : Pool.State) (live : 0 < r.lifecycle.counts.tasks) :
    Drain.observe r = ⟨false, false, false⟩ ∧
    Drain.authorize n pool r now deadline = none ∧
    Drain.submits n pool r now deadline = false := by
  have report : Drain.observe r = ⟨false, false, false⟩ := by
    simp [Drain.observe, DrainAccounting.sample, Nat.ne_of_gt live]
  have denied : Drain.authorize n pool r now deadline = none := by
    simp [Drain.authorize, report, Pool.next, certify]
    grind
  exact ⟨report, denied, by simp [Drain.submits, denied]⟩

theorem held_at_read (first : r.lifecycle.tickets = (frame p).tickets ++ owner true :: extra) :
    Drain.observe r = ⟨false, false, false⟩ ∧
    Drain.authorize n (snapshot n q) r now deadline = none ∧
    Drain.submits n (snapshot n q) r now deadline = false := by
  apply busy
  change 0 < (Drain.frame r.lifecycle.tickets).counts.tasks
  rw [first, count]
  simp
  omega

private theorem clear_report (f : Frame) :
    f.counts.report = (true, true) ↔ Drain.Clear f := by
  simp [Frame.counts, DrainAccounting.report_all, Drain.Clear, Prod.ext_iff, forall_and]

-- The prefix can start before cancellation and span any number of
-- retries. Only the loads of the final poll require stopped dispatch.
theorem loss_blocks_retry (pool : Pool.State) (before : Frame)
    (history : DispatchRegistration.Trace before.tickets gs es r.lifecycle.tickets)
    (lost : before.counts.reapFailed ∨ DrainAccounting.Event.reap false ∈ es ∨
      before.counts.joinFailed ∨ DrainAccounting.Event.join false ∈ es)
    (ordered : Drain.Ordered r) :
    (Drain.observe r).evidence ≠ (true, true) ∧
    Drain.authorize n pool r now deadline = none ∧
    Drain.submits n pool r now deadline = false := by
  have missing : (Drain.observe r).evidence ≠ (true, true) := by
    rw [Ne, Drain.evidence_iff ordered, ← clear_report, Frame.counts,
      ← DrainAccounting.simulate history.walk]
    have flags := DrainAccounting.lost_exact before.counts es
    unfold Frame.counts at flags lost
    unfold DrainAccounting.Counters.report
    split <;> simp <;> grind
  have denied : Drain.authorize n pool r now deadline = none := by
    rw [Ne, Prod.ext_iff] at missing
    simp [Drain.authorize, Pool.next, certify]
    grind
  exact ⟨missing, denied, by simp [Drain.submits, denied]⟩

-- A zero first load unmasks each failure separately, even on expiry.
theorem released_poll (quiet : active p = 0)
    (first : r.lifecycle.tickets = (frame p).tickets ++ owner false :: extra)
    (rest : (Drain.frame extra).counts.tasks = 0) (ordered : Drain.Ordered r) :
    Drain.observe r =
      ⟨true, !(Drain.frame extra).counts.reapFailed, !(Drain.frame extra).counts.joinFailed⟩ := by
  obtain ⟨ab, bc, cd, de⟩ := ordered
  rw [Drain.observe, DispatchRegistration.shutdown_poll ab bc cd de]
  have zero : r.lifecycle.counts.tasks = 0 := by
    change (Drain.frame r.lifecycle.tickets).counts.tasks = 0
    rw [first, count, quiet, rest]
    rfl
  have idle := (DrainAccounting.tasks_zero _).mp zero
  have clean := (clear_report _).mpr ((clear_iff p).mpr quiet)
  have ready : (DrainAccounting.total (extra.map Ticket.slot)).idle = true :=
    (DrainAccounting.tasks_zero _).mp rest
  have good : (owner false).slot.cost.report = (true, true) := rfl
  unfold Frame.counts at clean ⊢
  rw [idle, first, List.map_append, DrainAccounting.total_append, DrainAccounting.report_merge,
    clean, List.map_cons, DrainAccounting.total, DrainAccounting.report_merge, good,
    DrainAccounting.Counters.report, ready]
  rfl

-- Arbitrary sealed-pool changes and stopped-dispatch gaps, including
-- completion after the first read. Releasing the last owner is only
-- sufficient with a fresh, funded poll and complete evidence.
theorem grant_iff (path : run a {} cs = some p) (closed : p.sealed)
    (later : run a p ds = some q)
    (first : r.lifecycle.tickets = (frame p).tickets ++ owner held :: extra)
    (ordered : Drain.Ordered r) :
    Drain.submits n (snapshot n q) r now deadline ↔
      now < deadline ∧ active p = 0 ∧ held = false ∧
      (Drain.frame extra).counts.tasks = 0 ∧
      (Drain.frame extra).counts.reapFailed = false ∧
      (Drain.frame extra).counts.joinFailed = false ∧
      ∃ w, w < n ∧ p.slots w ≠ .unused := by
  have rest : Drain.Clear (Drain.frame extra) ↔
      (Drain.frame extra).counts.tasks = 0 ∧
      (Drain.frame extra).counts.reapFailed = false ∧
      (Drain.frame extra).counts.joinFailed = false := by
    rw [← clear_report, DrainAccounting.Counters.report, Frame.counts, DrainAccounting.tasks_zero]
    split <;> simp [*]
  rw [later_submission path closed later first ordered]
  change (∀ t ∈ extra, t.slot.cost.report = (true, true)) ↔ _ at rest
  have ok : (owner held).slot.cost.report = (true, true) ↔ held = false := by
    cases held <;> decide
  simp only [List.forall_mem_cons, ok, rest, and_assoc]

private theorem unchanged (xs : List Ticket) : Gap (Drain.frame xs) (Drain.frame xs) :=
  ⟨[], [], .nil _, ⟨rfl, .inr rfl⟩, rfl⟩

def view (p : State k) (held : Bool) (extra : List Ticket) :=
  Drain.frame ((frame p).tickets ++ owner held :: extra)

-- The peer can finish before or after waiter drop. Only the resulting
-- sealed state and the stopped-dispatch premise matter here.
theorem release_window (path : run a {} cs = some p) (closed : p.sealed)
    (quiet : active p = 0) (used : ∃ w, w < n ∧ p.slots w ≠ .unused) :
    let before := view p true extra
    let after := view p false extra
    let stale : Drain.Reads := ⟨before, after, after, after, after⟩
    Drain.Ordered stale ∧ Drain.observe stale = ⟨false, false, false⟩ ∧
    Drain.submits n (snapshot n p) stale now deadline = false ∧
    (Drain.submits n (snapshot n p) (Drain.repeatPoll after) now deadline ↔
      now < deadline ∧ (Drain.frame extra).counts.tasks = 0 ∧
      (Drain.frame extra).counts.reapFailed = false ∧
      (Drain.frame extra).counts.joinFailed = false) := by
  let after := view p false extra
  let stale : Drain.Reads := ⟨view p true extra, after, after, after, after⟩
  have same : Gap after after := unchanged _
  have denied := held_at_read (r := stale) (n := n) (now := now) (deadline := deadline)
    (p := p) (q := p) (extra := extra) rfl
  refine ⟨⟨dispose _ _, same, same, same⟩, denied.1, denied.2.2, ?_⟩
  rw [grant_iff (extra := extra) (held := false) path closed (ds := []) rfl rfl
    ⟨same, same, same, same⟩]
  simp only [quiet, used, true_and, and_true]

-- The negative control accepts every such nonempty quiet pool if
-- the first sample is replaced with just the outer registrations.
theorem requests_only (path : run a {} cs = some p) (closed : p.sealed)
    (quiet : active p = 0) (used : ∃ w, w < n ∧ p.slots w ≠ .unused)
    (funded : now < deadline) :
    Drain.submits n (snapshot n p) (Drain.repeatPoll (frame p)) now deadline = true ∧
    Drain.submits n (snapshot n p) (Drain.repeatPoll (view p true [])) now deadline = false := by
  have same : Gap (frame p) (frame p) := unchanged _
  refine ⟨?_, (held_at_read (p := p) (extra := []) rfl).2.2⟩
  exact (submits_iff (extra := []) path closed (List.append_nil _).symm
    ⟨same, same, same, same⟩).mpr ⟨funded, quiet, by simp, used⟩

open EnvironmentDisposal
open CleanupAdmission (Request classify refresh command)

-- A concrete worker number maps to exactly one position in the batch.
-- Admission alone does not say whether setup or OS spawn will succeed.
def canLaunch {α : Type} (n w : Nat) (pool : Pool.State) (r : Drain.Reads)
    (now deadline : Nat) (request : Request α) (clock : AdmissionReads.Clock)
    (setup spawned : Bool) : Prop :=
  ∃ drained, Drain.authorize n pool r now deadline = some drained ∧
    ∃ i : Fin (ids n drained).length, ∃ batch,
      (ids n drained).get i = w ∧
      Batch.next (start (ids n drained).length) (.submit true) = some batch ∧
      (∀ j, (ids n drained).get j = w → j = i) ∧
      ∃ t, Batch.next batch (command i (classify (refresh request deadline) clock setup spawned)) =
        some t ∧ t.slots i = .running

theorem launch_iff {held : Bool} {α : Type} (request : Request α) (clock : AdmissionReads.Clock)
    (setup spawned : Bool) (monotone : AdmissionReads.monotone clock)
    (path : run a {} cs = some p) (closed : p.sealed)
    (first : r.lifecycle.tickets = (frame p).tickets ++ owner held :: extra)
    (ordered : Drain.Ordered r) (w : Nat) (hw : w < n) :
    canLaunch n w (snapshot n p) r now deadline request clock setup spawned ↔
      now < deadline ∧ active p = 0 ∧ held = false ∧
      (Drain.frame extra).counts.tasks = 0 ∧
      (Drain.frame extra).counts.reapFailed = false ∧
      (Drain.frame extra).counts.joinFailed = false ∧
      p.slots w ≠ .unused ∧ setup ∧ spawned ∧ clock .finalClock < deadline := by
  have gate := grant_iff (n := n) (now := now) (deadline := deadline)
    path closed (ds := []) rfl first ordered
  have spawn := CleanupAdmission.launch_iff request deadline clock setup spawned monotone
  constructor
  · rintro ⟨d, auth, i, b, id, submit, _, t, eq, running⟩
    have allowed : Drain.submits n (snapshot n p) r now deadline := by
      simp [Drain.submits, auth, submit]
    obtain ⟨time, idle, released, tasks, reap, output, _⟩ := gate.mp allowed
    refine ⟨time, idle, released, tasks, reap, output, (table path auth w hw).mp
      (List.mem_iff_get.mpr ⟨i, id⟩), spawn.mp ?_⟩
    have reg := EnvironmentHandoff.registers_all submit i
    obtain ⟨u, ok, effect, _⟩ := CleanupAdmission.advance i reg
      (classify (refresh request deadline) clock setup spawned)
    rw [eq] at ok
    obtain rfl := Option.some.inj ok
    rw [running] at effect
    cases h : classify (refresh request deadline) clock setup spawned <;>
      simp [h, CleanupAdmission.target] at effect ⊢
  · rintro ⟨time, idle, released, tasks, reap, output, used, ready⟩
    have granted := gate.mpr ⟨time, idle, released, tasks, reap, output, w, hw, used⟩
    unfold Drain.submits at granted
    split at granted
    · contradiction
    rename_i d auth
    obtain ⟨b, submit⟩ := Option.isSome_iff_exists.mp granted
    obtain ⟨i, id⟩ := List.mem_iff_get.mp ((table path auth w hw).mpr used)
    obtain ⟨t, ok, running, _⟩ := CleanupAdmission.advance i
      (EnvironmentHandoff.registers_all submit i) .launch
    exact ⟨d, auth, i, b, id, submit, fun j eq => EnvironmentHandoff.unique j i (eq.trans id.symm),
      t, by rwa [spawn.mpr ready], running⟩

-- Count actual launch commands across the entire history, including
-- arbitrary pre-spawn cutoffs, owner changes and repeated drains.
theorem receipts {s t : Batch.Registry n} {xs ys : List (Batch.Command n)}
    (history : Batch.execute (start n) xs = some s)
    (later : Batch.execute s ys = some t) (i : Fin n) :
    xs.count (.launch i) + ys.count (.launch i) ≤ 1 ∧
    (s.slots i = .owed ∨ s.slots i = .registered → xs.count (.launch i) = 0) ∧
    (Batch.snapshot s i = none → xs.count (.launch i) = 1 ∧
      ys.count (.launch i) = 0 ∧ Batch.snapshot t i = none) := by
  have prior := Batch.starts history i
  have suffix := Batch.starts later i
  change 0 + xs.count (.launch i) = started (s.slots i) at prior
  rw [Nat.zero_add] at prior
  refine ⟨?_, ?_, ?_⟩
  · rw [prior, suffix]
    cases t.slots i <;> simp [started]
  · rintro (h | h) <;> simp [prior, h, started]
  · intro clean
    cases h : s.slots i <;> rw [Batch.snapshot, h] at clean <;> try contradiction
    rename_i result
    have same := Batch.terminal_persists later i result h
    rw [same, h] at suffix
    exact ⟨by rw [prior, h]; rfl, by omega, by rw [Batch.snapshot, same]; exact clean⟩

-- One continuation for the whole table, not a different schedule for
-- each worker. This is possibility under cooperative scheduling and
-- successful OS operations. The launch bound itself needs neither.
def completable (n : Nat) (pool : Pool.State) (r : Drain.Reads) (now deadline : Nat) : Prop :=
  ∃ drained, Drain.authorize n pool r now deadline = some drained ∧
    let handles := ids n drained
    ∃ es t, Retry.run { pool := start handles.length } es = some t ∧
      EnvironmentHandoff.Settled t.pool ∧ es.length ≤ 9 * handles.length ∧
      ∀ w, w < n → pool.slots w ≠ .unused →
        ∃ i : Fin handles.length, handles.get i = w ∧
          (Retry.commands es).count (.launch i) = 1 ∧ Batch.snapshot t.pool i = none ∧
          ∀ ys u, Batch.execute t.pool ys = some u →
            ys.count (.launch i) = 0 ∧ Batch.snapshot u i = none

theorem completion_iff {held : Bool} (path : run a {} cs = some p) (closed : p.sealed)
    (used : ∃ w, w < n ∧ p.slots w ≠ .unused)
    (first : r.lifecycle.tickets = (frame p).tickets ++ owner held :: extra)
    (ordered : Drain.Ordered r) :
    completable n (snapshot n p) r now deadline ↔
      now < deadline ∧ active p = 0 ∧ held = false ∧
      (Drain.frame extra).counts.tasks = 0 ∧
      (Drain.frame extra).counts.reapFailed = false ∧
      (Drain.frame extra).counts.joinFailed = false := by
  have gate := grant_iff (n := n) (now := now) (deadline := deadline)
    path closed (ds := []) rfl first ordered
  simp only [used, and_true] at gate
  rw [← gate]
  constructor
  · rintro ⟨d, auth, _⟩
    obtain ⟨w, hw, mem⟩ := used
    rw [Drain.submits, auth]
    exact EnvironmentHandoff.funded_iff.mpr
      (List.ne_nil_of_mem ((table path auth w hw).mpr mem))
  · unfold Drain.submits
    intro grant
    split at grant
    · contradiction
    rename_i d auth
    let size := (ids n d).length
    let initial : Retry.Model size := { pool := start size }
    obtain ⟨es, t, accepted, done, bound, result⟩ :=
      Retry.best_case (s := initial) rfl (.inl rfl)
    refine ⟨d, auth, es, t, accepted, done, ?_, ?_⟩
    · simp [initial, EnvironmentHandoff.Progress.remaining, start,
        EnvironmentHandoff.Progress.cost, List.map_const', List.sum_replicate_nat] at bound
      change es.length ≤ 9 * size
      omega
    intro w hw present
    obtain ⟨i, id⟩ := List.mem_iff_get.mp ((table path auth w hw).mpr present)
    have clean : Batch.snapshot t.pool i = none := result i
    have once := receipts (Retry.refines accepted) (ys := []) rfl i
    exact ⟨i, id, (once.2.2 clean).1, clean, fun _ _ later =>
      ((receipts (Retry.refines accepted) later i).2.2 clean).2⟩

-- Commands shared with the ITF reader. The cancellation token leaves
-- the pool unchanged. Early return retires the cancelled worker.
def acquireBoth : List (Contention.Command 2) :=
  [0, 1].flatMap fun i => [.act i .submit, .act i .poll, .act i .claim]

def finishPeer : List (Contention.Command 2) :=
  [.act 1 (.publish true), .act 1 .release, .act 1 .leave]

def returnCancelled : List (Contention.Command 2) :=
  [.act 0 (.publish false), .act 0 .release]

-- Insert peer completion at any of the three cuts around waiter
-- detachment and return. Discharge reachability, sealing, inactivity
-- and allocation from the actual commands for each order.
theorem two_workers (order : List (Contention.Command 2))
    (placement : order ∈ [finishPeer ++ [.act 0 .leave] ++ returnCancelled,
      [.act 0 .leave] ++ finishPeer ++ returnCancelled,
      [.act 0 .leave] ++ returnCancelled ++ finishPeer]) :
    ∃ p : State 2, run Fin.val {} (acquireBoth ++ order ++ [.close]) = some p ∧
      p.sealed ∧ active p = 0 ∧ p.slots 0 = .retired ∧ p.slots 1 = .dirty ∧
      let held := view p true []
      let freed := view p false []
      let stale : Drain.Reads := ⟨held, freed, freed, freed, freed⟩
      held.counts.tasks = 1 ∧ freed.counts.tasks = 0 ∧ Drain.Ordered stale ∧
      Drain.submits 2 (snapshot 2 p) stale now deadline = false ∧
      (completable 2 (snapshot 2 p) (Drain.repeatPoll freed) now deadline ↔ now < deadline) := by
  have reachable : ∃ p : State 2, run Fin.val {} (acquireBoth ++ order ++ [.close]) = some p ∧
      p.sealed ∧ active p = 0 ∧ p.slots 0 = .retired ∧ p.slots 1 = .dirty := by
    simp only [List.mem_cons, List.not_mem_nil, or_false] at placement
    rcases placement with rfl | rfl | rfl <;> exact ⟨_, rfl, rfl, rfl, rfl, rfl⟩
  obtain ⟨p, path, closed, quiet, retired, dirty⟩ := reachable
  have used : ∃ w, w < 2 ∧ p.slots w ≠ .unused := ⟨0, by decide, by simp [retired]⟩
  have same : Gap (view p false []) (view p false []) := unchanged _
  have window := release_window (now := now) (deadline := deadline) (extra := [])
    path closed quiet used
  refine ⟨p, path, closed, quiet, retired, dirty, ?_, ?_, window.1, window.2.2.1, ?_⟩
  · rw [view, count, quiet]; rfl
  · rw [view, count, quiet]; rfl
  · rw [completion_iff (extra := []) (held := false) path closed used rfl ⟨same, same, same, same⟩]
    simp [quiet, Drain.frame, Frame.counts, DrainAccounting.total]

end HoiminOracle.ManagedEnvironment.Contention.Supervisor
