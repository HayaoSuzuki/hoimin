import HoiminOracle.ManagedEnvironmentAdmission
import HoiminOracle.EnvironmentCleanupEvidence

namespace HoiminOracle.ManagedEnvironment.Completion

open DrainAccounting (Counters)
open EnvironmentDisposal (Origin Termination Output Outcome combine admitted purpose preparation)

-- ProcessHandler.completion_evidence reads two failure flags in order.
-- The caller is itself active. A shutdown poll would mask both flags.
structure Reads where
  reapFailed : Bool
  joinFailed : Bool
  deriving DecidableEq, Repr

def sample (first second : Counters) : Reads :=
  ⟨first.reapFailed, second.joinFailed⟩

def confirmed (r : Reads) (o : Outcome) : Bool :=
  o.complete && !r.reapFailed && !r.joinFailed

-- A missing receipt propagates the original error. An incomplete receipt
-- or a visible supervisor failure becomes environment.drain. Cancellation
-- reaches the caller but does not authorize another reset.
inductive Result where
  | failed | drain | returned (t : Termination)
  deriving DecidableEq, Repr

def assess (r : Reads) : Option Outcome → Result
  | none => .failed
  | some o => if confirmed r o then .returned o.termination else .drain

def reusable : Result → Bool
  | .returned t => t != .cancelled
  | _ => false

def test (r : Reads) (a : Origin) (t : Termination) (o : Output) : Result :=
  assess r (combine (.test a) t o)

theorem returned_iff (r : Reads) (a : Origin) (t u : Termination) (o : Output) :
    test r a t o = .returned u ↔
      o = .complete ∧ r.reapFailed = false ∧ r.joinFailed = false ∧ t = u := by
  cases o <;> cases a <;> simp [test, combine, assess, confirmed] <;> grind

theorem reusable_iff (r : Reads) (a : Origin) (t : Termination) (o : Output) :
    reusable (test r a t o) ↔
      o = .complete ∧ r.reapFailed = false ∧ r.joinFailed = false ∧ t ≠ .cancelled := by
  have eq := returned_iff r a t
  cases h : test r a t o with
  | returned u => specialize eq u o; rw [h] at eq; simp [reusable]; grind
  | failed | drain => specialize eq t o; rw [h] at eq; simp [reusable]; grind

theorem timeout (r : Reads) (t : Termination) :
    test r .baseline t .closeTimeout = .failed ∧
    test r .mutant t .closeTimeout = .drain := ⟨rfl, rfl⟩

-- No recorded spool error. Even a joined collector and a known
-- termination cannot compensate for either pipe timing out.
theorem drain_iff (r : Reads) (a : Origin) (t : Termination) (d : ProcessOutput.Drain) :
    test r a t (EnvironmentDisposal.Cleanup.output d) = .returned t ↔
      d.stdout = .complete ∧ d.stderr = .complete ∧ d.collector = .complete ∧
      r.reapFailed = false ∧ r.joinFailed = false := by
  rw [returned_iff]
  have clear : EnvironmentDisposal.Cleanup.output d = .complete ↔
      d.stdout = .complete ∧ d.stderr = .complete ∧ d.collector = .complete := by
    rcases d with ⟨x,y,z⟩
    cases x <;> cases y <;> cases z <;> decide
  simp [clear, and_assoc]

-- Prefix ends at the reap load. Events between loads can still revoke
-- the output observation. A new reap failure is visible on a later call.
def reads (x : Counters) (prior between : List DrainAccounting.Event) : Reads :=
  let first := prior.foldl DrainAccounting.update x
  sample first (between.foldl DrainAccounting.update first)

theorem evidence_iff (x : Counters) (prior between : List DrainAccounting.Event)
    (o : Outcome) :
    confirmed (reads x prior between) o ↔ o.complete ∧
      x.reapFailed = false ∧ x.joinFailed = false ∧
      .reap false ∉ prior ∧ .join false ∉ prior ++ between := by
  have one := DrainAccounting.lost_exact x prior
  have two := DrainAccounting.lost_exact x (prior ++ between)
  rw [List.foldl_append] at two
  simp [confirmed, reads, sample] at *
  grind

theorem stale_reap :
    let x := DrainAccounting.total [.spawned, .queued]
    let y := DrainAccounting.total [.joined true false true, .queued]
    DrainAccounting.Walk [.spawned, .queued] [.reap false] [.joined true false true, .queued] ∧
    test (sample x y) .mutant (.exit 0) .complete = .returned (.exit 0) ∧
    test (sample y y) .mutant (.exit 0) .complete = .drain := by
  exact ⟨.cons (left := []) (right := [.queued]) (a := .spawned)
    (b := .joined true false true) rfl (.nil _), rfl, rfl⟩

-- Both admission reads and the actual hook receipt matter. A nonzero
-- test may leave a reusable lease even though a nonzero hook cannot.
theorem lease_iff {prior : Slot} {sealed waiting : Bool} {hook body : Admission.Sample}
    {deadline : Nat} (claim : (Admission.reserve prior sealed).isSome)
    (first : AdmissionReads.monotone hook.clock) (second : AdmissionReads.monotone body.clock)
    (r : Reads) (a : Origin) (ht t : Termination) (ho o : Output) :
    let ok := admitted (combine (purpose a (preparation (prior == .dirty))) ht ho)
    let attempt := Admission.decideRun (.owned waiting .queued) prior sealed hook body deadline ok
    Admission.after prior (reusable (test r a t o)) attempt = .dirty ↔
      Admission.Live hook deadline ∧ ht = .exit 0 ∧ ho = .complete ∧
      Admission.Live body deadline ∧ o = .complete ∧ r.reapFailed = false ∧
      r.joinFailed = false ∧ t ≠ .cancelled := by
  dsimp only
  have h := Admission.reusable_iff (waiting := waiting) (hook := hook) (test := body)
    (deadline := deadline) (confirmed := admitted (combine (purpose a (preparation (prior == .dirty))) ht ho))
    claim (reusable (test r a t o))
  dsimp only at h
  rw [h, Admission.attempt_iff first second,
    EnvironmentDisposal.hook_acceptance, reusable_iff]
  simp [(Admission.reservation_iff.mp claim).1, (Admission.reservation_iff.mp claim).2, and_assoc]

end HoiminOracle.ManagedEnvironment.Completion
