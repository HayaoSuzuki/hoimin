import HoiminOracle.ReleaseChecksumModel
import HoiminOracle.SbomAssemblyModel

namespace HoiminOracle.ReleaseManifestWrite

abbrev Bytes := List UInt8

inductive File | absent | directory | bytes (data : Bytes)
  deriving DecidableEq, Repr

inductive Write | complete | refused | interrupted (count : Nat) | closeFailed
  deriving DecidableEq, Repr

inductive Mode | write (event : Write) | verify (readable : Bool)
  deriving DecidableEq, Repr

inductive Access | none | read | write
  deriving DecidableEq, Repr

inductive Outcome
  | validationFailed (error : SbomAssembly.Error)
  | written | verified | mismatch | readFailed | openFailed | transferFailed | closeFailed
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
  | .write .closeFailed, _ => ⟨.closeFailed, .write, .bytes payload⟩
  | .write .complete, _ => ⟨.written, .write, .bytes payload⟩

def run (pairs : List SbomAssembly.Pair) (assets : List ReleaseChecksum.Entry)
    (before : File) (mode : Mode) : Observation :=
  match SbomAssembly.assemble pairs with
  | .error error => ⟨.validationFailed error, .none, before⟩
  | .ok _ => finish (canonicalBytes assets) before mode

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

end HoiminOracle.ReleaseManifestWrite
