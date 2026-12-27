import HoiminOracle.ManagedSelectionITF
import HoiminOracle.ManagedEnvironmentITF
import HoiminOracle.ManagedEnvironmentIsolation
import HoiminOracle.ManagedEnvironmentOutcomes
import HoiminOracle.ManagedEnvironmentStickyITF
import HoiminOracle.ManagedEnvironmentSupervisorITF
import HoiminOracle.ManagedEnvironmentBinding
import HoiminOracle.ManagedEnvironmentRoutingCases
import HoiminOracle.ManagedEnvironmentSparseCases
import HoiminOracle.ManagedEnvironmentAdmission
import HoiminOracle.ManagedEnvironmentReuse
import HoiminOracle.ManagedEnvironmentDrain
import HoiminOracle.EnvironmentSessionHandoff
import HoiminOracle.MutationScoreExitPolicyJson

namespace HoiminOracle.Cli.ManagedEnvironmentAuditMain

open Lean HoiminOracle.ManagedEnvironment

structure Case where
  name : String
  workers : List (List Event)
  deriving Inhabited

def base : List Event := [.create, .seeded, .launch, .pass]
def reuse (result : Event) : List Event := [.reset, .seeded, .launch, result]
def finish (es : List Event) : List Event := es ++ [.destroy, .removed]
def normal := base ++ reuse .pass ++ reuse .kill

def schedules : List Case := [
  ⟨"serial", [finish normal]⟩,
  ⟨"parallel", [finish (base ++ reuse .pass), finish [.create, .seeded, .launch, .kill]]⟩,
  ⟨"timeout", [finish (base ++ reuse .timeout ++ reuse .kill)]⟩,
  ⟨"create", [finish [.create, .failed]]⟩,
  ⟨"reset", [finish (base ++ [.reset, .failed])]⟩,
  ⟨"hookTimeout", [finish (base ++ [.reset, .failed])]⟩,
  ⟨"destroy", [normal ++ [.destroy, .leak]]⟩,
  ⟨"cancel", [finish (base ++ [.reset, .reaped])]⟩,
  ⟨"baselineFailure", [finish [.create, .seeded, .launch, .kill]]⟩,
  ⟨"baselineTimeout", [finish [.create, .seeded, .launch, .timeout]]⟩]

def gate : Event → Gate
  | .reaped => .closed
  | .destroy | .leak | .removed => .drained
  | _ => .accepting

def replay (es : List Event) : Option Slot :=
  es.foldlM (fun s e => step (gate e) s e) Slot.unused

def observable : Event → Option String
  | .create => some "create" | .reset => some "reset"
  | .launch => some "test" | .destroy => some "destroy" | _ => none

def observations (worker : Nat) (es : List Event) : List (List String) := Id.run do
  let mut baseline := worker == 0
  let mut rows := []
  for e in es do
    if let some phase := observable e then
      let hook := phase != "test"
      let view := commandView "project" "worker" (if baseline then none else some "mutant") hook
      rows := [phase, view.cwd, view.root, view.mutant.getD "none"] :: rows
      if !hook then baseline := false
  return rows.reverse

private def receiptRow (row : Isolation.Receipt) (result : Event) : Json :=
  -- The probe deliberately uses exit 75 for a failing baseline. A
  -- timed-out probe records its intended zero before the sleep.
  let intrinsic := if result == .kill then (if row.writer == 1 then 75 else 1) else 0
  let code := HoiminOracle.DatabaseIsolation.probeCode row.writer row.before row.after intrinsic
  Json.mkObj [("writer", toJson row.writer), ("before", toJson row.before),
    ("after", toJson row.after), ("code", toJson code)]

open HoiminOracle.MutationScoreExitPolicy in
def expected (c : Case) : Json := Id.run do
  let some receipts := Isolation.receipts 1 c.workers | return .null
  let es := c.workers.flatten
  let exits := es.filter Event.returned
  if receipts.length != exits.length then return .null
  -- In this two-candidate fixture, SIGINT drains the remaining selection.
  -- A fatal reset only closes the already announced mutant.
  let pending := if es.contains .reaped then 2
    else if es.contains .failed && es.contains .reset then 1 else 0
  let os := Notifications.outcomes (exits.drop 1) pending
  let statuses := os.map HoiminOracle.DatabaseIsolation.Report.score
  let flags : RunFlags := {
    interrupted := es.contains .reaped
    infrastructureError := es.contains .failed || es.contains .leak
    baselineFailed := exits.head?.any (· != .pass) }
  let report := observe statuses flags
  return Json.mkObj [("schema", toJson 3), ("mode", toJson "strict"),
    ("id", toJson c.name), ("exit", toJson report.exitCode), ("counts", Wire.countsWithScore report),
    ("candidateEvents", HoiminOracle.DatabaseIsolation.Report.orderJson (c.workers.length == 2) os),
    ("calls", toJson (c.workers.zipIdx.map (fun (es, w) => observations w es))),
    ("receipts", toJson (receipts.zipWith receiptRow exits)), ("results", Wire.statusesJson statuses)]

def corpus := String.join (schedules.map fun c => (expected c).compress ++ "\n")

-- Validate a serial interleaving of every per-handle fixture. A failed
-- baseline or preparation has already stopped the scheduler.
open HoiminOracle.EnvironmentHandoff HoiminOracle.EnvironmentDisposal.Batch in
private def validSession (c : Case) : Bool := Id.run do
  let n := c.workers.length
  let commands := c.workers.zipIdx.flatMap fun (es, i) =>
    es.map (Pool.Command.worker i)
  let atGate := fun g => commands.filter fun cmd => match cmd with
    | .worker _ e => gate e == g
    | _ => false
  let some active := Pool.Session.run n {} (atGate .accepting) | return false
  let some counted := Scoring.results n {} (atGate .accepting) | return false
  let stop := if active.pool.gate == .accepting then [Pool.Command.stop] else []
  let some drained := Pool.Session.run n active (stop ++ atGate .closed ++ [.drain true true])
    | return false
  let ws := ids n drained.pool
  let starts : List (Command ws.length) := if ws.isEmpty then [] else [.submit true]
  let commands := starts ++ (List.finRange ws.length).flatMap fun i =>
    let es := c.workers[ws.get i]?.getD []
    let code := if es.contains .leak then 75 else 0
    [.launch i, .finish i ⟨.exit code, true⟩]
  let some final := execute (start ws.length) commands | return false
  let replayed := Global.translate ws commands
  let some done := Pool.Session.run n drained replayed | return false
  if Scoring.results n drained replayed != some [] then return false
  let exits := c.workers.flatten.filter Event.returned
  return !pending final && !busy final && replayed == atGate .drained &&
    done.passed == active.passed && done.kills == active.kills &&
    counted == (exits.drop 1).filterMap Scoring.status &&
    done.kills == (HoiminOracle.MutationScoreExitPolicy.summarize counted).killed &&
    (List.range n).all fun i => [Slot.done, .leaked].contains (done.pool.slots i)

-- The definition is parsed first but merged last. Exact reads alternate
-- between paths so an earlier conflict takes precedence over the merge.
def versions : List (Nat × Nat × Nat) :=
  [0, 1].flatMap fun a => [0, 1].flatMap fun b => [0, 1].map fun c => (a,b,c)

def inputCase (p s : Nat × Nat × Nat) : String × Inputs.Records :=
  let (p₀, p₁, p₂) := p
  let (s₀, s₁, s₂) := s
  let project := fun n : Nat => ("pyproject.toml", toString n)
  let seed := fun n : Nat => ("seed.sql", toString n)
  match Inputs.run [] [seed s₀, project p₁, seed s₁, project p₂, seed s₂] with
  | .error path => (path, [])
  | .ok exacts =>
    match Inputs.run exacts [project p₀] with
    | .error _ => ("definition", [])
    | .ok records => ("ok", records)

def inputCorpus : String := String.join <| versions.flatMap fun p => versions.map fun s =>
  let (outcome, records) := inputCase p s
  let triple := fun t : Nat × Nat × Nat => toJson [t.1, t.2.1, t.2.2]
  let row := Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("project", triple p), ("seed", triple s), ("outcome", toJson outcome),
    ("records", toJson records)]
  row.compress ++ "\n"

-- The baseline handle is idle, but another worker has a live reservation.
-- Losing that reservation from the counter would allow premature disposal.
def poolSensitivity : Bool := Id.run do
  let start := base.map (Pool.Command.worker 0)
  let peer := [.create, .seeded, .launch].map (Pool.Command.worker 1)
  let some blocked := Pool.run 2 {} (start ++ peer ++ [.worker 0 .reset, .worker 0 .failed])
    | return false
  let drain := Pool.Command.drain true true
  let destroy := Pool.Command.worker 0 .destroy
  let early := { blocked with active := 0 }
  let some quiet := Pool.next 2 blocked (.worker 1 .reaped) | return false
  let some released := Pool.run 2 quiet [drain, destroy, .worker 0 .removed] | return false
  return blocked.active == 1 && blocked.gate == .closed &&
    (Pool.next 2 blocked drain).isNone && (Pool.next 2 blocked destroy).isNone &&
    (Pool.next 2 early drain).isSome && Pool.count 2 early.slots != early.active &&
    (Pool.next 2 quiet (.drain true false)).isNone &&
    (Pool.next 2 quiet (.drain false true)).isNone &&
    (Pool.next 2 released destroy).isNone &&
    (Pool.next 2 released (.worker 1 .destroy)).isSome

-- Count the phase inside each command view. Comparing a whole view
-- with the phase string used to skip every public database receipt.
private def checkReceipts (c : Case) : Bool := Id.run do
  let some rows := Isolation.receipts 1 c.workers | return false
  let views := c.workers.zipIdx.flatMap fun (es, w) => observations w es
  let launches := views.countP fun v => v.head? == some "test"
  return rows == (List.range' 1 launches).map Isolation.clean &&
    c.workers.all fun es =>
      let count := es.count .launch
      (Isolation.replay HoiminOracle.DatabaseIsolation.initial (List.range (count + 1)) es).isNone &&
      (count == 0 || (Isolation.replay HoiminOracle.DatabaseIsolation.initial [] es).isNone)

def sensitivity : Bool :=
  let read : ReadProject := fun _ => some ("project", [("seed", "old")])
  let hook := commandView "project" "worker" (some "mutant") true
  let lastOnly := fun (first : Nat) (later : List Nat) => later.getLast? == some first
  (inputCase (0,1,1) (0,0,0)).1 == "definition" &&
  (inputCase (0,1,1) (0,1,0)).1 == "seed.sql" &&
  (inputCase (0,1,0) (0,0,1)).1 == "pyproject.toml" &&
  (inputCase (1,1,1) (0,0,0)).2 == [("pyproject.toml","1"), ("seed.sql","0")] &&
  poolSensitivity && consistent 0 [0,0] && (consistent 0 [1,0] != lastOnly 0 [1,0]) &&
  decide (hook ≠ {hook with root := hook.cwd}) &&
  decide (hook ≠ {hook with mutant := some "mutant"}) &&
  verifyEnvironment read .plain &&
  verifyEnvironment read (.managed ⟨"database", "project", [("seed", "old")]⟩) &&
  !verifyEnvironment read (.managed ⟨"database", "project", [("seed", "new")]⟩) &&
  decide (certify .closed 0 true false = .closed) &&
  decide (certify .closed 0 true true = .drained) &&
  schedules.all (fun c => expected c != .null && checkReceipts c) && schedules.any (fun c =>
    (Isolation.receipts 1 c.workers).any fun rows => rows.length > 1) &&
  schedules.all validSession && validSession ⟨"empty", []⟩ &&
  ([Event.outOfMemory, .processLimit].all fun e =>
    validSession ⟨"limit", [finish (base ++ reuse e ++ reuse .kill)]⟩ &&
    !validSession ⟨"after_limit_baseline", [finish [.create, .seeded, .launch, e], finish base]⟩) &&
  Scoring.result (.returned .outOfMemory) == some .outOfMemory &&
  Scoring.result (.returned .processLimit) == some .processLimit &&
  Scoring.result (.returned .cancelled) == none &&
  !validSession ⟨"unfinished", [base ++ [.destroy]]⟩ &&
  !validSession ⟨"duplicate", [finish base ++ [.destroy]]⟩ &&
  !validSession ⟨"baseline_peer", [finish [.create, .failed], finish base]⟩ &&
  schedules.all (fun c => c.workers.all fun es =>
    replay es == some (if es.contains .leak then Slot.leaked else .done)) &&
  (replay (base ++ [.launch])).isNone &&
  (replay (base ++ reuse .timeout ++ [.launch])).isNone &&
  (replay [.create, .failed, .launch]).isNone &&
  (replay (base ++ [.reset, .failed, .kill])).isNone &&
  (replay (finish base ++ [.destroy])).isNone &&
  (step .closed .ready .launch).isNone && (step .closed .dirty .destroy).isNone &&
  (step .drained .running .destroy).isNone

namespace SelectionCases
open Inputs Preflight

-- Edits at three separate observations. Each is relative to the
-- original bytes, so a later "stable" explicitly restores prior edits.
abbrev Case := String × String × String × String

def casesToRun : List Case :=
  [("missing","stable","stable","stable"), ("plain","invalid","project","seed"),
   ("explicit","invalid","stable","stable"), ("explicit","stable","stable","project"),
   ("explicit","stable","project","stable")] ++
  ["database","queue"].flatMap fun n =>
    [(n,"stable","stable","stable"), (n,"seed","seed","seed")] ++
    (["project","invalid","hook","seed"].map fun e => (n,e,"stable","stable")) ++
    (["project","hook","seed","missing","excluded","extra","unrelated"].map fun e =>
      (n,"stable",e,"stable")) ++
    (["project","invalid","hook","seed","missing","extra"].map fun e => (n,"stable","stable",e))

def files (edit : String) : Records :=
  let value := fun key => if edit == key then "new" else "old"
  [project (value "project"), ("seed.sql", value "seed")] ++
    (if edit == "missing" || edit == "excluded" then [] else [("hook.py", value "hook")]) ++
    (if edit == "extra" then [("extra.sql", "new")] else []) ++
    (if edit == "unrelated" then [("note.txt", "new")] else [])

def resolve (n edit : String) : Option Records := do
  if n == "plain" then return []
  if n == "explicit" then return [(project (if edit == "project" then "new" else "old"))]
  guard (n != "missing" && edit != "invalid" && edit != "missing")
  (Inputs.run [] (files edit)).toOption

def outcome (c : Case) : String := Id.run do
  let (n, load, copy, now) := c
  let some prepared := resolve n "stable" | return "prepare"
  let managed := n != "plain" && n != "explicit"
  let parsed := if load == "invalid" then none else some (if load == "project" then "new" else "old")
  if managed && !reload prepared parsed then return "reload"
  let snapshot : Snapshot := {
    entries := files copy
    matched := if managed then ["seed.sql", "extra.sql"] else []
    required := (prepared.map Prod.fst).filter fun path => copy != "excluded" || path != "hook.py" }
  let live := resolve n now
  if live != some prepared then return "live"
  if !preflight prepared live snapshot then return "snapshot"
  return if managed then n else "plain"

def corpus : String := String.join <| casesToRun.map fun c =>
  let (n, load, copy, now) := c
  let row := Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
    ("selection", toJson n), ("reload", toJson load), ("copy", toJson copy),
    ("live", toJson now), ("outcome", toJson (outcome c))]
  row.compress ++ "\n"

def sensitivity : Bool :=
  casesToRun.length == 43 &&
  outcome ("database","seed","stable","stable") == "database" &&
  outcome ("database","project","stable","stable") == "reload" &&
  outcome ("database","seed","seed","seed") == "live" &&
  outcome ("database","stable","seed","stable") == "snapshot" &&
  outcome ("queue","stable","excluded","stable") == "queue" &&
  outcome ("queue","stable","missing","stable") == "snapshot" &&
  outcome ("queue","stable","extra","stable") == "snapshot" &&
  outcome ("plain","invalid","project","seed") == "plain"

end SelectionCases

namespace Reservation

open Admission HoiminOracle.DispatchRegistration

-- Seal the registry at the indicated barrier. The hook and the test
-- have separate entry reads. Each successful fixture child exits zero.
inductive Barrier where
  | unpolled | before | hook | test
  deriving DecidableEq, Repr

inductive Signal where
  | live | token | gate | deadline
  deriving DecidableEq, Repr

def casesToRun : List (Barrier × Signal × Bool) :=
  [(.unpolled, .live, false), (.before, .live, false), (.test, .live, true)] ++
  [Barrier.hook, .test].flatMap fun b =>
    [Signal.live, .token, .gate, .deadline].map fun signal => (b, signal, false)

def sample (signal : Signal) : Sample :=
  { requests := ⟨if signal == .gate then 1 else 0, if signal == .token then 1 else 0⟩
    clock := fun _ => if signal == .deadline then 1 else 0 }

def request (barrier : Barrier) (signal : Signal) (detach : Bool) : Option Reuse.Request := do
  let first ← next .submitted (if barrier == .unpolled then .drop else .poll)
  let ticket ← if detach then next first .drop else some first
  let hook := sample (if barrier == .hook then signal else .live)
  return { ticket, sealed := barrier == .before, hook, test := sample signal, deadline := 1
           receipt := some ⟨.exit 0, true⟩, result := .returned (.exit 0) }

def policy (prior : Slot) (barrier : Barrier) (signal : Signal) (detach : Bool) : Option Outcome :=
  (request barrier signal detach).map (Reuse.decideRequest prior)

def reason : HoiminOracle.AdmissionReads.Point → String
  | .entryClock | .finalClock => "process.deadline.before_spawn"
  | _ => "process.cancelled.before_spawn"

-- Hold one submitted request at the first lifecycle load, then drop it
-- between loads. A fresh, expired poll sees both certificates but has
-- no budget to submit. The final funded call can spend the obligation.
def dropPolls (reset : Bool) : Option (List (List Bool)) := do
  let before := if reset then base.map (Pool.Command.worker 0) else []
  let closed ← Pool.run 1 {} (before ++ [.stop])
  let fresh := Drain.repeatPoll Drain.dropped.joined
  let sampleOne := fun (reads : Drain.Reads) (now : Nat) =>
    let observed := Drain.observe reads
    [observed.evidence.1, observed.evidence.2, Drain.submits 1 closed reads now 1]
  guard (!Drain.submits 1 closed Drain.dropped 0 1)
  return [sampleOne Drain.dropped 1, sampleOne fresh 1, sampleOne fresh 0]

def dropControls : Bool := Id.run do
  let some closed := Pool.run 1 {} (base.map (Pool.Command.worker 0) ++ [.stop]) | return false
  let allowed := fun tickets => Drain.submits 1 closed (Drain.repeatPoll (Drain.frame tickets)) 0 1
  return allowed [.discarded] && !allowed [.submitted] && !allowed [.owned false .queued] &&
    !allowed [.owned false (.finished true true true)] &&
    !allowed [.owned false (.finished false false true)] &&
    !allowed [.owned false (.finished false true false)] &&
    allowed [.owned false (.finished false true true)] &&
    dropPolls true == some [[false,false,false], [true,true,false], [true,true,true]] &&
    dropPolls false == some [[false,false,false], [true,true,false], [true,true,false]]

def row (reset : Bool) (b : Barrier) (signal : Signal) (detach : Bool) : Option Json := do
  let seed ← request .test .live false
  let current ← request b signal detach
  let prior := if reset then Reuse.finish .unused seed else .unused
  let outcome := Reuse.decideRequest prior current
  let phase := if Reuse.preparation prior == .reset then "environment.reset" else "environment.create"
  let (hook, code, detail) := match outcome with
    | .discarded => (false, "discarded", none)
    | .unavailable => (false, "environment.unavailable", none)
    | .deniedHook p => (false, phase, some (reason p))
    | .failedHook => (true, phase, none)
    | .deniedTest p => (true, reason p, none)
    | .attempted => (true, if detach then "detached" else "exit:0", none)
  let calls := if reset then [seed, current] else [current]
  let log := Reuse.history .unused calls
  let last := calls.foldl Reuse.finish .unused
  guard (replay log == some last)
  guard (log.filterMap Reuse.mark == Reuse.pairs (log.count .reset) ++ Reuse.pending last)
  let lease ← match last with
    | .unused => some "unused"
    | .dirty => some "needs_reset"
    | .retired => some "quarantined"
    | _ => none
  let barrier := match b with
    | .unpolled => "unpolled" | .before => "before" | .hook => "hook" | .test => "test"
  let input := match signal with
    | .live => "live" | .token => "token" | .gate => "gate" | .deadline => "deadline"
  let polls ← if b == .unpolled then dropPolls reset else some []
  let expected := Json.mkObj [("hook", toJson hook), ("test", toJson (outcome == .attempted)),
    ("code", toJson code), ("detail", toJson detail), ("lease", toJson lease), ("polls", toJson polls)]
  return Json.mkObj [("schema", toJson 2), ("mode", toJson "internal-fixture"),
    ("reset", toJson reset), ("barrier", toJson barrier), ("signal", toJson input),
    ("detach", toJson detach), ("expected", expected)]

def rows := [false, true].flatMap fun reset =>
  casesToRun.filterMap fun (b, signal, detach) => row reset b signal detach

def corpus := String.join (rows.map fun r => r.compress ++ "\n")

private def cycles : Bool := Id.run do
  let some ok := request .test .live false | return false
  let some dropped := request .unpolled .live false | return false
  let ignored := { ok with sealed := true }
  let cancel := { ok with result := .returned .cancelled }
  let noReset := { ok with receipt := none }
  let release := { ok with result := .returned .processLimit }
  let script := [ok, dropped, release, cancel, ok]
  let log := Reuse.history .unused script
  return log == base ++ reuse .processLimit ++ [.reset, .seeded, .launch, .reaped] &&
    script.foldl Reuse.finish .unused == .retired &&
    Reuse.history .unused [ok, noReset, ok] == base ++ [.reset, .failed] &&
    Reuse.history .unused [ok, ignored] == base &&
    (replay (base ++ [.reset, .reset])).isNone &&
    (replay (base ++ [.reset, .seeded, .launch, .reaped, .reset])).isNone

def sensitivity : Bool :=
  cycles && dropControls && rows.length == 22 && [Slot.unused, .dirty].all fun prior =>
    let live := policy prior .test .live false
    live == some .attempted && policy prior .hook .live false == live &&
    policy prior .test .live true == live && policy prior .before .live false != live &&
    (decideRun (.owned true .queued) prior false (sample .live) (sample .live) 1 false == .failedHook) &&
    [Signal.token, .gate, .deadline].all fun signal =>
      let late := policy prior .test signal false
      late != live && late != policy prior .hook signal false

end Reservation

namespace BindingCases

open Contention (Command)
open HoiminOracle.EnvironmentDisposal.CleanupAdmission (Request refresh classify)

-- Register in one fixed order. Poll one at a time so that the first
-- successful reservation, including a mutant, need not be ticket zero.
abbrev Ticket := Fin 3
def ids := List.finRange 3
def orders := ids.flatMap fun i => (ids.erase i).flatMap fun j =>
  ((ids.erase i).erase j).map fun l => [i, j, l]

def context (i : Ticket) : Binding.Context :=
  ⟨81 + i.val, s!"worker-{i.val}", s!"run-{i.val}",
    if i == 0 then none else some s!"mutant-{i.val}", (256 + i.val) * 1024 * 1024, 8 + i.val⟩

def script (order : List Ticket) : List (Command 3) :=
  ids.map (fun i => .act i .submit) ++ (order.flatMap fun i =>
    [.act i .poll, .act i .claim, .act i (.publish true), .act i .release, .act i .leave]) ++ [.close]

def inherited : Binding.Env
  | .other "HOIMIN_RUN_ID_EXTRA" => some "preserved"
  | _ => some "stale"

def receipt (name phase : String) (h : Binding.Hook) : Option Json := do
  let v := Binding.install inherited h.payload (some h.handle)
  guard (v (.canonical .handle) == some name)
  guard ([Binding.Field.worker, .runId, .mutant, .handle].all fun f =>
    (v (.variant f "mixed")).isNone)
  return Json.mkObj [("phase", toJson phase), ("cwd", toJson h.payload.cwd),
    ("worker", toJson (v (.canonical .worker))), ("run", toJson (v (.canonical .runId))),
    ("mutant", toJson (v (.canonical .mutant))), ("extra", toJson (v (.other "HOIMIN_RUN_ID_EXTRA")))]

def row (order : List Ticket) : Option Json := do
  let cmds := script order
  let worker := fun (_ : Ticket) => 0
  let last ← Contention.run worker {} cmds
  guard (last.sealed && last.slots 0 == .dirty && Contention.claims worker 0 {} cmds == order)
  let first ← order.head?
  let draw := fun i : Ticket => s!"lease-{i.val}"
  let saved ← Binding.saved worker "project" context draw 0 cmds
  guard (saved.handle == draw first && saved.payload == Binding.prepare "project" (context first) true)
  let pairs ← order.mapM fun i => do
    let hook := if i == first then saved else Binding.reset saved "project" (context i)
    let phase := if i == first then "create" else "reset"
    let before ← receipt saved.handle phase hook
    let test ← receipt saved.handle "test" ⟨Binding.prepare "project" (context i) false, hook.handle⟩
    return [before, test]
  -- Closed token and gate from the original request. Cross one cutoff
  -- at entry and fund a second attempt while the original is expired.
  let original : Request Binding.Hook := ⟨saved, ⟨1, 1⟩, 1⟩
  let late := refresh original 2
  let retry := refresh late 4
  let clock := fun _ => 3
  guard (classify original clock true true == .reject && classify late clock true true == .defer &&
    classify retry clock true true == .launch)
  let p := late.payload.payload
  let destroy ← receipt saved.handle "destroy" retry.payload
  let pending := Json.mkObj [("effect", toJson p.effect), ("memory", toJson p.memory),
    ("processes", toJson p.processes)]
  return Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
    ("order", toJson (order.map Fin.val)), ("pending", pending),
    ("calls", toJson (pairs.flatten ++ [destroy]))]

def rows := orders.filterMap row
def corpus := String.join (rows.map fun r => r.compress ++ "\n")

def sensitivity : Bool :=
  rows.length == 6 && orders.eraseDups.length == 6 &&
  (row [0, 1, 1]).isNone && (row [1, 2, 0] != row [0, 2, 1]) &&
  ids.all fun i =>
    let p := Binding.prepare "project" (context i) true
    let h : Binding.Hook := ⟨p, "first"⟩
    (receipt "second" "reset" h).isNone &&
    (Binding.identity (Binding.bind inherited "first") p (.canonical .handle)).isNone &&
    (ids.erase i).all fun j =>
      receipt "first" "destroy" h != receipt "first" "destroy" (Binding.reset h "project" (context j))

end BindingCases

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  if !sensitivity || !SelectionCases.sensitivity then return 1
  match args with
  | ["--check-quint", dir] =>
    if (← Pool.ITF.check dir) != 0 then return 1
    if (← Contention.ITF.check dir) != 0 then return 1
    if (← Contention.Supervisor.ITF.check dir) != 0 then return 1
    if (← Contention.Sticky.ITF.check dir) != 0 then return 1
    ManagedSelection.ITF.check dir
  | ["--output-inputs", path] => IO.FS.writeFile path inputCorpus *> pure 0
  | ["--output-selection", path] => IO.FS.writeFile path SelectionCases.corpus *> pure 0
  | ["--check-selection", path] =>
    if (← IO.FS.readFile path) == SelectionCases.corpus then return 0 else return 1
  | ["--output-routing", path] => IO.FS.writeFile path Routing.Cases.corpus *> pure 0
  | ["--check-routing", path] =>
    if (← IO.FS.readFile path) == Routing.Cases.corpus then return 0 else return 1
  | ["--output-sparse", path] => IO.FS.writeFile path Sparse.Cases.corpus *> pure 0
  | ["--check-sparse", path] =>
    if (← IO.FS.readFile path) == Sparse.Cases.corpus then return 0 else return 1
  | ["--output-binding", path] => IO.FS.writeFile path BindingCases.corpus *> pure 0
  | ["--check-binding", path] =>
    if (← IO.FS.readFile path) == BindingCases.corpus then return 0 else return 1
  | ["--output-admission", path] => IO.FS.writeFile path Reservation.corpus *> pure 0
  | ["--check-admission", path] =>
    if (← IO.FS.readFile path) == Reservation.corpus then return 0 else return 1
  | ["--check-inputs", path] => if (← IO.FS.readFile path) == inputCorpus then return 0 else return 1
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] => if (← IO.FS.readFile path) == corpus then return 0 else return 1
  | ["--sensitivity"] =>
    return if Pool.ITF.sensitivity && Contention.ITF.sensitivity &&
        Contention.Supervisor.ITF.sensitivity &&
        Contention.Sticky.ITF.sensitivity && BindingCases.sensitivity && Routing.Cases.sensitivity &&
        Sparse.Cases.sensitivity && Reservation.sensitivity && ManagedSelection.ITF.sensitivity
      then 0 else 1
  | _ => return 2

end HoiminOracle.Cli.ManagedEnvironmentAuditMain

def main := HoiminOracle.Cli.ManagedEnvironmentAuditMain.main
