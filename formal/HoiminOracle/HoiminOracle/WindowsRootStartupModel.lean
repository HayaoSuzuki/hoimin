namespace HoiminOracle.WindowsRootStartup

inductive Outcome where
  | attached | runFailed | nestedFailed | registerFailed
  | resumeFailed | alreadyRunnable | stillSuspended
  deriving DecidableEq

structure Startup where
  retained : Bool
  resumeCalled : Bool
  outcome : Outcome
  deriving DecidableEq

def resumeFailure : Nat := 4294967295

def resumeOutcome (previousCount : Nat) : Outcome :=
  if previousCount = resumeFailure then .resumeFailed
  else if previousCount = 1 then .attached
  else if previousCount = 0 then .alreadyRunnable
  else .stillSuspended

def attach (outer nested exitHandle : Bool) (previousCount : Nat) : Startup :=
  if !outer then ⟨false, false, .runFailed⟩
  else if !nested then ⟨true, false, .nestedFailed⟩
  else if !exitHandle then ⟨true, false, .registerFailed⟩
  else ⟨true, true, resumeOutcome previousCount⟩

theorem registration_precedes_resume (outer nested exitHandle : Bool) (previousCount : Nat) :
    (attach outer nested exitHandle previousCount).resumeCalled = true ↔
      outer = true ∧ nested = true ∧ exitHandle = true := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]

theorem successful_startup_releases_exactly_the_expected_hold
    (outer nested exitHandle : Bool) (previousCount : Nat) :
    (attach outer nested exitHandle previousCount).outcome = .attached ↔
      outer = true ∧ nested = true ∧ exitHandle = true ∧ previousCount = 1 := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]
  unfold resumeOutcome
  split
  · subst previousCount
    decide
  · split
    · simp_all
    · split <;> simp_all

theorem assigning_the_run_job_retains_pid_identity (outer nested exitHandle : Bool)
    (previousCount : Nat) : (attach outer nested exitHandle previousCount).retained = outer := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]

theorem a_nested_assignment_failure_precedes_a_registration_failure
    (exitHandle : Bool) (previousCount : Nat) :
    attach true false exitHandle previousCount = ⟨true, false, .nestedFailed⟩ := rfl

example : resumeOutcome 0 = .alreadyRunnable := rfl
example : resumeOutcome 2 = .stillSuspended := rfl
example : resumeOutcome resumeFailure = .resumeFailed := rfl

inductive ThreadOutcome where
  | openFailed | ownerFailed | foreignThread | resumed | resumeFailed
  deriving DecidableEq

structure ThreadResume where
  checked : Bool
  resumeCalled : Bool
  outcome : ThreadOutcome
  deriving DecidableEq

def resumeThread (expected : Nat) (opened : Bool) (owner : Option Nat) (resumeOk : Bool) :
    ThreadResume :=
  if !opened then ⟨false, false, .openFailed⟩
  else match owner with
    | none => ⟨true, false, .ownerFailed⟩
    | some actual =>
        if actual = expected then ⟨true, true, if resumeOk then .resumed else .resumeFailed⟩
        else ⟨true, false, .foreignThread⟩

theorem verifies_only_an_opened_handle (expected : Nat) (opened : Bool) (owner : Option Nat)
    (resumeOk : Bool) : (resumeThread expected opened owner resumeOk).checked = opened := by
  cases opened <;> cases owner <;> simp [resumeThread]
  split <;> rfl

theorem a_resume_call_requires_a_verified_owner (expected : Nat) (opened : Bool)
    (owner : Option Nat) (resumeOk : Bool) :
    (resumeThread expected opened owner resumeOk).resumeCalled = true ↔
      opened = true ∧ owner = some expected := by
  cases opened <;> cases owner <;> simp [resumeThread]
  split <;> simp_all

theorem unreadable_owner_cannot_admit_resume (expected : Nat) (resumeOk : Bool) :
    resumeThread expected true none resumeOk = ⟨true, false, .ownerFailed⟩ := rfl

theorem a_foreign_thread_cannot_admit_resume (expected actual : Nat) (resumeOk : Bool)
    (different : actual ≠ expected) :
    resumeThread expected true (some actual) resumeOk = ⟨true, false, .foreignThread⟩ := by
  simp [resumeThread, different]

