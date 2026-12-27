import HoiminOracle.ProcessOutputCases
import HoiminOracle.ProcessSpoolFailure
import HoiminOracle.SpoolAcknowledgement
import HoiminOracle.SpoolCursor
import HoiminOracle.SpoolReversalCases
import HoiminOracle.SpoolCounterCases
import HoiminOracle.BaselineCases
import HoiminOracle.BaselineDeliveryCases
import HoiminOracle.BaselineHandoffCases
import HoiminOracle.BaselineSerial
import HoiminOracle.ShutdownWindow
import HoiminOracle.CancellationGateCases
import HoiminOracle.CancellationPoolCases
import HoiminOracle.CancellationPoolOutstanding
import HoiminOracle.TimedAdmissionCases
import HoiminOracle.AdmissionReadsCases
import HoiminOracle.SharedAdmissionTable
import HoiminOracle.ChildLifecycleCases
import HoiminOracle.DrainAccountingCases
import HoiminOracle.DispatchRegistrationCases
import HoiminOracle.ShellDrainCases
import HoiminOracle.EffectRoutingRust
import HoiminOracle.EffectQueueCases
import HoiminOracle.BaselineTransitions
import HoiminOracle.FinalDiskSampleModel
import Lean.Data.Json

open HoiminOracle.ProcessOutput

namespace HoiminOracle.ProcessOutput.Executable

private def optionJson (value : Option String) : Lean.Json :=
  match value with
  | some value => .str value
  | none => .null

private def processTermination? : ProcessOutcome → Option String
  | .known termination => some (terminationName termination)
  | .failed => none

private def caseJson (item : OracleCase) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson item.schema),
    ("id", .str item.id),
    ("mode", .str item.mode),
    ("execution", .str (executionName item.execution)),
    ("process", .str (processName item.process)),
    ("output", .str (outputName item.output)),
    ("expected_fatal", Lean.toJson item.expected.fatal),
    ("expected_failure_source", optionJson (item.expected.failure.map failureSourceName)),
    ("expected_status", optionJson (item.expected.status.map statusName)),
    ("expected_termination", optionJson (item.expected.termination.map terminationName)),
    ("expected_output_incomplete", Lean.toJson item.expected.outputIncomplete),
    ("expected_diagnostic", Lean.toJson item.expected.diagnostic),
    ("expected_continue", Lean.toJson item.expected.continueRun),
    ("input_termination", optionJson (processTermination? item.process)) ]

def renderCorpus : String :=
  String.join (cases.map fun item => (caseJson item).compress ++ "\n")

private def drainSourceName : DrainSource → String
  | .stdout => "stdout"
  | .stderr => "stderr"
  | .collector => "collector"

private def cleanupJson (d : Drain) : Lean.Json :=
  let flags := [false, true]
  .arr <| (flags.flatMap fun reaped => flags.flatMap fun scan => flags.map fun monitor =>
    let evidence := HoiminOracle.FinalDiskSample.fromDrains [d] reaped scan monitor
    let expected := HoiminOracle.FinalDiskSample.settle evidence none none
    Lean.Json.mkObj [
      ("reaped", Lean.toJson reaped), ("scan", Lean.toJson scan),
      ("monitor", Lean.toJson monitor), ("requests", Lean.toJson expected.requests) ]).toArray

private def drainJson (stdout stderr collector : OutputOutcome) : Lean.Json :=
  let d : Drain := ⟨stdout, stderr, collector⟩
  let decision := d.decision .exitSuccess
  let failure := d.failure
  Lean.Json.mkObj [
    ("schema", Lean.toJson (3 : Nat)),
    ("cleanup", cleanupJson d),
    ("collector_joined", Lean.toJson d.joined),
    ("mutant_continues", Lean.toJson decision.continueRun),
    ("mutant_incomplete", Lean.toJson decision.outputIncomplete),
    ("stdout", .str (outputName stdout)), ("stderr", .str (outputName stderr)),
    ("collector", .str (outputName collector)),
    ("expected_source", optionJson (failure.map fun item => drainSourceName item.1)),
    ("expected_error", optionJson (failure.map fun item => outputName item.2)) ]

def renderDrainCorpus : String :=
  String.join (drainAssignments.map fun (stdout, stderr, collector) =>
    (drainJson stdout stderr collector).compress ++ "\n")

private def diagnosticName (pipe : String) : JoinDiagnostic → String
  | .spool => "write"
  | .admission .ownedLimit => "owned"
  | .admission .filesystemReserve => "reserve"
  | .pipe => pipe
  | .join => "join"
  | .closeTimeout => "timeout"
  | .process => "process"

private def spoolJson (h : Spool.History) : Lean.Json :=
  let finish := match h.finish with
    | .returned => "returned"
    | .joinFailed => "join_failed"
    | .expired => "expired"
  let name := diagnosticName (if h.stdout == .failed then "stdout" else "stderr")
  let growth := Spool.fixture h.published 4
  let failure := Spool.fixtureFailure h.published
  Lean.Json.mkObj [
    ("schema", Lean.toJson (2 : Nat)),
    ("limit", Lean.toJson growth.limit), ("floor", Lean.toJson growth.floor),
    ("pending", Lean.toJson failure.accounting.pendingOwned),
    ("cancelled", Lean.toJson failure.cancelled),
    ("published", .str (name failure.published.diagnostic)),
    ("stdout", .str (outputName h.stdout)), ("stderr", .str (outputName h.stderr)),
    ("finish", .str finish), ("process_failed", Lean.toJson h.processFailed),
    ("merged", Lean.toJson (h.merged.map name)),
    ("final", Lean.toJson (h.final.map name)),
    ("joined", Lean.toJson h.drain.joined),
    ("infer_joined", Lean.toJson (Spool.decode h.final)) ]

