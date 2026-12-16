import HoiminOracle.ShellDrainProofs

namespace HoiminOracle.ShellDrain

-- Component order matches the shell: process, output, monitor. Prefixes
-- of length one and two probe defensive recovery from partial evidence.
private def vectors : Nat → List (List Bool)
  | 0 => [[]]
  | n + 1 => (vectors n).flatMap fun xs => [false :: xs, true :: xs]

private def events (bits : List Bool) : List DiskGuard.Event :=
  bits.zipWith (fun bit f => f bit)
    [result, fun ok => if ok then .outputDrained else .outputDrainFailed,
     fun ok => if ok then .monitorJoined else .monitorJoinFailed]

structure Row where
  prior : List Bool
  fresh : List Bool
  settled : List Bool
  active : Nat
  dispatched : Nat
  admitted : Bool
  safe : Bool
  quiescent : Bool

private def success : DiskGuard.ComponentState → Bool
  | .succeeded => true
  | _ => false

def replay (prior fresh : List Bool) : Option Row := do
  let initial : State := {}
  let busy ← DiskGuard.run initial.disk [.dispatch, .dispatch, .dispatch]
  let saved ← DiskGuard.run busy (events prior)
  let final ← DiskGuard.run saved ((events fresh).drop prior.length)
  let components := [final.processDrain, final.outputDrain, final.monitorJoin]
  guard (components.all DiskGuard.componentSettled)
  let next := DiskGuard.transition final .dispatch
  guard (next == DiskGuard.step final .dispatch)
  let safe := DiskGuard.safetyComponentsSucceeded final
  return ⟨prior, fresh, components.map success, final.active, final.dispatched,
    next.isSome, safe, safe && fresh.all id⟩

def casesToRun : List Row :=
  ((List.range 4).flatMap vectors).flatMap fun prior =>
    (vectors 3).filterMap (replay prior)

def audit : Bool :=
  casesToRun.length == 120 && casesToRun.all fun row =>
    let expected := row.prior ++ row.fresh.drop row.prior.length
    row.settled == expected && row.active == 0 && row.dispatched == 3 &&
    !row.admitted && row.safe == expected.all id &&
    row.quiescent == (row.prior.all id && row.fresh.all id)

-- A stop-only guard would reopen after a successful drain. Trusting
-- just the fresh evidence or just the saved state can authorize removal.
def sensitive : Bool :=
  let initial : State := {}
  let successOnly := DiskGuard.step initial.disk (result true)
  successOnly.any (fun d => d.stop.isNone && (DiskGuard.transition d .dispatch).isNone) &&
  casesToRun.any (fun r => r.fresh.all id && !r.safe && !r.quiescent) &&
  casesToRun.any (fun r => r.safe && !r.fresh.all id && !r.quiescent) &&
  casesToRun.any (fun r => r.quiescent)

end HoiminOracle.ShellDrain
