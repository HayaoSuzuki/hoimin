import HoiminOracle.EnvironmentRetryBounds
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.EnvironmentDisposal.Batch.ITF

open Lean (Json toJson)
open TransitionTrace

private structure Snapshot extends Retry.Model 2 where
  cutoffs : Fin 2 → Nat := fun _ => 0
  grants : Nat := 0
  localSteps : Nat := 0
  detached : Bool := false
  observed : Bool := false
  polls : Nat := 0
  timeouts : Nat := 0
  last : Fin 2 → Option Issue := fun _ => some .deferred

private def failed : Outcome := ⟨.exit 75, true⟩

-- Quint distinguishes five post-launch observations. An incomplete
-- receipt retains only its output class in this projection.
private def commands : List (Command 2) :=
  [.acquire, .reap, .drain, .leave, .observe, .submit true, .poll, .ownerTimeout] ++
  ([0, 1] : List (Fin 2)).flatMap fun i =>
    [.cutoff i, .reject i, .launch i, .finish i ⟨.exit 0, true⟩, .finish i failed,
     .loseReceipt i, .finish i ⟨.timeout, true⟩, .finish i ⟨.exit 75, false⟩]

private def advance (s : Snapshot) (event : Retry.Event 2) : Option Snapshot := do
  let model ← Retry.advance s.toModel event
  let .batch c := event | return { s with toModel := model }
  -- Once observed is sticky, an idle observation and leaving the lock
  -- have identical rows and successor states. Use leave for both.
  guard (!(s.observed && c == .observe))
  return {
    toModel := model
    cutoffs := fun i => s.cutoffs i + if c == .cutoff i then 1 else 0
    grants := s.grants + (c == .submit true).toNat
    localSteps := s.localSteps + (Bounds.localStep c).toNat
    polls := s.polls + if c == .poll then 1 else 0
    timeouts := s.timeouts + if c == .ownerTimeout then 1 else 0
    last := if c == .poll || c == .ownerTimeout then snapshot s.pool else s.last
    detached := s.detached || (c == .leave && busy s.pool) || c == .ownerTimeout
    observed := s.observed || c == .observe }

private def phase : State → String
  | .owed => "Owed"
  | .registered => "Registered"
  | .rejected => "Rejected"
  | .running => "Running"
  | .lost => "Unknown"
  | .terminal ⟨_, false⟩ => "Incomplete"
  | .terminal ⟨.exit 0, true⟩ => "Removed"
  | .terminal ⟨.exit _, true⟩ => "Failed"
  | .terminal ⟨.timeout, true⟩ => "TimedOut"
  | .terminal _ => "Unknown"

private def reported : Option Issue → String
  | none => "Removed"
  | some .deferred => "Owed"
  | some .awaitingReceipt => "Awaiting"
  | some .preSpawnFailure => "Rejected"
  | some .missingReceipt => "Unknown"
  | some (.failed _) => "Failed"
  | some (.unconfirmed o) => phase (.terminal o)

private def slot (s : Snapshot) (i : Fin 2) : Json :=
  let x := s.pool.slots i
  let total := s.cutoffs i + held x
  let error := x == .rejected || (started x == 1 && x != .running && (observe x).isSome)
  Json.mkObj [("phase", tag (phase x)), ("registrations", number total),
    ("launches", number (started x)), ("failed", toJson error)]

private def row (index : Nat) (s : Snapshot) : Json :=
  let p := s.pool
  let slots := Json.mkObj [("#map", toJson [[number 0, slot s 0], [number 1, slot s 1]])]
  let last := Json.mkObj [("#map", toJson [[number 0, tag (reported (s.last 0))],
    [number 1, tag (reported (s.last 1))]])]
  let fields := Json.mkObj [
    ("polls", number s.polls), ("timeouts", number s.timeouts), ("last", last),
    ("sealed", toJson p.sealed), ("reaped", toJson p.reaped), ("drained", toJson p.drained),
    ("lostReap", toJson s.lostReap), ("lostOutput", toJson s.lostOutput),
    ("owner", toJson (p.owner != .absent)), ("batches", number (if p.owner == .spent then 1 else 0)),
    ("slots", slots), ("unsafe", toJson false), ("detached", toJson s.detached),
    ("observed", toJson s.observed), ("cutoffs", number (s.cutoffs 0 + s.cutoffs 1)),
    ("grants", number s.grants), ("localSteps", number s.localSteps)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def trace : EnvironmentTrace Snapshot (Retry.Event 2) :=
  { start := {}, commands := commands.map .batch ++ [.loseReap, .loseOutput], advance, row }

private def detects (path : List (Command 2)) (count : Nat)
    (corrupt : Snapshot → Command 2 → Snapshot → Option Snapshot) : Bool :=
  trace.detects (path.map .batch) count fun s e t =>
    match e with
    | .batch c => corrupt s c t
    | _ => none

def lossPath (loss : Retry.Event 2) : List (Retry.Event 2) :=
  let first : List (Command 2) :=
    [.acquire, .reap, .drain, .submit true, .launch 0, .finish 0 failed]
  let rest : List (Command 2) :=
    [.cutoff 1, .observe, .acquire, .poll, .poll, .leave, .acquire, .leave]
  first.map .batch ++ [loss] ++ rest.map .batch

private def detectsLoss (loss : Retry.Event 2) : Bool :=
  trace.detects (lossPath loss) 3 fun _ e t =>
    match e with
    | .batch .observe => some { t with lostReap := false, lostOutput := false }
    | .batch .acquire =>
      if Retry.intact t.toModel then none
      else some { t with pool := { t.pool with slots := fun _ => .registered } }
    | _ => none

private def partialRetry : List (Command 2) :=
  [.acquire, .reap, .drain, .submit true, .launch 1, .finish 1 failed, .cutoff 0, .leave,
   .acquire, .submit true, .leave, .launch 0, .finish 0 ⟨.exit 0, true⟩, .acquire, .observe]

private def rejection : List (Command 2) :=
  [.acquire, .reap, .drain, .submit true, .reject 0, .cutoff 1, .leave,
   .acquire, .submit true, .cutoff 1, .leave, .acquire, .submit true, .reject 1, .observe]

private def polls : List (Command 2) :=
  [.acquire, .reap, .drain, .submit true, .poll, .launch 0, .poll, .finish 0 failed,
   .poll, .launch 1, .poll, .loseReceipt 1, .poll, .poll, .observe]

private def handoff : List (Command 2) :=
  [.acquire, .reap, .drain, .submit true, .launch 0, .finish 0 failed, .ownerTimeout,
   .acquire, .ownerTimeout, .cutoff 1, .acquire, .submit true, .launch 1,
   .finish 1 ⟨.exit 0, true⟩, .observe]

private def detectsRetryErrors : Bool :=
  detects partialRetry 4 fun s c t =>
    match c with
    | .cutoff _ => some { t with pool := { t.pool with owner := .ready } }
    | .submit _ =>
      if s.cutoffs 0 == 0 then none
      else some { t with pool := { t.pool with slots := fun _ => .registered } }
    | .leave => if busy s.pool then some { t with detached := false } else none
    | .observe => some { t with cutoffs := fun _ => 0 }
    | _ => none

private def detectsCountErrors : Bool :=
  detects rejection 5 fun _ c t =>
    match c with
    | .submit _ => some { t with grants := t.grants + 1 }
    | .reject _ => some { t with localSteps := t.localSteps + 1 }
    | _ => none

private def detectsRejectionErrors : Bool :=
  detects rejection 5 fun s c t =>
    let replace := fun (i : Fin 2) (x : State) =>
      some { t with pool := { t.pool with slots := fun j => if j == i then x else t.pool.slots j } }
    match c with
    | .reject i => replace i .lost
    | .submit _ => if s.cutoffs 1 > 0 then replace 0 .registered else none
    | .observe => replace 1 .owed
    | _ => none

private def detectsPollErrors : Bool :=
  detects polls 6 fun s c t =>
    if c != .poll then none else
    match t.polls with
    | 1 => some { t with last := fun _ => some .missingReceipt }
    | 2 => some { t with pool := { t.pool with owner := .ready } }
    | 3 => some { t with last := fun i => t.last (1 - i) }
    | 4 => some { t with last := fun i => if i == 1 then none else t.last i }
    | 5 => some { t with last := s.last }
    | _ => some s

def sensitivity : Bool :=
  detectsRetryErrors && detectsCountErrors && detectsRejectionErrors && detectsPollErrors &&
  detectsLoss .loseReap && detectsLoss .loseOutput &&
  detects handoff 4 fun s c t =>
    match c with
    | .ownerTimeout =>
      if s.pool.owner == .spent then
        some { t with pool := { t.pool with slots := fun i => if i == 1 then .owed else t.pool.slots i } }
      else some { t with pool := { t.pool with owner := .ready } }
    | .cutoff _ => some { t with last := snapshot t.pool }
    | .submit _ => if s.timeouts > 0 then some { t with cutoffs := fun _ => 0 } else none
    | _ => none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_disposal"
    [("partialRetryStep_0", partialRetry.map .batch), ("rejectionStep_0", rejection.map .batch),
     ("pollStep_0", polls.map .batch), ("handoffStep_0", handoff.map .batch),
     ("reapLossStep_0", lossPath .loseReap), ("outputLossStep_0", lossPath .loseOutput)] 15

end HoiminOracle.EnvironmentDisposal.Batch.ITF
