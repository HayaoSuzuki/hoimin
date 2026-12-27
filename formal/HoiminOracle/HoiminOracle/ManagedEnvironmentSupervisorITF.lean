import HoiminOracle.ManagedEnvironmentSupervisor
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.Contention.Supervisor.ITF

open Lean (Json toJson)
open TransitionTrace
open DispatchRegistration (Ticket Frame)
open EnvironmentDisposal

inductive Event where
  | Init | Cancel | Detach | Peer | Return | Release | Seal | Read
  | Funded | Expired | ReapLoss | OutputLoss | Success | Cutoff
  deriving Repr, DecidableEq

inductive Stage where
  | Working | Sealed | Sampled | Retry | Submitted | Reported
  deriving Repr, DecidableEq

-- Both creates have succeeded. Reconstruct the actual reservations,
-- including the peer's receipt and the cancelled test's quarantine.
private def initial : Contention.State 2 :=
  (Contention.run Fin.val {} acquireBoth).get (by decide)

structure Model where
  jobs : Contention.State 2 := initial
  cancelled : Bool := false
  target : Ticket := .owned true .queued
  stage : Stage := .Working
  event : Event := .Init
  first : Frame := Drain.frame []
  reapLost : Bool := false
  outputLost : Bool := false
  evidence : Bool × Bool := (false, false)
  reports : Nat := 0
  batch : Batch.Registry 2 := EnvironmentHandoff.start 2

private def live (s : Model) := decide (s.target = owner true)

private def current (s : Model) : Frame :=
  view s.jobs (live s) [.owned false (.finished false (!s.reapLost) (!s.outputLost))]

private def counts (s : Model) : Nat :=
  (current s).counts.tasks + ((List.finRange 2).filter fun i =>
    s.batch.slots i == .registered).length

private def decidePoll (s : Model) (funded : Bool) : Option Model := do
  guard (s.stage == .Sampled)
  let f := current s
  let r : Drain.Reads := ⟨s.first, f, f, f, f⟩
  let poll := Drain.observe r
  let t := { s with evidence := poll.evidence }
  if !poll.settled && funded then return { t with stage := .Retry }
  if let some drained := Drain.authorize 2 (snapshot 2 s.jobs) r 0 funded.toNat then
    guard (EnvironmentHandoff.ids 2 drained == [0, 1])
    if Batch.pending s.batch then
      let b ← Batch.next s.batch (.submit true)
      return { t with stage := .Submitted, batch := b }
  return { t with stage := .Reported, reports := s.reports + 1 }

-- Both tasks cross the same clock boundary. The per-command admission
-- rule selects a real batch command. Renewal preserves the slot table.
private def finish (s : Model) (ok : Bool) : Option Model := do
  guard (s.stage == .Submitted)
  let request : CleanupAdmission.Request Unit := ⟨(), ⟨1, 1⟩, 0⟩
  let decision := CleanupAdmission.classify (CleanupAdmission.refresh request 1)
    (fun _ => if ok then 0 else 1) true true
  let children := (List.finRange 2).flatMap fun i =>
    [CleanupAdmission.command i decision] ++
      (if decision == .launch then [.finish i ⟨.exit 0, true⟩] else [])
  let b ← Batch.execute s.batch (children ++ [.leave, .acquire])
  guard (!Batch.busy b)
  -- finish_shutdown sees a busy first load on cutoff and a fresh idle
  -- sample after successful cleanup.
  let guards := if ok then [owner false, owner false] else [Ticket.submitted, .submitted]
  let f := Drain.frame ((current s).tickets ++ guards)
  let report := Drain.observe (Drain.repeatPoll f)
  return { s with
    stage := .Reported, batch := b, reports := s.reports + 1, evidence := report.evidence }

private def step (s : Model) (e : Event) : Option Model := do
  let s := { s with event := e }
  match e with
  | .Init => none
  | .Cancel =>
    guard (!s.cancelled)
    return { s with cancelled := true }
  | .Detach =>
    guard s.cancelled
    let jobs ← Contention.next Fin.val s.jobs (.act 0 .leave)
    let target ← DispatchRegistration.next s.target .drop
    return { s with jobs, target }
  | .Peer =>
    guard s.cancelled
    let jobs ← Contention.run Fin.val s.jobs finishPeer
    return { s with jobs }
  | .Return =>
    guard (s.target == .owned false .queued)
    let prepared ← DispatchRegistration.next s.target (.inner .prepare)
    let target ← DispatchRegistration.next prepared (.inner .finish)
    let jobs ← Contention.run Fin.val s.jobs returnCancelled
    return { s with jobs, target }
  | .Release =>
    let target ← DispatchRegistration.next s.target (.inner .dispose)
    return { s with target }
  | .ReapLoss | .OutputLoss =>
    guard (active s.jobs == 0 && s.stage == .Working)
    if e == .ReapLoss then
      guard (!s.reapLost)
      return { s with reapLost := true }
    guard (!s.outputLost)
    return { s with outputLost := true }
  | .Seal =>
    guard (active s.jobs == 0)
    let jobs ← Contention.next Fin.val s.jobs .close
    return { s with jobs, stage := .Sealed }
  | .Read =>
    guard (s.jobs.sealed && s.reports < 3 &&
      [Stage.Sealed, .Retry, .Reported].contains s.stage)
    return { s with first := current s, stage := .Sampled, evidence := (false, false) }
  | .Funded | .Expired => decidePoll s (e == .Funded)
  | .Success | .Cutoff => finish s (e == .Success)

private def targetName (s : Model) : String :=
  if !s.cancelled then "Held"
  else if (s.jobs.jobs 0).waiting then "Cancelled"
  else if (s.jobs.jobs 0).active then "Detached"
  else "Returned"

private def eventName : Event → String
  | .Init => "Init" | .Cancel => "Cancel" | .Detach => "Detach" | .Peer => "Peer"
  | .Return => "Return" | .Release => "Release" | .Seal => "Seal" | .Read => "Read"
  | .Funded => "Funded" | .Expired => "Expired" | .Success => "Success"
  | .ReapLoss => "ReapLoss" | .OutputLoss => "OutputLoss" | .Cutoff => "Cutoff"

private def stageName : Stage → String
  | .Working => "Working" | .Sealed => "Sealed" | .Sampled => "Sampled" | .Retry => "Retry"
  | .Submitted => "Submitted" | .Reported => "Reported"

private def row (index : Nat) (s : Model) : Json :=
  let starts := (List.finRange 2).map fun i => [number i.val, number (started (s.batch.slots i))]
  let fields := Json.mkObj [
    ("index", number index), ("event", tag (eventName s.event)),
    ("target", tag (targetName s)), ("peer", toJson (s.jobs.jobs 1).active),
    ("requests", number (active s.jobs)), ("owner", toJson (live s)), ("active", number (counts s)),
    ("phase", tag (stageName s.stage)), ("sample", number s.first.counts.tasks),
    ("reports", number s.reports), ("reapLost", toJson s.reapLost), ("outputLost", toJson s.outputLost),
    ("reaped", toJson s.evidence.1), ("joined", toJson s.evidence.2),
    ("starts", Json.mkObj [("#map", toJson starts)])]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def trace : EnvironmentTrace Model Event := {
  start := {}, advance := step, row
  commands := [.Cancel, .Detach, .Peer, .Return, .Release, .Seal, .Read, .Funded,
    .Expired, .ReapLoss, .OutputLoss, .Success, .Cutoff] }

open Supervisor.ITF.Event

private def detachFirst := [Cancel, Detach, Return, Peer]
private def peerFirst := [Cancel, Peer, Detach, Return]
private def overlap := [Cancel, Detach, Peer, Return]
private def retry := [Read, Funded, Success, Read, Funded]
private def late := [Seal, Read, Release, Funded] ++ retry ++ [Read, Funded]
private def retryRelease := [Seal, Read, Funded, Release] ++ retry ++ [Read, Funded]
private def loss := [Seal, Read, Release, Funded, Read, Funded, Read, Funded, Read, Expired]