def renderSpoolCorpus : String :=
  String.join (Spool.histories.map fun h => (spoolJson h).compress ++ "\n")

private def observations := (Spool.histories.map Spool.History.final).eraseDups

-- Column order is the same as row order. Only the pipe identity is
-- erased here, after checking it in the individual schedules.
def renderPairCorpus : String :=
  String.join (observations.map fun first =>
    let predictions := observations.map fun second =>
      HoiminOracle.FinalDiskSample.predictAdmission [first, second] true true true
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)),
      ("first", Lean.toJson (first.map (diagnosticName "pipe"))),
      ("admission", Lean.toJson predictions) ]
    row.compress ++ "\n")

private def expectedJson (i : HoiminOracle.SpoolPartialWrite.Input) (accepted : Nat)
    (point : Lean.Json) (e : HoiminOracle.SpoolPartialWrite.Expected) : Lean.Json :=
  let r := HoiminOracle.SpoolPartialWrite.build i.capacity i.before
  let cursor := HoiminOracle.SpoolPartialWrite.Cursor.trace i.capacity r i.data.length accepted
  Lean.Json.mkObj [
    ("offset", Lean.toJson cursor.offset), ("seeks", Lean.toJson cursor.seeks),
    ("point", point), ("file", Lean.toJson e.file), ("retained", Lean.toJson e.retained),
    ("next", Lean.toJson e.next), ("pending", Lean.toJson e.pendingBytes) ]

private def cutJson (i : HoiminOracle.SpoolPartialWrite.Input)
    (cut : HoiminOracle.SpoolPartialWrite.Cut) : Lean.Json :=
  let point := match cut with
    | .write n => Lean.Json.mkObj [("write", Lean.toJson n)]
    | .flush => Lean.Json.str "flush"
    | .success => Lean.Json.str "success"
  expectedJson i (HoiminOracle.SpoolPartialWrite.acceptedBytes i cut) point
    (HoiminOracle.SpoolPartialWrite.predict i cut)

def renderPartialCorpus : String :=
  String.join (HoiminOracle.SpoolPartialWrite.inputs.map fun i =>
    let r := HoiminOracle.SpoolPartialWrite.build i.capacity i.before
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (3 : Nat)), ("capacity", Lean.toJson i.capacity),
      ("initial_offset", Lean.toJson (HoiminOracle.SpoolPartialWrite.Cursor.physical i.capacity r)),
      ("detached", if .flush ∈ HoiminOracle.SpoolPartialWrite.cuts i then
        expectedJson i (min i.capacity i.data.length) (.str "detached")
          (HoiminOracle.SpoolPartialWrite.Ack.detached i)
        else .null),
      ("before", Lean.toJson i.before), ("data", Lean.toJson i.data),
      ("initial_file", Lean.toJson r.file), ("position", Lean.toJson r.position),
      ("cuts", .arr (((HoiminOracle.SpoolPartialWrite.cuts i).map (cutJson i)).toArray)) ]
    row.compress ++ "\n")

private def transferJson (file : List Nat) :
    List HoiminOracle.SpoolReversal.Transfer → List Lean.Json
  | [] => []
  | t :: rest =>
    let images := (List.range t.bytes.length).map (t.apply file)
    Lean.Json.mkObj [
      ("writing", Lean.toJson t.writing), ("offset", Lean.toJson t.offset),
      ("bytes", Lean.toJson t.bytes), ("prefixes", Lean.toJson images) ] ::
      transferJson (t.apply file t.bytes.length) rest

def renderReversalCorpus : String :=
  String.join (HoiminOracle.SpoolReversal.inputs.map fun i =>
    let r := i.ring
    let actions := HoiminOracle.SpoolReversal.program i.block r i.marker
    let expected := HoiminOracle.SpoolReversal.finish i.block r.file.length (r.file.length + 1) i.marker r
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("block", Lean.toJson i.block),
      ("file", Lean.toJson r.file), ("position", Lean.toJson r.position),
      ("marker", Lean.toJson i.marker), ("expected", Lean.toJson expected),
      ("actions", .arr ((transferJson r.file actions).toArray)) ]
    row.compress ++ "\n")

private def counterJson (p : HoiminOracle.SpoolCounter.Prediction) : Lean.Json :=
  let diagnostic := match p.diagnostic with
    | some true => "true"
    | some false => "false"
    | none => "unknown"
  Lean.Json.mkObj [
    ("observed", Lean.toJson p.observed), ("retained", Lean.toJson p.retained),
    ("position", Lean.toJson p.position), ("truncated", Lean.toJson p.truncated),
    ("diagnostic", .str diagnostic) ]

def renderCounterCorpus : String :=
  String.join (HoiminOracle.SpoolCounter.inputs.map fun i =>
    let states := HoiminOracle.SpoolCounter.history i.capacity 0 i.amounts
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("capacity", Lean.toJson i.capacity),
      ("amounts", Lean.toJson i.amounts), ("states", .arr ((states.map counterJson).toArray)) ]
    row.compress ++ "\n")

