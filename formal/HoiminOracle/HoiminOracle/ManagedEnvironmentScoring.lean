import HoiminOracle.ManagedEnvironmentCompletion
import HoiminOracle.ManagedEnvironmentSession
import HoiminOracle.MutationScoreExitPolicyProofs

namespace HoiminOracle.ManagedEnvironment.Scoring

open Pool MutationScoreExitPolicy
open EnvironmentDisposal (Termination)

-- These are ordinary test returns only. Cancellation, missing evidence
-- and setup errors instead retire the reservation during finalization.
def result : Completion.Result → Option Event
  | .returned (.exit code) => some (if code = 0 then .pass else .kill)
  | .returned .timeout => some .timeout
  | .returned .outOfMemory => some .outOfMemory
  | .returned .processLimit => some .processLimit
  | _ => none

theorem reusable (r : Completion.Result) :
    (result r).isSome = Completion.reusable r := by
  cases r with
  | returned t => cases t <;> simp [result, Completion.reusable]
  | _ => rfl

theorem release {r : Completion.Result} {e : Event} (h : result r = some e) (g : Gate) :
    step g .running e = some .dirty := by
  rw [dirty_iff]
  unfold result at h
  split at h <;> simp at h <;> subst e <;> first | exact ⟨rfl, rfl⟩ | split <;> exact ⟨rfl, rfl⟩

def status : Event → Option Status
  | .pass => some .survived
  | .kill => some .killed
  | .timeout => some .timeout
  | .outOfMemory => some .outOfMemory
  | .processLimit => some .processLimit
  | _ => none

-- Only delivered mutant results before stop contribute to this list.
-- Interrupted selections and infrastructure diagnostics are separate.
def contribution (s : Session.Model) (c : Command) : Option Status :=
  if s.passed && s.pool.gate == .accepting then
    match c with
    | .worker _ e => status e
    | _ => none
  else none

def results (n : Nat) (s : Session.Model) : List Command → Option (List Status)
  | [] => some []
  | c :: cs => do
    let t ← Session.next n s c
    return (contribution s c).toList ++ (← results n t cs)

theorem baseline {t : Termination} {e : Event}
    (ok : result (.returned t) = some e) (s : Session.Model)
    (base : s.passed = false) (running : s.pool.gate = .accepting) :
    Session.baselineFailure s (.worker 0 e) ↔ t ≠ .exit 0 := by
  cases t <;> simp [result] at ok <;> subst e <;>
    simp [Session.baselineFailure, base, running, Event.returned] <;> split <;> simp_all

theorem limit_preserves (counts : Counts) (e : Event)
    (limit : e = .outOfMemory ∨ e = .processLimit ∨ e = .timeout) :
    ∃ v, status e = some v ∧ exactScore (record counts v) = exactScore counts ∧
      (policyFromCounts (record counts v)).incomplete := by
  rcases limit with rfl | rfl | rfl <;>
    simp [status, record, exactScore, MutationScoreExitPolicy.decidable, policyFromCounts]

private theorem count (s : Session.Model) (c : Command) :
    (contribution s c).toList.count .killed = Session.score s c := by
  unfold contribution Session.score
  split <;> try rfl
  cases c with
  | worker _ e => cases e <;> rfl
  | _ => rfl

theorem recorded {n : Nat} {s t : Session.Model} {cs : List Command}
    (h : Session.run n s cs = some t) :
    ∃ vs, results n s cs = some vs ∧ t.kills = s.kills + (summarize vs).killed ∧
      (s.pool.gate ≠ .accepting → vs = []) := by
  induction cs generalizing s with
  | nil =>
    simp [Session.run] at h
    subst t
    exact ⟨[], rfl, rfl, fun _ => rfl⟩
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨vs, tail, hits, sealed⟩ := ih rest
    have one := Session.transition first
    refine ⟨(contribution s c).toList ++ vs, by simp [results, first, tail], ?_, ?_⟩
    · have kills (xs : List Status) : (summarize xs).killed = xs.count .killed :=
        summarize_counts_each_status xs .killed
      rw [hits, one.2.2.2, kills, kills, List.count_append, count, Nat.add_assoc]
    · intro closed
      simp [contribution, closed, sealed (stays_closed closed one.2.1)]

-- The scheduler closes announced or cancelled candidates separately.
-- None of the delivered process results generates a synthetic not_run.
theorem delivered {n : Nat} {s : Session.Model} {cs : List Command} {vs : List Status}
    (logged : results n s cs = some vs) : Status.notRun ∉ vs := by
  induction cs generalizing s vs with
  | nil => simp [results] at logged; subst vs; simp
  | cons c cs ih =>
    obtain ⟨t, _, rest⟩ := Option.bind_eq_some_iff.mp logged
    obtain ⟨tail, accepted, eq⟩ := Option.bind_eq_some_iff.mp rest
    cases Option.some.inj eq
    cases c with
    | worker _ e => cases e <;> simp [ih accepted, contribution, status]
    | _ => simp [ih accepted, contribution]

-- Keep the emission premise explicit. The number of synthetic closures
-- comes from the scheduler and need not equal the number of active leases.
theorem reported {n pending : Nat} {s t : Session.Model} {cs : List Command}
    {vs rows : List Status} (accepted : Session.run n s cs = some t)
    (logged : results n s cs = some vs)
    (emitted : rows.Perm (vs ++ List.replicate pending .notRun)) (flags : RunFlags) :
    let report := observe rows flags
    t.kills = s.kills + report.counts.killed ∧ report.counts.notRun = pending ∧
    total report.counts = vs.length + pending ∧ report.score = exactScore (summarize vs) ∧
    (0 < pending → report.complete = false) := by
  obtain ⟨_, resultEq, hits, _⟩ := recorded accepted
  cases Option.some.inj (resultEq.symm.trans logged)
  let allRows := vs ++ List.replicate pending Status.notRun
  have killed : (summarize allRows).killed = (summarize vs).killed := by
    change countStatus _ .killed = countStatus _ .killed
    simp [summarize_counts_each_status, allRows, List.count_replicate]
  have survived : (summarize allRows).survived = (summarize vs).survived := by
    change countStatus _ .survived = countStatus _ .survived
    simp [summarize_counts_each_status, allRows, List.count_replicate]
  have stopped : (summarize allRows).notRun = pending := by
    change countStatus _ .notRun = pending
    simp [summarize_counts_each_status, allRows, List.count_eq_zero.mpr (delivered logged)]
  rw [observation_order_invariant emitted]
  change t.kills = s.kills + (summarize allRows).killed ∧ _
  refine ⟨by rw [killed, hits], stopped, ?_, ?_, ?_⟩
  · simp [observe, summarize_total]
  · change exactScore (summarize allRows) = _
    simp [exactScore, MutationScoreExitPolicy.decidable, killed, survived]
  · intro pos
    change complete (composePolicy (summarize allRows) flags) = false
    simp [← Bool.not_eq_true, composed_complete_iff, stopped, Nat.ne_of_gt pos]

end HoiminOracle.ManagedEnvironment.Scoring
