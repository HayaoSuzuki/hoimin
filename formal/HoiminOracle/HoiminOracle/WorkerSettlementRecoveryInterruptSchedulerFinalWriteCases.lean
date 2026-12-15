import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerCases

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWriteCases
open Lean (Json toJson)
open FinalWrite

def trials : List Trial :=
  [none, some Issue.failed, some Issue.deferred].flatMap fun issue =>
  [true, false].flatMap fun capacity =>
  [Record.body, .newline, .flush, .ok].flatMap fun record =>
  [true, false].flatMap fun stdout =>
  [true, false].flatMap fun stderr =>
  [true, false].flatMap fun cleanup =>
  let t : Trial := { issue, capacity, record, stdout, stderr, cleanup, commit := true }
  -- Only an acknowledged summary can reach the deferred FK check.
  if t.ack then [t, { t with commit := false }] else [t]

-- A rejected commit is relevant only when close is requested. The
-- default success value covers every trial where close is unreachable.
theorem coverage (t : Trial) : t ∈ trials ↔ t.commit = true ∨ t.ack = true := by
  unfold trials
  simp only [List.mem_flatMap]
  constructor
  · rintro ⟨issue, _, capacity, _, record, _, out, _, err, _, cleanup, _, h⟩
    split at h
    · rename_i ok
      simp only [List.mem_cons, List.not_mem_nil, or_false] at h
      rcases h with rfl | rfl
      · exact Or.inl rfl
      · exact Or.inr ok
    · simp only [List.mem_singleton] at h
      subst t
      exact Or.inl rfl
  · rintro ready
    rcases t with ⟨issue, capacity, record, out, err, cleanup, commit⟩
    refine ⟨issue, ?_, capacity, ?_, record, ?_, out, ?_, err, ?_, cleanup, ?_, ?_⟩
    · rcases issue with _ | (_ | _) <;> simp
    · cases capacity <;> simp
    · cases record <;> simp
    · cases out <;> simp
    · cases err <;> simp
    · cases cleanup <;> simp
    · cases commit
      · split
        · simp
        · rename_i no
          exact False.elim (no (ready.resolve_left (by simp)))
      · split <;> simp

private def action : Action → String
  | .body => "body"
  | .newline => "newline"
  | .recordFlush => "record_flush"
  | .stdout => "stdout"
  | .stderr => "stderr"

private def fault : Fault → String
  | .deferred => "deferred"
  | .capacity => "capacity"
  | .body => "body"
  | .newline => "newline"
  | .recordFlush => "record_flush"
  | .stdout => "stdout"
  | .stderr => "stderr"
  | .cleanup => "cleanup"

def events (t : Trial) : List String :=
  (if t.record == .ok then ["run_finished_written"] else []) ++
  ["delivery_cleanup_requested_once"] ++
  (if t.cleanup then ["delivery_root_absent"] else []) ++
  if t.ack then ["output_acknowledged", "session_finish_requested",
    if t.commit then "session_finished" else "session_finish_commit_failed"] else []

inductive Change | none | newlineIsLine | flushHidesLine | skipStderr | lastError |
  visibleAck | forgetDeferred | commitOnRequest | reuseMissing
  deriving DecidableEq, Repr

private def expected (t : Trial) (code : Nat) (change : Change) : Json :=
  let result := session t code
  let resume := HoiminOracle.DiskGuard.resumeAfterDelivery result false
  let bytes := match frame t.record with
    | .fragment => "fragment"
    | .document => if change == Change.newlineIsLine then "line" else "document"
    | .line => if change == Change.flushHidesLine && t.record == Record.flush then "fragment" else "line"
  let calls := if change == Change.skipStderr && !t.stdout then (attempts t.record).dropLast
               else attempts t.record
  let errors := if change == Change.lastError && !t.stdout && !t.stderr then
    faults { t with stdout := true } else faults t
  let accepted := match change with
    | .visibleAck => frame t.record == Frame.line
    | .forgetDeferred => Finalization.acknowledge none t.delivery
    | _ => t.ack
  let finished := if change == Change.commitOnRequest then t.ack else result.finished
  Json.mkObj [
    ("frame", toJson bytes), ("attempts", toJson (calls.map action)),
    ("errors", toJson (errors.map fault)), ("events", toJson (events t)),
    ("report_complete", toJson result.reportComplete), ("exit_code", toJson result.exitCode),
    ("acknowledged", toJson accepted), ("finished", toJson finished),
    ("complete", toJson result.complete), ("resumed", toJson resume.resumesPrior),
    ("executes", toJson (resume.executesMore && change != Change.reuseMissing))]

def sensitivity : IO UInt32 := do
  for change in [Change.newlineIsLine, .flushHidesLine, .skipStderr, .lastError,
      .visibleAck, .forgetDeferred, .commitOnRequest, .reuseMissing] do
    let witnesses := trials.filter fun t => expected t 2 change != expected t 2 .none
    IO.println s!"{repr change} detected by {witnesses.length} trials"
    if witnesses.isEmpty then return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut transitions := 0
  let mut withheld := 0
  let mut count := 0
  for queued in [none, some Team.Cause.cancel] do
    for t in trials do
      let c : Cases.Case := { site := .persist, queued, issue := t.issue }
      let (steps, missing) ← IO.ofExcept (Cases.trace c .none (some t))
      let cleanup := match t.issue with
        | none => "clean"
        | some .failed => "failed"
        | some .deferred => "deferred"
      let record := match t.record with
        | .ok => "ok" | .body => "body" | .newline => "newline" | .flush => "flush"
      let flush := match t.stdout, t.stderr with
        | true, true => "ok" | true, false => "stderr" | false, true => "stdout"
        | false, false => "both"
      let code := if queued.isSome then 130 else 2
      let recovery := Json.mkObj [("schema", toJson 2), ("site", .str "persist"),
        ("queued", .str (Cases.signal queued)), ("trigger", .str "quiet"),
        ("cleanup", toJson cleanup), ("withheld", toJson missing), ("steps", .arr steps)]
      let doc := Json.mkObj [("schema", toJson 1), ("recovery", recovery),
        ("record", .str record), ("flush", .str flush), ("capacity_ok", toJson t.capacity),
        ("cleanup_ok", toJson t.cleanup), ("commit_ok", toJson t.commit),
        ("expected", expected t code .none)]
      count := count + 1
      transitions := transitions + (steps.size - missing)
      withheld := withheld + missing
      output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker final write corpus: {path}"
    return 1
  IO.println s!"final write: {count} histories, {transitions} CLI transitions, {withheld} withheld replies"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWriteCases
