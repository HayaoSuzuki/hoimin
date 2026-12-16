import HoiminOracle.CancellationGateProofs

namespace HoiminOracle.CancellationGate

structure Row where
  action : Action
  state : State

def next (s : State) (recorded tick : Nat) : List Action :=
  let caller := if recorded < 2 then [Action.record recorded tick] else []
  let task := match s.stage with
    | .idle => [Action.dispatch]
    | .held => [.insert]
    | .queued => [.spawn]
    | _ => []
  caller ++ s.pending.map Action.publish ++ task

-- Name callers by recording order. A denied dispatch has no task to
-- insert or poll. All other histories take seven transitions.
def enumerate (s : State) (recorded tick : Nat) : Nat → List (List Row)
  | 0 => if (next s recorded tick).isEmpty then [[]] else []
  | fuel + 1 =>
    let choices := next s recorded tick
    if choices.isEmpty then [[]] else
    choices.flatMap fun a =>
      match step s a with
      | none => []
      | some t =>
        let n := if (stamp a).isSome then recorded + 1 else recorded
        (enumerate t n (tick + 1) fuel).map fun tail => ⟨a, t⟩ :: tail

def cases : List (List Row) := enumerate {} 0 3 7

def finalState (rows : List Row) : State :=
  (rows.getLast?.map Row.state).getD {}

def expected (rows : List Row) := (finalState rows).shutdown 32 5 10 3

-- Cross-check every prefix with the independent fold used by the proofs.
def validRows (rows : List Row) : Bool := Id.run do
  let mut actions := []
  for row in rows do
    actions := actions ++ [row.action]
    if run {} actions != some row.state then return false
  let s := finalState rows
  return s.pending.isEmpty && s.published && (expected rows).isSome &&
    match s.stage with
    | .refused => s.insertions == 0 && s.attempts == 0
    | .cancelled => s.insertions == 1 && s.attempts == 0
    | .attempted => s.insertions == 1 && s.attempts == 1
    | _ => false

def count (stage : Stage) : Nat := (cases.filter fun rows => (finalState rows).stage == stage).length

def audit : Bool :=
  cases.length == 64 && (cases.map (fun rows => rows.map Row.action)).eraseDups.length == 64 &&
    cases.all validRows && count .refused == 7 && count .cancelled == 33 && count .attempted == 24

-- A complete task can pass both gates between recording and publication.
-- The second caller publishes first, but its timestamp cannot replace 3.
theorem overtaking :
    let actions := [Action.record 0 3, .dispatch, .record 1 5, .insert, .spawn, .publish 1, .publish 0]
    let result := run {} actions
    result.map State.stage = some .attempted ∧
      (result.bind fun s => s.shutdown 32 5 10 3) = some ⟨.cancellation, 6⟩ := by
  decide +kernel

end HoiminOracle.CancellationGate
