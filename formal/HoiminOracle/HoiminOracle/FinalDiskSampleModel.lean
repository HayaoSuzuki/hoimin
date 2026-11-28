namespace HoiminOracle.FinalDiskSample

structure Evidence where
  processReaped : Bool
  outputJoined : Bool
  executionScanJoined : Bool
  monitorJoined : Bool

structure Cleanup where
  requests : Nat
  reportedStop : Option Nat
  deriving DecidableEq

def settle (evidence : Evidence) (earlier finalSample : Option Nat) : Cleanup :=
  { requests := if evidence.processReaped && evidence.outputJoined &&
      evidence.executionScanJoined && evidence.monitorJoined then 1 else 0
    reportedStop := earlier.or finalSample }

def stopDeadline (cleanupDeadline observedAt grace : Nat) : Nat :=
  min cleanupDeadline (observedAt + grace)

theorem final_sample_preserves_the_earlier_stop (evidence : Evidence) (earlier : Nat)
    (finalSample : Option Nat) : (settle evidence (some earlier) finalSample).reportedStop =
      some earlier := rfl

theorem stop_during_final_scan_is_visible_even_when_cleanup_is_deferred
    (evidence : Evidence) (reason : Nat) :
    (settle evidence none (some reason)).reportedStop = some reason := rfl

theorem unjoined_monitor_prevents_cleanup (evidence : Evidence) (earlier finalSample : Option Nat)
    (unjoined : evidence.monitorJoined = false) : (settle evidence earlier finalSample).requests = 0 := by
  simp [settle, unjoined]

theorem cleanup_is_requested_once_after_all_owners_join
    (earlier finalSample : Option Nat) : (settle ⟨true, true, true, true⟩ earlier finalSample).requests = 1 := rfl

theorem final_stop_cannot_extend_either_deadline (cleanupDeadline observedAt grace : Nat) :
    stopDeadline cleanupDeadline observedAt grace ≤ cleanupDeadline ∧
      stopDeadline cleanupDeadline observedAt grace ≤ observedAt + grace := by
  exact ⟨Nat.min_le_left _ _, Nat.min_le_right _ _⟩

end HoiminOracle.FinalDiskSample
