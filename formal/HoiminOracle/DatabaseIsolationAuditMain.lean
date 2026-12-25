import HoiminOracle.DatabaseIsolationITF
import Lean.Data.Json

open HoiminOracle.DatabaseIsolation Lean

-- 1 = baseline, 2 = x + y, 3 = y + x at (1, 0). Only the second
-- subtraction changes the pair. Order the shared writes 2 then 3.
inductive Schedule where
  | serial | parallel | external | shared | residue | timeout | setup
  deriving Repr, DecidableEq

def schedules : List Schedule :=
  [.serial, .parallel, .external, .shared, .residue, .timeout, .setup]

def label : Schedule → String
  | .serial => "serial" | .parallel => "parallel" | .external => "external"
  | .shared => "shared" | .residue => "residue" | .timeout => "timeout" | .setup => "setup"

def commit (c : Cell) (owner : Nat) : Cell :=
  (next c (.start owner)).get!

def reuse (c : Cell) (expired stale : Bool) : Cell :=
  let dirty := (next c (if expired then .timeout else .finish)).get!
  if stale then { dirty with phase := .ready } else (next dirty .restore).get!

def observe (owner before after : Nat) (special : Option String := none) : Json :=
  let code := if owner == 3 then 1 else 0
  Json.mkObj [("before", toJson before), ("after", toJson after),
    ("status", toJson (special.getD (verdict owner before after code)))]

def expected (s : Schedule) : Json :=
  let parallel := [.parallel, .external, .shared].contains s
  let base := commit initial 1
  let a := reuse base false (s == .residue)
  let wrote := if s == .setup then a else commit a 2
  let b := if parallel || s == .setup then initial
           else reuse wrote (s == .timeout) (s == .residue)
  let last := commit b 3
  let seen := if s == .shared then last.row else wrote.row
  let special := match s with
    | .timeout => some "timeout"
    | .setup => some (classify 75)
    | _ => none
  Json.mkObj [("schema", toJson 1), ("mode", toJson "strict"), ("id", toJson (label s)),
    ("jobs", toJson (if parallel then 2 else 1)),
    ("exit", toJson (if s == .timeout then 4 else 0)),
    ("observations", toJson [observe 1 initial.row base.row (some "passed"), observe 2 a.row seen special,
      observe 3 b.row last.row])]

def corpus : String := String.join (schedules.map fun s => (expected s).compress ++ "\n")

-- Probe the shortest bad prefixes. Failure must not admit a new writer or
-- turn setup into evidence that a mutation was detected.
def sensitivity : Bool :=
  let base := commit initial 1
  let stale := reuse base false true
  let expired := reuse (commit initial 2) true true
  let retired := (next base .fail).get!
  let peer := commit initial 3
  let clean := verdict 2 initial.row (commit initial 2).row 0
  verdict 2 stale.row 2 0 != clean && verdict 2 expired.row 2 0 != clean &&
    verdict 2 initial.row peer.row 0 != clean &&
    (next retired (.start 2)).isNone && (next initial (.start 2)).isSome &&
    classify 75 == classify 1 && classify 75 != clean

-- Enumerate enabled local prefixes in breadth-first order, retaining duplicates.
-- The frame lemma handles arbitrary peer schedules separately.
def explore (depth : Nat) : IO UInt32 := do
  let events : List Event := [.start 1, .start 2, .start 3, .finish, .timeout, .restore, .fail, .cancel]
  let mut frontier := [initial]
  for i in [:depth + 1] do
    IO.println s!"depth={i} prefixes={frontier.length} alphabet={events.length}"
    for c in frontier do
      let valid := match c.phase with
        | .ready => c.row == 0
        | .reading n => c.row == n
        | _ => true
      if !valid then
        IO.eprintln s!"invalid cell at depth {i}: {repr c}"
        return 1
    if i < depth then frontier := frontier.flatMap fun c => events.filterMap (next c)
  return 0

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) = corpus then return 0
    IO.eprintln s!"stale database isolation corpus: {path}"
    return 1
  | ["--check-quint", dir] => ITF.check dir
  | ["--sensitivity"] => if sensitivity && ITF.sensitivity then explore 4 else pure 1
  | ["--depth", n] =>
    match n.toNat? with
    | some d => if d ≤ 4 then explore d else pure 2
    | none => return 2
  | _ => return 2
