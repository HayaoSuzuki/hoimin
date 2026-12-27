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
        simp only [selectMember, ite_eq_right overflow, withAcquiredHandle] at witness ⊢ <;>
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

inductive PidToken where
  | empty | plus | decimal (value : Nat) | invalid
  deriving DecidableEq

structure PidScan where
  token : PidToken := .empty
  found : Bool := false
  deriving DecidableEq

inductive MembershipDecision where
  | present | absent | invalid | unreadable
  deriving DecidableEq

def closeToken (token : PidToken) : PidToken × Option Nat :=
  match token with
  | .empty | .invalid => (token, none)
  | .plus => (.invalid, none)
  | .decimal pid => (.empty, some pid)

def appendDigit (value byte : Nat) : PidToken :=
  if 48 ≤ byte ∧ byte ≤ 57 ∧ value * 10 + (byte - 48) ≤ 4294967295 then
    .decimal (value * 10 + (byte - 48))
  else .invalid

def feedToken (token : PidToken) (byte : Nat) : PidToken × Option Nat :=
  if [9, 10, 12, 13, 32].contains byte then closeToken token
  else (match token with
        | .empty => if byte = 43 then .plus else appendDigit 0 byte
        | .plus => appendDigit 0 byte
        | .decimal value => appendDigit value byte
        | .invalid => .invalid, none)

def rememberPid (target : Nat) (found : Bool) (result : PidToken × Option Nat) : PidScan :=
  ⟨result.1, found || decide (result.2 = some target)⟩

def feedPid (target : Nat) (state : PidScan) (byte : Nat) : PidScan :=
  rememberPid target state.found (feedToken state.token byte)

def collectPid (state : PidToken × List Nat) (byte : Nat) : PidToken × List Nat :=
  let result := feedToken state.1 byte
  (result.1, state.2 ++ result.2.toList)

def summarizePids (target : Nat) (state : PidToken × List Nat) : PidScan :=
  ⟨state.1, decide (target ∈ state.2)⟩

theorem remembering_pid_agrees_with_collecting (target : Nat) (state : PidToken × List Nat)
    (bytes : List Nat) : bytes.foldl (feedPid target) (summarizePids target state) =
      summarizePids target (bytes.foldl collectPid state) := by
  induction bytes generalizing state with
  | nil => rfl
  | cons byte rest ih =>
    simp only [List.foldl_cons]
    have agrees : feedPid target (summarizePids target state) byte =
        summarizePids target (collectPid state byte) := by
      obtain ⟨token, pids⟩ := state
      cases result : feedToken token byte with
      | mk next emitted =>
        cases emitted <;>
          simp [feedPid, summarizePids, collectPid, rememberPid, result, eq_comm]
    rw [agrees, ih]

def feedPidChunks (target : Nat) (state : PidScan) (chunks : List (List Nat)) : PidScan :=
  chunks.foldl (fun current chunk => chunk.foldl (feedPid target) current) state

def membershipDecision (target : Nat) (read : Option PidScan) : MembershipDecision :=
  match read with
  | none => .unreadable
  | some state =>
    let final := rememberPid target state.found (closeToken state.token)
    if final.token = .invalid then .invalid else if final.found then .present else .absent

theorem membership_is_independent_of_chunk_boundaries (target : Nat) (state : PidScan)
    (chunks : List (List Nat)) :
    feedPidChunks target state chunks = chunks.flatten.foldl (feedPid target) state := by
  induction chunks generalizing state with
  | nil => rfl
  | cons chunk rest ih => simp [feedPidChunks, List.foldl_append, ← ih]

theorem invalid_token_remains_invalid (target : Nat) (found : Bool) (remaining : List Nat) :
    remaining.foldl (feedPid target) ⟨.invalid, found⟩ = ⟨.invalid, found⟩ := by
  induction remaining with
  | nil => rfl
  | cons byte rest ih =>
    have unchanged : feedPid target ⟨.invalid, found⟩ byte = ⟨.invalid, found⟩ := by
      unfold feedPid feedToken
      split <;> simp [rememberPid, closeToken]
    simpa only [List.foldl_cons, unchanged] using ih

theorem malformed_suffix_prevents_authorization (target : Nat) (remaining : List Nat) :
    membershipDecision target (some (remaining.foldl (feedPid target) ⟨.invalid, true⟩)) = .invalid := by
  rw [invalid_token_remains_invalid]
  rfl

theorem read_error_never_authorizes (target : Nat) : membershipDecision target none = .unreadable := rfl

example : membershipDecision 41 (some (feedPidChunks 41 {} [[43], [48, 52], [49]])) = .present := by decide
example : membershipDecision 41 (some (feedPidChunks 41 {} [[52, 49, 10], [255]])) = .invalid := by decide

inductive ReadResult where
  | data | interrupted | eof | failed
  deriving DecidableEq

inductive ReadStatus where
  | pending | timedOut | complete | unreadable
  deriving DecidableEq

structure ReadRun where
  admitted : List ReadResult
  status : ReadStatus
  deriving DecidableEq

def readWithin : Nat → List ReadResult → ReadRun
  | _, [] => ⟨[], .pending⟩
  | 0, _ :: _ => ⟨[], .timedOut⟩
  | remaining + 1, result :: rest =>
    match result with
    | .eof => ⟨[.eof], .complete⟩
    | .failed => ⟨[.failed], .unreadable⟩
    | .data | .interrupted =>
      let next := readWithin remaining rest
      ⟨result :: next.admitted, next.status⟩

theorem read_attempts_fit_budget (budget : Nat) (script : List ReadResult) :
    (readWithin budget script).admitted.length ≤ budget := by
  induction budget generalizing script with
  | zero => cases script <;> simp [readWithin]
  | succ remaining ih =>
    cases script with
    | nil => simp [readWithin]
    | cons result rest => cases result <;> simp [readWithin, ih rest]

theorem interrupted_read_cannot_start_a_retry_without_budget (next : ReadResult)
    (rest : List ReadResult) : readWithin 1 (.interrupted :: next :: rest) =
      ⟨[.interrupted], .timedOut⟩ := rfl

theorem complete_read_ends_with_admitted_eof (budget : Nat) (script : List ReadResult)
    (settled : (readWithin budget script).status = .complete) :
    (readWithin budget script).admitted.getLast? = some .eof := by
  induction budget generalizing script with
  | zero => cases script <;> simp [readWithin] at settled
  | succ remaining ih =>
    cases script with
    | nil => simp [readWithin] at settled
    | cons result rest =>
      cases result <;> simp_all [readWithin, List.getLast?_cons]

end HoiminOracle.CgroupMember
