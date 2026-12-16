import HoiminOracle.WorkerSettlementStream
import HoiminOracle.WorkerSettlementLifecycle

namespace HoiminOracle.WorkerSettlement.Resume
open ResultLifecycle (Status)

inductive Mode
  | lookup | apply | output | next | diagnostic | cleanup | report | closeSession | done
  deriving Repr, DecidableEq

-- Keep the accepted row separate from the journal. A cancelled lookup
-- never accepted a row, even if a late callback carries a cache hit.
inductive Source
  | unknown
  | miss (row : Option Status)
  | hit (h : Hit)
  | cancelled (h : Option Hit)
  | effect (h : Hit)
  | delivery (h : Hit)
  deriving Repr, DecidableEq

def Source.late : Source → Option Bool
  | .cancelled _ => some true
  | .effect _ | .delivery _ => some false
  | _ => none

structure State where
  mode : Mode := .lookup
  source : Source := .unknown
  worker : Team.Worker := {}
  lateChecked : Bool := false
  deriving Repr, DecidableEq

inductive Command
  | reply (row : Option Status) (identityOk : Bool)
  | ack | cancel | fail (delivery : Bool) | late
  deriving Repr, DecidableEq

inductive Verdict | init | accepted | identity | retired | duplicate
  deriving Repr, DecidableEq

def acknowledge (s : State) : Option State :=
  match s.mode with
  | .output => do
    let c ← step true s.worker.phase .drain
    let w : Team.Worker := ⟨c.phase, s.worker.log.append c.delta⟩
    let mode := if !w.closed then Mode.output else
      match s.source with
      | .effect _ => .diagnostic
      | _ => .next
    return { s with worker := w, mode }
  | .diagnostic => some { s with mode := .cleanup }
  | .cleanup =>
    let mode := match s.source with
      | .delivery _ => Mode.done
      | _ => .report
    some { s with mode }
  | .report => some { s with mode := .closeSession }
  | .closeSession => some { s with mode := .done }
  | _ => none

def replaceOutput (s : State) (source : Source) : State :=
  { s with mode := .output, source, worker := s.worker.withdraw true }

def transition (s : State) (e : Command) : Option (State × Verdict) :=
  match e, s.mode, s.source with
  | .reply none false, .lookup, _ => none
  | .reply (some _) false, .lookup, _ => some (s, .identity)
  | .reply row true, .lookup, _ =>
    match reuse row with
    | none => some ({ s with mode := .apply, source := .miss row }, .accepted)
    | some h => some ({ s with mode := .output, source := .hit h, worker := Stream.seed h }, .accepted)
  | .ack, _, _ => (acknowledge s).map (·, .accepted)
  | .cancel, .lookup, _ => some (replaceOutput s (.cancelled none), .accepted)
  | .cancel, .output, .hit h => some (replaceOutput s (.cancelled (some h)), .accepted)
  | .fail false, .output, .hit h => some (replaceOutput s (.effect h), .accepted)
  -- Report I/O abandons the outstanding output without acknowledging it.
  | .fail true, .output, .hit h =>
    some ({ s with mode := .diagnostic, source := .delivery h }, .accepted)
  | .late, _, source =>
    if s.lateChecked then none else source.late.map fun retired =>
      ({ s with lateChecked := true }, if retired then .retired else .duplicate)
  | _, _, _ => none

inductive Reached : State → Prop
  | start : Reached {}
  | next {s t e v} : Reached s → transition s e = some (t, v) → Reached t

end HoiminOracle.WorkerSettlement.Resume
