import HoiminOracle.WorkerSettlementRecoveryJournals

namespace HoiminOracle.WorkerSettlement.Recovery.Late

-- A disk batch projects to the confirmed capacity observations, in
-- evidence order. An empty batch includes admission and measurement
-- errors without any observed limit. Values identify whole observations.
inductive Signal
  | cancel
  | deadline
  | disk (observations : List Nat)
  deriving Repr, DecidableEq

def sample : Signal → Option Nat
  | .disk values => values.head?
  | _ => none

inductive Event
  | stop (s : Signal)
  | reply (e : Input)

def replies : List Event → List Input
  | [] => []
  | .stop _ :: es => replies es
  | .reply e :: es => e :: replies es

-- Only stops before the cleanup reply can supply the first observation.
def first : List Event → Option Nat
  | [] | .reply _ :: _ => none
  | .stop s :: es => (sample s).or (first es)

def observe (m : Mode) (prior : Option Nat) (s : Signal) : Option Nat :=
  match m with
  | .cleanup _ => prior.or (sample s)
  | _ => prior

-- Before cleanup a stop may retire work. Do not erase such events.
def execute (session : Bool) : Mode → Option Nat → List Event → Option (Mode × Option Nat)
  | m, prior, [] => some (m, prior)
  | m, prior, .stop s :: es =>
      if m.ordinal ≤ 4 then execute session m (observe m prior s) es else none
  | m, prior, .reply e :: es =>
      (step session m e).bind fun t => execute session t prior es

variable {session : Bool} {m t : Mode} {prior last : Option Nat} {es : List Event}

theorem erase (ok : execute session m prior es = some (t, last)) :
    run session m (replies es) = some t := by
  induction es generalizing m prior with
  | nil => cases ok; rfl
  | cons event es ih =>
    cases event with
    | stop s =>
      rw [execute] at ok
      split at ok
      · exact ih ok
      · contradiction
    | reply e =>
      simp only [execute, Option.bind_eq_some_iff] at ok
      obtain ⟨u, ran, tail⟩ := ok
      rw [replies, run, ran]
      exact ih tail

-- An exact characterization, including invalid replies and stops after
-- termination. No reply can reopen the window for a disk observation.
theorem projection (session : Bool) (prior : Option Nat) (es : List Event)
    (late : m.ordinal ≤ 4) :
    execute session m prior es =
      (run session m (replies es)).map fun t =>
        (t, if m.ordinal = 4 then prior.or (first es) else prior) := by
  induction es generalizing m prior with
  | nil => cases prior <;> simp [execute, run, replies, first]
  | cons event es ih =>
    cases event with
    | stop s =>
      rw [execute, ite_eq_left late, ih _ late, replies, first]
      cases m <;> cases prior <;> cases h : sample s <;>
        simp [Mode.ordinal, observe, h]
    | reply e =>
      rw [execute, replies, run]
      cases ran : step session m e with
      | none => rfl
      | some u =>
        have less := once ran (by omega) (es := []) (u := u) rfl
        have below : u.ordinal < 4 := by omega
        simp only [Option.bind_some, ih _ (by omega : u.ordinal ≤ 4), ite_eq_right (by omega : u.ordinal ≠ 4)]
        cases prior <;> simp [first]

theorem bound_with_stops (ok : execute session m prior es = some (t, last)) :
    (replies es).length + rank session t ≤ rank session m + retries session m (replies es) :=
  bound (erase ok)

theorem first_observation (session broken : Bool) (prior : Option Nat) (es : List Event)
    (ok : run session (.cleanup broken) (replies es) = some t) :
    execute session (.cleanup broken) prior es = some (t, prior.or (first es)) := by
  rw [projection session prior es (by exact Nat.le_refl _), ok]
  rfl

end HoiminOracle.WorkerSettlement.Recovery.Late