private def baselineJson (e : HoiminOracle.BaselineOutput.Entry) : Lean.Json :=
  Lean.Json.mkObj [
    ("offset", Lean.toJson e.offset), ("consumed", Lean.toJson e.raw.length),
    ("decoded", Lean.toJson e.text),
    ("rendered", Lean.toJson (HoiminOracle.BaselineOutput.render e.text)) ]

def renderBaselineCorpus : String :=
  String.join (HoiminOracle.BaselineOutput.inputs.map fun i =>
    let t := HoiminOracle.BaselineOutput.stream (i.missing == 0) 0 [] i.reads
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("reads", Lean.toJson i.reads),
      ("missing", Lean.toJson i.missing), ("pending", Lean.toJson t.pending),
      ("events", .arr ((t.events.map baselineJson).toArray)) ]
    row.compress ++ "\n")

open HoiminOracle.BaselineOutput.Delivery in
private def deliveryJson (s : Snapshot) : Lean.Json :=
  Lean.Json.mkObj [("reads", Lean.toJson s.reads), ("lines", Lean.toJson s.lines),
    ("fragment", Lean.toJson s.fragment)]

def renderDeliveryCorpus : String :=
  String.join (HoiminOracle.BaselineOutput.Delivery.cases.map fun c =>
    let gate := match c.gate with
      | .read => "read" | .queued => "queued" | .writing => "writing"
      | .fragment => "fragment" | .flushing => "flushing" | .returned => "returned"
    let mode := match c.mode with
      | .resume => "resume" | .cancel => "cancel" | .expire => "expire" | .abandon => "abandon"
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("input", Lean.toJson c.input),
      ("target", Lean.toJson c.target), ("gate", .str gate), ("mode", .str mode),
      ("fail", Lean.toJson c.fail), ("before", deliveryJson c.before),
      ("after", deliveryJson c.after), ("result", .str c.result),
      ("recovery", Lean.toJson c.recovery) ]
    row.compress ++ "\n")

section
open HoiminOracle.BaselineOutput.Handoff

private def noticeJson : Notice → Lean.Json
  | .header => .str "header"
  | .warning => .str "warning"
  | .body e => baselineJson e

private def attemptJson : Attempt → Lean.Json
  | .ok => .str "ok"
  | .writeError => .str "write_error"
  | .flushError => .str "flush_error"
  | .panic => .str "panic"
  | .expire => .str "expire"
  | .dropWrite => .str "drop_write"
  | .dropFlush => .str "drop_flush"

def renderHandoffCorpus : String :=
  String.join (HoiminOracle.BaselineOutput.Handoff.cases.map fun c =>
    let t := c.trace
    let file := match c.file with
      | .invalidToken => "invalid_token" | .missing => "missing" | .empty => "empty"
      | .one => "one" | .invalidByte => "invalid_byte" | .short => "short"
      | .held => "held" | .emptyShort => "empty_short"
    let reply := match t.reply with
      | .acknowledged => "acknowledged" | .ioFailure => "io_failure"
      | .unavailable => "unavailable" | .refused => "refused" | .dropped => "dropped"
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("termination", .str (terminationName c.termination)),
      ("file", .str file), ("bytes", Lean.toJson c.file.bytes),
      ("retained", Lean.toJson c.file.retained), ("target", Lean.toJson c.target),
      ("diagnostic", attemptJson c.diagnostic), ("output", attemptJson c.output),
      ("stderr", .arr (t.stderr.map noticeJson).toArray), ("stdout", Lean.toJson t.stdout),
      ("late", (t.lateDiagnostic.map noticeJson).getD .null),
      ("settled_output", Lean.toJson t.settledOutput), ("reply", .str reply),
      ("quiescent", Lean.toJson t.quiescent), ("can_flush", Lean.toJson t.canFlush) ]
    row.compress ++ "\n")

end

def renderSerialCorpus : String :=
  String.join (HoiminOracle.BaselineOutput.Handoff.Serial.scenarios.map fun c =>
    let site := match c.site with
      | .header => "header" | .body => "body" | .primary => "primary"
    let trigger := match c.trigger with
      | .normal => "normal" | .cancel => "cancel" | .deadline => "deadline"
      | .disk => "disk" | .lateCancel => "late_cancel" | .overtaken => "overtaken"
    let sample := match c.sample with
      | .early => "early" | .waiting => "waiting" | .exact => "exact" | .after => "after"
    let expiry := c.expiry.map fun cause => match cause with
      | .cancel => "cancellation" | .deadline => "total timeout" | .disk => "failure"
    let t := c.trace
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (3 : Nat)), ("site", .str site), ("flush", Lean.toJson c.flush),
      ("grace", Lean.toJson c.grace),
      ("trigger", .str trigger), ("sample", .str sample), ("expiry", Lean.toJson expiry),
      ("exit", Lean.toJson c.exit),
      ("steps", Lean.toJson (c.steps.map fun step => match step with
        | .baseline => "baseline" | .cancel => "cancel"
        | .deadline => "deadline" | .disk => "disk")),
      ("disk_code", if c.diskDiagnostic then .str "filesystem.reserve.reached" else .null),
      ("diagnostics", Lean.toJson t.stderr.length), ("baseline", Lean.toJson t.stdout),
      ("settled_diagnostics", Lean.toJson t.settled.length),
      ("settled_baseline", Lean.toJson t.settledOutput) ]
    row.compress ++ "\n")

