import HoiminOracle.WorkerSettlementRecoveryStops

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt

-- Follow recovery up to the cleanup request. From that point Late.execute
-- handles any further stops. A disk diagnostic remembers where to resume.
inductive Source | original | replacement | delivery | verification
  deriving Repr, DecidableEq

-- A delivery error during the drain leaves the earlier generic failure
-- pending. Its payload can resurface when the disk diagnostic succeeds.
-- Some false denotes the original failure, some true a replacement failure.
inductive Stage
  | drain (more : Nat) (reissued : Bool)
  | notice (reason : Source) (broken : Bool) (saved : Option Bool)
  | verify (broken : Bool) (saved : Option Bool)
  | diskDrain (more : Nat) (reissued : Bool)
  | diskFinal (broken : Bool) (saved : Option Bool)
  | cleanup (broken : Bool)
  deriving Repr, DecidableEq

structure State where
  stage : Stage
  disk : Bool := false
  cancelled : Bool := false
  deriving Repr, DecidableEq

inductive Event | stop (cause : Team.Cause) | reply (input : Input)
  deriving Repr, DecidableEq

def reason (reissued : Bool) : Source := if reissued then .replacement else .original

def outputs (reissued : Bool) : Nat → Stage
  | 0 => .notice (reason reissued) false none
  | n+1 => .drain n reissued

def initial (kind : Failure.Kind) (n : Nat) : State :=
  { stage := match kind with
    | .effect => outputs false n
    | .delivery => .notice .delivery true none }

def Stage.pending : Stage → Nat
  | .drain n _ | .diskDrain n _ => n+1
  | _ => 0

def Stage.protected : Stage → Bool
  | .diskDrain .. | .diskFinal .. => true
  | _ => false

def Stage.broken : Stage → Bool
  | .notice _ b _ | .verify b _ | .diskFinal b _ | .cleanup b => b
  | _ => false

def State.exitCode (s : State) : Nat := if s.cancelled then 130 else 2

def newDisk (s : State) (c : Team.Cause) : Bool := !s.disk && c == .disk

def interrupt (first : Bool) : Stage → Option Stage
  | .drain n r => some (if first then .diskDrain n r else .drain n r)
  | .notice _ b saved | .verify b saved =>
    some (if first then .diskFinal b saved else .verify b saved)
  | .diskDrain n r => some (.diskDrain n r)
  | .diskFinal b saved => some (.diskFinal b saved)
  | .cleanup _ => none

def respond : Stage → Input → Option Stage
  | .drain n r, .ack => some (outputs r n)
  | .drain n _, .fail => some (.drain n true)
  | .drain _ r, .delivery => some (.notice .delivery true (some r))
  | .notice _ b _, .ack | .notice _ b _, .fail | .verify b _, .ack => some (.cleanup b)
  | .verify b saved, .fail => some (.notice .verification b saved)
  | .diskDrain n r, .ack => some (.drain n r)
  | .diskDrain .., .fail => some (.cleanup false)
  | .diskFinal b none, .ack => some (.verify b none)
  | .diskFinal b (some r), .ack => some (.notice (reason r) b none)
  | .diskFinal b _, .fail => some (.cleanup b)
  | .notice .., .delivery | .diskDrain .., .delivery | .diskFinal .., .delivery =>
    some (.cleanup true)
  | _, _ => none

def step (s : State) : Event → Option State
  | .stop c => (interrupt (newDisk s c) s.stage).map fun t =>
    { stage := t, disk := s.disk || c == .disk, cancelled := s.cancelled || c == .cancel }
  | .reply e => (respond s.stage e).map fun t => { s with stage := t }

def run : State → List Event → Option State
  | s, [] => some s
  | s, e :: es => (step s e).bind (fun t => run t es)

def consumed : Stage → Event → Nat
  | .drain .., .reply .ack => 1
  | _, _ => 0

def discarded : Stage → Event → Nat
  | .drain n _, .reply .delivery | .diskDrain n _, .reply .delivery
  | .diskDrain n _, .reply .fail => n+1
  | _, _ => 0

def tally (f : State → Event → Nat) : State → List Event → Nat
  | _, [] => 0
  | s, e :: es => f s e + (step s e).elim 0 (fun t => tally f t es)

def replies : List Event → Nat
  | [] => 0
  | .stop _ :: es => replies es
  | .reply _ :: es => 1 + replies es

end HoiminOracle.WorkerSettlement.Recovery.Interrupt
