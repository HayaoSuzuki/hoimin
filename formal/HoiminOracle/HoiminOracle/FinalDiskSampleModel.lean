import HoiminOracle.DiskGuardProofs
import HoiminOracle.ProcessSpoolFailure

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

open ProcessOutput

def fromDrains (drains : List Drain) (reaped scan monitor : Bool) : Evidence :=
  ⟨reaped, drains.foldl Drain.record true, scan, monitor⟩

theorem cleanup_after_drains (drains : List Drain) (reaped scan monitor : Bool)
    (earlier finalSample : Option Nat) :
    (settle (fromDrains drains reaped scan monitor) earlier finalSample).requests = 1 ↔
      reaped = true ∧ (∀ d ∈ drains, d.collector ≠ .closeTimedOut) ∧
        scan = true ∧ monitor = true := by
  simp [settle, fromDrains, all_collectors_joined, and_assoc]

-- The disk lifecycle records process, output and monitor results.
-- The shell separately checks the final measurement thread before removal.
def lifecycle (e : Evidence) : Option DiskGuard.State :=
  DiskGuard.run (DiskGuard.State.initial [DiskGuard.executionRoot, DiskGuard.deliveryRoot]
    [DiskGuard.deliveryRoot]) [
      if e.processReaped then .processDrainSucceeded else .processDrainFailed,
      if e.outputJoined then .outputDrained else .outputDrainFailed,
      if e.monitorJoined then .monitorJoined else .monitorJoinFailed ]

theorem lifecycle_accepts_settlement (e : Evidence) :
    (lifecycle e).isSome = true := by
  rcases e with ⟨p, o, s, m⟩
  cases p <;> cases o <;> cases m <;> rfl

def admit (e : Evidence) : Bool :=
  match lifecycle e with
  | none => false
  | some state =>
    e.executionScanJoined && DiskGuard.safetyComponentsSucceeded state &&
      (DiskGuard.step state (.requestCleanup DiskGuard.executionRoot)).isSome

theorem lifecycle_admission (e : Evidence) (earlier finalSample : Option Nat) :
    admit e = true ↔ (settle e earlier finalSample).requests = 1 := by
  change admit e = true ↔ (settle e none none).requests = 1
  rcases e with ⟨p, o, s, m⟩
  cases p <;> cases o <;> cases s <;> cases m <;> decide +kernel

-- The process result can be an error even when reap has been proven.
-- Keep the other three observations independent of that result.
def afterPublished (hs : List Spool.History) (reaped scan monitor : Bool) : Bool :=
  admit (fromDrains (hs.map Spool.History.drain) reaped scan monitor)

theorem admission_after_publication (hs : List Spool.History) (r s m : Bool) :
    afterPublished hs r s m = (r && s && m && Spool.allJoined hs) := by
  apply Bool.eq_iff_iff.mpr
  rw [afterPublished, lifecycle_admission _ none none, cleanup_after_drains]
  simp [Spool.allJoined, Drain.joined, and_assoc, and_comm]

def predictAdmission (hs : List (List JoinDiagnostic)) (r s m : Bool) : Option Bool :=
  if r && s && m then Spool.predict hs else some false

theorem admission_possible_iff (hs : List Spool.History) (r s m value : Bool) :
    Spool.possible (predictAdmission (hs.map Spool.History.final) r s m) value ↔
      ∃ es : List Spool.History, es.map Spool.History.final = hs.map Spool.History.final ∧
        afterPublished es r s m = value := by
  unfold predictAdmission
  cases ready : (r && s && m)
  · simp only [admission_after_publication, ready, Bool.false_and]
    simp [Spool.possible]
  · simpa only [admission_after_publication, ready, Bool.true_and, ite_true] using
      Spool.sequence_witness hs value

open DiskGuard

private theorem reasons_keep_output (s : State) (rs : List StopReason) :
    (recordReasons s rs).outputDrain = s.outputDrain := by
  induction rs generalizing s with
  | nil => rfl
  | cons r rs ih =>
    rw [recordReasons, ih]
    cases s.stop <;> simp [addSecondary] <;> split <;> rfl

private theorem failed_output_step {s t : State} {a : Event}
    (failed : s.outputDrain = .failed) (ok : step s a = some t) :
    t.outputDrain = .failed := by
  cases tr : transition s a with
  | none => simp [step, tr] at ok
  | some candidate =>
    have accepted : acceptStep s candidate = some t := by simpa [step, tr] using ok
    rw [(acceptStep_implies_contract accepted).1]
    unfold transition at tr
    split at tr
    · contradiction
    cases a <;> simp only [failed] at tr <;>
      (repeat' split at tr) <;> simp_all only [Option.some.injEq, reduceCtorEq,
        reasons_keep_output] <;> subst candidate <;> simp_all [reasons_keep_output]

theorem failed_output_persists {s t : State} {events : List Event}
    (failed : s.outputDrain = .failed) (ok : run s events = some t) :
    t.outputDrain = .failed := by
  induction events generalizing s with
  | nil => simp [run] at ok; exact ok ▸ failed
  | cons a rest ih =>
    cases first : step s a with
    | none => simp [run, first] at ok
    | some next =>
      exact ih (failed_output_step failed first) (by simpa [run, first] using ok)

theorem missed_collector_blocks_cleanup {drains : List Drain} {d : Drain}
    (member : d ∈ drains) (missed : d.collector = .closeTimedOut)
    {reaped scan monitor : Bool} {s t : State} {events : List Event}
    (observed : lifecycle (fromDrains drains reaped scan monitor) = some s)
    (accepted : run s events = some t) :
    t.cleanupClean = [] ∧ t.cleanupFailed = [] := by
  have lost : drains.foldl Drain.record true = false := by
    apply Bool.eq_false_iff.mpr
    intro joined
    exact (all_collectors_joined drains true |>.mp joined).2 d member missed
  have initial : Invariant s = true ∧ s.outputDrain = .failed := by
    simp only [fromDrains, lost] at observed
    cases reaped <;> cases monitor <;>
      obtain rfl := Option.some.inj observed <;> exact ⟨rfl, rfl⟩
  have failed := failed_output_persists initial.2 accepted
  have safe := destructive_cleanup_implies_components_succeeded initial.1 accepted
  simpa [safetyComponentsSucceeded, failed] using safe

end HoiminOracle.FinalDiskSample