private def budgetJson (budget : Option HoiminOracle.ShutdownWindow.Budget) : Lean.Json :=
  match budget with
  | none => .null
  | some b =>
    let cause := match b.cause with
      | .timeout => "timeout" | .cancellation => "cancellation" | .failure => "failure"
    Lean.Json.mkObj [("cause", .str cause), ("due", Lean.toJson b.due)]

def renderWindowCorpus : String :=
  String.join (HoiminOracle.ShutdownWindow.inputs.map fun i =>
    let event := match i.event with
      | .deadline => "deadline" | .cancel => "cancel" | .disk => "disk"
      | .failure => "failure" | .finish => "finish" | .abort => "abort"
      | .measurement => "measurement" | .other => "other"
    let row := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("event", .str event),
      ("deadline", Lean.toJson i.deadline), ("observed", Lean.toJson i.observed),
      ("request", Lean.toJson i.request), ("grace", Lean.toJson i.grace),
      ("ordinary", budgetJson (i.candidate 16)), ("edge", budgetJson (i.candidate 10)) ]
    row.compress ++ "\n")

private def stageName : HoiminOracle.CancellationGate.Stage → String
  | .idle => "idle" | .held => "held" | .queued => "queued"
  | .refused => "refused" | .attempted => "attempted" | .cancelled => "cancelled"

private def gateRowJson (row : HoiminOracle.CancellationGate.Row) : Lean.Json :=
  let action := match row.action with
    | .record caller tick => Lean.Json.mkObj [
        ("op", .str "record"), ("caller", Lean.toJson caller), ("tick", Lean.toJson tick)]
    | .publish caller => Lean.Json.mkObj [("op", .str "publish"), ("caller", Lean.toJson caller)]
    | .dispatch => Lean.Json.mkObj [("op", .str "dispatch")]
    | .insert => Lean.Json.mkObj [("op", .str "insert")]
    | .spawn => Lean.Json.mkObj [("op", .str "spawn")]
  let stage := stageName row.state.stage
  Lean.Json.mkObj [("action", action), ("stage", .str stage), ("first", Lean.toJson row.state.first),
    ("published", Lean.toJson row.state.published), ("pending", Lean.toJson row.state.pending)]

def renderGateCorpus : String :=
  String.join (HoiminOracle.CancellationGate.cases.map fun rows =>
    let item := Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)),
      ("rows", .arr (rows.map gateRowJson).toArray),
      ("budget", budgetJson (HoiminOracle.CancellationGate.expected rows))]
    item.compress ++ "\n")

private def poolJson (width : Nat) (actions : List HoiminOracle.CancellationPool.Action) : String := Id.run do
  let some finalState := HoiminOracle.CancellationPool.run {} actions | return ""
  let steps := actions.map fun a => match a with
    | .record caller _ => ("record", caller)
    | .publish caller => ("publish", caller)
    | .dispatch id => ("dispatch", id)
    | .insert id => ("insert", id)
    | .spawn id => ("spawn", id)
  let item := Lean.Json.mkObj [
    ("schema", Lean.toJson (2 : Nat)), ("actions", Lean.toJson steps),
    ("outstanding", Lean.toJson (HoiminOracle.CancellationPool.checkpoints width false {} actions)),
    ("delayed", Lean.toJson (if width == 4 then
      HoiminOracle.CancellationPool.checkpoints width true {} actions else none)),
    ("stages", Lean.toJson ((List.range width).map fun i => stageName (finalState.task i))),
    ("first", Lean.toJson finalState.first),
    ("budget", budgetJson ((finalState.view 0).shutdown 32 5 16 3))]
  return item.compress ++ "\n"

def renderPoolCorpus : String :=
  String.join (HoiminOracle.CancellationPool.histories.map (poolJson 2)) ++
  String.join (HoiminOracle.CancellationPool.groups.map (poolJson 4))

private def phaseName : HoiminOracle.TimedAdmission.Phase → String
  | .idle => "idle"
  | .queued => "queued"
  | .setup => "setup"
  | .entryCancelled => "entry_cancelled"
  | .entryExpired => "entry_expired"
  | .cancelled => "cancelled"
  | .expired => "expired"
  | .attempted => "attempted"

private def timedRow (row : HoiminOracle.TimedAdmission.Row) : Lean.Json :=
  let action := match row.action with
    | .advance n => Lean.Json.mkObj [("advance", Lean.toJson n)]
    | .enter i => Lean.Json.mkObj [("enter", Lean.toJson i)]
    | .admit i => Lean.Json.mkObj [("admit", Lean.toJson i)]
    | .publish => Lean.toJson "publish"
    | .stop => Lean.toJson "stop"
  Lean.Json.arr #[action, Lean.toJson (phaseName row.first), Lean.toJson (phaseName row.second)]

def renderTimedCorpus : String :=
  String.join (HoiminOracle.TimedAdmission.cases.map fun (deadline, actions) =>
    let data := HoiminOracle.TimedAdmission.rows deadline (HoiminOracle.TimedAdmission.initial 2) actions
    (Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("deadline", Lean.toJson deadline),
      ("rows", Lean.toJson (data.map (List.map timedRow)))]).compress ++ "\n")

