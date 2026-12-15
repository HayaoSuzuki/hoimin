import HoiminOracle.CandidateDispatch
import HoiminOracle.TransitionTrace

namespace HoiminOracle.CandidateDispatch.ITF
open Lean (Json toJson)
open TransitionTrace

private structure Replay where
  state : State := {}
  scanned : Nat := 0
  applied : List Nat := []
  killed : Nat := 0
  missing : Option Nat := none
  deriving Repr, DecidableEq

-- None is explicit-stream padding after verification. Ordered discovery
-- ends on a missing selection or when both workers have an apply request.
private abbrev Cmd := Option Event

private def move (mode : Mode) (r : Replay) : Cmd → Option (Replay × Result)
  | none => if r.state.phase == .finished then some (r, .accepted) else none
  | some e => do
    guard (r.missing.isNone && (r.scanned < 4 || (supplied e).isEmpty))
    let c ← step ⟨mode, [3,1]⟩ r.state e
    let missing := match mode, c.result with
      | .ordered, .missing id => some id
      | _, _ => none
    return (⟨c.state, r.scanned + (supplied e).length, r.applied ++ c.dispatch.toList,
      r.killed + (if e == .complete then 1 else 0), missing⟩, c.result)

private def dispatch (mode : Mode) : Cmd → Json
  | none => tag "Idle"
  | some (.supply id) => tag (if mode == .ordered then "Discover" else "Supply") (number id)
  | some .complete => tag "Complete"
  | some .wrongWorker => tag "WrongWorker"
  | some .eof => tag "EndOfSpool"
  | some (.body received) => tag "Body" (number (received.getD 0))

private def found (r : Replay) : Json :=
  Json.mkObj [("#set", toJson ((r.state.found.mergeSort (· ≤ ·)).map number))]

private def streamRow (r : Replay) (result : Result) : Json :=
  let phase := match r.state.phase with
    | .scanning => tag "Reading"
    | .applying id => tag "Applying" (number id)
    | .finished => tag "Verifying"
    | .fetching .. => tag "Invalid"
  let reply := match result with
    | .accepted => tag "Accepted"
    | .missing id => tag "Missing" (number id)
    | .wrongWorker => tag "WorkerMismatch"
    | .mismatch .. => tag "Invalid"
  Json.mkObj [("phase", phase), ("consumed", number r.scanned),
    ("admitted", toJson (r.applied.map number)), ("seen", found r),
    ("killed", number r.killed), ("result", reply)]

private def orderedRow (r : Replay) (result : Result) : Json :=
  let read := match r.state.phase with
    | .scanning => tag (if r.missing.isSome then "NoRead" else "Scan")
    | .fetching id _ => tag "Fetch" (number id)
    | .finished => tag "NoRead"
    | .applying .. => tag "Invalid"
  let mismatch := match result with
    | .mismatch .. => true
    | _ => false
  Json.mkObj [("read", read), ("scanned", number r.scanned),
    ("applied", toJson (r.applied.map number)), ("found", found r),
    ("missing", number (r.missing.getD 0)), ("mismatch", toJson mismatch)]

private def protocol (mode : Mode) : Protocol Replay Cmd Result :=
  let ordered := mode == .ordered
  let common : List Cmd := [some (.supply 1), some (.supply 2), some (.supply 3), some .eof]
  let extra : List Cmd := if ordered then
    [none, some 1, some 2, some 3].map (fun id => some (.body id))
    else [some .complete, some .wrongWorker, none]
  { name := if ordered then "OrderedDiscovery" else "ExplicitStream"
    stem := if ordered then "ordered_discovery" else "explicit_stream"
    start := {}, accepted := .accepted, commands := common ++ extra,
    dispatch := dispatch mode, snapshot := if ordered then orderedRow else streamRow
    step := move mode }

private def schedule (mode : Mode) (required : List Cmd) (h : History Replay Cmd) : Bool :=
  if !required.isEmpty then h.inputs.map Prod.snd == required
  else h.inputs.length == 24 || (mode == .ordered && h.inputs.length < 24 &&
    (h.finalState.missing.isSome || h.finalState.state.phase == .finished))

