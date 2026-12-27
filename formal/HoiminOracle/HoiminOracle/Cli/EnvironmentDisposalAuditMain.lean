import HoiminOracle.EnvironmentDisposalResolution
import HoiminOracle.EnvironmentDisposalITF
import HoiminOracle.EnvironmentBackendITF
import HoiminOracle.EnvironmentCleanupAdmission
import HoiminOracle.EnvironmentPoolSettlement
import HoiminOracle.EnvironmentReachability
import HoiminOracle.EnvironmentRegistration
import HoiminOracle.EnvironmentReport
import HoiminOracle.EnvironmentCleanupEvidence
import HoiminOracle.ManagedEnvironmentCompletion
import Lean.Data.Json

namespace HoiminOracle.Cli.EnvironmentDisposalAuditMain

open Lean HoiminOracle.EnvironmentDisposal

-- The adapter supplies the named OS schedule and observes real child starts.
inductive Schedule where
  | normal | idleCutoff | busy | lostReap | lostOutput | dropped | running | registeredCutoff | concurrent
  deriving Repr, DecidableEq

def prefixEvents : Schedule → List Input
  | .normal => []
  | .idleCutoff => [.admit true false]
  | .busy | .lostReap | .lostOutput => [.admit false true]
  | .dropped => [.admit true true, .dropWaiter]
  | .running => [.admit true true, .spawn, .dropWaiter]
  | .registeredCutoff => [.admit true true, .expiredBeforeSpawn]
  | .concurrent => [.admit true true, .observe]

def events (schedule : Schedule) (outcome : Outcome) : List Input :=
  let quiet := schedule != .lostReap && schedule != .lostOutput
  let resume := if schedule == .concurrent then [Input.observe] else [.admit quiet true]
  prefixEvents schedule ++ resume ++ [.spawn, .finish outcome, .observe]

def termination : Termination → String
  | .exit n => s!"exit:{n}"
  | .timeout => "timeout"
  | .outOfMemory => "oom"
  | .processLimit => "process_limit"
  | .cancelled => "cancelled"

def report (s : State) : String :=
  match observe s with
  | none => "clean"
  | some .deferred => "deferred"
  | some .awaitingReceipt => "awaiting_receipt"
  | some .preSpawnFailure => "rejected_before_spawn"
  | some .missingReceipt => "missing_receipt"
  | some (.failed n) => s!"failed:{n}"
  | some (.unconfirmed o) => s!"unconfirmed:{termination o.termination}:{o.complete}"

def pass : Outcome := ⟨.exit 0, true⟩
def fail : Outcome := ⟨.exit 75, true⟩
def timeout : Outcome := ⟨.timeout, true⟩

def label : Schedule → String
  | .normal => "normal" | .idleCutoff => "idle_cutoff" | .busy => "busy"
  | .lostReap => "lost_reap" | .lostOutput => "lost_output" | .dropped => "dropped"
  | .running => "running"
  | .registeredCutoff => "registered_cutoff" | .concurrent => "concurrent"

def singles : List (Schedule × Outcome) :=
  [Schedule.normal, .idleCutoff, .busy, .lostReap, .lostOutput, .dropped, .running,
    .registeredCutoff, .concurrent].flatMap (fun s => [(s, pass), (s, fail)]) ++
    [(.normal, timeout)]

def pairs : List (Outcome × Outcome) :=
  let outcomes := [pass, fail, timeout]
  outcomes.flatMap fun a => outcomes.map fun b => (a, b)

def receipts : List Outcome :=
  [Termination.exit 0, .exit 75, .timeout, .cancelled, .outOfMemory, .processLimit].flatMap
    fun t => [⟨t, true⟩, ⟨t, false⟩]

private def workerRow (hook : String) (first : Option (List Input)) (es repeated : List Input) : Json :=
  Json.mkObj [("hook", toJson hook),
    ("first", toJson (first.map fun xs => report (run .owed xs))),
    ("firstStarts", toJson (first.map (launches .owed))),
    ("result", toJson (report (run .owed es))), ("again", toJson (report (run .owed repeated))),
    ("starts", toJson (launches .owed repeated))]

def worker (s : Schedule) (o : Outcome) (completedFirst := false) : Json :=
  let es := events s o
  let repeated := if s == .lostReap || s == .lostOutput then es ++ es else es ++ events .normal o
  let first := if completedFirst then some es else
    match s with
    | .normal | .dropped | .running => none
    | _ => some (prefixEvents s)
  workerRow (termination o.termination) first es repeated

def row (name : String) (workers : List Json) (settled : Option (List String) := none)
    (ids : Option (List Nat) := none) : Json :=
  Json.mkObj ([("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("schedule", toJson name), ("workers", toJson workers)] ++
    (settled.toList.map fun results => ("settled", toJson results)) ++
    ids.toList.map fun ws => ("worker_ids", toJson ws))

-- The fixture seeds two dirty leases, pauses the peer and fails the first.
-- The first observation has time to start cleanup but still lacks drain.
open HoiminOracle.ManagedEnvironment HoiminOracle.EnvironmentHandoff in
private def resetPair (n a b : Nat) (left right : Outcome) : Option Json := do
  let dirty := fun w => [.create, .seeded, .launch, .pass].map (Pool.Command.worker w)
  let blocked ← Pool.run n {}
    (dirty a ++ dirty b ++ [.worker b .reset, .worker a .reset, .worker a .failed])
  guard ((Pool.next n blocked (.drain true true)).isNone && (ids n blocked).isEmpty)
  let drained ← Pool.run n blocked [.worker b .failed, .drain true true]
  let workers := ids n drained
  guard (workers == [a, b])
  let commands : List (Batch.Command 2) :=
    [.submit true, .launch 1, .launch 0, .finish 1 right, .finish 0 left, .observe]
  let again := commands ++ [.acquire, .observe]
  let final ← Batch.execute (start 2) again
  let whole ← Pool.run n drained (Global.translate [a, b] again)
  guard (whole.gate == .drained && whole.active == 0 && (List.range n).all fun w =>
    workers.contains w || whole.slots w == .unused)
  let receipts ← (List.finRange 2).mapM fun i => do
    let w ← workers[i.val]?
    let old := drained.slots w
    let localResult ← replay old (again.flatMap (EnvironmentHandoff.events i))
    guard (localResult == view old (final.slots i) && localResult == whole.slots w)
    let first := [Input.admit false true]
    let hook := if i == 0 then left else right
    return workerRow (termination hook.termination) (some first)
      (commands.map (Batch.project i)) (again.map (Batch.project i))
  return row "peer_reset" receipts (ids := some workers)

-- A new list after launch omits the live child. Empty eligibility
-- also cannot distinguish successful publication from a lost receipt.
open HoiminOracle.ManagedEnvironment HoiminOracle.EnvironmentHandoff in
private def poolReplayControls : Bool := Id.run do
  let some seed := Pool.run 1 {} [.worker 0 .create, .worker 0 .failed, .drain true true]
    | return false
  let some live := Pool.next 1 seed (.worker 0 .destroy) | return false
  let some done := Pool.next 1 live (.worker 0 .removed) | return false
  let some lost := Pool.next 1 live (.worker 0 .leak) | return false
  let commands : List (Batch.Command 2) :=
    [.submit true, .launch 1, .cutoff 0, .loseReceipt 1, .leave, .acquire, .submit true, .reject 0]
  let worker := Pool.Command.worker
  let expected := [worker 7 .destroy, worker 7 .leak, worker 1 .destroy, worker 1 .leak]
  return ids 1 seed == [0] && [live, done, lost].all (fun p => (ids 1 p).isEmpty) &&
    live.slots 0 == .destroying && done.slots 0 == .done && lost.slots 0 == .leaked &&
    (Batch.execute (start 2) commands).isSome &&
    Global.translate [1, 7] commands == expected &&
    Global.translate [7, 1] commands != expected &&
    Global.translate [1, 1] commands != expected &&
    Global.translate [1, 7] (commands.take 3) == [worker 7 .destroy] &&
    Global.translate [1, 7] (commands.take 7) != expected

private def peerReset := resetPair 2 0 1 pass fail
private def sparseReset := resetPair 8 1 7 fail pass

-- Two identical commands. Index zero settles while the original waiter
-- is held. Only index one expires and can be submitted on the next call.
private def heldCutoff (name hook : String) (settle : Fin 2 → List (Batch.Command 2)) : Option Json := do
  let first : List (Batch.Command 2) :=
    [.acquire, .reap, .drain, .submit true] ++ settle 0 ++ [.cutoff 1, .observe]
  let second := first ++ [.acquire, .submit true] ++ settle 1 ++ [.observe]
  let again := second ++ [.acquire, .observe]
  let _ ← Batch.execute {} again
  return row name ([0, 1].map fun i =>
    let select := Batch.project (n := 2) i
    workerRow hook (some (first.map select)) (second.map select) (again.map select))

private def failedCutoff :=
  heldCutoff "held_cutoff" (termination fail.termination) fun i => [.launch i, .finish i fail]

-- Keep the registration history of held_cutoff. Lose one supervisor
-- certificate after the first publication, before the second cutoff.
private def blockedCutoff (name : String) (loss : Retry.Event 2) : Option Json := do
  let history := Batch.ITF.lossPath loss
  let retry ← Retry.run {} (history.take 10)
  guard ((Batch.next retry.pool (.submit true)).isSome &&
    (Retry.advance retry (.batch (.submit true))).isNone)
  let _ ← Retry.run {} history
  let select := fun k i => (Retry.commands (history.take k)).map (Batch.project i)
  return row name ([0, 1].map fun i =>
    workerRow (termination fail.termination) (some (select 9 i)) (select 13 i) (select 15 i))

private def lostCases := [blockedCutoff "cutoff_lost_reap" .loseReap,
  blockedCutoff "cutoff_lost_output" .loseOutput]

-- The original worker is stopped, its gate is closed and its deadline
-- has passed. Pause the first cleanup at entry or after argv validation.
open CleanupAdmission in
private def freshAttempt (name : String) (atEntry valid : Bool) : Option Json := do
  let hook := if valid then termination pass.termination else "empty_argv"
  let old : Request String := ⟨hook, ⟨1, 1⟩, 0⟩
  let first := refresh old 2
  let clock : HoiminOracle.AdmissionReads.Clock := fun p =>
    if atEntry || p.index ≥ HoiminOracle.AdmissionReads.Point.finalClock.index then 2 else 1
  let expired := classify first clock valid true
  let second := refresh { first with signals := ⟨0, 1⟩ } 4
  let now := fun _ => 3
  let resumed := classify second now valid true
  guard (expired == .defer && classify first now valid true == .defer &&
    resumed == (if valid then .launch else .reject))
  let i : Fin 1 := 0
  let before : List (Batch.Command 1) :=
    [.acquire, .reap, .drain, .submit true, .leave, command i expired, .acquire, .observe]
  let after := before ++ [.acquire, .submit true, command i resumed] ++
    (if resumed == .launch then [.finish i pass] else []) ++ [.observe]
  let again := after ++ [.acquire, .observe]
  let _ ← Batch.execute {} again
  let select := Batch.project i
  return row name [workerRow second.payload (some (before.map select))
    (after.map select) (again.map select)]

private def freshCases := [freshAttempt "fresh_entry" true true,
  freshAttempt "fresh_setup" false true, freshAttempt "fresh_invalid" true false]

open CleanupAdmission in
private def detectsStale : Bool :=
  let now := fun _ => 3
  let old : Request Unit := ⟨(), ⟨1, 1⟩, 0⟩
  let live := refresh old 4
  classify live now true true == .launch &&
  classify { live with signals := ⟨1, 0⟩ } now true true == .reject &&
  classify { live with signals := ⟨0, 1⟩ } now true true == .reject &&
  classify { live with deadline := old.deadline } now true true == .defer &&
  classify live now true false == .reject

private def rejectedCutoff :=
  heldCutoff "rejected_cutoff" "empty_argv" fun i => [.reject i]

private def rejectedPeer : Option Json := do
  let es : List (Batch.Command 2) :=
    [.acquire, .reap, .drain, .submit true, .reject 0, .launch 1, .finish 1 pass, .observe]
  let again := es ++ [.acquire, .observe]
  let _ ← Batch.execute {} again
  let result := fun (i : Fin 2) hook =>
    workerRow hook none (es.map (Batch.project i)) (again.map (Batch.project i))
  return row "normal" [result 0 "empty_argv", result 1 (termination pass.termination)]

-- Worker zero is held in the child, or between reap and output join.
-- Its peer has already published. Neither of two lock timeouts may
-- release the owner, renew its grant or change the per-ID snapshot.
private def contended (name : String) (held : Outcome) (peerHook : String)
    (peer : List (Batch.Command 2)) : Option Json := do
  let first : List (Batch.Command 2) :=
    [.acquire, .reap, .drain, .submit true, .launch 0] ++ peer ++ [.poll, .poll]
  let completed := first ++ [.finish 0 held, .observe]
  let again := completed ++ [.acquire, .observe]
  let _ ← Batch.execute {} again
  return row name ([0, 1].map fun i =>
    let select := Batch.project (n := 2) i
    let hook := if i == 0 then termination held.termination else peerHook
    workerRow hook (some (first.map select)) (completed.map select) (again.map select))

private def contendedCases : List (Option Json) :=
  [contended "concurrent_running" pass (termination fail.termination) [.launch 1, .finish 1 fail],
   contended "concurrent_running" fail (termination pass.termination) [.launch 1, .finish 1 pass],
   contended "concurrent_join" fail "empty_argv" [.reject 1]]

-- The first owner times out after submission, the second while waiting
-- for authorization. Read the delayed publication before funding a retry.
private def handoff (beforeSpawn : Bool) (o : Outcome) : Option Json := do
  let hooks : List (Batch.Command 2) := if beforeSpawn then [.launch 0, .finish 0 o]
    else [.reject 0, .launch 1]
  let first := [.acquire, .reap, .drain, .submit true] ++ hooks ++ [.ownerTimeout]
  let second := first ++ [.acquire, .ownerTimeout]
  let publication := if beforeSpawn then Batch.Command.cutoff (n := 2) 1 else .finish 1 o
  let settled := second ++ [publication, .acquire, .observe]
  let retry := if beforeSpawn then [Batch.Command.submit (n := 2) true, .launch 1, .finish 1 o] else []
  let completed := settled ++ [.acquire] ++ retry ++ [.observe]
  let again := completed ++ [.acquire, .observe]
  let initial ← Batch.execute {} first
  let waiting ← Batch.execute {} second
  let published ← Batch.execute {} settled
  let _ ← Batch.execute {} again
  let ids := List.finRange 2
  guard (ids.all fun i => initial.slots i == waiting.slots i)
  let workers := ids.map fun i =>
    let select := Batch.project i
    let hook := if !beforeSpawn && i == 0 then "empty_argv" else termination o.termination
    workerRow hook (some (first.map select)) (completed.map select) (again.map select)
  return row (if beforeSpawn then "handoff_entry" else "handoff_join") workers
    (some (ids.map fun i => report (published.slots i)))

private def handoffCases := [pass, fail].flatMap fun o => [handoff true o, handoff false o]

def schedules : List Json :=
  (singles.map fun (s, o) => row (label s) [worker s o]) ++
  (pairs.map fun (a, b) => row "normal" [worker .normal a, worker .normal b]) ++
  [row "running" [worker .running fail, worker .normal pass],
   row "partial_cutoff" [worker .normal pass true, worker .registeredCutoff pass]] ++
  peerReset.toList ++ sparseReset.toList ++ lostCases.filterMap id ++ freshCases.filterMap id ++
  failedCutoff.toList ++ rejectedCutoff.toList ++ rejectedPeer.toList ++
  (contendedCases ++ handoffCases).filterMap id

def projection (o : Outcome) : Json :=
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("termination", toJson (termination o.termination)), ("complete", toJson o.complete),
    ("result", toJson (report (.terminal o)))]

-- Each hook takes its outcome from the position of its own sorted
-- name. Index the ordered, filtered report by the baseline name's rank.
private def issueOrder (left right : State) : List (List Nat) :=
  let byRank := fun (i : Fin 2) => if i = 0 then left else right
  (List.finRange 2).map fun base => (Report.Pair.order byRank base).map Fin.val

-- A public run has one final diagnostic. Repeated internal observations
-- and injected barriers are tested separately through the process handler.
def publicRun (a b : Outcome) : Json :=
  let outcomes := [a, b]
  let left := run .owed (events .normal a)
  let right := run .owed (events .normal b)
  let states := [left, right]
  Json.mkObj [("schema", toJson 2), ("mode", toJson "strict"),
    ("hooks", toJson (outcomes.map fun o => termination o.termination)),
    ("results", toJson (states.map report)),
    ("orderByBaseline", toJson (issueOrder left right)),
    ("exit", toJson (if states.all (fun s => (observe s).isNone) then 0 else 2))]

private def outcomes :=
  [Termination.exit 0, .exit 75, .timeout, .cancelled, .outOfMemory, .processLimit].flatMap fun t =>
  [Output.complete, .closeTimeout, .failed].map fun o => (t, o)

private def outputName : Output → String
  | .complete => "complete" | .closeTimeout => "close_timeout" | .failed => "failed"

def hookCases : List (Origin × Hook × Termination × Output) :=
  [Origin.baseline, .mutant].flatMap fun a =>
  [Hook.create, .reset, .destroy].flatMap fun h =>
  outcomes.map fun (t, o) => (a, h, t, o)

def hookRow (a : Origin) (h : Hook) (t : Termination) (o : Output) : Json :=
  let result := match combine (purpose a h) t o with
    | none => "output_error"
    | some receipt => report (.terminal receipt)
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("origin", toJson (if a == .baseline then "baseline" else "mutant")),
    ("phase", toJson (phaseName h)),
    ("admitted", toJson (admitted (combine (purpose a h) t o))),
    ("diagnostic", toJson (diagnostic h (combine (purpose a h) t o))),
    ("termination", toJson (termination t)),
    ("output", toJson (outputName o)),
    ("result", toJson result)]

namespace TestCompletion

open HoiminOracle.ManagedEnvironment.Completion

def flags : List Reads := [⟨false, false⟩, ⟨true, false⟩, ⟨false, true⟩, ⟨true, true⟩]

-- Each call observes a fresh handler. The receipt and both failure
-- flags are controlled independently of any wall clock.
def rows : List Json := [Origin.baseline, .mutant].flatMap fun a =>
  outcomes.map fun (t, o) =>
    let checks := flags.map fun r =>
      let verdict := test r a t o
      let value := match verdict with
        | .failed => if o == Output.failed then "process.stdout.read" else "process.output.close.timeout"
        | .drain => "environment.drain"
        | .returned status => termination status
      Json.mkObj [("lost_reap", toJson r.reapFailed), ("lost_join", toJson r.joinFailed),
        ("result", toJson value), ("reusable", toJson (reusable verdict))]
    Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
      ("origin", toJson (if a == .baseline then "baseline" else "mutant")),
      ("termination", toJson (termination t)), ("output", toJson (outputName o)),
      ("checks", toJson checks)]

def corpus := String.join (rows.map fun row => row.compress ++ "\n")

def sensitivity : Bool :=
  let ok : Reads := ⟨false, false⟩
  let t := Termination.exit 75
  let late := reads {} [] [.reap false]
  let next := reads {} [.reap false] []
  let good := fun r => test r .mutant t .complete
  rows.length == 36 && flags.length == 4 &&
    reusable (good ok) && !admitted (combine (.hook .reset) t .complete) &&
    !reusable (test ok .mutant .cancelled .complete) &&
    test ok .baseline t .closeTimeout == .failed &&
    test ok .mutant t .closeTimeout == .drain &&
    reusable (good late) && good next == .drain &&
    good (reads {} [] [.join false]) == .drain &&
    flags.all (fun r => reusable (good r) == (r == ok))

end TestCompletion

def routeCases : List (Bool × Bool × Response) :=
  [false, true].flatMap fun r =>
    [(false, r, Response.success)] ++
    [Response.success, .writeError, .flushError, .dropped, .unrelated].map fun d => (true, r, d)

-- The fixture observes workers in registry order, deliberately opposite
-- to lexical name order. Only these three issue classes are rendered.
private def renderReport (rows : Report.Payload) : String :=
  String.intercalate ", " (rows.map fun (name, issue) =>
    match issue with
    | .deferred => s!"environment.destroy: {name} deferred before spawn"
    | .awaitingReceipt => s!"environment.destroy: {name} unconfirmed"
    | .failed code => s!"environment.destroy for {name}: Exit({code}), output Complete"
    | _ => "unsupported fixture issue")

private def refreshCases (failed : Bool) : Option (List (Option String)) := do
  let start := HoiminOracle.EnvironmentHandoff.start 2
  let registered ← Batch.execute start [.submit true]
  let retry ← Batch.execute registered [.launch 0, .finish 0 pass, .cutoff 1, .leave]
  let final ← Batch.execute retry [.acquire, .submit true, .launch 1,
    .finish 1 (if failed then fail else pass), .observe]
  let names := fun (i : Fin 2) => if i == 0 then "h2" else "h1"
  let messages := [registered, retry, final].map fun s =>
    Report.message renderReport (Report.collect names s)
  guard (messages.map Option.isSome == [true, true, failed])
  return messages

private def refreshControls : Bool := Id.run do
  let some [some first, some second, some final] := refreshCases true | return false
  let some [_, _, none] := refreshCases false | return false
  let refresh := Report.Signal.refresh
  let send := fun i => Report.Signal.output (.send i)
  let ack := fun i => Report.Signal.output (.ack i)
  let log := [refresh (some first), refresh (some second), refresh (some final),
    send 1, refresh none, ack 2, send 2]
  return first != second && second != final && Report.writes none log == 1 &&
    log.foldl Report.update none == some (.awaiting 1 final) &&
    (log ++ [ack 1, refresh (some first)]).foldl Report.update none == some .acknowledged

def routeRow (p r : Bool) (d : Response) : Json :=
  let path := match route p r d with
    | .silent => "silent" | .inner => "inner" | .outer => "outer" | .retained => "retained"
  let response := match d with
    | .success => "success" | .writeError => "write_error" | .flushError => "flush_error"
    | .dropped => "dropped" | .unrelated => "unrelated"
  let i := if r then 1 else 2
  let snapshots := (refreshCases p).getD []
  let signals := snapshots.map Report.Signal.refresh ++
    [.output (.send i), .output (reply i d), .output (.send 2)]
  let writes := Report.writes none signals
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("pending", toJson p), ("receipt", toJson r), ("response", toJson response),
    ("snapshots", toJson snapshots), ("writes", toJson writes), ("route", toJson path)]

def observations := [false, true].flatMap fun a => [false, true].map fun b => (a,b)

def closeCases := (observations.map fun (a,b) => (a,b,false)) ++
  [(false,false,true), (false,true,true)]

def deferralRow (a b cleaned : Bool) : Json :=
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("inner", toJson a), ("outer", toJson b), ("cleaned", toJson cleaned),
    ("deferrals", toJson (observeClose a cleaned b))]

def pipeResults (a b : Bool) : List String :=
  [a,b].map fun joined =>
    ((Cleanup.receipt (.exit 75) (Cleanup.heldPipes joined)).map
      (fun o => report (.terminal o))).getD "output_error"

def collectorPair (a b : Bool) : Json :=
  let ds := [Cleanup.heldPipes a, Cleanup.heldPipes b]
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("collectors", toJson [a,b]), ("results", toJson (pipeResults a b)),
    ("cleanup", toJson (ds.foldl HoiminOracle.ProcessOutput.Drain.record true))]

def pipePair : Json := Id.run do
  let some left := Cleanup.receipt (.exit 75) (Cleanup.heldPipes true) | return .null
  let some right := Cleanup.receipt (.exit 75) (Cleanup.heldPipes false) | return .null
  let count := fun joined => Cleanup.reasons true [Cleanup.heldPipes true, Cleanup.heldPipes joined]
  return Json.mkObj [("schema", toJson 2), ("mode", toJson "strict"), ("portablePipes", toJson true),
    ("deferrals", Json.mkObj [("clean", toJson (count true)), ("deferred", toJson (count false))]),
    ("hooks", toJson ["exit:75", "exit:75"]), ("exit", toJson 2),
    ("orderByBaseline", toJson (issueOrder (.terminal left) (.terminal right))),
    ("results", toJson (pipeResults true false))]

def runCases : List (Bool × Bool × Bool × Response) :=
  observations.flatMap fun (c, a) =>
    [(false, Response.success), (true, .success), (true, .writeError), (true, .flushError)].map
      fun (f,r) => (c,a,f,r)

def libraryError (s : Resolution) : Bool :=
  match library s with
  | .error _ => true
  | .ok _ => false

def runRow (c a f : Bool) (r : Response) : Json :=
  let result := scenario c a f r
  let writer := match r with
    | .writeError => "write_error" | .flushError => "flush_error" | _ => "success"
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("finalization", toJson "shell"), ("cancel", toJson c), ("archive", toJson a),
    ("destroy", toJson (if f then 75 else 0)), ("writer", toJson writer),
    ("writes", toJson f.toNat), ("retained", toJson (!result.details.isEmpty)),
    ("libraryError", toJson (libraryError result)), ("exit", toJson (status result.cause))]

def boundaryCases : List (Bool × Bool × Bool × Boundary) :=
  observations.flatMap fun (c,a) =>
  [false,true].flatMap fun f =>
  [Boundary.delivered, .body, .newline, .flush, .barrier, .cleanup].map fun b => (c,a,f,b)

def boundaryRow (c a f : Bool) (b : Boundary) : Json :=
  let initial := beforeDelivery c f
  let save := if !a then Save.unchanged else if c then .interrupted
              else if b == .delivered || b == .cleanup then .unchanged else .failure
  let result := record (EnvironmentDisposal.handoff initial b) (.archive save)
  let fault := match b with
    | .delivered => "none" | .body => "body" | .newline => "newline"
    | .flush => "flush" | .barrier => "barrier" | .cleanup => "cleanup" | .abandoned => "abandoned"
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("finalization", toJson "delivery"), ("cancel", toJson c), ("archive", toJson a),
    ("destroy", toJson (if f then 75 else 0)), ("fault", toJson fault),
    ("requests", toJson (claims false [.permitted, .permitted])),
    ("ack", toJson (b == .delivered)), ("saved", toJson (a && save == .unchanged)),
    ("summary", toJson (status initial.cause)), ("libraryError", toJson (libraryError result)),
    ("exit", toJson (status result.cause))]

inductive Fault where
  | none | close | both | reported
  deriving DecidableEq

def compositionCases : List (Cause × Save × Fault) :=
  [Cause.success, .incomplete, .baseline, .infrastructure, .cancelled].flatMap fun c =>
  [Save.unchanged, .failure, .cutoff, .interrupted].flatMap fun a =>
  [Fault.none, .close, .both, .reported].map fun f => (c,a,f)

def compose (c : Cause) (a : Save) (f : Fault) : Resolution :=
  let es := match f with
    | .none => []
    | .close => [Evidence.failure "close"]
    | .both => [.failure "close", .disposal .retained "id"]
    | .reported => [.disposal .inner "id"]
  es.foldl record (record ⟨c, []⟩ (.archive a))

def compositionRow (c : Cause) (a : Save) (f : Fault) : Json :=
  let result := compose c a f
  let archive := match a with
    | .unchanged => Json.null | .failure => toJson 2
    | .cutoff => toJson 4 | .interrupted => toJson 130
  Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("finalization", toJson "composition"), ("primary", toJson (status c)),
    ("archive", archive), ("close", toJson (f == .close || f == .both)), ("lost", toJson (f == .both)),
    ("reported", toJson (f == .reported)), ("refresh", toJson [false, true]),
    ("details", toJson result.details), ("libraryError", toJson (libraryError result)), ("exit", toJson (status result.cause))]

-- The former projection erased the interrupt when converting a lost
-- receipt to an error. Only an explicit archive override restored it.
def legacyExit (cancel archive failed : Bool) (r : Response) :=
  if archive && cancel then 130 else if failed && r != .success then 2
  else if cancel then 130 else if failed then 2 else 0

def corpus := String.join ((schedules ++ receipts.map projection ++
    pairs.map (fun (a,b) => publicRun a b) ++
    hookCases.map (fun (a,h,t,o) => hookRow a h t o) ++
    routeCases.map (fun (p,r,d) => routeRow p r d) ++
    closeCases.map (fun (a,b,d) => deferralRow a b d) ++ [pipePair] ++
    observations.map (fun (a,b) => collectorPair a b) ++
    runCases.map (fun (c,a,f,r) => runRow c a f r) ++
    boundaryCases.map (fun (c,a,f,b) => boundaryRow c a f b) ++
    compositionCases.map (fun (c,a,f) => compositionRow c a f)).map fun (j : Json) => j.compress ++ "\n")

open Registration in
private def scanSensitivity : Bool := Id.run do
  let initial : Retry.Model 2 := { pool := HoiminOracle.EnvironmentHandoff.start 2 }
  let some first := enter initial | return false
  let some half := nextScan first .visit | return false
  let some live := nextScan half (.event (.batch (.launch 0))) | return false
  -- Without the mutex this would report just one awaiting child.
  let torn := Batch.snapshot half.current.pool
  let some lost := nextScan live (.event .loseOutput) | return false
  let some full := nextScan lost .visit | return false
  let some report := nextScan full (.event (.batch .poll)) | return false
  let some result := nextScan report (.event (.batch (.finish 0 fail))) | return false
  let some returned := nextScan result (.event (.batch (.cutoff 1))) | return false
  let some observed := nextScan returned (.event (.batch .observe)) | return false
  let some peer := nextScan observed (.event (.batch .acquire)) | return false
  return torn 0 == some .awaitingReceipt && torn 1 == some .deferred &&
    Batch.snapshot (complete half).pool 1 == some .awaitingReceipt &&
    (nextScan first (.event (.batch (.launch 0)))).isNone &&
    (nextScan half (.event (.batch (.launch 1)))).isNone &&
    (nextScan half (.event (.batch .poll))).isNone &&
    (nextScan half (.event (.batch (.cutoff 0)))).isNone &&
    (nextScan live (.event (.batch (.finish 0 fail)))).isNone &&
    (nextScan live (.event (.batch .ownerTimeout))).isNone &&
    (nextScan full .visit).isNone && full.todo.isEmpty &&
    (List.finRange 2).all (fun i => Batch.snapshot report.current.pool i == some .awaitingReceipt) &&
    Batch.snapshot peer.current.pool 0 == some (.failed 75) &&
    Batch.snapshot peer.current.pool 1 == some .deferred &&
    (nextScan peer (.event (.batch (.submit true)))).isNone

private def batchSensitivity : Bool := Id.run do
  let start : List (Batch.Command 2) := [.acquire, .drain, .reap, .submit true]
  let some busy := Batch.execute {} (start ++ [.cutoff 0, .launch 1]) | return false
  let some spent := Batch.next busy (.loseReceipt 1) | return false
  let some fresh := Batch.execute spent [.leave, .acquire] | return false
  let some retried := Batch.next fresh (.submit true) | return false
  let some rejected := Batch.next retried (.reject 0) | return false
  let some later := Batch.execute rejected [.observe, .acquire] | return false
  let renewed := { spent with owner := Batch.Owner.ready }
  return (Batch.execute busy [.leave, .acquire, .submit true]).isNone &&
    (Batch.execute busy [.ownerTimeout, .acquire, .submit true]).isNone &&
    (Batch.execute busy [.ownerTimeout, .acquire, .ownerTimeout]).isSome &&
    (Batch.next busy (.cutoff 1)).isNone && (Batch.next spent .ownerTimeout).isNone &&
    (Batch.next spent (.submit true)).isNone && (Batch.next renewed (.submit true)).isSome &&
    (Batch.next fresh (.submit false)).isNone &&
    retried.slots 0 == .registered && retried.slots 1 == .lost &&
    (Batch.next retried (.launch 1)).isNone &&
    (Batch.next retried (.reject 1)).isNone &&
    report (later.slots 0) == "rejected_before_spawn" && started (later.slots 0) == 0 &&
    (Batch.next later (.cutoff 0)).isNone && (Batch.next later (.launch 0)).isNone &&
    (Batch.next later (.submit true)).isNone &&
    (Batch.execute {} (start ++ [.cutoff 0, .cutoff 1, .submit true])).isNone

def sensitivity : Bool :=
  let detects := fun (broken : State → Input → State) =>
    singles.any fun (s, o) =>
      let es := events s o
      report (es.foldl broken .owed) != report (run .owed es)
  let evidence := fun (broken : Outcome → State) =>
    receipts.any fun o => report (broken o) != report (.terminal o)
  let snapshot := fun a b => [report (.terminal a), report (.terminal b)]
  refreshControls && scanSensitivity && poolReplayControls && lostCases.all Option.isSome &&
  freshCases.all Option.isSome && detectsStale &&
  (freshAttempt "invalid_setup" false false).isNone &&
  peerReset.isSome && sparseReset.isSome && (resetPair 8 7 1 fail pass).isNone &&
  (resetPair 8 1 1 pass fail).isNone &&
  failedCutoff.isSome && rejectedCutoff.isSome && rejectedPeer.isSome &&
  (contendedCases ++ handoffCases).all Option.isSome && batchSensitivity &&
  boundaryCases.any (fun (c,a,f,b) =>
    let s := beforeDelivery c f
    !a && (legacyHandoff s b).cause != (EnvironmentDisposal.handoff s b).cause) &&
  claims false [.permitted, .permitted] != 2 &&
  hookCases.any (fun (a,h,t,o) => exitOnly t != admitted (combine (purpose a h) t o)) &&
  hookCases.any (fun (a,h,t,o) =>
    let r := combine (purpose a h) t o
    diagnostic (preparation true) r != diagnostic (preparation false) r) &&
  runCases.any (fun (c,a,f,r) => legacyExit c a f r != status (scenario c a f r).cause) &&
  runCases.any (fun (c,a,f,r) => (scenario c a f r).details != (scenario c a f .success).details) &&
  compositionCases.any (fun (c,a,f) => (compose c a f).cause != (compose c .unchanged f).cause) &&
  compositionCases.any (fun (c,a,f) => overwrite c (compose c a f) != compose c a f) &&
  compositionCases.all (fun (c,a,f) => project c (compose .success a f) == compose c a f) &&
  compositionCases.any (fun (c,a,f) => (compose c a f).details != (compose c a f).details.reverse) &&
  hookCases.any (fun (a,h,t,o) => combine (.test a) t o != combine (purpose a h) t o) &&
  hookCases.any (fun (a,h,t,o) => combine (purpose a h) t .complete != combine (purpose a h) t o) &&
  routeCases.any (fun (p,r,d) => r && route p r d != route p r .success) &&
  routeCases.any (fun (p,r,d) => route p r d != route p false d) &&
  routeCases.any (fun (p,r,d) => d == .unrelated && route p r d != route p r .success) &&
  closeCases.any (fun (a,b,d) => observeClose a d b != deferrals a (b && !d)) &&
  observations.all (fun (a,b) =>
    pipeResults a b == ["unconfirmed:exit:75:false", "unconfirmed:exit:75:false"] &&
    Cleanup.reasons true [Cleanup.heldPipes a, Cleanup.heldPipes b] == (!a || !b).toNat) &&
  runCases.any (fun (c,a,f,r) => c && libraryError (scenario c a f r)) &&
  observations.any (fun (a,b) => deferrals a b != a.toNat + b.toNat) &&
  detects (fun s e => if e == .observe then .terminal pass else step s e) &&
  detects (fun s e => if e == .dropWaiter then .terminal timeout else step s e) &&
  detects (fun s e => if e == .expiredBeforeSpawn then .terminal fail else step s e) &&
  detects (fun s e => if e == .admit false true then .registered else step s e) &&
  detects (fun s e => if e == .admit true false then .terminal timeout else step s e) &&
  detects (fun s e => if e == .finish timeout then .terminal pass else step s e) &&
  evidence (fun o => if o == timeout then .running else .terminal o) &&
  evidence (fun o => .terminal {o with complete := true}) &&
  pipePair != .null && issueOrder (.terminal fail) (.terminal fail) == [[0, 1], [1, 0]] &&
  issueOrder (.terminal pass) (.terminal timeout) == [[1], [1]] &&
  issueOrder (.terminal pass) (.terminal pass) == [[], []] &&
  pairs.any (fun (a,b) => snapshot a b != snapshot b a) &&
  pairs.any (fun (a,b) => snapshot a b != snapshot b b)

-- Exercise the theorem on all ordered pairs of representative slots.
-- Include synthetically assembled snapshots as well as reachable ones.
private def continuations : List (Retry.Model 2) :=
  let slots : List State := [.owed, .registered, .running, .rejected, .lost,
    .terminal pass, .terminal fail, .terminal timeout, .terminal ⟨.exit 0, false⟩]
  slots.flatMap fun left => slots.flatMap fun right =>
    [Batch.Owner.absent, .ready, .spent].flatMap fun owner =>
      [false, true].flatMap fun lostReap => [false, true].map fun lostOutput =>
        { pool := { (HoiminOracle.EnvironmentHandoff.start 2) with
            owner, slots := fun i => if i == 0 then left else right }
          lostReap, lostOutput }

private def checkContinuation (s : Retry.Model 2) : Bool := Id.run do
  let both := List.finRange 2
  let finishOne := fun i => [Batch.Command.launch i, .finish i pass]
  let before := both.flatMap fun i => match s.pool.slots i with
    | .registered => finishOne i
    | .running => [.finish i pass]
    | _ => []
  let owed := both.filter fun i => s.pool.slots i == .owed
  let after := if owed.isEmpty then [] else
    Batch.renewal s.pool.owner ++ [.submit true] ++ owed.flatMap finishOne
  let plan := before ++ after
  -- First check the schedule independently of evidence loss, so a bad
  -- command cannot masquerade as a legitimately blocked submission.
  let some q := Batch.execute s.pool plan | return false
  if Batch.busy q || Batch.pending q then return false
  if !both.all (fun i => Batch.snapshot q i == Retry.retained (Batch.snapshot s.pool i)) then
    return false
  match Retry.run s (plan.map .batch) with
  | none => return !decide (Retry.CanFinish s)
  | some t =>
    return decide (Retry.CanFinish s) && t.lostReap == s.lostReap &&
      t.lostOutput == s.lostOutput && both.all (fun i => t.pool.slots i == q.slots i)

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  if !sensitivity || !TestCompletion.sensitivity then return 1
  match args with
  | ["--check-quint", dir] =>
    if (← Batch.ITF.check dir) != 0 then return 1
    if (← Orphan.ITF.check dir) != 0 then return 1
    Orphan.Backend.ITF.check dir
  | ["--output-completion", path] => IO.FS.writeFile path TestCompletion.corpus *> pure 0
  | ["--check-completion", path] =>
    if (← IO.FS.readFile path) == TestCompletion.corpus then return 0 else return 1
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] => if (← IO.FS.readFile path) == corpus then return 0 else return 1
  | ["--sensitivity"] =>
    if !Batch.ITF.sensitivity || !Orphan.ITF.sensitivity || !Orphan.Backend.ITF.sensitivity ||
        !continuations.all checkContinuation then
      return 1
    IO.println s!"continuations={continuations.length} feasible={continuations.countP (fun s => decide (Retry.CanFinish s))}"
    IO.println s!"delivery={boundaryCases.length}"
    IO.println s!"schedules={schedules.length} pairs={pairs.length} receipts={receipts.length} hooks={hookCases.length} routes={routeCases.length} deferrals={closeCases.length} pipePairs=1 shell={runCases.length} composition={compositionCases.length}"
    return 0
  | _ => return 2

end HoiminOracle.Cli.EnvironmentDisposalAuditMain

def main := HoiminOracle.Cli.EnvironmentDisposalAuditMain.main