private def readName : HoiminOracle.AdmissionReads.Point → String
  | .entryToken => "entry_token"
  | .entryClock => "entry_clock"
  | .externalLock => "external_lock"
  | .tokenLock => "token_lock"
  | .finalClock => "final_clock"
  | .spawn => "spawn"

private def readJson (o : HoiminOracle.AdmissionReads.Observation) : Lean.Json :=
  Lean.Json.mkObj [
    ("point", Lean.toJson (readName o.point)),
    ("held", Lean.toJson [o.externalHeld, o.tokenHeld]),
    ("flags", Lean.toJson [o.externalSet, o.tokenSet]),
    ("expired", Lean.toJson o.expired)]

def renderReadsCorpus : String :=
  String.join (HoiminOracle.AdmissionReads.cases.map fun (r, d) =>
    let clock := HoiminOracle.AdmissionReads.Point.index
    let endpoint := HoiminOracle.AdmissionReads.last r clock d
    let data := HoiminOracle.AdmissionReads.trace r clock d
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("external", Lean.toJson r.external),
      ("token", Lean.toJson r.token), ("deadline", Lean.toJson d),
      ("rows", Lean.toJson (data.map readJson)),
      ("result", Lean.toJson (phaseName endpoint.result))]).compress ++ "\n")

private def cursorJson : HoiminOracle.SharedAdmission.Cursor → Lean.Json
  | .next p => Lean.Json.mkObj [("next", Lean.toJson (readName p))]
  | .done p => Lean.Json.mkObj [("done", Lean.toJson (readName p))]

private def signalName : HoiminOracle.SharedAdmission.Signal → String
  | .live => "live"
  | .waiting => "waiting"
  | .set => "set"

private def sharedOp : HoiminOracle.SharedAdmission.Graph.Op → String
  | .expire => "expire"
  | .askExternal => "ask_external"
  | .askToken => "ask_token"
  | .publishExternal => "publish_external"
  | .publishToken => "publish_token"
  | .first => "first"
  | .second => "second"

def renderSharedCorpus : String :=
  String.join (HoiminOracle.SharedAdmission.Graph.explore.toList.map fun node =>
    let f := node.state
    let owner : Option Nat := match f.owner with
      | .free => none
      | .external id | .both id => some id
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)),
      ("workers", Lean.Json.arr #[cursorJson f.first, cursorJson f.second]),
      ("owner", Lean.toJson owner), ("inner", Lean.toJson f.owner.inner),
      ("signals", Lean.toJson [signalName f.external, signalName f.token]),
      ("expired", Lean.toJson f.expired),
      ("edges", Lean.toJson (node.edges.map fun (op, dest) => (sharedOp op, dest)))]).compress ++ "\n")

private def childWinner : Option HoiminOracle.ChildLifecycle.Winner → String
  | some .cancelled => "cancelled"
  | some .timeout => "timeout"
  | some .exited => "exited"
  | none => "pending"

private def childRow (s : HoiminOracle.ChildLifecycle.State) : Lean.Json :=
  let (task, process, output) := s.phase.guards
  Lean.Json.mkObj [
    ("held", Lean.toJson [s.phase.locks.1, s.phase.locks.2]),
    ("flags", Lean.toJson [s.gates.external == .set, s.gates.token == .set]),
    ("active", Lean.toJson [task, process, output]),
    ("drain", Lean.toJson [s.report.1, s.report.2]),
    ("now", Lean.toJson s.gates.now),
    ("winner", .str (childWinner s.phase.winner))]

open HoiminOracle.ChildLifecycle in
def renderChildCorpus : String :=
  let choices := polls.map fun (token, r) =>
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("kind", .str "poll"),
      ("ready", Lean.toJson [token, r.outputCancel, r.timer, r.wait]),
      ("winner", .str (childWinner (choose (if token then .set else .live) r)))]).compress ++ "\n"
  let traces := schedules.map fun c =>
    let stop := match c.stop with
      | .never => "never"
      | .blocked => "blocked"
      | .watching => "watching"
      | .output => "output"
      | .late => "late"
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("kind", .str "child"),
      ("external", Lean.toJson c.external), ("stop", .str stop),
      ("detached", Lean.toJson c.detached), ("quick", Lean.toJson c.quick),
      ("run", Lean.toJson runLimit), ("local", Lean.toJson c.localLimit),
      ("at_spawn", Lean.toJson c.atSpawn), ("at_watch", Lean.toJson c.atWatch),
      ("rows", Lean.toJson (((sample c).getD []).map childRow))]).compress ++ "\n"
  String.join (choices ++ traces)

private def guardEvent : HoiminOracle.DrainAccounting.Event → String
  | .register => "register"
  | .prepare => "prepare"
  | .spawn => "spawn"
  | .watch => "watch"
  | .dispose => "dispose"
  | .reap true => "reaped"
  | .reap false => "lost_reap"
  | .join true => "joined"
  | .join false => "lost_join"
  | .finish => "finish"

private def drainCountersJson (x : HoiminOracle.DrainAccounting.Counters) : Lean.Json :=
  Lean.Json.mkObj [
    ("active", Lean.toJson [x.tasks, x.processes, x.outputs]),
    ("lost", Lean.toJson [x.reapFailed, x.joinFailed]),
    ("idle", Lean.toJson x.idle),
    ("report", Lean.toJson [x.report.1, x.report.2])]

