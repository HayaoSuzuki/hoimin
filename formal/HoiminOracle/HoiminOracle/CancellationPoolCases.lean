import HoiminOracle.CancellationPoolDrain

namespace HoiminOracle.CancellationPool

open CancellationGate (Stage)

-- Name callers by recording order and tasks by dispatch order. Refusal
-- stops dispatch, but already inserted tasks still have to check the gate.
def choices (s : State) (recorded tick : Nat) : List Action :=
  let calls := if recorded < 2 then [Action.record recorded tick] else []
  let publish := s.pending.map Action.publish
  let dispatch := match s.owner with
    | some i => [Action.insert i]
    | none =>
      if s.task 0 == .idle then [.dispatch 0]
      else if s.task 0 != .refused && s.task 1 == .idle then [.dispatch 1]
      else []
  let spawns := ([0, 1].filter fun i => s.task i == .queued).map Action.spawn
  calls ++ publish ++ dispatch ++ spawns

def enumerate (s : State) (recorded tick : Nat) : Nat → List (List Action)
  | 0 => if (choices s recorded tick).isEmpty then [[]] else []
  | fuel + 1 =>
    let candidates := choices s recorded tick
    if candidates.isEmpty then [[]] else
    candidates.flatMap fun a =>
      match step s a with
      | none => []
      | some t =>
        let n := match a with | .record .. => recorded + 1 | _ => recorded
        (enumerate t n (tick + 1) fuel).map (a :: ·)

-- Two actions per caller and at most three per task.
def histories := enumerate {} 0 3 10

-- Release any subset of four queued tasks as a group before publication.
-- Rust accepts any completion order within each group by order_independent.
def groups : List (List Action) :=
  let ids := [0, 1, 2, 3]
  let setup := ids.flatMap fun i => [Action.dispatch i, .insert i]
  (List.range 16).map fun mask =>
    let early := ids.filter fun i => mask.testBit i
    let late := ids.filter fun i => !(mask.testBit i)
    setup ++ [.record 0 11] ++ early.map Action.spawn ++ [.publish 0] ++ late.map Action.spawn

def finished : Stage → Bool
  | .held | .queued => false
  | _ => true

def valid (width : Nat) (actions : List Action) : Bool :=
  match run {} actions with
  | none => false
  | some s =>
    s.owner.isNone && s.published && s.pending.isEmpty && s.first.isSome &&
      (List.range width).all fun i => finished (s.task i)

def audit : Bool :=
  histories.length == 902 && histories.all (valid 2) &&
    groups.length == 16 && groups.all (valid 4)

-- A newer effect can spawn while the older one is still queued.
-- Reject stale inserts, ownership substitution and repeated spawn checks.
def sensitive : Bool := Id.run do
  let some held := step {} (.dispatch 0) | return false
  let some both := run held [.insert 0, .dispatch 1, .insert 1] | return false
  let some one := run both [.record 0 3, .spawn 1, .publish 0] | return false
  let some done := step one (.spawn 0) | return false
  return (step held (.insert 1)).isNone && (step both (.insert 0)).isNone &&
    (step both (.dispatch 1)).isNone && (step one (.spawn 1)).isNone &&
    (step done (.spawn 0)).isNone && done.task 0 == .cancelled && done.task 1 == .attempted

theorem distinguishes : sensitive = true := by decide +kernel

end HoiminOracle.CancellationPool
