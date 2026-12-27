import ReleaseOracle.ReleaseChecksumModel
import ReleaseOracle.SbomAssemblyModel

namespace ReleaseOracle.ReleaseManifestWrite

abbrev Bytes := List UInt8

inductive File | absent | directory | bytes (data : Bytes)
  deriving DecidableEq, Repr

inductive Write | complete | refused | interrupted (count : Nat) | shortReturn (count : Nat) | closeFailed
  deriving DecidableEq, Repr

inductive Mode | write (event : Write) | verify (readable : Bool)
  deriving DecidableEq, Repr

inductive Access | none | read | write
  deriving DecidableEq, Repr

inductive Outcome
  | validationFailed (error : SbomAssembly.Error)
  | written | verified | mismatch | readFailed | openFailed | transferFailed | closeFailed | replaceFailed
  deriving DecidableEq, Repr

structure Observation where
  outcome : Outcome
  access : Access
  file : File
  deriving DecidableEq, Repr

def canonicalBytes (assets : List ReleaseChecksum.Entry) : Bytes :=
  (ReleaseChecksum.render (ReleaseChecksum.order assets)).toUTF8.data.toList

/-- The write opens and truncates the destination before transferring bytes.
    A late close error represents a close that reports failure after saving all bytes. -/
def finish (payload : Bytes) (before : File) (mode : Mode) : Observation :=
  match mode, before with
  | .verify readable, .bytes actual =>
    ⟨if !readable then .readFailed else if actual = payload then .verified else .mismatch, .read, before⟩
  | .verify _, _ => ⟨.mismatch, .none, before⟩
  | .write _, .directory => ⟨.openFailed, .write, before⟩
  | .write .refused, _ => ⟨.openFailed, .write, before⟩
  | .write (.interrupted count), _ => ⟨.transferFailed, .write, .bytes (payload.take count)⟩
  | .write (.shortReturn count), _ => ⟨.written, .write, .bytes (payload.take count)⟩
  | .write .closeFailed, _ => ⟨.closeFailed, .write, .bytes payload⟩
  | .write .complete, _ => ⟨.written, .write, .bytes payload⟩

def run (pairs : List SbomAssembly.Pair) (assets : List ReleaseChecksum.Entry)
    (before : File) (mode : Mode) : Observation :=
  match SbomAssembly.assemble pairs with
  | .error error => ⟨.validationFailed error, .none, before⟩
  | .ok _ => finish (canonicalBytes assets) before mode

/-- The candidate is private and on the destination filesystem. A failed
    replace leaves the destination unchanged. This is a file visibility model,
    without a crash or durability transition. -/
def finishAtomic (payload : Bytes) (before : File) (mode : Mode) (replaceOK : Bool) : Observation :=
  let commit := if before = .directory ∨ !replaceOK then ⟨Outcome.replaceFailed, .write, before⟩
    else ⟨.written, .write, .bytes payload⟩
  match mode with
  | .verify _ => finish payload before mode
  | .write .refused => ⟨.openFailed, .write, before⟩
  | .write (.interrupted _) => ⟨.transferFailed, .write, before⟩
  | .write (.shortReturn count) =>
    if count < payload.length then ⟨.transferFailed, .write, before⟩ else commit
  | .write .closeFailed => ⟨.closeFailed, .write, before⟩
  | .write .complete => commit

def runAtomic (pairs : List SbomAssembly.Pair) (assets : List ReleaseChecksum.Entry)
    (before : File) (mode : Mode) (replaceOK : Bool := true) : Observation :=
  match SbomAssembly.assemble pairs with
  | .error error => ⟨.validationFailed error, .none, before⟩
  | .ok _ => finishAtomic (canonicalBytes assets) before mode replaceOK

theorem failed_atomic_write_preserves_the_manifest (payload : Bytes) (before : File) (write : Write)
    (replaceOK : Bool) (failed : (finishAtomic payload before (.write write) replaceOK).outcome ≠ .written) :
    (finishAtomic payload before (.write write) replaceOK).file = before := by
  cases write <;> simp [finishAtomic] at *
  all_goals split <;> simp_all
  all_goals split <;> simp_all