private def schedules : List (String × List Event) :=
  let early := [Seal, Release, Read, Funded, Success, Read, Funded, Read, Funded]
  let earlyExpired := [Seal, Release, Read, Expired] ++ retry
  let lateExpired := [Seal, Read, Release, Expired] ++ retry
  [("earlyStep_0", detachFirst ++ early), ("lateStep_0", detachFirst ++ late),
   ("earlyExpiredStep_0", detachFirst ++ earlyExpired),
   ("lateExpiredStep_0", detachFirst ++ lateExpired),
   ("peerEarlyStep_0", peerFirst ++ early), ("peerLateStep_0", peerFirst ++ late),
   ("peerEarlyExpiredStep_0", peerFirst ++ earlyExpired),
   ("peerLateExpiredStep_0", peerFirst ++ lateExpired),
   ("heldStep_0", overlap ++ [Seal, Read, Funded, Read, Expired, Release] ++ retry),
   ("retryReleaseStep_0", detachFirst ++ retryRelease),
   ("retryExpiredStep_0", peerFirst ++ [Seal, Read, Funded, Release, Read, Expired] ++ retry),
   ("reenterStep_0", overlap ++ [Seal, Read, Expired, Read, Funded, Read, Release, Expired,
       Read, Funded, Success]),
   ("cutoffStep_0", overlap ++ [Seal, Read, Release, Funded, Read, Funded, Cutoff] ++ retry),
   ("reapStep_0", detachFirst ++ [ReapLoss] ++ loss),
   ("outputStep_0", peerFirst ++ [OutputLoss] ++ loss),
   ("bothStep_0", overlap ++ [ReapLoss, OutputLoss] ++ loss)]

def sensitivity : Bool :=
  (trace.detects (detachFirst ++ late) 1 fun _ e t =>
    if e == Return then some { t with target := owner false } else none) &&
  (trace.detects (peerFirst ++ late) 1 fun _ _ t =>
    if t.stage == .Retry then some { t with stage := .Submitted } else none) &&
  (trace.detects (detachFirst ++ retryRelease) 1 fun _ e t =>
    if e == Release then some { t with first := current t } else none) &&
  (trace.detects (detachFirst ++ [ReapLoss] ++ loss) 2 fun _ e t =>
    if e == Funded && t.stage == .Reported then some { t with evidence := (true, true) } else none) &&
  trace.detects (detachFirst ++ late) 1 fun _ e t =>
    if e == Success then some { t with batch := EnvironmentHandoff.start 2 } else none

-- Reproduce the counterexample by projecting out the supervisor only
-- for the decision. Retain the actual sampled count in the ITF row.
private def requestsOnly : Option Json := do
  let mut s := trace.start
  let mut rows := #[row 0 s]
  for e in detachFirst ++ [Seal, Read] do
    s ← step s e
    rows := rows.push (row rows.size s)
  let correct ← step s Funded
  let broken ← step { s with first := frame s.jobs } Funded
  guard (correct.stage == .Retry && broken.stage == .Submitted)
  rows := rows.push (row rows.size { broken with first := s.first })
  guard (!(trace.replay rows (rows.size - 1)).isOk)
  return Json.mkObj [("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "violation")]),
    ("vars", toJson ["s"]), ("states", .arr rows)]

def check (dir : System.FilePath) : IO UInt32 := do
  let index := dir / "environment_supervisor.json"
  let config ← IO.ofExcept (Json.parse (← IO.FS.readFile index))
  let limit ← IO.ofExcept (config.getObjValAs? Nat "maxSteps")
  unless schedules.all (fun (_, path) => path.length ≤ limit) do
    throw (IO.userError s!"{index}: step limit would truncate a required schedule")
  let file := dir / ".." / "counterexamples" / "environment_supervisor_requestsOnlyStep.itf.json"
  let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
  unless requestsOnly == some doc do throw (IO.userError s!"{file}: wrong requests-only violation")
  trace.check dir "environment_supervisor" schedules limit (sampleLimit := limit)

end HoiminOracle.ManagedEnvironment.Contention.Supervisor.ITF
