namespace HoiminOracle.ReduceShutdownCleanup

structure Drain where
  allReaped : Bool
  outputJoined : Bool
  backendClosed : Bool

def Drain.quiescent (drain : Drain) : Bool :=
  drain.allReaped && drain.outputJoined && drain.backendClosed

inductive Cleanup
  | monitorUnjoined | retained | authorized
  deriving DecidableEq

/-- Authorization permits writing the ready marker and attempting root cleanup.
The monitor stops independently, including after an unproven process drain. -/
def close (drain : Drain) (monitorJoined : Bool) : Cleanup :=
  if !monitorJoined then .monitorUnjoined
  else if drain.quiescent then .authorized else .retained

theorem authorization_requires_all_evidence (drain : Drain) (monitorJoined : Bool) :
    close drain monitorJoined = .authorized ↔
      drain.allReaped = true ∧ drain.outputJoined = true ∧ drain.backendClosed = true ∧
        monitorJoined = true := by
  rcases drain with ⟨reaped, output, backend⟩
  cases monitorJoined <;> cases reaped <;> cases output <;> cases backend <;>
    decide

theorem unproven_drain_preserves_root (drain : Drain) (unproven : drain.quiescent = false) :
    close drain true = .retained := by
  simp [close, unproven]

private def treat_monitor_join_as_quiescence (monitorJoined : Bool) : Cleanup :=
  if monitorJoined then .authorized else .monitorUnjoined

example : close ⟨false, true, true⟩ true = .retained := rfl
example : close ⟨true, false, true⟩ true = .retained := rfl
example : close ⟨true, true, false⟩ true = .retained := rfl
example : close ⟨true, true, true⟩ false = .monitorUnjoined := rfl
example : treat_monitor_join_as_quiescence true ≠ close ⟨false, true, true⟩ true := by decide

end HoiminOracle.ReduceShutdownCleanup
