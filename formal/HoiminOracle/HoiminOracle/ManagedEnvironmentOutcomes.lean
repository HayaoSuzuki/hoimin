import HoiminOracle.DatabaseIsolationReport
import HoiminOracle.ManagedEnvironmentScoring

namespace HoiminOracle.ManagedEnvironment.Notifications

open DatabaseIsolation.Report (Notice orders returned score executed)
open ReportSequence (Outcome)
open EnvironmentDisposal (Termination)

-- This projection is for a delivered test with complete output. A lost
-- receipt, hook failure or cancellation is handled by the scheduler.
def body : Event → Option Outcome
  | .pass => some (executed 0 false)
  | .kill => some (executed 1 false)
  | .timeout => some (executed 0 true)
  | .outOfMemory => some (.executed .outOfMemory .complete)
  | .processLimit => some (.executed .processLimit .complete)
  | _ => none

theorem classifies (e : Event) : (body e).map score = Scoring.status e := by
  cases e <;> rfl

def observed (t : Termination) : Outcome :=
  match t with
  | .exit code => executed code false
  | .timeout => executed 0 true
  | .outOfMemory => .executed .outOfMemory .complete
  | .processLimit => .executed .processLimit .complete
  | .cancelled => .executed .cancelled .complete

theorem confirmed {t : Termination} {e : Event}
    (accepted : Scoring.result (.returned t) = some e) :
    body e = some (observed t) ∧ Scoring.status e = some (score (observed t)) := by
  have wire : body e = some (observed t) := by
    cases t with
    | exit code =>
      by_cases zero : code = 0 <;>
        simp [Scoring.result, zero] at accepted <;> subst e <;>
        simp [body, observed, executed, zero]
    | _ => simp [Scoring.result] at accepted <;> subst e <;> rfl
  exact ⟨wire, by rw [← classifies, wire]; rfl⟩

def outcomes (es : List Event) (pending : Nat) : List Outcome :=
  es.filterMap body ++ List.replicate pending .notRun

private theorem counted (es : List Event) :
    (es.filterMap body).map score = es.filterMap Scoring.status := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    simp only [List.filterMap_cons, ← classifies e]
    cases body e <;> simp [ih]

-- Supply the emission premise of Scoring.reported. The client separately
-- checks the run, candidate identity, raw termination and receipt values.
theorem emission {es : List Event} {pending : Nat} {overlap : Bool} {ns : List Notice}
    (choice : ns ∈ orders overlap (outcomes es pending)) :
    ((ns.filterMap Notice.outcome).map score).Perm
      (es.filterMap Scoring.status ++ List.replicate pending .notRun) := by
  have perm := (returned choice).map score
  simpa [outcomes, counted, score, ReportSequence.statusOfOutcome] using perm

end HoiminOracle.ManagedEnvironment.Notifications
