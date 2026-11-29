import Std

namespace HoiminOracle.CgroupMember

inductive Errno where
  | noSuchProcess | permission | unsupported | tooManyFiles | invalid | io
  deriving DecidableEq, BEq

inductive Membership where
  | present | absent | unreadable | malformed | invalidUtf8 | decimalOverflow
  deriving DecidableEq, BEq

inductive Event where
  | openHandle (pid : Nat) | readMembership | signal (handle : Nat) | release (handle : Nat)
  deriving DecidableEq, BEq

inductive Failure where
  | pidOverflow | invalidMembership | syscall (errno : Errno)
  deriving DecidableEq, BEq

structure Observation where
  trace : List Event
  failure : Option Failure := none
  deriving DecidableEq

def largestSignedPid : Nat := 2147483647

def withAcquiredHandle (handle : Nat) (membership : Membership) (sendError : Option Errno) : Observation :=
  match membership with
  | .present =>
    ⟨[.readMembership, .signal handle, .release handle], match sendError with
      | none | some .noSuchProcess => none
      | some error => some (.syscall error)⟩
  | .absent => ⟨[.readMembership, .release handle], none⟩
  | .unreadable => ⟨[.readMembership, .release handle], some (.syscall .io)⟩
  | .malformed | .invalidUtf8 | .decimalOverflow =>
    ⟨[.readMembership, .release handle], some .invalidMembership⟩

def selectMember (pid handle : Nat) (openError : Option Errno) (membership : Membership)
    (sendError : Option Errno) : Observation :=
  if pid > largestSignedPid then ⟨[], some .pidOverflow⟩
  else
    let opened := Event.openHandle pid
    match openError with
    | none =>
      let remaining := withAcquiredHandle handle membership sendError
      { remaining with trace := opened :: remaining.trace }
    | some .noSuchProcess => ⟨[opened], none⟩
    | some error => ⟨[opened], some (.syscall error)⟩

theorem overflow_stops_before_any_operation (pid handle : Nat) (opening : Option Errno)
    (membership : Membership) (sending : Option Errno) (overflow : pid > largestSignedPid) :
    selectMember pid handle opening membership sending = ⟨[], some .pidOverflow⟩ := by
  simp [selectMember, overflow]

theorem signaling_requires_rechecking_and_uses_the_acquired_handle (pid handle signaled : Nat)
    (opening sending : Option Errno) (membership : Membership)
    (witness : Event.signal signaled ∈ (selectMember pid handle opening membership sending).trace) :
    pid ≤ largestSignedPid ∧ opening = none ∧ membership = .present ∧ signaled = handle ∧
      (selectMember pid handle opening membership sending).trace =
        [.openHandle pid, .readMembership, .signal handle, .release handle] := by
  by_cases overflow : pid > largestSignedPid
  · simp [selectMember, overflow] at witness
  · have fits := Nat.le_of_not_gt overflow
    cases opening with
    | some error => cases error <;> simp [selectMember, overflow] at witness
    | none =>
      cases membership <;>
        simp only [selectMember, if_neg overflow, withAcquiredHandle] at witness ⊢ <;>
        simp_all

theorem acquired_handle_is_released_on_every_result (pid handle : Nat)
    (membership : Membership) (sending : Option Errno) (fits : pid ≤ largestSignedPid) :
    (selectMember pid handle none membership sending).trace.getLast? = some (.release handle) := by
  have overflow : ¬pid > largestSignedPid := Nat.not_lt_of_ge fits
  cases membership <;> simp [selectMember, withAcquiredHandle, overflow]

theorem no_such_process_at_open_is_benign_and_skips_membership (pid handle : Nat)
    (membership : Membership) (sending : Option Errno) (fits : pid ≤ largestSignedPid) :
    selectMember pid handle (some .noSuchProcess) membership sending = ⟨[.openHandle pid], none⟩ := by
  simp [selectMember, Nat.not_lt_of_ge fits]

theorem old_handle_can_disappear_even_after_confirmed_membership (pid handle : Nat)
    (fits : pid ≤ largestSignedPid) :
    selectMember pid handle none .present (some .noSuchProcess) =
      ⟨[.openHandle pid, .readMembership, .signal handle, .release handle], none⟩ := by
  simp [selectMember, withAcquiredHandle, Nat.not_lt_of_ge fits]

inductive DeadlineStep where
  | readMembership | signal
  deriving DecidableEq

structure BoundedObservation where
  member : Observation
  expiresBefore : Option DeadlineStep
  deriving DecidableEq

def withAcquiredHandleBudget (handle : Nat) (readAllowed signalAllowed : Bool)
    (membership : Membership) (sendError : Option Errno) : BoundedObservation :=
  if !readAllowed then ⟨⟨[.release handle], none⟩, some .readMembership⟩
  else if membership = .present ∧ !signalAllowed then
    ⟨⟨[.readMembership, .release handle], none⟩, some .signal⟩
  else ⟨withAcquiredHandle handle membership sendError, none⟩

theorem expiry_after_open_releases_without_reading (handle : Nat) (signalAllowed : Bool)
    (membership : Membership) (sendError : Option Errno) :
    withAcquiredHandleBudget handle false signalAllowed membership sendError =
      ⟨⟨[.release handle], none⟩, some .readMembership⟩ := rfl

theorem expiry_after_live_membership_releases_without_signaling (handle : Nat)
    (sendError : Option Errno) :
    withAcquiredHandleBudget handle true false .present sendError =
      ⟨⟨[.readMembership, .release handle], none⟩, some .signal⟩ := by
  simp [withAcquiredHandleBudget]

theorem live_budget_preserves_membership_outcome (handle : Nat) (membership : Membership)
    (sendError : Option Errno) : withAcquiredHandleBudget handle true true membership sendError =
      ⟨withAcquiredHandle handle membership sendError, none⟩ := by
  simp [withAcquiredHandleBudget]

theorem absent_member_needs_no_signal_admission (handle : Nat) (signalAllowed : Bool)
    (sendError : Option Errno) : withAcquiredHandleBudget handle true signalAllowed .absent sendError =
      ⟨⟨[.readMembership, .release handle], none⟩, none⟩ := by
  simp [withAcquiredHandleBudget, withAcquiredHandle]

theorem budgeted_handle_is_released_on_every_outcome (handle : Nat)
    (readAllowed signalAllowed : Bool) (membership : Membership) (sendError : Option Errno) :
    (withAcquiredHandleBudget handle readAllowed signalAllowed membership sendError).member.trace.getLast? =
      some (.release handle) := by
  cases readAllowed <;> cases signalAllowed <;> cases membership <;>
    simp [withAcquiredHandleBudget, withAcquiredHandle]

example : withAcquiredHandleBudget 1 true false .present none ≠
    ⟨withAcquiredHandle 1 .present none, none⟩ := by decide

end HoiminOracle.CgroupMember
