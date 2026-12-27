import ReleaseOracle.ReleaseTagPushModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseTagTimeoutAuditMain

open ReleaseOracle.ReleaseTagPush

private structure Fixture where
  id : String
  attempts : Nat
  applied : Bool
  readable : Bool := true

private def fixtures : List Fixture := [
  ⟨"observed_after_timeout", 2, true, true⟩,
  ⟨"retry_after_unapplied_timeout", 2, false, true⟩,
  ⟨"final_read_finds_applied_timeout", 1, true, true⟩,
  ⟨"final_read_confirms_absence", 1, false, true⟩,
  ⟨"unavailable_read_after_applied_timeout", 2, true, false⟩,
  ⟨"unavailable_read_after_unapplied_timeout", 2, false, false⟩
]

private def recovery (fixture : Fixture) : Recovery :=
  let lookup := if !fixture.readable then TagLookup.unavailable
    else if fixture.applied then .found 1 else .missing
  recoverUncertainPush (fixture.attempts - 1) lookup

private def observation (result : String) (commands : List String) (installed : Bool) : Lean.Json :=
  Lean.Json.mkObj [("result", .str result), ("commands", Lean.toJson commands), ("installed", .bool installed)]

private def expected (fixture : Fixture) (decision : Recovery) : Lean.Json :=
  let commands := ["ls-remote", "push", "ls-remote"]
  let (result, operations) := match decision with
    | .reserved _ => ("reserved", commands)
    | .retry => ("reserved", commands ++ ["push"])
    | .exhausted => ("exhausted", commands)
    | .readFailed => ("read_failed", commands)
  observation result operations (fixture.applied || decision == .retry)

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("attempts", Lean.toJson fixture.attempts), ("applied", .bool fixture.applied),
    ("readable", .bool fixture.readable), ("expected", expected fixture (recovery fixture))]

private def corpus : String :=
  String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def variants : List (String × (Fixture → Lean.Json)) := [
  ("abort_on_push_timeout", fun fixture => observation "push_failed" ["ls-remote", "push"] fixture.applied),
  ("skip_final_lookup", fun fixture =>
    if fixture.attempts == 1 then observation "exhausted" ["ls-remote", "push"] fixture.applied
    else expected fixture (recovery fixture)),
  ("assume_missing_on_read_failure", fun fixture =>
    if !fixture.readable then expected fixture .retry else expected fixture (recovery fixture))
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release tag timeout corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture => variant fixture != expected fixture (recovery fixture)) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release tag timeout variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_tag_timeout --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseTagTimeoutAuditMain

def main := ReleaseOracle.Cli.ReleaseTagTimeoutAuditMain.main
