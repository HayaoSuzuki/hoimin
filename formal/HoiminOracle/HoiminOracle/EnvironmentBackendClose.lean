import HoiminOracle.EnvironmentOrphanStability
import HoiminOracle.EnvironmentCleanupAdmission
import HoiminOracle.ProcessCloseCutoffModel

namespace HoiminOracle.EnvironmentDisposal.Orphan.Backend

open Batch Batch.Bounds CleanupAdmission ProcessCloseCutoff

-- A cutoff published before the owner checks the close budget. Only
-- bound a final read if setup reached it. The two reads and the close
-- check use the same time base, even when a waiter is dropped later.
def DeferredBy (deadline now : Nat) : Prop :=
  ∃ (α : Type) (r : Request α) (clock : AdmissionReads.Clock) (setup spawned : Bool),
    classify (refresh r deadline) clock setup spawned = .defer ∧
    clock .entryClock ≤ now ∧
    (clock .entryClock < deadline → setup → clock .finalClock ≤ now)

theorem expired {deadline now : Nat} (h : DeferredBy deadline now) : deadline ≤ now := by
  obtain ⟨_, r, clock, setup, spawned, decision, entry, final⟩ := h
  by_cases early : clock .entryClock < deadline
  · obtain ⟨ok, late⟩ := ((defer_iff r deadline clock setup spawned).mp decision).resolve_left
      (Nat.not_le_of_lt early)
    exact Nat.le_trans late (final early ok)
  · omega

variable {n : Nat} {s t p q : Model n} {es : List (Event n)} {a : Attempt}

-- The cases reaching close_after_drain under shutdown_owner. If
-- authorization succeeded, submit_pending traversed the whole registry
-- under its lock. A nonempty walk corresponds to one broadcast grant.
inductive Route (s : Model n) (deadline now : Nat) : Prop where
  | failed (lost : Retry.intact s.retry = false)
  | exhausted (late : deadline ≤ now)
  | empty (noneOwed : pending s.retry.pool = false)
  | submitted {p q : Model n} {es : List (Event n)}
      (grant : advance p (.normal (.batch (.submit true))) = some q)
      (progress : play q es = some s)
      (reads : ∀ i, Command.cutoff i ∈ log es → DeferredBy deadline now)

theorem consumed (grant : advance p (.normal (.batch (.submit true))) = some q)
    (progress : play q es = some s) (noneLate : ∀ i, Command.cutoff i ∉ log es) :
    pending s.retry.pool = false ∧ Command.submit true ∉ log es := by
  have path : play p (.normal (.batch (.submit true)) :: es) = some s := by
    simp [play, grant, progress]
  have bound := grants (projects path)
  have no : (log es).countP cutoff = 0 := by
    apply List.countP_eq_zero.mpr
    intro c mem
    cases c with
    | cutoff i => exact False.elim (noneLate i mem)
    | _ => simp [cutoff]
  change (Command.submit true :: log es).count (.submit true) + _ ≤
      _ + (Command.submit true :: log es).countP cutoff at bound
  simp only [List.count_cons_self, List.countP_cons, cutoff, no] at bound
  rw [← List.count_eq_zero]
  cases a : pending p.retry.pool <;> cases b : pending s.retry.pool <;>
    simp [a, b] at bound ⊢ <;> omega

-- The stronger claim holds even for a queued job that never starts.
theorem queued (idle : busy s.retry.pool = false)
    (route : Route s a.cutoff a.submit) (funded : a.submit < a.cutoff) : Inert s := by
  refine ⟨idle, ?_⟩
  cases route with
  | failed lost => exact .inl lost
  | exhausted late => omega
  | empty noneOwed => exact .inr noneOwed
  | submitted grant progress reads =>
    exact .inr (consumed grant progress fun i mem =>
      (Nat.not_le_of_lt funded) (expired (reads i mem))).1

-- Dropping the owner allows another drain to authorize *before* waiting
-- for the backend permit. The shared cutoff precludes even registration.
theorem running (idle : busy s.retry.pool = false)
    (route : Route s a.cutoff a.submit) (closed : (report a).2 = .closed)
    (later : play s es = some t) (name : Fin n → String) (now nextDeadline : Nat) :
    Command.submit true ∉ log es ∧ (∀ i, Command.launch i ∉ log es) ∧
    Report.collect name (raw t) = Report.collect name (raw s) ∧
    tryClose true now nextDeadline = (true, false) := by
  have funded := (starts_only_when_funded_and_waited_for a closed).1
  obtain ⟨noGrant, noStart, _, same⟩ := frozen (queued idle route funded) later name
  exact ⟨noGrant, noStart, same, held_permit_prevents_retry now nextDeadline⟩

-- Sensitivity control. Give close a new deadline after the original
-- deadline returned a destroy command. The first owner can then leave
-- an active close to overlap a second owner's real destroy launch.
private def prepare : List (Event 1) :=
  [.normal (.batch .acquire), .normal (.batch .reap), .normal (.batch .drain)]

private def ready := (play {} prepare).getD {}
private def batch := (advance ready (.normal (.batch (.submit true)))).getD {}
private def returnOne : List (Event 1) := [.normal (.batch (.cutoff 0))]
private def owed := (play batch returnOne).getD {}

private def retry : List (Event 1) :=
  [.normal (.batch .leave), .normal (.batch .acquire), .normal (.batch (.submit true)),
   .normal (.batch (.launch 0))]

private def attempt (limit : Nat) : Attempt := ⟨1, 1, limit, true, ⟨true, true⟩⟩

theorem split_deadline :
    play {} prepare = some ready ∧
    advance ready (.normal (.batch (.submit true))) = some batch ∧
    play batch returnOne = some owed ∧ busy owed.retry.pool = false ∧
    Route owed 1 1 ∧ outcome (attempt 1) = .expired ∧
    outcome (attempt 2) = .closed ∧ ¬ Route owed 2 1 ∧
    ∃ t, play owed retry = some t ∧ t.retry.pool.slots 0 = .running ∧
      Command.launch 0 ∈ log retry := by
  refine ⟨rfl, rfl, rfl, rfl, ?_, rfl, rfl, ?_, _, rfl, rfl, by decide⟩
  · refine .submitted (p := ready) (q := batch) (es := returnOne) rfl rfl (fun _ _ => ?_)
    exact ⟨Unit, ⟨(), ⟨0, 0⟩, 0⟩, fun _ => 1, false, false, rfl, by decide,
      fun early => False.elim (Nat.lt_irrefl _ early)⟩
  · intro route
    have stop := queued (s := owed) (a := attempt 2) rfl route (by decide)
    rcases stop.2 with lost | noneOwed <;> contradiction

-- Evidence loss still permits a funded close with a deferred command.
-- A proof requiring the physical registry to be empty would exclude it.
private def blockedPath : List (Event 1) :=
  .normal .loseOutput :: returnOne

private def blocked := (play batch blockedPath).getD {}

theorem deferred_close :
    play batch blockedPath = some blocked ∧ issue blocked 0 = some .deferred ∧
    busy blocked.retry.pool = false ∧ Route blocked 2 1 ∧
    outcome { attempt 2 with evidence := ⟨true, false⟩ } = .closed ∧
    play blocked retry = none :=
  ⟨rfl, rfl, rfl, .failed rfl, rfl, rfl⟩

end HoiminOracle.EnvironmentDisposal.Orphan.Backend