theorem reported_atomic_success_matches_canonical_bytes (payload : Bytes) (before : File)
    (write : Write) (replaceOK : Bool)
    (written : (finishAtomic payload before (.write write) replaceOK).outcome = .written) :
    (finishAtomic payload before (.write write) replaceOK).file = .bytes payload := by
  cases write <;> simp [finishAtomic] at *
  all_goals split <;> simp_all
  all_goals split <;> simp_all

/-- Failed attempts against the same prepared payload preserve the destination
    at every retry boundary, including when it was absent or a directory. -/
theorem failed_atomic_retries_preserve_manifest (payload : Bytes) (before : File)
    (attempts : List (Write × Bool))
    (failed : ∀ (attempt : Write × Bool), attempt ∈ attempts →
      (finishAtomic payload before (.write attempt.1) attempt.2).outcome ≠ .written) :
    attempts.foldl (fun file attempt =>
      (finishAtomic payload file (.write attempt.1) attempt.2).file) before = before := by
  induction attempts with
  | nil => rfl
  | cons attempt rest ih =>
    have preserved := failed_atomic_write_preserves_the_manifest payload before attempt.1 attempt.2
      (failed attempt (by simp))
    rw [List.foldl_cons, preserved]
    exact ih (fun next member => failed next (by simp [member]))

theorem validation_failure_does_not_access_manifest (pairs : List SbomAssembly.Pair)
    (assets : List ReleaseChecksum.Entry) (before : File) (mode : Mode) (error : SbomAssembly.Error)
    (failed : SbomAssembly.assemble pairs = .error error) :
    run pairs assets before mode = ⟨.validationFailed error, .none, before⟩ := by
  simp [run, failed]

theorem verification_preserves_manifest (pairs : List SbomAssembly.Pair) (assets : List ReleaseChecksum.Entry)
    (before : File) (readable : Bool) : (run pairs assets before (.verify readable)).file = before := by
  cases status : SbomAssembly.assemble pairs <;> cases before <;> simp [run, finish, status]

theorem verification_accepts_exact_bytes (payload : Bytes) (before : File) :
    (finish payload before (.verify true)).outcome = .verified ↔ before = .bytes payload := by
  cases before <;> simp [finish]

theorem incomplete_transfer_fails_verification (payload old : Bytes) (count : Nat) (short : count < payload.length) :
    let interrupted := finish payload (.bytes old) (.write (.interrupted count))
    interrupted.file = .bytes (payload.take count) ∧
      (finish payload interrupted.file (.verify true)).outcome = .mismatch := by
  have different : payload.take count ≠ payload := by
    intro same
    have lengths := congrArg List.length same
    simp [List.length_take, Nat.min_eq_left (Nat.le_of_lt short)] at lengths
    omega
  simp [finish, different]

theorem successful_retry_replaces_interrupted_bytes (payload old : Bytes) (count : Nat) :
    let interrupted := finish payload (.bytes old) (.write (.interrupted count))
    finish payload interrupted.file (.write .complete) = ⟨.written, .write, .bytes payload⟩ := rfl

theorem late_close_error_can_leave_verifiable_manifest (payload old : Bytes) :
    let failed := finish payload (.bytes old) (.write .closeFailed)
    failed.outcome = .closeFailed ∧ (finish payload failed.file (.verify true)).outcome = .verified := by
  simp [finish]

inductive RecoveryCut | afterMarker | beforeReplace | afterReplace
  deriving DecidableEq, Repr

inductive RecoveryStage | absent | marked | draft | foreign
  deriving DecidableEq, Repr

structure RecoveryState where
  file : File
  stage : RecoveryStage
  deriving DecidableEq, Repr

/-- A process exits while the checksum lock is held. The next process can take
    the lock. The after-replace cut presumes a successful replacement. -/
def interruptedState (payload : Bytes) (before : File) (cut : RecoveryCut) : RecoveryState :=
  match cut with
  | .afterMarker => ⟨before, .marked⟩
  | .beforeReplace => ⟨before, .draft⟩
  | .afterReplace => ⟨.bytes payload, .marked⟩

def verifyRecovery (payload : Bytes) (state : RecoveryState) : Option Outcome × RecoveryState :=
  (if state.stage == .foreign then none else some (finish payload state.file (.verify true)).outcome, state)