def renderAccountingCorpus : String :=
  String.join (HoiminOracle.DrainAccounting.table.map fun r =>
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)),
      ("edges", Lean.toJson (r.edges.map fun (e, j) => (guardEvent e, j))),
      ("pairs", Lean.toJson (r.pairs.map drainCountersJson))]).compress ++ "\n")

private def registrationOp : HoiminOracle.DispatchRegistration.Op → String
  | .submit => "submit"
  | .poll => "poll"
  | .abort => "abort"
  | .drop => "drop"
  | .inner e => guardEvent e

open HoiminOracle.DispatchRegistration in
def renderRegistrationCorpus : String :=
  String.join (routes.map fun route =>
    let observations := ((rows .free .free route).getD []).map fun o =>
      Lean.Json.mkObj [
        ("worker", Lean.toJson o.side.toNat), ("op", .str (registrationOp o.op)),
        ("active", Lean.toJson o.active), ("idle", Lean.toJson o.idle)]
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("rows", Lean.toJson observations)]).compress ++ "\n")

def renderShellDrainCorpus : String :=
  String.join (HoiminOracle.ShellDrain.casesToRun.map fun r =>
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("prior", Lean.toJson r.prior),
      ("fresh", Lean.toJson r.fresh), ("settled", Lean.toJson r.settled),
      ("active", Lean.toJson r.active), ("dispatched", Lean.toJson r.dispatched),
      ("admitted", Lean.toJson r.admitted), ("safe", Lean.toJson r.safe),
      ("quiescent", Lean.toJson r.quiescent)]).compress ++ "\n")

def renderEffectQueueCorpus : String :=
  String.join (HoiminOracle.EffectQueue.casesToRun.map fun r =>
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("early", Lean.toJson (r.earlyStops.map (·.name))),
      ("late", .str r.lateStop.name), ("deferred", Lean.toJson r.deferred),
      ("snapshots", Lean.toJson r.snapshots), ("retired", Lean.toJson r.retired)]).compress ++ "\n")

private def resumeJson (item : ResumeCase) : Lean.Json :=
  let status (value : Option HoiminOracle.SessionAudit.Status) :=
    optionJson (value.map HoiminOracle.SessionAudit.statusName)
  Lean.Json.mkObj [
    ("schema", Lean.toJson (2 : Nat)), ("id", .str item.id),
    ("termination", .str (terminationName item.termination)),
    ("close_timed_out", Lean.toJson item.closeTimedOut),
    ("expected_stored", status item.expected.stored),
    ("expected_reused", status item.expected.reused),
    ("expected_fault_error", .str item.expected.faultError),
    ("expected_stored_after_fault", status item.expected.storedAfterFault),
    ("expected_replacement_error", optionJson item.expected.replacementError),
    ("expected_stored_after_replacement", status item.expected.storedAfterReplacement) ]

def renderResumeCorpus : String :=
  String.join (resumeCases.map fun item => (resumeJson item).compress ++ "\n")

private def ensureAudit : IO (Except UInt32 Unit) := do
  unless allSafe do
    IO.eprintln "process output decision table is unsafe"
    return .error 2
  unless sensitivityPasses && drainErrorSensitivity && drainJoinSensitivity && Spool.sensitivity && resumeSensitivity do
    IO.eprintln "process output audit missed a broken family"
    return .error 2
  unless cases.length == 63 && cases.all caseSafe do
    IO.eprintln "process output cases violate the closed contract"
    return .error 2
  unless drainAssignments.length == 27 do
    IO.eprintln "process output drain cases do not cover the closed table"
    return .error 2
  unless Spool.histories.length == 162 && observations.length == 21 do
    IO.eprintln "process spool failure cases do not cover the closed table"
    return .error 2
  unless HoiminOracle.SpoolPartialWrite.inputs.length == 88 &&
      HoiminOracle.SpoolPartialWrite.sensitivity do
    IO.eprintln "process spool partial write audit failed"
    return .error 2
  unless HoiminOracle.SpoolReversal.inputs.length == 86 && HoiminOracle.SpoolReversal.sensitivity do
    IO.eprintln "process spool reversal audit failed"
    return .error 2
  unless HoiminOracle.SpoolCounter.inputs.length == 72 && HoiminOracle.SpoolCounter.sensitivity &&
      HoiminOracle.SpoolCounter.inputs.all HoiminOracle.SpoolCounter.wordCheck do
    IO.eprintln "process spool counter audit failed"
    return .error 2
  unless HoiminOracle.BaselineOutput.inputs.length == 548 && HoiminOracle.BaselineOutput.sensitivity &&
      HoiminOracle.BaselineOutput.inputs.all HoiminOracle.BaselineOutput.wordCheck &&
      HoiminOracle.BaselineOutput.inputs.all HoiminOracle.BaselineOutput.retryCheck do
    IO.eprintln "baseline output audit failed"
    return .error 2
  unless HoiminOracle.BaselineOutput.Delivery.cases.length == 728 do
    IO.eprintln "baseline cancellation cases do not cover the closed table"
    return .error 2
  unless HoiminOracle.BaselineOutput.Handoff.cases.length == 198 do
    IO.eprintln "baseline handoff cases do not cover the closed table"
    return .error 2
  unless HoiminOracle.BaselineOutput.Handoff.Serial.scenarios.length == 126 do
    IO.eprintln "baseline shutdown scenarios do not cover the closed table"
    return .error 2
  unless HoiminOracle.ShutdownWindow.inputs.length == 186 do
    IO.eprintln "shutdown window inputs do not cover the closed table"
    return .error 2
  unless HoiminOracle.CancellationGate.audit do
    IO.eprintln "cancellation gate histories or transition counts changed"
    return .error 2
  unless HoiminOracle.CancellationPool.audit && HoiminOracle.CancellationPool.sensitive do
    IO.eprintln "cancellation pool schedules or admission checks changed"
    return .error 2
  unless HoiminOracle.TimedAdmission.audit && HoiminOracle.TimedAdmission.sensitive do
    IO.eprintln "timed process admission schedules or precedence changed"
    return .error 2
  unless HoiminOracle.AdmissionReads.audit && HoiminOracle.AdmissionReads.sensitive do
    IO.eprintln "process admission read order or lock observations changed"
    return .error 2
  unless HoiminOracle.SharedAdmission.Graph.audit && HoiminOracle.SharedAdmission.Graph.sensitive &&
      HoiminOracle.SharedAdmission.Graph.checkedTable do
    IO.eprintln "shared process admission graph or lock ownership changed"
    return .error 2
  unless HoiminOracle.ChildLifecycle.audit && HoiminOracle.ChildLifecycle.sensitive do
    IO.eprintln "child lock release, wait selection or drain evidence changed"
    return .error 2
  unless HoiminOracle.DrainAccounting.audit && HoiminOracle.DrainAccounting.sensitive do
    IO.eprintln "shared drain counters or accumulated failures changed"
    return .error 2
  unless HoiminOracle.DispatchRegistration.audit && HoiminOracle.DispatchRegistration.sensitive do
    IO.eprintln "shell registration or cancellation handoff changed"
    return .error 2
  unless HoiminOracle.ShellDrain.audit && HoiminOracle.ShellDrain.sensitive do
    IO.eprintln "shell drain evidence or dispatch refusal changed"
    return .error 2
  unless HoiminOracle.EffectQueue.audit && HoiminOracle.EffectQueue.sensitive do
    IO.eprintln "effect queue retirement or protected head changed"
    return .error 2
  unless resumeCases.length == 12 do
    IO.eprintln "process output resume cases do not cover the closed table"
    return .error 2
  return .ok ()

private def writeCorpus (path : System.FilePath) (content : String) : IO UInt32 := do
  match ← ensureAudit with
  | .error code => return code
  | .ok () =>
      if let some parent := path.parent then IO.FS.createDirAll parent
      IO.FS.writeFile path content
      return 0

private def checkCorpus (path : System.FilePath) (content : String) : IO UInt32 := do
  match ← ensureAudit with
  | .error code => return code
  | .ok () =>
      try
        let actual ← IO.FS.readFile path
        if actual == content then return 0
        IO.eprintln s!"stale process output corpus: {path}"
        return 1
      catch error =>
        IO.eprintln s!"cannot check process output corpus {path}: {error}"
        return 1

private def utf8Corpus (action : System.FilePath → String → IO UInt32)
    (path : System.FilePath) : IO UInt32 := do
  match HoiminOracle.BaselineOutput.Utf8.transitions 4 with
  | .error message =>
    IO.eprintln message
    return 2
  | .ok table =>
    let obj := Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("tested", Lean.toJson table.tested),
      ("rows", Lean.toJson table.rows) ]
    action path (obj.compress ++ "\n")

private def printSensitivity : IO UInt32 := do
  IO.println s!"broken_families_detected={sensitivityPasses}"
  IO.println s!"drain_error_detected={drainErrorSensitivity}"
  IO.println s!"drain_join_detected={drainJoinSensitivity}"
  IO.println s!"spool_error_detected={Spool.sensitivity}"
  IO.println s!"partial_write_detected={HoiminOracle.SpoolPartialWrite.sensitivity}"
  IO.println s!"reversal_error_detected={HoiminOracle.SpoolReversal.sensitivity}"
  IO.println s!"counter_error_detected={HoiminOracle.SpoolCounter.sensitivity}"
  IO.println s!"baseline_decoding_detected={HoiminOracle.BaselineOutput.sensitivity}"
  IO.println s!"resume_error_detected={resumeSensitivity}"
  return if sensitivityPasses && drainErrorSensitivity && drainJoinSensitivity &&
    Spool.sensitivity && HoiminOracle.SpoolPartialWrite.sensitivity &&
    HoiminOracle.SpoolReversal.sensitivity && HoiminOracle.SpoolCounter.sensitivity &&
    HoiminOracle.BaselineOutput.sensitivity && resumeSensitivity then 0 else 2

