import Lean.Data.Json

namespace HoiminOracle.TransitionTrace
open Lean (Json toJson)

def number (n : Nat) : Json := Json.mkObj [("#bigint", .str (toString n))]

def tag (name : String) (value : Json := Json.mkObj [("#tup", .arr #[])]) : Json :=
  Json.mkObj [("tag", .str name), ("value", value)]

structure Protocol (S E R : Type) where
  name : String
  stem : String
  modelName : Option String := none
  start : S
  accepted : R
  initialReply : R := accepted
  commands : List E
  dispatch : E → Json
  snapshot : S → R → Json
  step : S → E → Option (S × R)

structure History (S E : Type) where
  finalState : S
  inputs : List (S × E)
  accepted : List E

namespace Protocol
variable {S E R : Type} (p : Protocol S E R)

private def variableName (field : String) := p.name ++ "::" ++ p.modelName.getD p.name ++ "Model::" ++ field

def row (index : Nat) (command : Json) (s : S) (reply : R) : Json :=
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]),
    (p.variableName "dispatch", command), (p.variableName "s", p.snapshot s reply)]

def initial := p.row 0 (tag "Init") p.start p.initialReply

variable [Repr S] [Repr E] [BEq R]

-- Only dispatch is input. The next transition always starts from Lean's
-- state, including when the callback was rejected.
def replay (rows : Array Json) : Except String (History S E) := do
  unless rows[0]? == some p.initial do throw s!"wrong initial {p.name} state"
  let mut state := p.start
  let mut events := #[]
  let mut accepted := #[]
  for actual in rows[1:] do
    let index := events.size + 1
    let command ← actual.getObjVal? (p.variableName "dispatch")
    let some e := p.commands.find? (fun e => p.dispatch e == command)
      | throw s!"unexpected command at {index}: {command.compress}"
    let some (next, reply) := p.step state e
      | throw s!"disabled command at {index}: {repr e} in {repr state}"
    let expected := p.row index command next reply
    unless expected == actual do
      throw s!"state {index} after {repr e}: expected {expected.compress}, got {actual.compress}"
    events := events.push (state, e)
    if reply == p.accepted then accepted := accepted.push e
    state := next
  return ⟨state, events.toList, accepted.toList⟩

def encode (events : List E) : Except String (Array Json) := do
  let mut rows := #[p.initial]
  let mut s := p.start
  for e in events do
    let some (t, v) := p.step s e | throw s!"disabled {repr e} in {repr s}"
    rows := rows.push (p.row rows.size (p.dispatch e) t v)
    s := t
  return rows

-- Replay a valid control, then change exactly one existing observation
-- in its final snapshot. A misspelt key cannot count as a detection.
def detect (name : String) (events : List E) (field : String) (value : Json) : IO Unit := do
  let control ← IO.ofExcept (p.encode events)
  let _ ← IO.ofExcept (p.replay control)
  let key := p.variableName "s"
  let state ← IO.ofExcept (control.back!.getObjVal? key)
  let original ← IO.ofExcept (state.getObjVal? field)
  if original == value then throw (IO.userError s!"unchanged control: {name}")
  let changed := control.back!.setObjVal! key (state.setObjVal! field value)
  if (p.replay (control.set! (control.size - 1) changed)).isOk then
    throw (IO.userError s!"accepted mutation: {name}")
  IO.println s!"{name}_detected=true"

variable [BEq E] [BEq S]

def fixedSchedule (required : List E) (history : History S E) : Bool :=
  history.inputs.length == (if required.isEmpty then 24 else 12) &&
    (required.isEmpty || history.accepted == required)

private def checkTrace (source : String) (required : List E)
    (schedule : List E → History S E → Bool) : Except String (History S E) := do
  let doc ← Json.parse source
  let .arr rows ← doc.getObjVal? "states" | throw "expected states"
  unless doc == Json.mkObj [
      ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
      ("vars", toJson [p.variableName "s", p.variableName "dispatch"]), ("states", .arr rows)] do
    throw s!"wrong {p.name} trace envelope"
  let history ← p.replay rows
  unless schedule required history do
    throw s!"wrong schedule ending in {repr history.finalState}, accepted {repr history.accepted}"
  return history

-- Include final states as well as sources. Closure under every enabled
-- input then accounts for every state reachable from the initial state.
def checkCoverage (histories : List (History S E)) : Except String (Nat × Nat) := do
  let inputs := (histories.flatMap (·.inputs)).eraseDups
  let states := (p.start :: histories.map (·.finalState) ++ inputs.map Prod.fst).eraseDups
  for s in states do
    for e in p.commands do
      if (p.step s e).isSome && !inputs.contains (s, e) then
        throw s!"missing {p.name} transition: {repr s} with {repr e}"
  return (states.length, inputs.length)

def checkFiles (dir : System.FilePath) (scenarios : List (String × List E))
    (schedule : List E → History S E → Bool := fixedSchedule)
    (siblingStems : List String := []) :
    IO (Except String (List (History S E))) := do
  let random : List (String × List E) := (List.range 4).map fun n => (toString n, [])
  let files := (random ++ scenarios).map fun (name, required) =>
    (s!"{p.stem}_{name}.itf.json", required)
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith (p.stem ++ "_") && name.endsWith ".itf.json" &&
        !(siblingStems.any fun stem => name.startsWith (stem ++ "_")) &&
        !(files.map Prod.fst).contains name then
      return .error s!"unregistered {p.name} trace: {name}"
  let mut histories := []
  for (name, required) in files do
    match p.checkTrace (← IO.FS.readFile (dir / name)) required schedule with
    | .error reason => return .error s!"{name}: {reason}"
    | .ok history => histories := history :: histories
  return .ok histories

def check (dir : System.FilePath) (scenarios : List (String × List E)) : IO UInt32 := do
  let histories ← IO.ofExcept (← p.checkFiles dir scenarios)
  let count := (histories.map (·.inputs.length)).sum
  match p.checkCoverage histories with
  | .error reason =>
    IO.eprintln reason
    return 1
  | .ok (states, inputs) =>
    IO.println s!"checked {histories.length} {p.name} traces, {count} transitions, {states} states, {inputs} distinct state/input pairs"
  return 0

end Protocol
end HoiminOracle.TransitionTrace
