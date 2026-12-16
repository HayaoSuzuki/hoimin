import Std

namespace HoiminOracle.CandidateDispatch

-- IDs are ranks in the lexical order of the candidate strings. No numeric
-- interpretation of a suffix such as the "10" in "m10" is required.
inductive Mode | explicitIds | ordered
  deriving DecidableEq, Repr

structure Plan where
  mode : Mode
  requested : List Nat
  deriving DecidableEq, Repr

def insertFirst (seen : List Nat) (id : Nat) : List Nat :=
  if id ∈ seen then seen else seen ++ [id]

def firsts (ids : List Nat) : List Nat := ids.foldl insertFirst []

def Plan.priority (p : Plan) : List Nat :=
  match p.mode with
  | .explicitIds => (firsts p.requested).mergeSort (· ≤ ·)
  | .ordered => firsts p.requested

def Plan.missing (p : Plan) (seen : List Nat) : Option Nat :=
  p.priority.find? fun id => decide (id ∉ seen)

-- One explicit worker completes a whole killed run before the next scan.
-- Ordered discovery stops at handoff. Each fetch assumes an idle worker.
inductive Phase
  | scanning
  | applying (id : Nat)
  | fetching (id : Nat) (remaining : List Nat)
  | finished
  deriving DecidableEq, Repr

structure State where
  found : List Nat := []
  phase : Phase := .scanning
  deriving DecidableEq, Repr

inductive Event
  | supply (id : Nat)
  | eof
  | wrongWorker
  | complete
  | body (received : Option Nat)
  deriving DecidableEq, Repr

inductive Result
  | accepted
  | missing (id : Nat)
  | wrongWorker
  | mismatch (expected : Nat) (received : Option Nat)
  deriving DecidableEq, Repr

structure Change where
  state : State
  result : Result := .accepted
  dispatch : Option Nat := none
  deriving DecidableEq, Repr

def fetch : List Nat → Phase
  | [] => .finished
  | id :: rest => .fetching id rest

-- Each rejection is a separate probe on the input state. Rust returns
-- only an error, so there is no post-error state to observe.
def step (p : Plan) (s : State) (e : Event) : Option Change :=
  match s.phase, e with
  | .scanning, .supply id =>
    if id ∈ p.requested ∧ id ∉ s.found then
      let found := s.found ++ [id]
      match p.mode with
      | .explicitIds => some ⟨⟨found, .applying id⟩, .accepted, some id⟩
      | .ordered => some { state := { found } }
    else some { state := s }
  | .scanning, .eof =>
    match p.missing s.found with
    | some id => some { state := s, result := .missing id }
    | none =>
      let next := if p.mode = .ordered then fetch p.priority else .finished
      some { state := { s with phase := next } }
  | .applying _, .complete => some { state := { s with phase := .scanning } }
  | .fetching id rest, .body received =>
    if received = some id then
      some { state := { s with phase := fetch rest }, dispatch := some id }
    else some { state := s, result := .mismatch id received }
  | .scanning, .wrongWorker | .fetching .., .wrongWorker =>
    some { state := s, result := .wrongWorker }
  | _, _ => none

def supplied : Event → List Nat
  | .supply id => [id]
  | _ => []

inductive Path (p : Plan) : State → List Nat → List Nat → Prop
  | start : Path p {} [] []
  | next {s records applied e c} :
    Path p s records applied → step p s e = some c →
    Path p c.state (records ++ supplied e) (applied ++ c.dispatch.toList)

end HoiminOracle.CandidateDispatch
