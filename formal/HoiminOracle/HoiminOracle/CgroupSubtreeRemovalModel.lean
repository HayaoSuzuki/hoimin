import Lean.Data.Json

namespace HoiminOracle.CgroupSubtreeRemoval

structure Candidate where
  id : Nat
  ancestors : List Nat
  fails : Bool

structure State where
  remaining : List Nat
  blocked : List Nat := []
  attempted : List Nat := []
  firstError : Option Nat := none
  deriving DecidableEq

def attempt (candidate : Candidate) (state : State) : State :=
  let attempted := state.attempted ++ [candidate.id]
  if candidate.fails then
    { state with
      attempted := attempted
      blocked := candidate.ancestors ++ state.blocked
      firstError := state.firstError.or (some candidate.id) }
  else
    { state with attempted := attempted, remaining := state.remaining.filter (· != candidate.id) }

def step (state : State) (candidate : Candidate) : State :=
  if candidate.id ∈ state.blocked ∨ candidate.id ∉ state.remaining then state
  else attempt candidate state

theorem blocked_ancestor_is_not_attempted (state : State) (candidate : Candidate)
    (blocked : candidate.id ∈ state.blocked) : step state candidate = state := by
  simp [step, blocked]

theorem absent_directory_is_already_settled (state : State) (candidate : Candidate)
    (absent : candidate.id ∉ state.remaining) : step state candidate = state := by
  simp [step, absent]

theorem failure_blocks_ancestors (state : State) (candidate : Candidate) (ancestor : Nat)
    (eligible : candidate.id ∉ state.blocked) (present : candidate.id ∈ state.remaining)
    (fails : candidate.fails = true) (related : ancestor ∈ candidate.ancestors) :
    ancestor ∈ (step state candidate).blocked := by
  simp [step, eligible, present, attempt, fails, related]

theorem failure_leaves_an_independent_directory_eligible (state : State)
    (failed sibling : Candidate) (eligible : failed.id ∉ state.blocked)
    (present : failed.id ∈ state.remaining) (fails : failed.fails = true)
    (unblocked : sibling.id ∉ state.blocked) (independent : sibling.id ∉ failed.ancestors)
    (siblingPresent : sibling.id ∈ state.remaining) :
    (step (step state failed) sibling).attempted = state.attempted ++ [failed.id, sibling.id] := by
  simp [step, eligible, present, attempt, fails, unblocked, independent, siblingPresent]
  cases sibling.fails <;> simp

theorem blocked_ancestor_stays_blocked (state : State) (work : List Candidate)
    (ancestor : Nat) (blocked : ancestor ∈ state.blocked) :
    ancestor ∈ (work.foldl step state).blocked := by
  induction work generalizing state with
  | nil => exact blocked
  | cons candidate rest ih =>
    apply ih
    unfold step
    split
    · exact blocked
    · unfold attempt
      split <;> simp [blocked]

theorem first_error_survives_the_remaining_candidates (state : State) (work : List Candidate)
    (id : Nat) (reported : state.firstError = some id) :
    (work.foldl step state).firstError = some id := by
  induction work generalizing state with
  | nil => exact reported
  | cons candidate rest ih =>
    apply ih
    simp only [step]
    split
    · exact reported
    · simp only [attempt]
      split <;> simp [reported]

structure Case where
  name : String
  faults : List Nat
  absent : List Nat

def cases : List Case := [⟨"complete", [], []⟩, ⟨"childFailure", [2], []⟩,
  ⟨"twoFailures", [2, 3], []⟩, ⟨"retry", [], [3]⟩]

def candidates (fixture : Case) : List Candidate :=
  [(2, [1, 0]), (1, [0]), (3, [0]), (0, [])].map fun (id, ancestors) =>
    ⟨id, ancestors, fixture.faults.contains id⟩

def observe (fixture : Case) (transition : State → Candidate → State := step) : State :=
  (candidates fixture).foldl transition ⟨[0, 1, 2, 3].filter (!fixture.absent.contains ·), [], [], none⟩

def corpus : String := String.join (cases.map fun fixture =>
  let result := observe fixture
  (Lean.Json.mkObj [("name", Lean.toJson fixture.name), ("faults", Lean.toJson fixture.faults),
    ("absent", Lean.toJson fixture.absent), ("remaining", Lean.toJson result.remaining),
    ("attempted", Lean.toJson result.attempted), ("firstError", Lean.toJson result.firstError)]).compress ++ "\n")

def stopOnError (state : State) (candidate : Candidate) : State :=
  if state.firstError.isSome then state else step state candidate

def attemptBlocked (state : State) (candidate : Candidate) : State :=
  if candidate.id ∈ state.remaining then attempt candidate state else state

def replaceError (state : State) (candidate : Candidate) : State :=
  let result := step state candidate
  if candidate.fails && result.attempted != state.attempted then
    { result with firstError := some candidate.id }
  else result

def sensitivity : IO UInt32 := do
  let mutations := [("stop on error", stopOnError), ("attempt blocked ancestor", attemptBlocked),
    ("replace first error", replaceError)]
  for (name, mutation) in mutations do
    if !(cases.any fun fixture => decide (observe fixture ≠ observe fixture mutation)) then
      IO.eprintln s!"cgroup subtree removal failed to detect mutation: {name}"
      return 1
  return 0

end HoiminOracle.CgroupSubtreeRemoval
