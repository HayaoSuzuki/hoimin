namespace HoiminOracle.ProcessSpawnCutoff

structure Request where
  entry : Nat
  admission : Nat
  cutoff : Nat
  cancelled : Bool

inductive Outcome | attempted | expired | cancelled
  deriving DecidableEq

def prepared (request : Request) : Bool := decide (request.entry < request.cutoff)

def admit (request : Request) : Outcome :=
  if !prepared request then .expired
  else if request.cancelled then .cancelled
  else if request.cutoff ≤ request.admission then .expired else .attempted

theorem spawn_requires_open_run (request : Request) (attempted : admit request = .attempted) :
    request.entry < request.cutoff ∧ request.admission < request.cutoff ∧ request.cancelled = false := by
  by_cases entered : request.entry < request.cutoff
  · by_cases cancelled : request.cancelled = true
    · simp [admit, prepared, entered, cancelled] at attempted
    · have live : request.cancelled = false := by simpa using cancelled
      simp [admit, prepared, entered, live, Nat.not_le] at attempted
      exact ⟨entered, attempted, live⟩
  · simp [admit, prepared, entered] at attempted

theorem cancellation_after_preparation_precedes_cutoff (request : Request)
    (entered : request.entry < request.cutoff) (cancelled : request.cancelled = true) :
    admit request = .cancelled := by
  simp [admit, prepared, entered, cancelled]

example : admit ⟨0, 2, 2, false⟩ = .expired := by decide

end HoiminOracle.ProcessSpawnCutoff
