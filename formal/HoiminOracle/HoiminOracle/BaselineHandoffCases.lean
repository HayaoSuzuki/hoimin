import HoiminOracle.BaselineHandoffProofs

namespace HoiminOracle.BaselineOutput.Handoff

open HoiminOracle.ProcessOutput

inductive File where
  | invalidToken | missing | empty | one | invalidByte | short | held | emptyShort
  deriving DecidableEq, BEq

def File.bytes : File → Bytes
  | .one => [65]
  | .invalidByte => [128]
  | .short => [120, 226, 130]
  | .held => [226, 130]
  | _ => []

def File.missingBytes : File → Nat
  | .invalidToken | .missing | .emptyShort => 1
  | .held => 2
  | .short => 3
  | _ => 0

def File.retained (f : File) : Nat := f.bytes.length + f.missingBytes

def File.source (f : File) : Option Loop.Result :=
  if f == .invalidToken || f == .missing then none
  else Loop.run 0 (UInt64.ofNat f.retained) [] (if f.bytes.isEmpty then [] else [f.bytes])

structure Case where
  termination : Termination
  file : File
  target : Option Nat := none
  diagnostic : Attempt := .ok
  output : Attempt := .ok

def Case.trace (c : Case) : Trace :=
  dispatch c.output (fun i => if c.target == some i then c.diagnostic else .ok)
    0 (diagnostics c.termination c.file.source)

def files : List File :=
  [.invalidToken, .missing, .empty, .one, .invalidByte, .short, .held, .emptyShort]

def attempts : List Attempt :=
  [.writeError, .flushError, .panic, .expire, .dropWrite, .dropFlush]

def positions (file : File) : List Nat :=
  List.range (diagnostics .exitFailure file.source).length

def cases : List Case :=
  let allTerms := files.flatMap fun file =>
    [.exitSuccess, .exitFailure, .timeout, .outOfMemory, .processLimit, .cancelled].map
      fun termination => { termination, file : Case }
  let primaryFaults := ({file := .missing, termination := .exitSuccess : Case} ::
    files.map fun file => {file, termination := .exitFailure}).flatMap fun c =>
      attempts.map fun output => { c with output }
  let diagnosticFaults := files.flatMap fun file =>
    (positions file).flatMap fun i =>
      attempts.map fun diagnostic =>
        { file, termination := .exitFailure, target := some i, diagnostic : Case }
  let paired := (positions .short).flatMap fun i =>
    [.writeError, .flushError].flatMap fun diagnostic =>
      [.writeError, .flushError].map fun output =>
        { file := .short, termination := .exitFailure, target := some i, diagnostic, output : Case }
  allTerms ++ primaryFaults ++ diagnosticFaults ++ paired

-- A failed warning does not consume the effect id. A full primary
-- line can be visible even when the corresponding flush failed.
theorem warning_failure :
    let t := dispatch .ok (fun _ => .writeError) 0 [.warning]
    t.stderr = [] ∧ t.stdout = true ∧ t.ack 42 = some 42 := by
  exact ⟨rfl, rfl, rfl⟩

theorem unacknowledged_line :
    let t := dispatch .flushError (fun _ => .ok) 0 [.warning]
    t.stdout = true ∧ t.ack 42 = none := by
  exact ⟨rfl, rfl⟩

end HoiminOracle.BaselineOutput.Handoff