private def padded (events : List Event) : List Cmd :=
  events.map some ++ List.replicate (12 - events.length) none

def check (dir : System.FilePath) : IO UInt32 := do
  let filtered : List Event := [.supply 2, .supply 3, .complete, .supply 3, .supply 1, .complete, .eof]
  let explicitTraces ← IO.ofExcept (← (protocol .explicitIds).checkFiles dir [
    ("filteredStep_0", padded filtered),
    ("workerStep_0", padded (.wrongWorker :: filtered)),
    ("partialStep_0", padded [.supply 1, .complete, .eof, .supply 3, .complete, .eof])]
    (schedule .explicitIds))
  let order : List Event := [.supply 1, .supply 2, .supply 1, .supply 3, .eof,
    .body none, .body (some 1), .body (some 3), .body (some 1)]
  let orderedTraces ← IO.ofExcept (← (protocol .ordered).checkFiles dir [
    ("orderedStep_0", order.map some),
    ("missingStep_0", [some (.supply 1), some (.supply 2), some .eof])]
    (schedule .ordered))
  for histories in [explicitTraces, orderedTraces] do
    let count := (histories.map (·.inputs.length)).sum
    IO.println s!"checked {histories.length} candidate histories, {count} transitions"
  return 0

-- Give each altered snapshot a valid control with the same dispatch.
private def detect (mode : Mode) (prefixRows : Array Json) (event : Event)
    (good bad : Replay × Result) (name : String) : IO Unit := do
  let p := protocol mode
  let accepted := fun pair : Replay × Result =>
    (p.replay (prefixRows.push (p.row prefixRows.size (dispatch mode (some event))
      pair.1 pair.2))).isOk
  unless accepted good do throw (IO.userError s!"rejected control: {name}")
  if accepted bad then throw (IO.userError s!"accepted mutation: {name}")
  IO.println s!"{name}_detected=true"

def sensitivity : IO UInt32 := do
  let stream := protocol .explicitIds
  let base : Replay := {}
  let applied : Replay := ⟨⟨[3], .applying 3⟩, 1, [3], 0, none⟩
  let read : Replay := ⟨⟨[3], .scanning⟩, 1, [3], 1, none⟩
  let first := #[stream.initial,
    stream.row 1 (dispatch .explicitIds (some (.supply 3))) applied .accepted,
    stream.row 2 (dispatch .explicitIds (some .complete)) read .accepted]
  detect .explicitIds #[stream.initial] .eof (base, .missing 1) (base, .missing 3)
    "explicit_wrong_priority"
  detect .explicitIds first (.supply 3) ({ read with scanned := 2 }, .accepted)
    ({ applied with scanned := 2, applied := [3,3], killed := 1 }, .accepted) "repeat_apply"
  detect .explicitIds first .wrongWorker (read, .wrongWorker) (read, .accepted)
    "worker_accepted"
  let ordered := protocol .ordered
  let discovered : Replay := { state := { found := [1] }, scanned := 1 }
  let both : Replay := { state := { found := [1,3] }, scanned := 2 }
  let waiting : Replay := { both with state := ⟨[1,3], .fetching 3 [1]⟩ }
  let scanned := #[ordered.initial,
    ordered.row 1 (dispatch .ordered (some (.supply 1))) discovered .accepted,
    ordered.row 2 (dispatch .ordered (some (.supply 3))) both .accepted]
  let request := scanned.push (ordered.row 3 (dispatch .ordered (some .eof)) waiting .accepted)
  detect .ordered #[ordered.initial] .eof ({ base with missing := some 3 }, .missing 3)
    ({ base with missing := some 1 }, .missing 1) "ordered_wrong_priority"
  detect .ordered scanned .eof (waiting, .accepted)
    ({ both with state := ⟨[1,3], .fetching 1 [3]⟩ }, .accepted) "sorted_instead_of_requested"
  for received in [none, some 1] do
    detect .ordered request (.body received) (waiting, .mismatch 3 received)
      ({ waiting with applied := [3], state := ⟨[1,3], .fetching 1 []⟩ }, .accepted)
      (if received.isSome then "wrong_body" else "absent_body")
  return 0

end HoiminOracle.CandidateDispatch.ITF