theorem a_verified_handles_resume_error_is_preserved (expected : Nat) :
    resumeThread expected true (some expected) false = ⟨true, true, .resumeFailed⟩ := by
  simp [resumeThread]

inductive SnapshotReply where
  | entry (bytes owner threadId : Nat) | endOfList | readError
  deriving DecidableEq

inductive SnapshotSearch where
  | pending | selected (threadId : Nat) | notFound | truncated | readFailed
  deriving DecidableEq

def findSnapshotThread (minimumSize pid : Nat) : List SnapshotReply → SnapshotSearch
  | [] => .pending
  | .endOfList :: _ => .notFound
  | .readError :: _ => .readFailed
  | .entry bytes owner threadId :: remaining =>
      if bytes < minimumSize then .truncated
      else if owner = pid then .selected threadId
      else findSnapshotThread minimumSize pid remaining

theorem selection_requires_a_complete_matching_entry (minimumSize pid thread : Nat)
    (replies : List SnapshotReply)
    (found : findSnapshotThread minimumSize pid replies = .selected thread) :
    ∃ size, minimumSize ≤ size ∧ SnapshotReply.entry size pid thread ∈ replies := by
  induction replies with
  | nil => simp [findSnapshotThread] at found
  | cons reply rest ih =>
      cases reply with
      | endOfList | readError => simp [findSnapshotThread] at found
      | entry bytes owner threadId =>
          by_cases short : bytes < minimumSize
          · simp [findSnapshotThread, short] at found
          · by_cases ownerMatches : owner = pid
            · simp [findSnapshotThread, short, ownerMatches] at found
              subst owner
              subst threadId
              exact ⟨bytes, Nat.le_of_not_gt short, by simp⟩
            · simp [findSnapshotThread, short, ownerMatches] at found
              obtain ⟨size, fits, present⟩ := ih found
              exact ⟨size, fits, List.mem_cons_of_mem _ present⟩

theorem a_short_entry_cannot_select_a_thread (minimumSize pid bytes owner thread : Nat)
    (short : bytes < minimumSize) (rest : List SnapshotReply) :
    findSnapshotThread minimumSize pid (.entry bytes owner thread :: rest) = .truncated := by
  simp [findSnapshotThread, short]

theorem absence_requires_end_of_list (minimumSize pid : Nat) (replies : List SnapshotReply)
    (absent : findSnapshotThread minimumSize pid replies = .notFound) :
    SnapshotReply.endOfList ∈ replies := by
  induction replies with
  | nil => simp [findSnapshotThread] at absent
  | cons reply rest ih =>
      cases reply with
      | endOfList => simp
      | readError => simp [findSnapshotThread] at absent
      | entry bytes owner threadId =>
          by_cases short : bytes < minimumSize
          · simp [findSnapshotThread, short] at absent
          · by_cases ownerMatches : owner = pid
            · simp [findSnapshotThread, short, ownerMatches] at absent
            · simp [findSnapshotThread, short, ownerMatches] at absent
              exact List.mem_cons_of_mem _ (ih absent)

def usableForeign (minimumSize pid : Nat) : SnapshotReply → Prop
  | .entry bytes owner _ => minimumSize ≤ bytes ∧ owner ≠ pid
  | _ => False

theorem complete_foreign_entries_preserve_a_later_read_failure (minimumSize pid : Nat)
    (entries rest : List SnapshotReply)
    (foreign : ∀ reply ∈ entries, usableForeign minimumSize pid reply) :
    findSnapshotThread minimumSize pid (entries ++ .readError :: rest) = .readFailed := by
  induction entries with
  | nil => rfl
  | cons head tail ih =>
      have usable := foreign head (by simp)
      have tailForeign : ∀ reply ∈ tail, usableForeign minimumSize pid reply := by
        intro reply present
        exact foreign reply (List.mem_cons_of_mem _ present)
      cases head with
      | endOfList | readError => simp [usableForeign] at usable
      | entry bytes owner threadId =>
          simp [usableForeign] at usable
          simp [findSnapshotThread, Nat.not_lt.mpr usable.1, usable.2, ih tailForeign]

end HoiminOracle.WindowsRootStartup
