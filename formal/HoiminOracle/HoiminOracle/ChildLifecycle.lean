import HoiminOracle.SharedAdmissionProjection
import HoiminOracle.ProcessOwnedDrainModel

namespace HoiminOracle.ChildLifecycle

open SharedAdmission (Action Channel Signal)
open ProcessOwnedDrain (Request)

-- One successfully spawned and attached child. Other workers keep
-- taking admission steps on the same gates throughout its lifetime.
inductive Winner | cancelled | timeout | exited
  deriving Repr, DecidableEq, BEq

-- Readiness at a biased poll. The timer is for the earlier of the local
-- and shared deadlines. Passage of time alone need not wake the timer.
structure Ready where
  outputCancel : Bool := false
  timer : Bool := false
  wait : Bool := false
  deriving Repr, DecidableEq

def choose (token : Signal) (r : Ready) : Option Winner :=
  if token = .set ∨ r.outputCancel then some .cancelled
  else if r.timer then some .timeout
  else if r.wait then some .exited
  else none

inductive Phase where
  | attaching | outer | attached | watching
  | selected (winner : Winner)
  | output (winner : Winner) (reaped : Bool)
  | joined (winner : Winner) (reaped clean : Bool)
  | settled (winner : Winner) (reaped clean : Bool)
  deriving Repr, DecidableEq, BEq

def Phase.winner : Phase → Option Winner
  | .selected w | .output w _ | .joined w _ _ | .settled w _ _ => some w
  | _ => none

def Phase.guards : Phase → Bool × Bool × Bool
  | .attaching | .outer | .attached => (true, true, false)
  | .watching | .selected _ => (true, true, true)
  | .output .. => (true, false, true)
  | .joined .. => (true, false, false)
  | .settled .. => (false, false, false)

-- The admission projection consumes the permit at spawn. Keep the
-- remaining critical section here until each real guard is dropped.
def Phase.locks (p : Phase) : Bool × Bool :=
  (p == .attaching || p == .outer, p == .attaching)

def blocks (p : Phase) : Action → Bool
  | .publish .external | .read _ .externalLock => p.locks.1
  | .publish .token => p.locks.2
  | _ => false

structure State where
  gates : SharedAdmission.State
  phase : Phase := .attaching
  waiting : Bool := true

def start (d i : Nat) (actions : List Action) : Option State := do
  let gates ← SharedAdmission.run d {} (actions ++ [.read i .spawn])
  return { gates }

def State.request (s : State) : Request :=
  let stage := match s.phase with
    | .settled .. => ProcessOwnedDrain.Stage.settled
    | .output .. | .joined .. => .output
    | _ => .running
  ⟨stage, s.waiting⟩

-- Evidence for this request only. A supervisor error can coexist with
-- proof of reap. A failed collector can still have joined.
def Phase.evidence : Phase → Bool × Bool
  | .settled _ reap clean | .joined _ reap clean => (reap, clean)
  | .output _ reap => (reap, false)
  | _ => (false, false)

def State.report (s : State) : Bool × Bool :=
  if s.phase.guards.1 || s.phase.guards.2.1 || s.phase.guards.2.2 then (false, false)
  else s.phase.evidence

inductive Change where
  | releaseToken | releaseExternal | watch
  | poll (ready : Ready)
  | finishProcess (reaped : Bool)
  | finishOutput (clean : Bool)
  | finishTask
  deriving Repr, DecidableEq

def next (token : Signal) : Phase → Change → Option Phase
  | .attaching, .releaseToken => some .outer
  | .outer, .releaseExternal => some .attached
  | .attached, .watch => some .watching
  | .watching, .poll r => some ((choose token r).map Phase.selected |>.getD .watching)
  | .selected w, .finishProcess reap => some (.output w reap)
  | .output w reap, .finishOutput clean => some (.joined w reap clean)
  | .joined w reap clean, .finishTask => some (.settled w reap clean)
  | _, _ => none

inductive Event where
  | shared (action : Action)
  | child (change : Change)
  | detach
  deriving Repr, DecidableEq

def step (d : Nat) (s : State) : Event → Option State
  | .shared a => if blocks s.phase a then none else
    (SharedAdmission.step d s.gates a).map fun gates => { s with gates }
  | .child c => (next s.gates.token s.phase c).map fun p => { s with phase := p }
  | .detach => some { s with waiting := false }

def run (d : Nat) (s : State) : List Event → Option State
  | [] => some s
  | e :: rest => (step d s e).bind fun t => run d t rest

def project : List Event → List Action
  | [] => []
  | .shared a :: rest => a :: project rest
  | _ :: rest => project rest

end HoiminOracle.ChildLifecycle
