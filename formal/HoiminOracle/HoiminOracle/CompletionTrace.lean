import HoiminOracle.CompletionRefinement
import Lean.Data.Json

namespace HoiminOracle.Completion.Trace
open Lean (Json toJson)

def number (n : Nat) : Json := Json.mkObj [("#bigint", .str (toString n))]

private def setOfRows (xs : List Json) : Json := Json.mkObj [("#set", .arr xs.toArray)]

private def work : Work → Nat × List Nat
  | .budget => (0, [])
  | .reset => (1, [])
  | .cleanup ids => (3, ids)
  | .output => (4, [])

private def result : Result → String
  | .issued => "issued" | .overflow => "overflow" | .ok => "ok" | .wrong => "wrong"
  | .mismatch => "reservation_mismatch" | .duplicate => "duplicate" | .retired => "retired"
  | .unknown => "unknown" | .notPending => "not_pending" | .retiredAll => "retired_all"

abbrev Fields := List (String × Json)

private def dispatch (next : Nat) (cmd : Option Command) : Fields :=
  let (op, id, kind, reservations) := match cmd with
    | none => ("init", 0, 0, [])
    | some .retire => ("retire", 0, 0, [])
    | some (.issue w) => ("issue", next, work w)
    | some (.complete id .failure) => ("complete", id, 2, [])
    | some (.complete id (.success w)) => ("complete", id, work w)
  [("op", .str op), ("id", number id), ("kind", number kind),
    ("reservations", toJson (reservations.map number))]

-- A seeded history represents all IDs below first by its initial floor.
-- Enumerate only the finite suffix, even when next is u64::MAX.
private def snapshot (first : Nat) (s : Ledger) (j : Journal) : Fields :=
  let ids := (List.range (s.next - first)).map (first + ·)
  let pending := ids.filterMap fun n => (s.pending n).map fun w =>
    let (kind, reservations) := work w
    Json.mkObj [("id", number n), ("kind", number kind),
      ("reservations", toJson (reservations.map number))]
  [("nextId", number s.next), ("floor", number s.cursor.floor),
    ("pending", setOfRows pending), ("gaps", setOfRows ((ids.filter s.cursor.gaps).map number)),
    ("retired", setOfRows ((ids.filter s.retired).map number)),
    ("completed", setOfRows ((ids.filter fun n => j.slot n == .done).map number))]

structure State where
  first : Nat
  ledger : Ledger
  journal : Journal

def start (first : Nat) : State := ⟨first, .seed first, .seed first⟩

def initial (s : State) : Fields :=
  dispatch s.first none ++ [("result", .str "init")] ++ snapshot s.first s.ledger s.journal

def advance (s : State) (cmd : Command) : Except String (State × Fields) := do
  let (l, r) := s.ledger.step cmd
  let (j, expected) := s.journal.step cmd
  unless r == expected do throw s!"journal disagrees on {repr cmd}"
  let fields := dispatch s.ledger.next (some cmd) ++ [("result", .str (result r))] ++
    snapshot s.first l j
  return (⟨s.first, l, j⟩, fields)

private def key (field : String) := "Completion::CompletionModel::" ++ field

private def row (index : Nat) (fields : Fields) : Json :=
  Json.mkObj (("#meta", Json.mkObj [("index", toJson index)]) ::
    fields.map (fun (name, value) => (key name, value)))

-- Compare the ITF sets without depending on iteration order. Sorting keeps
-- duplicates visible. The reservation lists inside requests stay ordered.
private def normalize (actual : Json) : Except String Json := do
  let mut normalized := actual
  for name in ["pending", "gaps", "retired", "completed"] do
    let value ← actual.getObjVal? (key name)
    let .arr items ← value.getObjVal? "#set" | throw s!"bad {name} set"
    unless value == setOfRows items.toList do throw s!"malformed {name}"
    let sorted := items.toList.mergeSort fun a b => a.compress ≤ b.compress
    normalized := normalized.setObjVal! (key name) (setOfRows sorted)
  return normalized

private def candidates (s : Ledger) : List Command :=
  let issue := if s.next > 4 then [] else
    [.issue .budget, .issue .reset] ++ (if s.next == 1 then [.issue (.cleanup [1,2])] else [])
  let completions := (List.range 6).flatMap fun id =>
    let cleanups := if s.pending id == some (.cleanup [1,2]) then
      [[], [1], [1,3], [1,2], [2,1], [1,1,2]] else [[]]
    let replies := [Reply.success .budget, .success .reset, .failure] ++
      cleanups.map (fun ids => .success (.cleanup ids))
    replies.map (Command.complete id)
  .retire :: issue ++ completions

