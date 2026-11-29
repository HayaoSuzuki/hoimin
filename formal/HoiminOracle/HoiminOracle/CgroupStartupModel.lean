import Std

namespace HoiminOracle.CgroupStartup

inductive FileStage where
  | missing | directory | memory | pids | oom
  deriving DecidableEq, BEq

inductive Registration where
  | absent | inactive | active
  deriving DecidableEq, BEq

structure State where
  files : FileStage := .missing
  registration : Registration := .absent
  memberWritten : Bool := false
  closed : Bool := false
  cleaned : Bool := false
  deriving DecidableEq

inductive Call where
  | validate | create | memory | pids | oom | rollback | wait | writeMembership | resume
  deriving DecidableEq, BEq

inductive Failure where
  | closed | validate | accounting | create | memory | pids | oom | initialCounters
  | missingPid | pidOverflow | wait | writeMembership | missingRoot | resume
  deriving DecidableEq, BEq

inductive PrepareFault where
  | none | validate | accounting | create | memory | pids | oom | initialCounters
  deriving DecidableEq, BEq

inductive AttachFault where
  | none | wait | accounting | writeMembership | resume
  deriving DecidableEq, BEq

inductive Pid where
  | missing | overflow | valid
  deriving DecidableEq, BEq

inductive Timing where
  | openRun | alreadyClosed | closeDuringWait
  deriving DecidableEq, BEq

structure Observation where
  after : State
  calls : List Call
  failure : Option Failure := none
  rollbackFailed : Bool := false
  deriving DecidableEq

private def rollback (start : State) (files : FileStage) (calls : List Call)
    (failure : Failure) (fails : Bool) : Observation :=
  ⟨{ start with files := if fails then files else .missing }, calls ++ [.rollback], some failure, fails⟩

def prepare (closed : Bool) (fault : PrepareFault) (rollbackFails : Bool) : Observation :=
  let start : State := { closed }
  if closed then ⟨start, [], some .closed, false⟩
  else match fault with
  | .validate => ⟨start, [.validate], some .validate, false⟩
  | .create => ⟨start, [.validate, .create], some .create, false⟩
  | .memory => rollback start .directory [.validate, .create, .memory] .memory rollbackFails
  | .pids => rollback start .memory [.validate, .create, .memory, .pids] .pids rollbackFails
  | .oom => rollback start .pids [.validate, .create, .memory, .pids, .oom] .oom rollbackFails
  | .initialCounters =>
    rollback start .oom [.validate, .create, .memory, .pids, .oom] .initialCounters rollbackFails
  | .none | .accounting =>
    ⟨{ start with files := .oom, registration := .inactive }, [.validate, .create, .memory, .pids, .oom], none, false⟩

def attach (pid : Pid) (registered : Bool) (timing : Timing) (fault : AttachFault) : Observation :=
  let start : State := ⟨.oom, if registered then .inactive else .absent, false, timing == .alreadyClosed, false⟩
  match pid with
  | .missing => ⟨start, [], some .missingPid, false⟩
  | .overflow => ⟨start, [], some .pidOverflow, false⟩
  | .valid =>
    if fault == .wait then ⟨start, [.wait], some .wait, false⟩
    else if timing == .closeDuringWait then
      ⟨{ closed := true, cleaned := true }, [.wait], some .closed, false⟩
    else if start.closed then ⟨start, [.wait], some .closed, false⟩
    else if !registered then ⟨start, [.wait], some .missingRoot, false⟩
    else if fault == .writeMembership then ⟨start, [.wait, .writeMembership], some .writeMembership, false⟩
    else
      ⟨{ start with memberWritten := true, registration := .active }, [.wait, .writeMembership, .resume],
        (if fault == .resume then some .resume else none), false⟩

def cleanupCalls (state : State) : List String :=
  if state.cleaned then []
  else if state.registration == .absent then ["run"]
  else ["root", "run"]

theorem failed_preparation_does_not_publish_root (closed : Bool) (fault : PrepareFault)
    (rollbackFails : Bool) (failed : (prepare closed fault rollbackFails).failure.isSome) :
    (prepare closed fault rollbackFails).after.registration = .absent := by
  revert failed
  cases closed <;> cases fault <;> cases rollbackFails <;> decide

theorem successful_preparation_publishes_an_inactive_root (closed : Bool) (fault : PrepareFault)
    (rollbackFails : Bool) (succeeded : (prepare closed fault rollbackFails).failure = none) :
    (prepare closed fault rollbackFails).after.registration = .inactive ∧
      (prepare closed fault rollbackFails).after.files = .oom := by
  revert succeeded
  cases closed <;> cases fault <;> cases rollbackFails <;> decide

theorem failed_preparation_with_successful_rollback_leaves_no_directory (closed : Bool)
    (fault : PrepareFault) (failed : (prepare closed fault false).failure.isSome) :
    (prepare closed fault false).after.files = .missing := by
  revert failed
  cases closed <;> cases fault <;> decide

theorem rollback_failure_preserves_original_preparation_error (closed : Bool) (fault : PrepareFault) :
    (prepare closed fault true).failure = (prepare closed fault false).failure := by
  cases closed <;> cases fault <;> rfl

theorem resume_requires_a_stopped_registered_member (pid : Pid) (registered : Bool)
    (timing : Timing) (fault : AttachFault) (resumes : (attach pid registered timing fault).calls.contains .resume) :
    (attach pid registered timing fault).calls = [.wait, .writeMembership, .resume] ∧
      (attach pid registered timing fault).after.registration = .active ∧
      (attach pid registered timing fault).after.memberWritten = true := by
  revert resumes
  cases pid <;> cases registered <;> cases timing <;> cases fault <;> decide

theorem close_during_wait_prevents_attaching (registered : Bool) (fault : AttachFault) :
    (attach .valid registered .closeDuringWait fault).calls = [.wait] := by
  cases registered <;> cases fault <;> decide

theorem sibling_accounting_failure_does_not_prevent_preparation (closed rollbackFails : Bool) :
    prepare closed .accounting rollbackFails = prepare closed .none rollbackFails := rfl

theorem sibling_accounting_failure_does_not_prevent_attachment (pid : Pid) (registered : Bool)
    (timing : Timing) : attach pid registered timing .accounting = attach pid registered timing .none := by
  cases pid <;> cases registered <;> cases timing <;> decide

theorem unregistered_root_cannot_write_membership (pid : Pid) (timing : Timing) (fault : AttachFault) :
    (attach pid false timing fault).calls.contains .writeMembership = false ∧
      (attach pid false timing fault).after.memberWritten = false := by
  cases pid <;> cases timing <;> cases fault <;> decide

theorem failed_resume_leaves_the_root_registered_for_cleanup :
    cleanupCalls (attach .valid true .openRun .resume).after = ["root", "run"] := rfl

end HoiminOracle.CgroupStartup