private def printCases : IO UInt32 := do
  for item in cases do IO.println s!"{item.id}={caseSafe item}"
  return if cases.length == 63 && cases.all caseSafe then 0 else 2

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => writeCorpus path renderCorpus
  | ["--check", path] => checkCorpus path renderCorpus
  | ["--output-drain", path] => writeCorpus path renderDrainCorpus
  | ["--check-drain", path] => checkCorpus path renderDrainCorpus
  | ["--output-spool", path] => writeCorpus path renderSpoolCorpus
  | ["--check-spool", path] => checkCorpus path renderSpoolCorpus
  | ["--output-spool-pairs", path] => writeCorpus path renderPairCorpus
  | ["--check-spool-pairs", path] => checkCorpus path renderPairCorpus
  | ["--output-spool-partial", path] => writeCorpus path renderPartialCorpus
  | ["--check-spool-partial", path] => checkCorpus path renderPartialCorpus
  | ["--output-spool-reversal", path] => writeCorpus path renderReversalCorpus
  | ["--check-spool-reversal", path] => checkCorpus path renderReversalCorpus
  | ["--output-spool-counter", path] => writeCorpus path renderCounterCorpus
  | ["--check-spool-counter", path] => checkCorpus path renderCounterCorpus
  | ["--output-baseline", path] => writeCorpus path renderBaselineCorpus
  | ["--check-baseline", path] => checkCorpus path renderBaselineCorpus
  | ["--output-baseline-delivery", path] => writeCorpus path renderDeliveryCorpus
  | ["--check-baseline-delivery", path] => checkCorpus path renderDeliveryCorpus
  | ["--output-baseline-handoff", path] => writeCorpus path renderHandoffCorpus
  | ["--check-baseline-handoff", path] => checkCorpus path renderHandoffCorpus
  | ["--output-baseline-serial", path] => writeCorpus path renderSerialCorpus
  | ["--check-baseline-serial", path] => checkCorpus path renderSerialCorpus
  | ["--output-shutdown-window", path] => writeCorpus path renderWindowCorpus
  | ["--check-shutdown-window", path] => checkCorpus path renderWindowCorpus
  | ["--output-cancellation-gate", path] => writeCorpus path renderGateCorpus
  | ["--check-cancellation-gate", path] => checkCorpus path renderGateCorpus
  | ["--output-cancellation-pool", path] => writeCorpus path renderPoolCorpus
  | ["--check-cancellation-pool", path] => checkCorpus path renderPoolCorpus
  | ["--output-timed-admission", path] => writeCorpus path renderTimedCorpus
  | ["--check-timed-admission", path] => checkCorpus path renderTimedCorpus
  | ["--output-admission-reads", path] => writeCorpus path renderReadsCorpus
  | ["--check-admission-reads", path] => checkCorpus path renderReadsCorpus
  | ["--output-shared-admission", path] => writeCorpus path renderSharedCorpus
  | ["--check-shared-admission", path] => checkCorpus path renderSharedCorpus
  | ["--output-child-lifecycle", path] => writeCorpus path renderChildCorpus
  | ["--check-child-lifecycle", path] => checkCorpus path renderChildCorpus
  | ["--output-drain-accounting", path] => writeCorpus path renderAccountingCorpus
  | ["--check-drain-accounting", path] => checkCorpus path renderAccountingCorpus
  | ["--output-dispatch-registration", path] => writeCorpus path renderRegistrationCorpus
  | ["--check-dispatch-registration", path] => checkCorpus path renderRegistrationCorpus
  | ["--output-shell-drain", path] => writeCorpus path renderShellDrainCorpus
  | ["--check-shell-drain", path] => checkCorpus path renderShellDrainCorpus
  | ["--output-effect-routing", path] => writeCorpus path HoiminOracle.EffectRouting.render
  | ["--check-effect-routing", path] => checkCorpus path HoiminOracle.EffectRouting.render
  | ["--output-effect-queue", path] => writeCorpus path renderEffectQueueCorpus
  | ["--check-effect-queue", path] => checkCorpus path renderEffectQueueCorpus
  | ["--output-utf8", path] => utf8Corpus writeCorpus path
  | ["--check-utf8", path] => utf8Corpus checkCorpus path
  | ["--output-resume", path] => writeCorpus path renderResumeCorpus
  | ["--check-resume", path] => checkCorpus path renderResumeCorpus
  | ["--sensitivity"] => printSensitivity
  | ["--cases"] => printCases
  | _ =>
      IO.eprintln "usage: generate_process_output (--output | --check | --output-drain | --check-drain | --output-spool | --check-spool | --output-spool-pairs | --check-spool-pairs | --output-spool-partial | --check-spool-partial | --output-spool-reversal | --check-spool-reversal | --output-spool-counter | --check-spool-counter | --output-baseline | --check-baseline | --output-baseline-delivery | --check-baseline-delivery | --output-baseline-handoff | --check-baseline-handoff | --output-baseline-serial | --check-baseline-serial | --output-shutdown-window | --check-shutdown-window | --output-cancellation-gate | --check-cancellation-gate | --output-cancellation-pool | --check-cancellation-pool | --output-timed-admission | --check-timed-admission | --output-admission-reads | --check-admission-reads | --output-shared-admission | --check-shared-admission | --output-child-lifecycle | --check-child-lifecycle | --output-drain-accounting | --check-drain-accounting | --output-dispatch-registration | --check-dispatch-registration | --output-shell-drain | --check-shell-drain | --output-effect-routing | --check-effect-routing | --output-effect-queue | --check-effect-queue | --output-utf8 | --check-utf8 | --output-resume | --check-resume) PATH | --sensitivity | --cases"
      return 2

end HoiminOracle.ProcessOutput.Executable

def main (args : List String) : IO UInt32 :=
  HoiminOracle.ProcessOutput.Executable.main args