-- Scripted commands can go beyond the random generator. In particular,
-- cleanupStep resends the original nonempty list after the slot is closed.
private def scenarios : List (String × List Command) :=
  let budget := Command.issue .budget
  let reset := Command.issue .reset
  let done := fun id => Command.complete id (.success .budget)
  let fail := fun id => Command.complete id .failure
  let cleanup := fun ids => Command.complete 1 (.success (.cleanup ids))
  (List.range 4).map (fun n => (toString n, [])) ++ [
    ("gapStep_0", List.replicate 4 budget ++ [done 4, done 3, done 2, done 1] ++
      List.replicate 4 (done 4)),
    ("wrongKindStep_0", [budget, .complete 1 (.success .reset)] ++ List.replicate 10 (fail 1)),
    ("cleanupStep_0", [.issue (.cleanup [1,2]), budget, done 2, cleanup [1,1,2],
      cleanup [1], cleanup [1,3]] ++ List.replicate 6 (cleanup [2,1])),
    ("retireGapStep_0", [budget, budget, done 2, .retire, reset, reset, fail 4,
      .complete 3 (.success .reset), fail 1, fail 2, fail 1, fail 2])]

private def replay (rows : Array Json) (script : List Command := []) : Except String Unit := do
  let mut s := start 1
  unless rows[0]? == some (row 0 (initial s)) do throw "wrong initial completion state"
  for index in [1:rows.size] do
    let actual := rows[index]!
    let choices := if script.isEmpty then candidates s.ledger else (script[index - 1]?).toList
    let some cmd := choices.find? (fun c =>
        (dispatch s.ledger.next (some c)).all fun (k,v) => (actual.getObjVal? (key k)).toOption == some v)
      | throw s!"disabled or malformed input at {index}"
    let (next, fields) ← advance s cmd
    unless (← normalize actual) == (← normalize (row index fields)) do
      throw s!"wrong completion snapshot at {index} after {repr cmd}"
    s := next

def checkQuint (dir : System.FilePath) : IO UInt32 := do
  let files := scenarios.map (fun (name, schedule) => (s!"completion_{name}.itf.json", schedule))
  for entry in ← dir.readDir do
    let n := entry.fileName
    if n.startsWith "completion_" && n.endsWith ".itf.json" && !(files.map Prod.fst).contains n then
      IO.eprintln s!"unregistered completion history {n}"
      return 1
  let mut count := 0
  for (file, schedule) in files do
    let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile (dir / file)))
    let .arr rows ← IO.ofExcept (doc.getObjVal? "states") | throw (IO.userError "expected states")
    let vars := ["retired", "op", "completed", "result", "gaps", "reservations",
      "pending", "floor", "kind", "nextId", "id"].map key
    let expected := Json.mkObj [("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
      ("vars", toJson vars), ("states", .arr rows)]
    unless doc == expected && rows.size == (if schedule.isEmpty then 25 else 13) do
      IO.eprintln s!"wrong completion trace envelope or length in {file}"
      return 1
    match replay rows schedule with
    | .error reason => IO.eprintln s!"{file}: {reason}"; return 1
    | .ok () => count := count + rows.size - 1
  IO.println s!"checked {files.length} completion histories and {count} transitions"
  return 0

def sensitivity : IO UInt32 := do
  let mut s := start 1
  let mut control := #[row 0 (initial s)]
  for cmd in [Command.issue .budget, .issue .reset, .complete 2 .failure, .retire,
      .complete 1 .failure, .complete 2 .failure] do
    let (next, fields) ← IO.ofExcept (advance s cmd)
    control := control.push (row control.size fields)
    s := next
  unless (replay control).isOk do
    IO.eprintln "valid completion history rejected"
    return 2
  let changes := [
    ("lose_gap", 3, "gaps", setOfRows []),
    ("duplicate_gap", 3, "gaps", setOfRows [number 2, number 2]),
    ("advance_past_live", 3, "floor", number 2),
    ("retire_completed", 4, "retired", setOfRows [number 1, number 2]),
    ("forget_completed", 4, "completed", setOfRows []),
    ("retired_as_duplicate", 5, "result", .str "duplicate"),
    ("duplicate_as_retired", 6, "result", .str "retired")]
  for (name, index, field, value) in changes do
    let changed := control.set! index (control[index]!.setObjVal! (key field) value)
    if (replay changed).isOk then
      IO.eprintln s!"accepted incorrect completion trace {name}"
      return 2
    IO.println s!"{name}_detected=true"
  return 0

end HoiminOracle.Completion.Trace
