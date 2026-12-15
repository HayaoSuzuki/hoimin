import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerProofs
import Lean.Data.Json

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases
open Lean (Json toJson)

inductive Site | persist | start | finish
  deriving Repr, DecidableEq

inductive Trigger | quiet | cancel | disk | afterVerify
  deriving Repr, DecidableEq

structure Case where
  site : Site
  queued : Queue
  trigger : Trigger := .quiet
  deferCleanup : Bool := false
  deriving Repr

def initialState (site : Site) :=
  if site == .persist then initial .effect 1 else initial .delivery 0

def label : Site → String
  | .persist => "persist"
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

private def request : Stage → String
  | .drain .. => "finish"
  | .notice .original .. => "session.commit"
  | .notice .delivery .. => "report.io"
  | .notice .verification .. => "workspace.original.changed"
  | .notice .replacement .. => "unexpected replacement"
  | .verify .. => "verify"
  | .diskDrain .. | .diskFinal .. => "filesystem.reserve.reached"
  | .cleanup _ => "cleanup"

private def post : Mode → String
  | .cleanupDiagnostic _ .deferred => "workspace.cleanup.deferred"
  | .report .. => "report"
  | .closeSession => "close"
  | .done => "done"
  | _ => "unexpected cleanup stage"

private def row (event request : String) (s : State) (retired : Bool) : Json :=
  .arr #[.str event, .str request, toJson s.exitCode, toJson retired, toJson s.disk]

inductive Change | none | eraseQueue | diskFirst | recheckCancel | loseDelivery | skipVerify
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
def trace (c : Case) (change : Change := .none) : Except String (Array Json) := do
  let mut s := if change == .loseDelivery then initialState .persist else initialState c.site
  let first := if c.site == .persist then "session.commit" else "report.io"
  let mut rows := #[row first (request s.stage) s false]
  let mut queue := c.queued
  let mut verified := false
  for _ in [:10] do
    if s.stage == .cleanup s.stage.broken then break
    let verify := match s.stage with | .verify .. => true | _ => false
    let p : Poll := {
      monitor := c.trigger == .disk || (c.trigger == .afterVerify && verified)
      cancel := c.trigger == .cancel
      failed := verify && c.trigger == .afterVerify }
    let event := choose change queue s p
    let some next := step s event | throw s!"unexpected event {repr event}"
    let name ← match event with
      | .stop cause => pure (signal (some cause))
      | .reply .ack => pure (if verify then "verified" else "emitted")
      | .reply .fail => pure "workspace.original.changed"
      | _ => throw "unexpected response"
    if event == .reply .fail then verified := true
    let dropped := match event with | .stop _ => !(retains s event) | _ => false
    rows := rows.push (row name (request next.stage) next dropped)
    s := next
    queue := none
  let .cleanup broken := s.stage | throw "missing cleanup"
  let mut m := Mode.cleanup broken
  for _ in [:4] do
    if m == .done then break
    let (input, name) ← match m with
      | .cleanup _ => pure (if c.deferCleanup then (Input.defer, "workspace.cleanup.deferred")
                            else (.ack, "cleaned"))
      | .closeSession => pure (.ack, "closed")
      | .cleanupDiagnostic .. | .report .. => pure (.ack, "emitted")
      | _ => throw "unexpected post-cleanup response"
    let some next := Recovery.step true m input | throw "missing final reply"
    rows := rows.push (row name (post next) s false)
    m := next
  unless m == .done do throw "incomplete scheduler trace"
  return rows

def fixtures : List Case :=
  [Site.persist, .start, .finish].flatMap fun site =>
    [⟨site, none, .quiet, false⟩, ⟨site, some .cancel, .quiet, false⟩,
     ⟨site, some .deadline, .quiet, false⟩, ⟨site, some .disk, .quiet, false⟩,
     ⟨site, none, .cancel, false⟩, ⟨site, none, .disk, false⟩,
     ⟨site, some .cancel, .disk, false⟩, ⟨site, some .deadline, .disk, false⟩] ++
    (if site == .persist then [] else
      [⟨site, some .cancel, .afterVerify, true⟩, ⟨site, some .deadline, .afterVerify, true⟩])

def sensitivity : IO UInt32 := do
  for change in [Change.eraseQueue, .diskFirst, .recheckCancel, .loseDelivery, .skipVerify] do
    let mut detected := false
    for c in fixtures do
      let normal ← IO.ofExcept (trace c)
      if let .ok altered := trace c change then
        if normal != altered then detected := true
    IO.println s!"{repr change} detected={detected}"
    unless detected do return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut total := 0
  for c in fixtures do
    let rows ← IO.ofExcept (trace c)
    total := total + rows.size
    let doc := Json.mkObj [("schema", toJson 1), ("site", .str (label c.site)),
      ("queued", .str (signal c.queued)), ("trigger", .str (trigger c.trigger)),
      ("defer_cleanup", toJson c.deferCleanup), ("steps", .arr rows)]
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker scheduler corpus: {path}"
    return 1
  IO.println s!"worker scheduler: {fixtures.length} histories, {total} transitions"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases
