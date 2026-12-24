import HoiminOracle.ManagedEnvironmentPool
import HoiminOracle.TransitionTrace

namespace HoiminOracle.ManagedEnvironment.Pool.ITF

open Lean (Json toJson)
open TransitionTrace

-- The shared gate abstracts over the baseline and ordinary test phases.
-- Keep the additional Quint observations here, outside the safety proof.
private structure Snapshot where
  pool : State := {}
  baseline : Bool := true
  seeded : Nat → Bool := fun _ => false
  expired : Nat → Bool := fun _ => false
  errors : Nat := 0
  kills : Nat := 0

private def commands : List Command :=
  [.stop, .drain true true] ++ [0, 1].flatMap fun i =>
    [.create, .reset, .seeded, .failed, .launch, .pass, .kill, .timeout,
      .reaped, .destroy, .removed, .leak].map (Command.worker i)

private def advance (s : Snapshot) (c : Command) : Option Snapshot := do
  let pool ← next 2 s.pool c
  match c with
  | .stop | .drain .. => return { s with pool }
  | .worker w e =>
    -- Restrict the local relation to managed_environment.step. Shutdown
    -- records interrupted work by reap. Only Pass completes its baseline.
    if s.pool.gate == .accepting then
      guard (!s.baseline || (w == 0 && e != .kill && e != .timeout))
    else
      guard (e == .reaped || e == .destroy || e == .removed || e == .leak)
    return {
      pool
      baseline := s.baseline && e != .pass
      seeded := fun i => if i != w then s.seeded i else
        e == .seeded || (s.seeded i && e != .launch)
      expired := fun i => if i == w then e == .timeout else s.expired i
      errors := s.errors + if e == .failed || e == .leak then 1 else 0
      kills := s.kills + if e == .kill then 1 else 0 }

private def phase (s : Snapshot) : String :=
  match s.pool.gate with
  | .accepting => if s.baseline then "Baseline" else "Testing"
  | .closed => "Stopping"
  | .drained => "Drained"

private def slotName (expired : Bool) : Slot → String
  | .unused => "Unused" | .creating => "Creating" | .resetting => "Resetting"
  | .ready => "Ready" | .running => "Running"
  | .dirty => if expired then "Expired" else "Dirty"
  | .retired => "Quarantined" | .destroying => "Destroying"
  | .done => "Done" | .leaked => "Leaked"

private def pairMap (f : Nat → Json) : Json :=
  Json.mkObj [("#map", toJson ([0, 1].map fun i => [number i, f i]))]

private def row (index : Nat) (s : Snapshot) : Json :=
  let slot := s.pool.slots
  let fields := Json.mkObj [
    ("phase", tag (phase s)), ("slot", pairMap fun i => tag (slotName (s.expired i) (slot i))),
    ("seeded", pairMap fun i => toJson (s.seeded i)),
    ("creates", pairMap fun i => number (allocated (slot i))),
    ("destroys", pairMap fun i => number (destroyed (slot i))),
    ("errors", number s.errors), ("kills", number s.kills),
    ("detections", number s.kills), ("stale", toJson false)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

-- These ITF rows carry no input label. Require a unique enabled successor
-- matching the entire row, and continue from that Lean state.
private def replay (rows : Array Json) : Except String (List Command) := do
  unless rows[0]? == some (row 0 {}) do throw "wrong initial pool"
  let mut s : Snapshot := {}
  let mut history := #[]
  for actual in rows[1:] do
    let i := history.size + 1
    let matchesRow := commands.filterMap fun c => do
      let t ← advance s c
      guard (row i t == actual)
      return (c, t)
    let [(c, t)] := matchesRow
      | throw s!"expected a unique successor at row {i}, found {matchesRow.length} after {repr history}"
    history := history.push c
    s := t
  if history.size > 24 || (history.size < 24 && commands.any fun c => (advance s c).isSome) then
    throw s!"unexpected trace length {history.size}"
  return history.toList

private def peerFailure : List Command :=
  [.worker 0 .create, .worker 0 .seeded, .worker 0 .launch, .worker 0 .pass,
   .worker 1 .create, .worker 1 .seeded, .worker 1 .launch, .worker 0 .reset,
   .worker 0 .failed, .worker 1 .reaped, .drain true true,
   .worker 0 .destroy, .worker 1 .destroy, .worker 1 .leak, .worker 0 .removed]

-- Change one row without changing its index or the rest of the history.
-- Reject premature drain, a repeated state and a dropped error.
def sensitivity : Bool := Id.run do
  let mut s : Snapshot := {}
  let mut rows := #[row 0 s]
  let mut changes : List (Nat × Json) := []
  for c in peerFailure do
    let some t := advance s c | return false
    let i := rows.size
    let broken := match c with
      | .worker 1 .reaped => some { s with pool := { s.pool with gate := .drained } }
      | .worker 1 .destroy => some s
      | .worker 1 .leak => some { t with errors := s.errors }
      | _ => none
    if let some b := broken then changes := (i, row i b) :: changes
    rows := rows.push (row i t)
    s := t
  let .ok history := replay rows | return false
  return history == peerFailure && changes.length == 3 &&
    changes.all fun (i, bad) => !(replay (rows.set! i bad)).isOk

def check (dir : System.FilePath) : IO UInt32 := do
  let files := ["0", "1", "2", "3", "peerFailureStep_0"]
  let names := files.map fun suffix => s!"managed_environment_{suffix}.itf.json"
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith "managed_environment_" && name.endsWith ".itf.json" && !names.contains name then
      throw (IO.userError s!"unregistered managed environment trace {name}")
  let mut count := 0
  for suffix in files do
    let file := dir / s!"managed_environment_{suffix}.itf.json"
    let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
    let .arr rows ← IO.ofExcept (doc.getObjVal? "states") | throw (IO.userError s!"{file}: no states")
    unless doc == Json.mkObj [
        ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
        ("vars", toJson ["s"]), ("states", .arr rows)] do
      throw (IO.userError s!"{file}: bad ITF envelope")
    let history ← IO.ofExcept ((replay rows).mapError fun reason => s!"{file}: {reason}")
    if suffix == "peerFailureStep_0" && history != peerFailure then
      throw (IO.userError s!"{file}: wrong peer failure history")
    count := count + history.length
  IO.println s!"checked {files.length} managed environment traces, {count} transitions"
  return 0

end HoiminOracle.ManagedEnvironment.Pool.ITF
