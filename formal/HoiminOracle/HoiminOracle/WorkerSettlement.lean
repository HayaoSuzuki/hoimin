import HoiminOracle.ResultLifecycleModel

namespace HoiminOracle.WorkerSettlement
open ResultLifecycle (Status)

-- A single worker with one loaded candidate. Process completion and the
-- two output acknowledgements are distinct observations.
inductive Outcome | killed | survived | timeout | outOfMemory | processLimit | error
  deriving Repr, DecidableEq

def Outcome.status : Outcome → Status
  | .killed => .killed
  | .survived => .survived
  | .timeout => .timeout
  | .outOfMemory => .outOfMemory
  | .processLimit => .processLimit
  | .error => .error

-- Only conclusive persisted outcomes can provide a synthetic result.
inductive Hit | killed | survived
  deriving Repr, DecidableEq

def Hit.status : Hit → Status
  | .killed => .killed
  | .survived => .survived

def reuse : Option Status → Option Hit
  | some .killed => some .killed
  | some .survived => some .survived
  | _ => none

inductive Result
  | executed (outcome : Outcome) (saved : Bool)
  | notRun
  deriving Repr, DecidableEq

def Result.status : Result → Status
  | .executed o _ => o.status
  | .notRun => .notRun

inductive Phase
  | applying | starting | running
  | persisting (o : Outcome)
  | finishing (o : Outcome)
  | resetting (o : Outcome)
  | reading (o : Outcome)
  | idle (o : Outcome)
  | reuseStart (hit : Hit) (stopped : Bool)
  | reuseFinish (hit : Hit) (stopped : Bool)
  | reused (hit : Hit) (stopped : Bool)
  | drainStart
  | drainFinish (r : Result)
  | settled (r : Result)
  deriving Repr, DecidableEq

inductive Input
  | ack (outcome : Outcome) (readNext : Bool)
  | stop
  | drain
  deriving Repr, DecidableEq

structure Journal where
  starts : Nat := 0
  executions : List Outcome := []
  saves : List Outcome := []
  hits : List Hit := []
  counts : List Status := []
  finishes : List Status := []
  deriving Repr, DecidableEq

def Journal.append (before delta : Journal) : Journal :=
  ⟨before.starts + delta.starts, before.executions ++ delta.executions,
   before.saves ++ delta.saves, before.hits ++ delta.hits, before.counts ++ delta.counts,
   before.finishes ++ delta.finishes⟩

structure Change where
  phase : Phase
  delta : Journal := {}
  deriving Repr, DecidableEq

-- Stop retires pending requests. A pending save has no successful
-- persistence acknowledgement, but its process result still counts.
def stop (session : Bool) : Phase → Change
  | .applying | .starting => { phase := .drainStart }
  | .running => { phase := .drainFinish .notRun }
  | .persisting o =>
    ⟨.drainFinish (.executed o false), { counts := [o.status] }⟩
  | .finishing o => { phase := .drainFinish (.executed o session) }
  | .resetting o | .reading o | .idle o => { phase := .settled (.executed o session) }
  | .reuseStart h _ => { phase := .reuseStart h true }
  | .reuseFinish h _ => { phase := .reuseFinish h true }
  | .reused h _ => { phase := .reused h true }
  | p => { phase := p }

def step (session : Bool) (p : Phase) (e : Input) : Option Change :=
  match p, e with
  | _, .stop => some (stop session p)
  | .applying, .ack .. => some { phase := .starting }
  | .starting, .ack .. => some ⟨.running, { starts := 1 }⟩
  | .running, .ack o _ =>
    if session then some ⟨.persisting o, { executions := [o] }⟩
    else some ⟨.finishing o, { executions := [o], counts := [o.status] }⟩
  | .persisting o, .ack .. =>
    some ⟨.finishing o, { saves := [o], counts := [o.status] }⟩
  | .finishing o, .ack .. =>
    some ⟨.resetting o, { finishes := [o.status] }⟩
  | .resetting o, .ack _ next =>
    some { phase := if next then .reading o else .idle o }
  | .reading o, .ack .. => some { phase := .idle o }
  | .reuseStart h stopped, _ =>
    some ⟨.reuseFinish h stopped, { starts := 1 }⟩
  | .reuseFinish h stopped, _ =>
    some ⟨.reused h stopped, { counts := [h.status], finishes := [h.status] }⟩
  | .drainStart, _ => some ⟨.drainFinish .notRun, { starts := 1 }⟩
  | .drainFinish .notRun, _ =>
    some ⟨.settled .notRun, { counts := [.notRun], finishes := [.notRun] }⟩
  | .drainFinish (.executed o saved), .drain =>
    some ⟨.settled (.executed o saved), { finishes := [o.status] }⟩
  | _, _ => none

def executed (o : Outcome) (saved finished : Bool) : Journal :=
  { starts := 1, executions := [o], saves := if saved then [o] else [],
    counts := [o.status], finishes := if finished then [o.status] else [] }

def Phase.expected (session : Bool) : Phase → Journal
  | .reuseStart h _ => { hits := [h] }
  | .reuseFinish h _ => { starts := 1, hits := [h] }
  | .reused h _ => { starts := 1, hits := [h], counts := [h.status], finishes := [h.status] }
  | .applying | .starting | .drainStart => {}
  | .running | .drainFinish .notRun => { starts := 1 }
  | .persisting o => { starts := 1, executions := [o] }
  | .finishing o => executed o session false
  | .resetting o | .reading o | .idle o => executed o session true
  | .drainFinish (.executed o saved) => executed o saved false
  | .settled (.executed o saved) => executed o saved true
  | .settled .notRun => { starts := 1, counts := [.notRun], finishes := [.notRun] }

def Phase.valid (session : Bool) : Phase → Prop
  | .persisting _ | .reuseStart .. | .reuseFinish .. | .reused .. => session = true
  | .drainFinish (.executed _ saved) | .settled (.executed _ saved) =>
    saved = true → session = true
  | _ => True

inductive Path (session : Bool) : Phase → Journal → Prop
  | start : Path session .applying {}
  | seeded (h : Hit) : session = true → Path session (.reuseStart h false) { hits := [h] }
  | next {p j e c} :
    Path session p j → step session p e = some c →
      Path session c.phase (j.append c.delta)

end HoiminOracle.WorkerSettlement