def retryRecovery (payload : Bytes) (state : RecoveryState) : RecoveryState :=
  if state.stage == .foreign || state.file == .directory then state else ⟨.bytes payload, .absent⟩

theorem interruption_before_replace_preserves_public_bytes (payload : Bytes) (before : File)
    (cut : RecoveryCut) (notReplaced : cut ≠ .afterReplace) :
    (interruptedState payload before cut).file = before := by
  cases cut <;> simp_all [interruptedState]

theorem interruption_after_replace_leaves_verifiable_bytes (payload : Bytes) (before : File) :
    (verifyRecovery payload (interruptedState payload before .afterReplace)).1 = some .verified := by
  simp [verifyRecovery, interruptedState, finish]

theorem verification_preserves_recovery_stage (payload : Bytes) (state : RecoveryState) :
    (verifyRecovery payload state).2 = state := rfl

theorem successful_retry_reclaims_interrupted_stage (payload freshPayload : Bytes) (before : File)
    (cut : RecoveryCut) (regularDestination : before ≠ .directory) :
    retryRecovery freshPayload (interruptedState payload before cut) = ⟨.bytes freshPayload, .absent⟩ := by
  cases cut <;> simp [retryRecovery, interruptedState, regularDestination]

theorem foreign_stage_is_preserved (payload : Bytes) (before : File) :
    retryRecovery payload ⟨before, .foreign⟩ = ⟨before, .foreign⟩ := rfl

inductive ChecksumHandle
  | regular (data : Bytes)
  | linkedRegular (data : Bytes)
  | absent | directory | fifo
  deriving DecidableEq, Repr

def ChecksumHandle.contents : ChecksumHandle → Option Bytes
  | .regular data | .linkedRegular data => some data
  | .absent | .directory | .fifo => none

inductive ChecksumReadback | equal | mismatch | openFailed | waitingForWriter
  deriving DecidableEq, Repr

structure ChecksumProbe where
  result : ChecksumReadback
  requested : Option Nat := none
  deriving DecidableEq, Repr

def checksumProbe (expected : Bytes) (opened : ChecksumHandle)
    (nonblocking := true) (bounded := true) : ChecksumProbe :=
  match opened with
  | .absent => ⟨.openFailed, none⟩
  | .directory => ⟨.mismatch, none⟩
  | .fifo => ⟨if nonblocking then .mismatch else .waitingForWriter, none⟩
  | .regular data | .linkedRegular data =>
    let count := if bounded then expected.length + 1 else data.length
    ⟨if data.take count = expected then .equal else .mismatch, some count⟩

def checksumVerification (expected : Bytes) (before opened : ChecksumHandle) : ChecksumProbe :=
  if before.contents.isSome then checksumProbe expected opened else ⟨.mismatch, none⟩

theorem exact_length_probe (actual expected : Bytes) :
    actual.take (expected.length + 1) = expected ↔ actual = expected := by
  constructor
  · intro equal
    have size := congrArg List.length equal
    rw [List.length_take] at size
    have within : actual.length ≤ expected.length + 1 := by omega
    simpa [List.take_of_length_le within] using equal
  · rintro rfl
    exact List.take_of_length_le (by omega)

theorem checksum_probe_requires_exact_opened_bytes (expected : Bytes) (opened : ChecksumHandle) :
    (checksumProbe expected opened).result = .equal ↔ opened.contents = some expected := by
  cases opened <;> simp [checksumProbe, ChecksumHandle.contents, exact_length_probe]

theorem checksum_verification_does_not_follow_a_replacement_fifo (expected : Bytes)
    (before : ChecksumHandle) :
    checksumVerification expected before .fifo = ⟨.mismatch, none⟩ := by
  simp [checksumVerification, checksumProbe]

theorem checksum_probe_requests_at_most_one_extra_byte (expected : Bytes) (opened : ChecksumHandle)
    (count : Nat) (requested : (checksumProbe expected opened).requested = some count) :
    count = expected.length + 1 := by
  cases opened <;> simp_all [checksumProbe]

end ReleaseOracle.ReleaseManifestWrite
