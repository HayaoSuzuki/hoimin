import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerDeliveryWait
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerFinalWriteCases

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWaitCases

open Lean (Json toJson)
open FinalWrite (Action Frame)
open DeliveryWait
open HoiminOracle.DiskGuard (resumeAfterDelivery)

-- The CLI reproduces the ordering with barriers and a virtual clock.
-- These ticks denote relative positions, independent of process runtime.
inductive Stop | quiet | cancel | deadline | lateCancel
  deriving DecidableEq, Repr

def clock (s : Stop) : Clock :=
  { deadline := 20, grace := 5, cancel := match s with
    | .cancel => some 1
    | .lateCancel => some 21
    | _ => none }

structure Trial where
  stop : Stop
  hold : Bool
  point : Action
  fail : Bool
  complete : Bool

def Trial.poll (t : Trial) : Nat :=
  if t.hold then match t.stop with
    | .cancel => 6
    | _ => 25
  else match t.stop with
    | .quiet | .cancel => 2
    | .deadline | .lateCancel => 22

def trials : List Trial :=
  [Stop.quiet, .cancel, .deadline, .lateCancel].flatMap fun stop =>
  (if stop == .quiet then [false] else [false, true]).flatMap fun hold =>
  [Action.body, .newline, .recordFlush, .stdout, .stderr].flatMap fun point =>
  [false, true].flatMap fun fail =>
  [false, true].map fun complete => ⟨stop, hold, point, fail, complete⟩

theorem coverage (t : Trial) : t ∈ trials ↔ (t.stop = .quiet → t.hold = false) := by
  unfold trials
  simp only [List.mem_flatMap, List.mem_map]
  constructor
  · rintro ⟨stop, _, hold, h, point, _, fail, _, complete, _, rfl⟩
    intro quiet
    change stop = .quiet at quiet
    subst stop
    simpa using h
  · rcases t with ⟨stop, hold, point, fail, complete⟩
    intro quiet
    refine ⟨stop, ?_, hold, ?_, point, ?_, fail, ?_, complete, ?_, rfl⟩
    · cases stop <;> simp
    · cases stop <;> cases hold <;> simp_all
    · cases point <;> simp
    · cases fail <;> simp
    · cases complete <;> simp

theorem schedule (t : Trial) (valid : t ∈ trials) :
    expired (clock t.stop) t.poll = t.hold := by
  rcases t with ⟨stop, hold, point, fail, complete⟩
  rw [coverage] at valid
  cases stop <;> cases hold <;> first | rfl | simp at valid

private def frameLabel : Frame → String
  | .fragment => "fragment"
  | .document => "document"
  | .line => "line"

private def label : Stop → String
  | .quiet => "quiet"
  | .cancel => "cancel"
  | .deadline => "deadline"
  | .lateCancel => "late_cancel"

inductive Change | none | extend | restart | truncate | hide | accept | execute | dropPrefix | releaseEarly
  deriving DecidableEq, Repr

private def expected (t : Trial) (change : Change) : Json :=
  let c := clock t.stop
  let a := t.point
  let timeout := if change == .extend && t.stop == .lateCancel then decide (21 + c.grace ≤ t.poll)
    else expired c t.poll
  let s := session a t.fail timeout t.complete
  let next := resumeAfterDelivery s t.complete
  let (held, released) := ownership c t.poll { task := .active }
  let written := !inRecord a || (!timeout && !t.fail)
  let events := (if written then ["run_finished_written"] else []) ++
    ["delivery_cleanup_requested_once"] ++
    (if timeout then [] else ["delivery_root_absent"]) ++
    if s.finishRequested then ["output_acknowledged", "session_finish_requested", "session_finished"]
    else []
  let cause := if c.limit.cause == .cancel then "cancellation" else "total timeout"
  let calls := DeliveryWait.settled a t.fail (timeout && change != .restart)
  let after := if change == .truncate && timeout then entered a else calls
  let visible := if change == .hide && timeout then Frame.fragment else observed a t.fail timeout
  let atReturn := if timeout then entered a else calls
  Json.mkObj [
    ("owner_at_return", toJson (held && change != .releaseEarly)),
    ("owner_after_settlement", toJson released),
    ("expiry", toJson (if timeout then some cause else none)), ("events", toJson events),
    ("entered", toJson ((entered a).map FinalWriteCases.action)),
    ("paused", toJson (frameLabel (paused a))),
    ("at_return", toJson ((if change == .dropPrefix then [] else atReturn).map FinalWriteCases.action)),
    ("frame", toJson (frameLabel visible)), ("settled", toJson (after.map FinalWriteCases.action)),
    ("final_frame", toJson (frameLabel (FinalWrite.frame (record a t.fail)))),
    ("report_complete", toJson s.reportComplete), ("exit_code", toJson s.exitCode),
    ("finished", toJson (s.finished || (change == .accept && timeout))),
    ("complete", toJson s.complete),
    ("resume", Json.mkObj [("resumes_prior", toJson next.resumesPrior),
      ("executes_more", toJson (next.executesMore || change == .execute))])]

def sensitivity : IO UInt32 := do
  for change in [Change.extend, .restart, .truncate, .hide, .accept, .execute, .dropPrefix, .releaseEarly] do
    let count := (trials.filter fun t => expected t change != expected t .none).length
    IO.println s!"{repr change} detected in {count} histories"
    if count == 0 then return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut held := 0
  for t in trials do
    let timeout := expired (clock t.stop) t.poll
    unless timeout == t.hold do throw (IO.userError "unrealizable writer schedule")
    if timeout then held := held + 1
    let doc := Json.mkObj [("schema", toJson 1), ("stop", toJson (label t.stop)),
      ("hold", toJson t.hold), ("point", toJson (FinalWriteCases.action t.point)),
      ("fail", toJson t.fail), ("complete", toJson t.complete), ("expected", expected t .none)]
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale delivery wait corpus: {path}"
    return 1
  IO.println s!"delivery wait: {trials.length} histories, {held} detached operations"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWaitCases
