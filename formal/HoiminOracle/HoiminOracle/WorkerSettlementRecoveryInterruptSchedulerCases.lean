import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerProofs
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerGrace
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerFinalWrite
import Lean.Data.Json

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases
open Lean (Json toJson)

inductive Site | persist | start | finish | spool
  deriving Repr, DecidableEq

inductive Trigger | quiet | cancel | disk | afterVerify | afterFinish
  deriving Repr, DecidableEq

structure Case where
  site : Site
  queued : Queue
  trigger : Trigger := .quiet
  issue : Option Issue := none
  deriving Repr

def initialState (site : Site) :=
  match site with
  | .persist => initial .effect 1
  | .spool => Admission.start 1
  | _ => initial .delivery 0

def label : Site → String
  | .persist => "persist"
  | .spool => "spool"
  | .start => "start"
  | .finish => "finish"

def signal : Queue → String
  | none => "none"
  | some .cancel => "cancel"
  | some .deadline => "deadline"
  | some .disk => "disk"

def trigger : Trigger → String
  | .quiet => "quiet"
  | .cancel => "cancel"
  | .disk => "disk"
  | .afterVerify => "after_verify"
  | .afterFinish => "after_finish"

private def request (original : String) : Stage → String
  | .drain .. => "finish"
  | .notice .original .. => original
  | .notice .delivery .. => "report.io"
  | .notice .verification .. => "workspace.original.changed"
  | .notice .replacement .. => "unexpected replacement"
  | .verify .. => "verify"
  | .diskDrain .. | .diskFinal .. => "filesystem.reserve.reached"
  | .cleanup _ => "cleanup"

private def post : Mode → String
  | .cleanupDiagnostic _ .deferred => "workspace.cleanup.deferred"
  | .cleanupDiagnostic _ .failed => "workspace.cleanup.failed"
  | .report .. => "report"
  | .closeSession => "close"
  | .done => "done"
  | _ => "unexpected cleanup stage"

private def row (event request : String) (s : State) (retired : Bool) : Json :=
  .arr #[.str event, .str request, toJson s.exitCode, toJson retired, toJson s.disk]

inductive Change | none | eraseQueue | diskFirst | recheckCancel | loseDelivery | skipVerify | maskMonitor | acknowledgeDeferred
  deriving DecidableEq, Repr

private def choose (change : Change) (q : Queue) (s : State) (p : Poll) : Event :=
  match change with
  | .eraseQueue => select none s p
  | .diskFirst => if p.monitor && !s.disk then .stop .disk else select q s p
  | .recheckCancel => if p.cancel && !s.cancelled then .stop .cancel else select q s p
  | .skipVerify => if p.failed then .reply .ack else select q s p
  | _ => select q s p

-- A rejected save already has an execution and owes one finish output.
-- Failed candidate outputs start with delivery suppressed.
def trace (c : Case) (change : Change := .none) (trial : Option FinalWrite.Trial := none) :
    Except String (Array Json × Nat) := do
  let ordinary := initialState c.site
  let mut s := if change == .loseDelivery && ordinary.stage.broken then
    initialState .persist else ordinary
  let first := match c.site with
    | .persist => "session.commit"
    | .spool => "workspace.size.exceeded"
    | _ => "report.io"
  let mut sent := false
  let mut rows := #[row first (request first s.stage) s false]
  let mut queue := c.queued
  let mut verified := false
  for _ in [:10] do
    if s.stage == .cleanup s.stage.broken then break
    let verify := match s.stage with | .verify .. => true | _ => false
    let p : Poll := {
      monitor := c.trigger == .disk || (c.trigger == .afterVerify && verified) ||
        (c.trigger == .afterFinish && s.stage.pending == 0)
      cancel := c.trigger == .cancel
      failed := verify && (c.trigger == .afterVerify || c.trigger == .afterFinish) }
    let event := if c.site == .spool && change != .maskMonitor then
      Admission.choose queue sent s p else choose change queue s p
    sent := Admission.delivered sent event
    let some next := step s event | throw s!"unexpected event {repr event}"
    let name ← match event with
      | .stop cause => pure (signal (some cause))
      | .reply .ack => pure (if verify then "verified" else "emitted")
      | .reply .fail => pure "workspace.original.changed"
      | _ => throw "unexpected response"
    if event == .reply .fail then verified := true
    let dropped := match event with | .stop _ => !(retains s event) | _ => false
    rows := rows.push (row name (request first next.stage) next dropped)
    s := next
    queue := none
  let .cleanup broken := s.stage | throw "missing cleanup"
  let mut m := Mode.cleanup broken
  let (submitted, missing) ← match trial with
    | some t => do
      unless !broken && t.issue == c.issue do throw "wrong recovery path for delivery trial"
      pure (FinalWrite.sent t, FinalWrite.missing t)
    | none => pure (Finalization.submitted true broken c.issue Finalization.successful,
                    Finalization.pendingReplies true broken c.issue Finalization.successful)
  for input in submitted ++ missing do
    let name ← match m, input with
      | .cleanup _, .defer => pure "workspace.cleanup.deferred"
      | .cleanup _, .fail => pure "workspace.cleanup.failed"
      | .cleanup _, .ack => pure "cleaned"
      | .closeSession, .ack => pure "closed"
      | .closeSession, .fail => pure "session.commit"
      | .cleanupDiagnostic .., .ack | .report .., .ack => pure "emitted"
      | _, _ => throw "unexpected post-cleanup response"
    let some next := Recovery.step true m input | throw "missing final reply"
    rows := rows.push (row name (post next) s false)
    m := next
  unless m == .done do throw "incomplete scheduler trace"
  return (rows, if change == .acknowledgeDeferred then 0 else missing.length)

def serial : List Case :=
  [Site.persist, .start, .finish].flatMap fun site =>
    [⟨site, none, .quiet, none⟩, ⟨site, some .cancel, .quiet, none⟩,
     ⟨site, some .deadline, .quiet, none⟩, ⟨site, some .disk, .quiet, none⟩,
     ⟨site, none, .cancel, none⟩, ⟨site, none, .disk, none⟩,
     ⟨site, some .cancel, .disk, none⟩, ⟨site, some .deadline, .disk, none⟩] ++
    (if site == .persist then [] else
      [⟨site, some .cancel, .afterVerify, some .deferred⟩, ⟨site, some .deadline, .afterVerify, some .deferred⟩])

def fixtures : List Case := serial ++
  [⟨.spool, none, .quiet, none⟩, ⟨.spool, none, .disk, none⟩,
   ⟨.spool, none, .afterFinish, some .deferred⟩,
   ⟨.spool, none, .afterFinish, some .failed⟩]

def sensitivity : IO UInt32 := do
  for change in [Change.eraseQueue, .diskFirst, .recheckCancel, .loseDelivery, .skipVerify, .maskMonitor, .acknowledgeDeferred] do
    let mut detected := false
    for c in fixtures do
      let normal ← IO.ofExcept (trace c)
      if let .ok altered := trace c change then
        if normal != altered then detected := true
    IO.println s!"{repr change} detected={detected}"
    unless detected do return 1
  return 0

-- Hold a serial operation past the grace period or release it after
-- cancellation wins against an already elapsed deadline.
private def boundary (site : Site) (stop : Team.Cause) (late hold : Bool) :
    IO (Json × Nat) := do
  let deadline := 10
  let observed := if late then 11 else if stop == .deadline then deadline else 7
  let p : Poll := { monitor := stop == .disk, cancel := stop == .cancel,
                    deadline := observed >= deadline }
  let some selected := priority false none false p | throw (IO.userError "missing stop")
  let w := Grace.window selected deadline observed 5
  let ready := if hold then none else some (observed + 1)
  let (rows, expiry) ← match Grace.admit selected w ready (initialState site) with
    | .error budget =>
      let cause := match budget.cause with
        | .deadline => "total timeout"
        | .cancel => "cancellation"
        | .disk => "failure"
      pure (#[], Json.str cause)
    | .ok (_, q) => do
      let (history, _) ← IO.ofExcept (trace { site, queued := q })
      pure (history, Json.null)
  return (Json.mkObj [("schema", toJson 2), ("site", .str (label site)),
    ("queued", .str (signal (some stop))), ("trigger", .str "quiet"),
    ("cleanup", .str "clean"), ("withheld", toJson 0), ("late_cancel", .bool late),
    ("hold", .bool hold), ("expiry", expiry), ("steps", .arr rows)], rows.size)

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut total := 0
  let mut withheld := 0
  for c in fixtures do
    let (rows, missing) ← IO.ofExcept (trace c)
    total := total + rows.size
    withheld := withheld + missing
    let cleanup := match c.issue with
      | none => "clean"
      | some .failed => "failed"
      | some .deferred => "deferred"
    let doc := Json.mkObj [("schema", toJson 2), ("site", .str (label c.site)),
      ("queued", .str (signal c.queued)), ("trigger", .str (trigger c.trigger)),
      ("cleanup", toJson cleanup), ("withheld", toJson missing), ("steps", .arr rows)]
    output := output ++ doc.compress ++ "\n"
  let mut count := fixtures.length
  for site in [Site.persist, .start, .finish] do
    for (stop, late, hold) in [(Team.Cause.cancel, false, true), (.deadline, false, true),
        (.disk, false, true), (.cancel, true, true), (.cancel, true, false)] do
      let (doc, size) ← boundary site stop late hold
      output := output ++ doc.compress ++ "\n"
      count := count + 1
      total := total + size
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker scheduler corpus: {path}"
    return 1
  IO.println s!"worker scheduler: {count} histories, {total-withheld} CLI transitions, {withheld} withheld replies"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases
