import HoiminOracle.WorkerSettlementTeam
import HoiminOracle.TransitionTrace

namespace HoiminOracle.WorkerSettlement.Team
open Lean (Json toJson)
open TransitionTrace (Protocol number tag)

def Mode.code : Mode → Nat
  | .active => 0
  | .draining => 1
  | .verify => 2
  | .cleanup => 3
  | .report => 4
  | .closeSession => 5
  | .done => 6
  | .diagnostic => 7
  | .eof => 8

def Cause.code : Cause → Nat
  | .cancel => 0
  | .deadline => 1
  | .disk => 2

def pending (s : State) := if s.mode == .draining then queue s.workers else []

def needsStart (s : State) : Bool :=
  (pending s).head?.any fun n => s.workers[n]?.any fun w => w.phase == .drainStart

namespace ITF

def commands : List Command :=
  [.global, .stop .cancel, .stop .deadline, .stop .disk] ++
    [0,1].flatMap fun n => [.ack n .killed, .ack n .survived, .ack n .timeout,
      .drain n, .probe .identity n, .probe .worker n, .probe .wrong n]

private def outcome : Outcome → Nat
  | .killed => 1
  | .survived => 2
  | .timeout => 4
  | .outOfMemory => 5
  | .processLimit => 6
  | .error => 7

private def kind : Probe → String
  | .identity => "identity"
  | .worker => "worker"
  | .wrong => "wrong"

def dispatch : Command → Json
  | .ack n o => tag "Ack" (Json.mkObj [("worker", number n), ("outcome", number (outcome o))])
  | .drain n => tag "Drain" (Json.mkObj [("worker", number n)])
  | .stop cause => tag "Stop" (Json.mkObj [("cause", number cause.code)])
  | .global => tag "Global"
  | .probe k n => tag "Probe" (Json.mkObj [("kind", .str (kind k)), ("worker", number n)])

private def status (w : Worker) : Nat :=
  match w.log.executions.head?, w.phase with
  | some o, _ => outcome o
  | none, .drainStart | none, .drainFinish .notRun | none, .settled .notRun => 3
  | _, _ => 0

private def snapshot (s : State) (_ : Unit) : Json :=
  let ws := s.workers
  let timedOut := (List.range ws.length).filter fun i =>
    ws[i]?.any fun w => w.log.executions.contains .timeout
  Json.mkObj [
    ("stages", toJson (ws.map fun w => number w.stage)),
    ("status", toJson (ws.map fun w => number (status w))),
    ("counted", toJson (ws.map fun w => number w.log.counts.length)),
    ("started", toJson (ws.map fun w => w.log.starts != 0)),
    ("finished", toJson (ws.map fun w => !w.log.finishes.isEmpty)),
    ("mode", number s.mode.code), ("queue", toJson ((pending s).map number)),
    ("drainStart", toJson (needsStart s)), ("exhausted", toJson s.exhausted),
    ("cause", s.cause.elim (Json.mkObj [("#bigint", .str "-1")]) fun c => number c.code),
    ("timedOut", Json.mkObj [("#set", toJson (timedOut.map number))])]

private def protocol (session : Bool) : Protocol State Command Unit :=
  { name := if session then "WorkersSession" else "Workers"
    modelName := some "Workers"
    stem := if session then "workers_session" else "workers"
    start := initial 2, accepted := (), commands, dispatch, snapshot
    step := fun s e => (transition session s e).map fun next => (next, ()) }

private def scripts (session : Bool) : List (String × List Command) :=
  let tail := List.replicate (if session then 3 else 2) Command.global
  let finish := [.global, .global] ++ tail
  let run := if session then 6 else 5
  let reverse := fun o => List.replicate (run + 1) (Command.ack 1 o) ++
    List.replicate run (.ack 0 .killed) ++ [.global] ++ tail
  let interrupt := fun o => List.replicate 3 (Command.ack 1 o) ++
    [.stop .cancel, .drain 0, .drain 0, .drain 1] ++ finish
  let both := [Command.drain 0, .drain 0, .drain 1, .drain 1]
  [("reverseStep_0", reverse .survived), ("timeoutStep_0", reverse .timeout),
   ("completedStopStep_0", interrupt .killed), ("timeoutStopStep_0", interrupt .timeout),
   ("startStopStep_0", [.ack 0 .killed, .stop .deadline] ++ both ++ finish),
   ("runningStopStep_0", [.ack 0 .killed, .ack 0 .killed, .ack 1 .killed, .ack 1 .killed,
     .stop .disk, .global, .drain 0, .drain 1] ++ finish),
   ("measuredCleanupStep_0", [.stop .deadline] ++ both ++ [.global, .global, .stop .disk] ++ tail)]

private def randomInput : State × Command → Bool
  | (s, .ack n .timeout) => s.workers[n]?.any fun w => w.phase == .running
  | _ => true

private def schedule (required : List Command) (h : TransitionTrace.History State Command) : Bool :=
  if required.isEmpty then h.inputs.all randomInput &&
    (h.inputs.length == 24 || (h.inputs.length < 24 && h.finalState.mode == .done))
  else h.accepted == required && h.finalState.mode == .done

def check (dir : System.FilePath) : IO UInt32 := do
  for session in [false, true] do
    let p := protocol session
    let siblings := if session then [] else ["workers_session"]
    let histories ← IO.ofExcept (← p.checkFiles dir (scripts session) schedule siblings)
    let count := (histories.map (·.inputs.length)).sum
    IO.println s!"checked {histories.length} {p.name} histories, {count} transitions"
  return 0

-- Replay the control first, then change only one field in its final row.
private def detect (name : String) (events : List Command) (field : String) (value : Json) :
    IO Unit := do
  let p := protocol true
  let mut rows := #[p.initial]
  let mut s := p.start
  for e in events do
    let some t := transition true s e | throw (IO.userError s!"disabled control: {name}")
    rows := rows.push (p.row rows.size (dispatch e) t ())
    s := t
  let _ ← IO.ofExcept (p.replay rows)
  let key := "WorkersSession::WorkersModel::s"
  let last := rows.back!.setObjVal! key ((snapshot s ()).setObjVal! field value)
  if (p.replay (rows.set! (rows.size - 1) last)).isOk then
    throw (IO.userError s!"accepted mutation: {name}")
  IO.println s!"{name}_detected=true"

def sensitivity : IO UInt32 := do
  let pendingSave := List.replicate 3 (Command.ack 1 .timeout)
  let stopped := pendingSave ++ [.stop .cancel]
  let counts := fun n => toJson [number 0, number n]
  detect "count_before_save" pendingSave "counted" (counts 1)
  detect "lose_pending_count" stopped "counted" (counts 0)
  detect "lose_timeout" stopped "timedOut" (Json.mkObj [("#set", .arr #[])])
  detect "reverse_queue" stopped "queue" (toJson [number 1, number 0])
  detect "skip_synthetic_start" stopped "drainStart" (.bool false)
  detect "double_count" (stopped ++ [.drain 0, .drain 0, .drain 1])
    "counted" (toJson [number 1, number 2])
  detect "early_disk_drain" (pendingSave ++ [.stop .disk]) "counted" (counts 1)
  detect "lose_cancellation" (stopped ++ [.drain 0, .drain 0, .drain 1, .global, .global,
    .stop .disk]) "cause" (number 2)
  return 0

end ITF
end HoiminOracle.WorkerSettlement.Team
