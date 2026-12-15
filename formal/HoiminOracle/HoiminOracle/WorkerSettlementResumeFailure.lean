import HoiminOracle.WorkerSettlementResumeStream
import HoiminOracle.WorkerSettlementFailure

namespace HoiminOracle.WorkerSettlement.Resume.Single

-- The single-candidate replay retains the precise pending output in its
-- worker journal. Both failure paths therefore admit a state projection,
-- including the partial journal left behind on delivery failure.
def failedView (s : State) : Option Failure.State :=
  match s.source, s.mode with
  | .effect _, .output => some (.effect
      { workers := [s.worker], mode := .draining, exhausted := true })
  | .effect _, .diagnostic => some (.effect
      { workers := [s.worker], mode := .verify, exhausted := true })
  | .effect _, .cleanup => some (.effect
      { workers := [s.worker], mode := .cleanup, exhausted := true })
  | .effect _, .report => some (.effect
      { workers := [s.worker], mode := .report, exhausted := true })
  | .effect _, .closeSession => some (.effect
      { workers := [s.worker], mode := .closeSession, exhausted := true })
  | .effect _, .done => some (.effect
      { workers := [s.worker], mode := .done, exhausted := true })
  | .delivery _, .diagnostic => some (.delivery [s.worker] .diagnostic)
  | .delivery _, .cleanup => some (.delivery [s.worker] .cleanup)
  | .delivery _, .done => some (.delivery [s.worker] .done)
  | _, _ => none

def failureKind (delivery : Bool) : Failure.Kind := if delivery then .delivery else .effect

variable {s t : State} {a : Failure.State} {v : Verdict} {delivery : Bool}

theorem fail (path : Reached s) (ran : transition s (.fail delivery) = some (t, v)) :
    let k := failureKind delivery
    Failure.enabled (view s) 0 k = true ∧
      failedView t = some (Failure.start true (view s) k) ∧
      Failure.cost true (view s) k = (if delivery then 2 else 6 - s.worker.log.starts) := by
  have shape := path.fits
  have journal := path.path.invariant.2
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  change j = p.expected true at journal
  subst j
  cases shape
  case' effect r => cases r
  case' abandonStart r => cases r
  case' abandonFinish r => cases r
  all_goals cases delivery <;> cases ran <;> exact ⟨rfl, rfl, rfl⟩

-- Agreement includes the disabled acknowledgement at termination.
theorem acknowledgement (path : Reached s) (projected : failedView s = some a) :
    (transition s .ack).bind (fun pair => failedView pair.1) = Failure.respond true a ∧
    (transition s .ack).isSome = (Failure.respond true a).isSome := by
  have shape := path.fits
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  cases shape
  case' effect r => cases r
  case' abandonStart r => cases r
  case' abandonFinish r => cases r
  all_goals try contradiction
  all_goals cases projected <;> exact ⟨rfl, rfl⟩

theorem duplicate (projected : failedView s = some a)
    (late : transition s .late = some (t, v)) :
    failedView t = some a ∧ v = .duplicate := by
  obtain ⟨rfl, _, status⟩ := late_reply late
  refine ⟨projected, ?_⟩
  rcases status with ⟨cancel, _⟩ | ⟨_, eq⟩
  · cases h : s.source <;> simp [h, Source.late, failedView] at cancel projected
  · exact eq

private theorem prefixes (path : Reached s) (projected : failedView s = some a) (n : Nat) :
    (advance n s).bind failedView = Failure.advance true n a ∧
    (advance n s).isSome = (Failure.advance true n a).isSome := by
  induction n generalizing s a with
  | zero => exact ⟨projected, rfl⟩
  | succ n ih =>
    obtain ⟨step, enabled⟩ := acknowledgement path projected
    cases h : transition s .ack with
    | none =>
      simp only [h, Option.bind_none] at step
      simp [advance, Failure.advance, h, ← step]
    | some pair =>
      rcases pair with ⟨u, verdict⟩
      cases next : Failure.respond true a with
      | none => simp [h, next] at enabled
      | some b =>
        simp [h, next] at step
        simpa only [advance, Failure.advance, h, next, Option.bind_some] using
          ih (path.next h) step

-- A failure cuts off the unread suffix, for any planned stored rows.
-- Agreement covers each recovery prefix and attempts beyond termination.
theorem stream_failure (path : Reached s) (ran : transition s (.fail delivery) = some (t, v))
    (tail : List (Option ResultLifecycle.Status)) :
    ∃ h, s.source = .hit h ∧
      Stream.Reached (plan (some h.status) tail) (view s) ∧
      ∀ n, let a := Failure.start true (view s) (failureKind delivery)
           (advance n t).bind failedView = Failure.advance true n a ∧
           (advance n t).isSome = (Failure.advance true n a).isSome := by
  obtain ⟨h, _, hit, _⟩ := recovery path delivery ran
  refine ⟨h, hit, reachable tail path (by rw [hit]; rfl), ?_⟩
  exact prefixes (path.next ran) (fail path ran).2.1

end HoiminOracle.WorkerSettlement.Resume.Single
