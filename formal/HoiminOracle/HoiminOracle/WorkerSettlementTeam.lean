import HoiminOracle.WorkerSettlement

namespace HoiminOracle.WorkerSettlement.Team

structure Worker where
  phase : Phase := .applying
  log : Journal := {}
  deriving Repr, DecidableEq

def Worker.withdraw (session : Bool) (w : Worker) : Worker :=
  let c := stop session w.phase
  ⟨c.phase, w.log.append c.delta⟩

def Worker.closed (w : Worker) : Bool :=
  match w.phase with
  | .idle _ | .settled _ | .reused .. => true
  | _ => false

def Worker.stage (w : Worker) : Nat :=
  match w.phase with
  | .applying => 0
  | .starting => 1
  | .running => 2
  | .persisting _ => 3
  | .finishing _ => 4
  | .resetting _ => 5
  | .reading _ => 6
  | _ => 7

-- A successful local transition changes exactly one worker.
def update (session : Bool) (e : Input) : List Worker → Nat → Option (List Worker)
  | [], _ => none
  | w :: ws, 0 => do
    let c ← step session w.phase e
    return ⟨c.phase, w.log.append c.delta⟩ :: ws
  | w :: ws, n+1 => (update session e ws n).map (w :: ·)

inductive Mode
  | active | draining | verify | cleanup | report | closeSession | done | diagnostic | eof
  deriving Repr, DecidableEq

inductive Cause | cancel | deadline | disk
  deriving Repr, DecidableEq

inductive Probe | identity | worker | wrong
  deriving Repr, DecidableEq

inductive Command
  | ack (worker : Nat) (outcome : Outcome)
  | stop (reason : Cause)
  | drain (worker : Nat)
  | global
  | probe (kind : Probe) (worker : Nat)
  deriving Repr, DecidableEq

structure State where
  workers : List Worker
  mode : Mode := .active
  exhausted : Bool := false
  cause : Option Cause := none
  deriving Repr, DecidableEq

def initial (jobs : Nat) : State := { workers := List.replicate jobs {} }

-- Workers are initially loaded in candidate sequence order. Acknowledged
-- results are skipped even if a reset or EOF read is still outstanding.
def queue (ws : List Worker) : List Nat :=
  (List.range ws.length).filter fun i => ws[i]?.any fun w => !w.closed

def afterDrain (s : State) (ws : List Worker) : State :=
  { s with workers := ws
           mode := if ws.all Worker.closed then
             (if s.exhausted then .verify else .eof) else .draining }

def withdraw (session : Bool) (s : State) : State :=
  afterDrain s (s.workers.map (Worker.withdraw session))

def normal (session : Bool) (s : State) (n : Nat) (o : Outcome) : Option State := do
  let w ← s.workers[n]?
  let canRead := !s.exhausted && !(s.workers.any (fun x => x.stage == 6))
  let ws ← update session (.ack o canRead) s.workers n
  return { s with workers := ws, exhausted := s.exhausted || w.stage == 6
                  mode := if ws.all Worker.closed then .verify else .active }

def allowed (w : Worker) : Probe → Bool
  | .identity => w.stage == 3
  | .worker => [0,2,3,5,6].contains w.stage
  | .wrong => w.stage != 7

-- Disk diagnostics are acknowledged before any pending saves are
-- counted. A measurement during cleanup can still escalate the cause.
def transition (session : Bool) (s : State) (cmd : Command) : Option State :=
  match s.mode, cmd with
  | .active, .ack n o => normal session s n o
  | .active, .stop cause =>
    let t := { s with cause := some cause }
    if cause == .disk then some { t with mode := .diagnostic }
    else some (withdraw session t)
  | .active, .probe k n => do
    let w ← s.workers[n]?
    guard (allowed w k)
    return s
  | .draining, .drain n => do
    guard ((queue s.workers).head? == some n)
    let ws ← update session .drain s.workers n
    return afterDrain s ws
  | .diagnostic, .global => some (withdraw session s)
  | .eof, .global => some { s with exhausted := true, mode := .verify }
  | .verify, .global => some { s with mode := .cleanup }
  | .cleanup, .stop reason =>
    if reason != .disk || s.cause == some .disk then none
    else some { s with cause := if s.cause == some .cancel then s.cause else some .disk }
  | .cleanup, .global => some { s with mode := .report }
  | .report, .global => some { s with mode := if session then .closeSession else .done }
  | .closeSession, .global => some { s with mode := .done }
  | _, _ => none

inductive Reached (session : Bool) (jobs : Nat) : State → Prop
  | start : Reached session jobs (initial jobs)
  | next {s t cmd} : Reached session jobs s → transition session s cmd = some t →
    Reached session jobs t

end HoiminOracle.WorkerSettlement.Team
