import HoiminOracle.ReleaseDispatchModel
import Lean.Data.Json

open HoiminOracle.ReleaseDispatch

private inductive Action
  | send (reply : Reply)
  | moveMain (revision : Nat)
  | settle (attempt : Nat) (accept : Bool)
  | prepare (id : Nat) (tagExists : Bool) (branchExists : Bool := false) (remoteTracking := false)

private def fixtures : List (String × List Action) := [
  ("refused_then_retried", [.send .refused, .send .accepted, .prepare 1 true]),
  ("response_lost_after_acceptance", [.send .acceptedWithoutReply, .moveMain 2,
    .send .accepted, .prepare 1 true, .prepare 2 true]),
  ("late_acceptance_after_retry", [.send .unresolved, .send .accepted,
    .moveMain 2, .settle 1 true, .prepare 1 true, .prepare 2 true]),
  ("late_refusal", [.send .unresolved, .moveMain 2, .settle 1 false,
    .send .accepted, .prepare 1 true]),
  ("pinned_checkout_on_retry", [.send .accepted, .moveMain 3, .send .accepted,
    .prepare 2 true, .prepare 2 true, .moveMain 2, .prepare 2 true, .prepare 1 true]),
  ("tag_unavailable", [.send .accepted, .prepare 1 false]),
  ("remote_tracking_branch_does_not_supply_revision", [.send .accepted, .moveMain 2,
    .send .accepted, .prepare 2 false false true]),
  ("same_name_branch_cannot_supply_tag_commit", [.send .accepted, .moveMain 2, .send .accepted,
    .prepare 1 false true, .prepare 2 false true, .prepare 2 true true])
]

private def source : Source := ⟨true, true, true, false, true, 1⟩

private def replyName : Reply → String
  | .refused => "refused"
  | .accepted => "accepted"
  | .acceptedWithoutReply => "accepted_without_reply"
  | .unresolved => "unresolved"

private def resultName : JobResult → String
  | .skipped => "skipped"
  | .failed => "failed"
  | .acknowledged => "acknowledged"

private def preparationJson : Preparation → Lean.Json
  | .unresolvedRevision => Lean.Json.mkObj [("kind", .str "unresolved_revision")]
  | .notReachable => Lean.Json.mkObj [("kind", .str "not_reachable")]
  | .admitted commit => Lean.Json.mkObj [("kind", .str "admitted"), ("commit", Lean.toJson commit)]

private def runJson (child : Run) : Lean.Json := Lean.Json.mkObj [
  ("id", Lean.toJson child.id), ("attempt", Lean.toJson child.request.attempt),
  ("tag", Lean.toJson child.request.tag), ("checkout", Lean.toJson child.checkout)]

private def stateJson (state : State) : Lean.Json := Lean.Json.mkObj [
  ("attempts", Lean.toJson state.attempts), ("main", Lean.toJson state.main),
  ("waiting", Lean.toJson (state.waiting.map Request.attempt)),
  ("runs", .arr (state.runs.map runJson).toArray)]

private def actionJson : Action → Lean.Json
  | .send reply => Lean.Json.mkObj [("action", .str "send"), ("reply", .str (replyName reply))]
  | .moveMain revision => Lean.Json.mkObj [("action", .str "move"), ("revision", Lean.toJson revision)]
  | .settle attempt accept => Lean.Json.mkObj [("action", .str "settle"),
      ("attempt", Lean.toJson attempt), ("accept", Lean.toJson accept)]
  | .prepare id tagExists branchExists remoteTracking => Lean.Json.mkObj [("action", .str "prepare"),
      ("id", Lean.toJson id), ("tag_exists", Lean.toJson tagExists),
      ("branch_exists", Lean.toJson branchExists), ("remote_tracking", Lean.toJson remoteTracking)]

private def execute (useLiveHead deduplicate useSameNameBranch : Bool)
    (state : State) (action : Action) : State × Lean.Json :=
  match action with
  | .send reply =>
    let original := dispatch state source reply
    let later := if deduplicate && !state.runs.isEmpty then { original.1 with runs := state.runs }
      else original.1
    (later, .str (resultName original.2))
  | .moveMain revision => ({ state with main := revision }, .null)
  | .settle attempt accept => (settle state attempt accept, .null)
  | .prepare id tagExists branchExists _ =>
    match state.runs.find? (·.id == id) with
    | none => (state, .null)
    | some child =>
      let checked := if useLiveHead then { child with checkout := state.main } else child
      let tagCommit := if tagExists then some 1 else if useSameNameBranch && branchExists then some 2 else none
      let result := prepare checked tagCommit
        (fun commit checkout =>
          (commit == 1 && (checkout == 1 || checkout == 2)) || (commit == 2 && checkout == 2))
      (state, preparationJson result)

private def replay (simulate : State → Action → State × Lean.Json)
    (state : State) : List Action → List Lean.Json
  | [] => []
  | action :: rest =>
    let (next, result) := simulate state action
    Lean.Json.mkObj [("from", actionJson action), ("state", stateJson next), ("result", result)] ::
      replay simulate next rest

private def corpus : String := String.join (fixtures.map fun (id, actions) => (Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str id),
  ("trace", .arr (replay (execute false false false) ⟨1, 0, [], []⟩ actions).toArray)]).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release dispatch corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, simulate) in [("read_live_checkout", execute true false false),
        ("deduplicate_accepted_dispatches", execute false true false),
        ("uses_same_name_branch_without_tag", execute false false true)] do
      if let some witness := fixtures.find? (fun (_, actions) =>
          replay simulate ⟨1, 0, [], []⟩ actions != replay (execute false false false) ⟨1, 0, [], []⟩ actions) then
        IO.println s!"{name}: {witness.1}"
      else
        IO.eprintln s!"missed release dispatch variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_dispatch --output PATH | --check PATH | --sensitivity"
    return 2
