import HoiminOracle.ShutdownWindow
import HoiminOracle.ProcessSpawnCutoffModel

namespace HoiminOracle.CancellationGate

-- A caller records its timestamp before waiting for the shared spawn
-- mutex. The first caller to record need not be the first to publish.
inductive Action where
  | record (caller tick : Nat)
  | publish (caller : Nat)
  | dispatch
  | insert
  | spawn
  deriving Repr, DecidableEq, BEq

inductive Stage where
  | idle | held | queued | refused | attempted | cancelled
  deriving Repr, DecidableEq, BEq

structure State where
  first : Option Nat := none
  pending : List Nat := []
  published : Bool := false
  stage : Stage := .idle
  insertions : Nat := 0
  attempts : Nat := 0
  deriving Repr, DecidableEq, BEq

-- Track one task from dispatch through the second gate check. Another
-- dispatch can follow a refusal or a terminal spawn decision. The run
-- deadline is open and the independent process token is live.
def step (s : State) : Action → Option State
  | .record id tick =>
    if id ∈ s.pending then none
    else some { s with first := some (s.first.getD tick), pending := id :: s.pending }
  | .publish id =>
    if id ∈ s.pending ∧ s.stage ≠ .held then
      some { s with pending := s.pending.erase id, published := true }
    else none
  | .dispatch =>
    if s.stage = .held ∨ s.stage = .queued then none
    else some { s with stage := if s.published then .refused else .held }
  | .insert =>
    if s.stage = .held then some { s with stage := .queued, insertions := s.insertions + 1 }
    else none
  | .spawn =>
    if s.stage = .queued then
      match ProcessSpawnCutoff.admit ⟨0, 0, 1, s.published⟩ with
      | .attempted => some { s with stage := .attempted, attempts := s.attempts + 1 }
      | .cancelled => some { s with stage := .cancelled }
      | .expired => none
    else none

def run (s : State) : List Action → Option State
  | [] => some s
  | a :: rest => (step s a).bind fun next => run next rest

def stamp : Action → Option Nat
  | .record _ tick => some tick
  | _ => none

def State.valid (s : State) : Prop :=
  (s.first = none → s.pending = [] ∧ s.published = false) ∧
  (s.published = true → s.stage ≠ .held)

def State.shutdown (s : State) (limit deadline observed grace : Nat) :
    Option ShutdownWindow.Budget :=
  if s.published then
    (ShutdownWindow.Input.mk .cancel deadline observed s.first grace).candidate limit
  else none

end HoiminOracle.CancellationGate
