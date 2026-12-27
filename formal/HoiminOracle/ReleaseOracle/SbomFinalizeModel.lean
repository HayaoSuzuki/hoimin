/- Two finalizers for different artifacts can derive the same SBOM path.
   Each filesystem operation occupies one scheduler step. Validation reads
   the candidate at that step and rename consumes whatever is there later. -/
namespace ReleaseOracle.SbomFinalize

inductive Caller | a | b
  deriving DecidableEq, Repr

inductive Layout | shared | privatePaths
  deriving DecidableEq, Repr

inductive Document | file (author : Caller) (valid : Bool) | fragment
  deriving DecidableEq, Repr

inductive Write | valid | invalid | prefixFailure | refused
  deriving DecidableEq, Repr

inductive Result
  | published (checked moved : Document)
  | writeFailed | missingCandidate | invalidDocument | otherArtifact | renameFailed | cleanupFailed
  deriving DecidableEq, Repr

inductive Phase | waiting | validating | ready (checked : Document) | cleaning (result : Result) | done (result : Result)
  deriving DecidableEq, Repr

inductive Operation | write (content : Write) | validate | replace (allowed : Bool) | unlink (allowed : Bool)
  deriving DecidableEq, Repr

structure Event where
  caller : Caller
  operation : Operation
  deriving DecidableEq, Repr

structure Change where
  phase : Phase
  candidate : Option Document
  /-- A successful rename makes its bytes visible even if cleanup fails. -/
  moved : Option Document := none

def advance (caller : Caller) (phase : Phase) (candidate : Option Document) (op : Operation) : Option Change :=
  match phase, op with
  | .waiting, .write content => some <| match content with
    | .valid => ⟨.validating, some (.file caller true), none⟩
    | .invalid => ⟨.validating, some (.file caller false), none⟩
    | .prefixFailure => ⟨.cleaning .writeFailed, some .fragment, none⟩
    | .refused => ⟨.cleaning .writeFailed, candidate, none⟩
  | .validating, .validate =>
    let checked := match candidate with
      | none => Phase.cleaning .missingCandidate
      | some (.file owner true) =>
        if owner = caller then .ready (.file owner true) else .cleaning .otherArtifact
      | some _ => .cleaning .invalidDocument
    some ⟨checked, candidate, none⟩
  | .ready checked, .replace allowed => some <| match allowed, candidate with
    | false, _ => ⟨.cleaning .renameFailed, candidate, none⟩
    | true, none => ⟨.cleaning .missingCandidate, none, none⟩
    | true, some moved => ⟨.cleaning (.published checked moved), none, some moved⟩
  | .cleaning result, .unlink allowed => some <|
    if allowed then ⟨.done result, none, none⟩ else ⟨.done .cleanupFailed, candidate, none⟩
  | _, _ => none

structure State where
  phase : Caller → Phase
  /-- Shared layout uses the slot indexed by A for both callers. -/
  candidates : Caller → Option Document
  /-- `none` means the initial release file has not been replaced. -/
  published : Option Document

def initial : State := ⟨fun _ => .waiting, fun _ => none, none⟩

def slot (layout : Layout) (caller : Caller) : Caller :=
  match layout with | .shared => .a | .privatePaths => caller

private def setAt (entries : Caller → α) (key : Caller) (value : α) : Caller → α :=
  fun index => if index = key then value else entries index

def step (layout : Layout) (state : State) (event : Event) : Option State := do
  let key := slot layout event.caller
  let next ← advance event.caller (state.phase event.caller) (state.candidates key) event.operation
  return ⟨setAt state.phase event.caller next.phase, setAt state.candidates key next.candidate,
    next.moved.or state.published⟩

def run (layout : Layout) (state : State) : List Event → Option State
  | [] => some state
  | event :: rest => (step layout state event).bind fun next => run layout next rest

inductive RecoveryDraft | absent | marked | prefix (count : Nat) | complete | unowned
  deriving DecidableEq, Repr

inductive ExitPoint | duringWrite (count : Nat) | beforeReplace | afterReplace
  deriving DecidableEq, Repr

structure RecoverySlot where
  live : Bool
  draft : RecoveryDraft
  deriving DecidableEq, Repr

structure RecoveryState where
  slots : Caller → RecoverySlot
  published : List UInt8

def exitFinalization (state : RecoveryState) (key : Caller) (approved : List UInt8)
    (cut : ExitPoint) : RecoveryState :=
  let draft := match cut with
    | .duringWrite count => RecoveryDraft.prefix count
    | .beforeReplace => .complete
    | .afterReplace => .marked
  ⟨setAt state.slots key ⟨false, draft⟩,
    if cut = .afterReplace then approved else state.published⟩

/-- Claims in the same slot are serialized. An owned draft from a dead
    process is discarded before the new attempt can write. -/
def beginRecovery (state : RecoveryState) (key : Caller) : Option RecoveryState :=
  let previous := state.slots key
  if previous.live || previous.draft == .unowned then none
  else some { state with slots := setAt state.slots key ⟨true, .marked⟩ }

def finishRecovery (state : RecoveryState) (key : Caller) (approved : List UInt8) : RecoveryState :=
  ⟨setAt state.slots key ⟨false, .absent⟩, approved⟩

theorem exit_before_replace_keeps_report (state : RecoveryState) (key : Caller)
    (approved : List UInt8) (cut : ExitPoint) (notReplaced : cut ≠ .afterReplace) :
    (exitFinalization state key approved cut).published = state.published := by
  simp [exitFinalization, notReplaced]

theorem recovery_refuses_live_slot (state : RecoveryState) (key : Caller)
    (live : (state.slots key).live = true) : beginRecovery state key = none := by
  simp [beginRecovery, live]

theorem recovery_refuses_unowned_slot (state : RecoveryState) (key : Caller)
    (unowned : (state.slots key).draft = .unowned) : beginRecovery state key = none := by
  simp [beginRecovery, unowned]

theorem recovery_preserves_other_slot (state next : RecoveryState) (key other : Caller)
    (different : other ≠ key) (claimed : beginRecovery state key = some next) :
    next.slots other = state.slots other := by
  simp only [beginRecovery] at claimed
  split at claimed
  · contradiction
  · injection claimed with equal
    subst next
    simp [setAt, different]

theorem successful_retry_clears_exited_slot (state : RecoveryState) (key : Caller)
    (first fresh : List UInt8) (cut : ExitPoint) :
    (beginRecovery (exitFinalization state key first cut) key).map
        (fun started => finishRecovery started key fresh) =
      some ⟨setAt state.slots key ⟨false, .absent⟩, fresh⟩ := by
  cases cut <;> simp [beginRecovery, exitFinalization, finishRecovery, setAt]
  all_goals funext other; by_cases same : other = key <;> simp [setAt, same]

def phasePreservesBinding : Phase → Prop
  | .cleaning (.published checked moved) | .done (.published checked moved) => checked = moved
  | _ => True

def localBinding (phase : Phase) (candidate : Option Document) : Prop :=
  (∀ checked, phase = .ready checked → candidate = some checked) ∧ phasePreservesBinding phase

theorem advance_preserves_binding (caller : Caller) (phase : Phase) (candidate : Option Document)
    (operation : Operation) (binding : localBinding phase candidate) (change : Change)
    (taken : advance caller phase candidate operation = some change) : localBinding change.phase change.candidate := by
  cases phase <;> cases operation <;> simp [advance] at taken
  case waiting.write content =>
    cases content <;> simp at taken <;> subst change <;> simp [localBinding, phasePreservesBinding]
  case validating.validate =>
    cases candidate with
    | none => subst change; simp [localBinding, phasePreservesBinding]
    | some document =>
      cases document with
      | fragment => subst change; simp [localBinding, phasePreservesBinding]
      | file owner valid =>
        cases valid <;> by_cases same : owner = caller <;>
          simp [same] at taken <;> subst change <;> simp [localBinding, phasePreservesBinding]
  case ready.replace checked allowed =>
    have current := binding.1 checked rfl
    subst candidate
    cases allowed <;> simp at taken <;> subst change <;> simp [localBinding, phasePreservesBinding]
  case cleaning.unlink result allowed =>
    cases allowed <;> simp at taken <;> subst change
    · simp [localBinding, phasePreservesBinding]
    · exact ⟨by simp, by cases result <;> exact binding.2⟩

