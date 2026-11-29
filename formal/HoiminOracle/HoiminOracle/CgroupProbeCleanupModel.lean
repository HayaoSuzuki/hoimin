namespace HoiminOracle.CgroupProbeCleanup

inductive Poll | running | reaped | unwaitable | retryableError
  deriving DecidableEq

inductive Target | descriptor | number
  deriving DecidableEq

structure State where
  childRetained : Bool
  complete : Bool
  deriving DecidableEq

structure Evidence where
  poll : Poll
  descriptor : Bool
  reapSettled : Bool
  firstPathsClean : Bool
  finalPathsClean : Bool

structure Attempt where
  next : State
  signal : Option Target
  deriving DecidableEq

def attempt (state : State) (evidence : Evidence) : Attempt :=
  if state.complete then ⟨state, none⟩
  else
    let retained := state.childRetained && (match evidence.poll with
      | .unwaitable | .reaped => false
      | .running => !evidence.reapSettled
      | .retryableError => true)
    let target := if state.childRetained && decide (evidence.poll = .running) then
      some (if evidence.descriptor then .descriptor else .number)
      else none
    ⟨⟨retained, !retained && evidence.finalPathsClean⟩, target⟩

theorem unwaitable_child_is_released_without_signal (descriptor reap firstPaths finalPaths : Bool) :
    attempt ⟨true, false⟩ ⟨.unwaitable, descriptor, reap, firstPaths, finalPaths⟩ =
      ⟨⟨false, finalPaths⟩, none⟩ := rfl

theorem retry_after_child_release_only_needs_paths (poll : Poll) (descriptor reap firstPaths finalPaths : Bool) :
    attempt ⟨false, false⟩ ⟨poll, descriptor, reap, firstPaths, finalPaths⟩ =
      ⟨⟨false, finalPaths⟩, none⟩ := rfl

theorem retryable_poll_failure_retains_child_without_signal (descriptor reap firstPaths finalPaths : Bool) :
    attempt ⟨true, false⟩ ⟨.retryableError, descriptor, reap, firstPaths, finalPaths⟩ =
      ⟨⟨true, false⟩, none⟩ := rfl

theorem captured_descriptor_is_the_only_signal_target (reap firstPaths finalPaths : Bool) :
    (attempt ⟨true, false⟩ ⟨.running, true, reap, firstPaths, finalPaths⟩).signal =
      some .descriptor := rfl

theorem first_path_sweep_does_not_latch_a_failure (state : State) (evidence : Evidence) :
    attempt state { evidence with firstPathsClean := false } =
      attempt state { evidence with firstPathsClean := true } := rfl

theorem completed_retry_has_no_side_effects (evidence : Evidence) :
    attempt ⟨false, true⟩ evidence = ⟨⟨false, true⟩, none⟩ := rfl

end HoiminOracle.CgroupProbeCleanup
