import HoiminOracle.TransitionTrace

namespace HoiminOracle
open Lean (Json toJson)

-- These environment specs have no input label. Reconstruct every move
-- from a complete snapshot of the declared variables, then continue
-- from Lean's state. The caller must combine observationally equal inputs.
structure EnvironmentTrace (S E : Type) where
  start : S
  commands : List E
  advance : S → E → Option S
  row : Nat → S → Json

namespace EnvironmentTrace
variable {S E : Type} [Repr E] (p : EnvironmentTrace S E)

def replay (rows : Array Json) (limit : Nat) : Except String (List E) := do
  unless rows[0]? == some (p.row 0 p.start) do throw "wrong initial state"
  let mut s := p.start
  let mut history := #[]
  for actual in rows[1:] do
    let i := history.size + 1
    let matchesRow := p.commands.filterMap fun c => do
      let t ← p.advance s c
      guard (p.row i t == actual)
      return (c, t)
    let [(c, t)] := matchesRow
      | throw s!"expected a unique successor at row {i}, found {matchesRow.length} after {repr history}"
    history := history.push c
    s := t
  if history.size > limit || (history.size < limit && p.commands.any fun c => (p.advance s c).isSome) then
    throw s!"unexpected trace length {history.size}"
  return history.toList

variable [BEq E]

-- Change one snapshot at a time and preserve indices and length.
def detects (path : List E) (expected : Nat) (breakRow : S → E → S → Option S) : Bool := Id.run do
  let mut s := p.start
  let mut rows := #[p.row 0 s]
  let mut changes : List (Nat × Json) := []
  for c in path do
    let some t := p.advance s c | return false
    let i := rows.size
    if let some b := breakRow s c t then changes := (i, p.row i b) :: changes
    rows := rows.push (p.row i t)
    s := t
  let .ok history := p.replay rows path.length | return false
  return history == path && changes.length == expected &&
    changes.all fun (i, bad) => !(p.replay (rows.set! i bad) path.length).isOk

-- Quint supplies the search budgets and inventory. Only Lean supplies the
-- required command sequences. Never use unchecked filenames from the index.
private def readGroup (index : Json) (group : String) : IO (Nat × List String) := do
  let data ← IO.ofExcept (index.getObjVal? group)
  let limit ← IO.ofExcept (data.getObjValAs? Nat "maxSteps")
  let names ← IO.ofExcept (data.getObjValAs? (List String) "traces")
  if limit == 0 || names.isEmpty then throw (IO.userError s!"empty replay group {group}")
  return (limit, names)

/-- Check the complete inventory, then reconstruct every transition. A short
    sample must be terminal. A scenario must also match its named path. -/
def check (dir : System.FilePath) (stem : String) (scenarios : List (String × List E))
    (variables : List String := ["s"]) : IO UInt32 := do
  let file := dir / s!"{stem}.json"
  let index ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
  let (sampleLimit, samples) ← readGroup index "samples"
  let (scenarioLimit, scheduled) ← readGroup index "scenarios"
  let name := fun suffix : String => s!"{stem}_{suffix}.itf.json"
  let random := (List.range samples.length).map toString
  unless (random.map name).mergeSort == samples &&
      (scenarios.map (fun (suffix, _) => name suffix)).mergeSort == scheduled do
    throw (IO.userError s!"{file}: inventory disagrees with the sample numbers or Lean scenarios")
  unless scenarios.all (fun (_, path) => path.length ≤ scenarioLimit) do
    throw (IO.userError s!"{file}: step limit would truncate a required schedule")
  let files := random ++ scenarios.map Prod.fst
  let names := samples ++ scheduled
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith (stem ++ "_") && name.endsWith ".itf.json" && !names.contains name then
      throw (IO.userError s!"unregistered trace {name}")
  let mut count := 0
  for suffix in files do
    let file := dir / name suffix
    let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
    let .arr rows ← IO.ofExcept (doc.getObjVal? "states") | throw (IO.userError s!"{file}: no states")
    unless doc == Json.mkObj [
        ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
        ("vars", toJson variables), ("states", .arr rows)] do
      throw (IO.userError s!"{file}: bad ITF envelope")
    let required := scenarios.lookup suffix
    let limit := if required.isSome then scenarioLimit else sampleLimit
    let history ← IO.ofExcept ((p.replay rows limit).mapError fun reason => s!"{file}: {reason}")
    if let some path := required then
      unless history == path do throw (IO.userError s!"{file}: wrong {suffix} history")
    count := count + history.length
  IO.println s!"checked {files.length} {stem} traces, {count} transitions"
  return 0

end EnvironmentTrace
end HoiminOracle