def privateBinding (state : State) : Prop :=
  ∀ caller, localBinding (state.phase caller) (state.candidates caller)

theorem private_step_preserves_binding (state next : State) (event : Event)
    (bound : privateBinding state) (taken : step .privatePaths state event = some next) : privateBinding next := by
  cases localStep : advance event.caller (state.phase event.caller)
      (state.candidates event.caller) event.operation with
  | none => simp [step, slot, localStep] at taken
  | some change =>
    simp [step, slot, localStep] at taken
    subst next
    intro caller
    by_cases same : caller = event.caller
    · subst caller
      simpa [setAt] using advance_preserves_binding _ _ _ _ (bound event.caller) _ localStep
    · simpa [setAt, same] using bound caller

theorem private_step_preserves_other_candidate (state next : State) (event : Event)
    (other : Caller) (distinct : other ≠ event.caller)
    (taken : step .privatePaths state event = some next) :
    next.candidates other = state.candidates other := by
  cases localStep : advance event.caller (state.phase event.caller)
      (state.candidates event.caller) event.operation with
  | none => simp [step, slot, localStep] at taken
  | some change =>
    simp [step, slot, localStep] at taken
    subst next
    simp [setAt, distinct]

theorem private_run_preserves_binding (events : List Event) (state final : State)
    (bound : privateBinding state) (ran : run .privatePaths state events = some final) : privateBinding final := by
  induction events generalizing state with
  | nil => cases ran; exact bound
  | cons event rest ih =>
    cases taken : step .privatePaths state event with
    | none => simp [run, taken] at ran
    | some next => exact ih next (private_step_preserves_binding _ _ _ bound taken) (by simpa [run, taken] using ran)

theorem private_success_moved_validated_document (events : List Event) (final : State)
    (ran : run .privatePaths initial events = some final) (caller : Caller) (checked moved : Document)
    (reported : final.phase caller = .done (.published checked moved)) : checked = moved := by
  have initialBound : privateBinding initial := fun _ => ⟨by simp [initial], trivial⟩
  have bound := (private_run_preserves_binding events initial final initialBound ran caller).2
  simpa [reported, phasePreservesBinding] using bound

def foreignReplacement : List Event := [⟨.a, .write .valid⟩, ⟨.a, .validate⟩,
  ⟨.b, .write .valid⟩, ⟨.b, .validate⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩,
  ⟨.b, .replace true⟩, ⟨.b, .unlink true⟩]

theorem shared_success_can_publish_other_document :
    ((run .shared initial foreignReplacement).map (·.phase .a)) =
      some (.done (.published (.file .a true) (.file .b true))) := by decide

def invalidReplacement : List Event := [⟨.a, .write .valid⟩, ⟨.a, .validate⟩,
  ⟨.b, .write .invalid⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩,
  ⟨.b, .validate⟩, ⟨.b, .unlink true⟩]

theorem shared_success_can_publish_invalid_document :
    ((run .shared initial invalidReplacement).map (fun final => (final.phase .a, final.published))) =
      some (.done (.published (.file .a true) (.file .b false)), some (.file .b false)) := by decide

def lateCleanup : List Event := [⟨.a, .write .valid⟩, ⟨.a, .validate⟩, ⟨.a, .replace true⟩,
  ⟨.b, .write .valid⟩, ⟨.a, .unlink true⟩, ⟨.b, .validate⟩, ⟨.b, .unlink true⟩]

theorem shared_cleanup_can_remove_other_candidate :
    ((run .shared initial lateCleanup).map (·.phase .b)) = some (.done .missingCandidate) := by decide

end ReleaseOracle.SbomFinalize
