import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerArchive
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerDeliveryWaitCases

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ArchiveCases

open Lean (Json toJson)
open Archive (Live Save finish summaryCode)
open FinalWrite (Action)
open DeliveryWaitCases (Stop clock label frameLabel)

structure Trial where
  stop : Stop
  live : Live
  allDone : Bool
  occupied : Bool

def points := [Action.body, .newline, .recordFlush, .stdout, .stderr]

def lives (s : Stop) : List Live :=
  [.ready, .capacity, .cleanup, .commit] ++ points.map Live.failed ++
  if s == .quiet then [] else points.flatMap fun a => [.detached a false, .detached a true]

def trials : List Trial :=
  [Stop.quiet, .cancel, .deadline, .lateCancel].flatMap fun stop =>
  (lives stop).flatMap fun live =>
  [false, true].flatMap fun allDone =>
  [false, true].map fun occupied => ⟨stop, live, allDone, occupied⟩

theorem schedules (s : Stop) (l : Live) : l ∈ lives s ↔ (s = .quiet → l.held = false) := by
  cases l with
  | failed p => cases s <;> cases p <;> decide
  | detached p fail => cases s <;> cases p <;> cases fail <;> decide
  | _ => cases s <;> decide

theorem coverage (t : Trial) : t ∈ trials ↔ (t.stop = .quiet → t.live.held = false) := by
  unfold trials
  simp only [List.mem_flatMap, List.mem_map]
  constructor
  · rintro ⟨s, _, l, h, x, _, y, _, rfl⟩
    exact (schedules s l).mp h
  · rcases t with ⟨s, l, x, y⟩
    intro valid
    refine ⟨s, ?_, l, (schedules s l).mpr valid, x, ?_, y, ?_, rfl⟩
    · cases s <;> simp
    · cases x <;> simp
    · cases y <;> simp

private def phase : Save → Option String
  | .unavailable | .installed => none
  | .liveError => some "live report"
  | .interrupted => some "close frame"
  | .collision => some "publish"

private def mode : Live → String
  | .ready => "ready"
  | .capacity => "capacity"
  | .cleanup => "cleanup"
  | .commit => "commit"
  | .failed _ | .detached .. => "io"

inductive Change
  | none | cancelCloses | tieToSession | ignoreStdout | overwrite | undoOnCollision
  | restartComplete | loseLateCancel | forceInterrupt | rewriteSummary
  deriving DecidableEq, Repr

private def expected (t : Trial) (change : Change) : Json :=
  let l := t.live
  let c := clock t.stop
  let r := finish c l t.allDone t.occupied
  let s := r.stored
  let next := HoiminOracle.DiskGuard.resumeAfterDelivery s t.allDone
  let published := match change with
    | .tieToSession => s.finished && !t.occupied && c.cancel.isNone
    | .ignoreStdout => r.receipt == Save.installed ||
        (l == Live.failed Action.stdout && !t.occupied && c.cancel.isNone)
    | .overwrite => r.receipt == Save.installed || r.receipt == Save.collision
    | _ => r.receipt == Save.installed
  let finished := match change with
    | .cancelCloses => s.finished && c.cancel.isNone
    | .undoOnCollision => s.finished && r.receipt != Save.collision
    | _ => s.finished
  let exitCode := match change with
    | .loseLateCancel => if t.stop == Stop.lateCancel then s.exitCode else r.exitCode
    | .forceInterrupt => if c.cancel.isSome then some 130 else r.exitCode
    | _ => r.exitCode
  let summary := if change == .rewriteSummary then r.exitCode else some (summaryCode l t.allDone)
  let events := (if l.written then ["run_finished_written"] else []) ++
    ["delivery_cleanup_requested_once"] ++
    (if !l.held && l != .cleanup then ["delivery_root_absent"] else []) ++
    if s.finishRequested then ["output_acknowledged", "session_finish_requested",
      if s.finished then "session_finished" else "session_finish_commit_failed"] else []
  let frame := DeliveryWait.observed l.point l.fails l.held
  let finalFrame := FinalWrite.frame (DeliveryWait.record l.point l.fails)
  let expiry := if l.held then some (if c.limit.cause == .cancel then "cancellation" else "total timeout")
    else none
  Json.mkObj [
    ("events", toJson events), ("published", toJson published), ("phase", toJson (phase r.receipt)),
    ("expiry", toJson expiry), ("exit_code", toJson exitCode),
    ("frame", toJson (frameLabel frame)), ("final_frame", toJson (frameLabel finalFrame)),
    ("summary_code", toJson summary), ("report_complete", toJson s.reportComplete),
    ("finished", toJson finished), ("complete", toJson s.complete),
    ("resume", Json.mkObj [("resumes_prior", toJson next.resumesPrior),
      ("executes_more", toJson (next.executesMore || change == .restartComplete))])]

def sensitivity : IO UInt32 := do
  for change in [Change.cancelCloses, .tieToSession, .ignoreStdout, .overwrite, .undoOnCollision,
      .restartComplete, .loseLateCancel, .forceInterrupt, .rewriteSummary] do
    let count := (trials.filter fun t => expected t change != expected t .none).length
    IO.println s!"{repr change} detected in {count} histories"
    if count == 0 then return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut saved := 0
  let mut finished := 0
  for t in trials do
    let l := t.live
    let r := finish (clock t.stop) l t.allDone t.occupied
    if r.receipt == Save.installed then saved := saved + 1
    if r.stored.finished then finished := finished + 1
    let doc := Json.mkObj [("schema", toJson 1), ("stop", toJson (label t.stop)),
      ("complete", toJson t.allDone), ("occupied", toJson t.occupied), ("mode", toJson (mode l)),
      ("point", toJson (FinalWriteCases.action l.point)), ("fail", toJson l.fails),
      ("hold", toJson l.held), ("expected", expected t .none)]
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker archive corpus: {path}"
    return 1
  IO.println s!"archives: {trials.length} histories, {saved} installed, {finished} sessions closed"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ArchiveCases
