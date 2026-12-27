import ReleaseOracle.ReleaseDispatchModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseDispatchAuditMain

open ReleaseOracle.ReleaseDispatch

private inductive Action
  | send (reply : Reply)
  | moveMain (revision : Nat)
  | settle (attempt : Nat) (accept : Bool)
  | prepare (id : Nat) (tagExists : Bool) (branchExists : Bool := false) (remoteTracking := false)
      (tagRevision : Nat := 1)
  | prepareManual (tagRevision : Nat) (expectedCommit : Option Nat)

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
    .prepare 1 false true, .prepare 2 false true, .prepare 2 true true]),
  ("automatic_dispatch_rejects_reachable_retargeted_tag", [.send .unresolved, .moveMain 2,
    .settle 1 true, .prepare 1 true false false 2, .prepare 1 true]),
  ("manual_recovery_can_pin_or_omit_commit", [.moveMain 2,
    .prepareManual 2 none, .prepareManual 2 (some 2), .prepareManual 2 (some 1)])
]

private def source : Source := ⟨true, true, true, false, true, 1, 1, 1⟩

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
  | .commitMismatch => Lean.Json.mkObj [("kind", .str "commit_mismatch")]
  | .notReachable => Lean.Json.mkObj [("kind", .str "not_reachable")]
  | .admitted commit => Lean.Json.mkObj [("kind", .str "admitted"), ("commit", Lean.toJson commit)]

private def requestFields (request : Request) : List (String × Lean.Json) :=
  [("attempt", Lean.toJson request.attempt), ("tag", Lean.toJson request.tag),
   ("release_commit", Lean.toJson request.releaseCommit),
   ("manifest_sha256", Lean.toJson request.manifestSha256)]

private def runJson (child : Run) : Lean.Json := Lean.Json.mkObj
  (requestFields child.request ++ [("id", Lean.toJson child.id), ("checkout", Lean.toJson child.checkout)])

private def stateJson (state : State) : Lean.Json := Lean.Json.mkObj [
  ("attempts", Lean.toJson state.attempts), ("main", Lean.toJson state.main),
  ("waiting", .arr (state.waiting.map (Lean.Json.mkObj ∘ requestFields)).toArray),
  ("runs", .arr (state.runs.map runJson).toArray)]

private def actionJson : Action → Lean.Json
  | .send reply => Lean.Json.mkObj [("action", .str "send"), ("reply", .str (replyName reply))]
  | .moveMain revision => Lean.Json.mkObj [("action", .str "move"), ("revision", Lean.toJson revision)]
  | .settle attempt accept => Lean.Json.mkObj [("action", .str "settle"),
      ("attempt", Lean.toJson attempt), ("accept", Lean.toJson accept)]
  | .prepare id tagExists branchExists remoteTracking tagRevision => Lean.Json.mkObj [("action", .str "prepare"),
      ("id", Lean.toJson id), ("tag_exists", Lean.toJson tagExists),
      ("branch_exists", Lean.toJson branchExists), ("remote_tracking", Lean.toJson remoteTracking),
      ("tag_revision", Lean.toJson tagRevision)]
  | .prepareManual tagRevision expectedCommit => Lean.Json.mkObj [("action", .str "prepare_manual"),
      ("tag_revision", Lean.toJson tagRevision), ("expected_commit", Lean.toJson expectedCommit)]

private def ancestor (commit checkout : Nat) : Bool :=
  (commit == 1 && (checkout == 1 || checkout == 2)) || (commit == 2 && checkout == 2)

private def execute (useLiveHead deduplicate useSameNameBranch ignoreDispatchCommit : Bool)
    (state : State) (action : Action) : State × Lean.Json :=
  match action with
  | .send reply =>
    let original := dispatch state source reply
    let later := if deduplicate && !state.runs.isEmpty then { original.1 with runs := state.runs }
      else original.1
    (later, .str (resultName original.2))
  | .moveMain revision => ({ state with main := revision }, .null)
  | .settle attempt accept => (settle state attempt accept, .null)
  | .prepare id tagExists branchExists _ tagRevision =>
    match state.runs.find? (·.id == id) with
    | none => (state, .null)
    | some child =>
      let checkout := if useLiveHead then state.main else child.checkout
      let tagCommit := if tagExists then some tagRevision else if useSameNameBranch && branchExists then some 2 else none
      let expectedCommit := if ignoreDispatchCommit then none else some child.request.releaseCommit
      let result := prepare checkout tagCommit expectedCommit ancestor
      (state, preparationJson result)
  | .prepareManual tagRevision expectedCommit =>
    (state, preparationJson (prepare state.main (some tagRevision) expectedCommit ancestor))

private def replay (simulate : State → Action → State × Lean.Json)
    (state : State) : List Action → List Lean.Json
  | [] => []
  | action :: rest =>
    let (next, result) := simulate state action
    Lean.Json.mkObj [("from", actionJson action), ("state", stateJson next), ("result", result)] ::
      replay simulate next rest

private def corpus : String := String.join (fixtures.map fun (id, actions) => (Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str id),
  ("trace", .arr (replay (execute false false false false) ⟨1, 0, [], []⟩ actions).toArray)]).compress ++ "\n")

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
    for (name, simulate) in [("read_live_checkout", execute true false false false),
        ("deduplicate_accepted_dispatches", execute false true false false),
        ("uses_same_name_branch_without_tag", execute false false true false),
        ("omits_publisher_commit", execute false false false true)] do
      if let some witness := fixtures.find? (fun (_, actions) =>
          replay simulate ⟨1, 0, [], []⟩ actions != replay (execute false false false false) ⟨1, 0, [], []⟩ actions) then
        IO.println s!"{name}: {witness.1}"
      else
        IO.eprintln s!"missed release dispatch variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_dispatch --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseDispatchAuditMain

def main := ReleaseOracle.Cli.ReleaseDispatchAuditMain.main
