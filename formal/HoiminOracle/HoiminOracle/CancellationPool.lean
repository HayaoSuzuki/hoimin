import HoiminOracle.CancellationGateProofs

namespace HoiminOracle.CancellationPool

open CancellationGate (Stage)

-- IDs are unique process effect IDs, not reusable worker slots.
-- Only dispatch through insertion holds the lock across two steps.
-- Any number of inserted tasks may wait to make their spawn decision.
inductive Action where
  | record (caller tick : Nat)
  | publish (caller : Nat)
  | dispatch (id : Nat)
  | insert (id : Nat)
  | spawn (id : Nat)
  deriving Repr, DecidableEq, BEq

structure State where
  first : Option Nat := none
  pending : List Nat := []
  published : Bool := false
  owner : Option Nat := none
  task : Nat → Stage := fun _ => .idle

def update (tasks : Nat → Stage) (id : Nat) (stage : Stage) : Nat → Stage :=
  fun i => if i = id then stage else tasks i

def step (s : State) : Action → Option State
  | .record caller tick =>
    if caller ∈ s.pending then none else
      some { s with first := some (s.first.getD tick), pending := caller :: s.pending }
  | .publish caller =>
    if caller ∈ s.pending ∧ s.owner = none then
      some { s with pending := s.pending.erase caller, published := true }
    else none
  | .dispatch id =>
    if s.owner = none ∧ s.task id = .idle then
      if s.published then some { s with task := update s.task id .refused }
      else some { s with owner := some id, task := update s.task id .held }
    else none
  | .insert id =>
    if s.owner = some id then
      some { s with owner := none, task := update s.task id .queued }
    else none
  | .spawn id =>
    if s.owner = none ∧ s.task id = .queued then
      some { s with task := update s.task id (if s.published then .cancelled else .attempted) }
    else none

def run (s : State) : List Action → Option State
  | [] => some s
  | a :: rest => (step s a).bind fun next => run next rest

def State.locked (s : State) : Prop :=
  ∀ i, s.task i = .held ↔ s.owner = some i

def Action.project (id : Nat) : Action → Option CancellationGate.Action
  | .record caller tick => some (.record caller tick)
  | .publish caller => some (.publish caller)
  | .dispatch i => if id = i then some .dispatch else none
  | .insert i => if id = i then some .insert else none
  | .spawn i => if id = i then some .spawn else none

def inserted : Stage → Nat
  | .queued | .attempted | .cancelled => 1
  | _ => 0

def State.view (s : State) (id : Nat) : CancellationGate.State :=
  { first := s.first, pending := s.pending, published := s.published
    stage := s.task id, insertions := inserted (s.task id)
    attempts := if s.task id = .attempted then 1 else 0 }

end HoiminOracle.CancellationPool
