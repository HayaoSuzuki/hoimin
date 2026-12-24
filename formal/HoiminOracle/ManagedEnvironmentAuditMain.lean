import HoiminOracle.ManagedEnvironmentITF
import Lean.Data.Json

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

def expected (c : Case) : Json := Id.run do
  let es := c.workers.flatten
  let baseline := es.find? fun e => [.pass, .kill, .timeout].contains e
  let code : Nat := if es.contains .reaped then 130
    else if es.contains .failed || es.contains .leak then 2
    else if baseline == some .kill || baseline == some .timeout then 3
    else if es.contains .timeout then 4 else 0
  let results := es.filterMap fun e => match e with
    | .pass => some "survived" | .kill => some "killed"
    | .timeout => some "timeout" | _ => none
  -- In this two-candidate fixture, SIGINT drains the remaining selection.
  -- A fatal reset only closes the already announced mutant.
  let statuses := if es.contains .reaped then ["not_run", "not_run"]
    else if es.contains .failed && es.contains .reset then ["not_run"]
    else results.drop 1
  return Json.mkObj [("schema", toJson 2), ("mode", toJson "strict"),
    ("id", toJson c.name), ("exit", toJson code),
    ("calls", toJson (c.workers.zipIdx.map (fun (es, w) => observations w es))),
    ("results", toJson statuses)]

def corpus := String.join (schedules.map fun c => (expected c).compress ++ "\n")

-- Validate a serial interleaving of every per-handle fixture. A failed
-- baseline or preparation has already stopped the scheduler.
private def validSession (c : Case) : Bool := Id.run do
  let n := c.workers.length
  let commands := c.workers.zipIdx.flatMap fun (es, i) =>
    es.map (Pool.Command.worker i)
  let atGate := fun g => commands.filter fun cmd => match cmd with
    | .worker _ e => gate e == g
    | _ => false
  let some active := Pool.Session.run n {} (atGate .accepting) | return false
  let stop := if active.pool.gate == .accepting then [Pool.Command.stop] else []
  let some done := Pool.Session.run n active
    (stop ++ atGate .closed ++ [.drain true true] ++ atGate .drained)
    | return false
  let exits := c.workers.flatten.filter fun e => [.pass, .kill, .timeout].contains e
  return done.kills == (exits.drop 1).count .kill &&
    (List.range n).all fun i => [Slot.done, .leaked].contains (done.pool.slots i)

def inputCorpus : String := Id.run do
  let mut rows := []
  for path in ["pyproject.toml", "seed.sql"] do
    for a in [0, 1] do
      for b in [0, 1] do
        for c in [0, 1] do
          let row := Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
            ("path", toJson path), ("reads", toJson [a,b,c]),
            ("accepted", toJson (consistent a [b,c]))]
          rows := (row.compress ++ "\n") :: rows
  return String.join rows.reverse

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

def sensitivity : Bool :=
  let read : ReadProject := fun _ => some ("project", [("seed", "old")])
  let hook := commandView "project" "worker" (some "mutant") true
  let lastOnly := fun (first : Nat) (later : List Nat) => later.getLast? == some first
  poolSensitivity && consistent 0 [0,0] && (consistent 0 [1,0] != lastOnly 0 [1,0]) &&
  decide (hook ≠ {hook with root := hook.cwd}) &&
  decide (hook ≠ {hook with mutant := some "mutant"}) &&
  verifyEnvironment read .plain &&
  verifyEnvironment read (.managed ⟨"database", "project", [("seed", "old")]⟩) &&
  !verifyEnvironment read (.managed ⟨"database", "project", [("seed", "new")]⟩) &&
  decide (certify .closed 0 true false = .closed) &&
  decide (certify .closed 0 true true = .drained) &&
  schedules.all validSession && schedules.all (fun c => c.workers.all fun es =>
    replay es == some (if es.contains .leak then Slot.leaked else .done)) &&
  (replay (base ++ [.launch])).isNone &&
  (replay (base ++ reuse .timeout ++ [.launch])).isNone &&
  (replay [.create, .failed, .launch]).isNone &&
  (replay (base ++ [.reset, .failed, .kill])).isNone &&
  (replay (finish base ++ [.destroy])).isNone &&
  (step .closed .ready .launch).isNone && (step .closed .dirty .destroy).isNone &&
  (step .drained .running .destroy).isNone

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  if !sensitivity then return 1
  match args with
  | ["--check-quint", dir] => Pool.ITF.check dir
  | ["--output-inputs", path] => IO.FS.writeFile path inputCorpus *> pure 0
  | ["--check-inputs", path] => if (← IO.FS.readFile path) == inputCorpus then return 0 else return 1
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] => if (← IO.FS.readFile path) == corpus then return 0 else return 1
  | ["--sensitivity"] => return if Pool.ITF.sensitivity then 0 else 1
  | _ => return 2
