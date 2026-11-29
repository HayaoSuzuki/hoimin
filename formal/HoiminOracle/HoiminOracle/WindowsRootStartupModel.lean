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
  | pending | selected (threadId : Nat) | notFound | truncated | readFailed | ambiguous
  deriving DecidableEq

def scanSnapshotThreads (minimumSize pid : Nat) :
    Option Nat → List SnapshotReply → SnapshotSearch
  | _, [] => .pending
  | none, .endOfList :: _ => .notFound
  | some threadId, .endOfList :: _ => .selected threadId
  | _, .readError :: _ => .readFailed
  | candidate, .entry bytes owner threadId :: remaining =>
      if bytes < minimumSize then .truncated
      else if owner ≠ pid then scanSnapshotThreads minimumSize pid candidate remaining
      else match candidate with
        | none => scanSnapshotThreads minimumSize pid (some threadId) remaining
        | some _ => .ambiguous

def findSnapshotThread (minimumSize pid : Nat) (replies : List SnapshotReply) : SnapshotSearch :=
  scanSnapshotThreads minimumSize pid none replies

def completeEntry (minimumSize : Nat) : SnapshotReply → Prop
  | .entry bytes _ _ => minimumSize ≤ bytes
  | _ => False

def ownedThread (pid : Nat) : SnapshotReply → Option Nat
  | .entry _ owner threadId => if owner = pid then some threadId else none
  | _ => none

theorem selection_requires_clean_end_and_one_match (minimumSize pid thread : Nat)
    (candidate : Option Nat) (replies : List SnapshotReply)
    (found : scanSnapshotThreads minimumSize pid candidate replies = .selected thread) :
    ∃ entries rest, replies = entries ++ .endOfList :: rest ∧
      (∀ reply ∈ entries, completeEntry minimumSize reply) ∧
      candidate.toList ++ entries.filterMap (ownedThread pid) = [thread] := by
  induction replies generalizing candidate with
  | nil => simp [scanSnapshotThreads] at found
  | cons reply rest ih =>
      cases reply with
      | endOfList =>
          cases candidate with
          | none => simp [scanSnapshotThreads] at found
          | some id =>
              simp [scanSnapshotThreads] at found
              exact ⟨[], rest, rfl, by simp, by simp [found]⟩
      | readError => simp [scanSnapshotThreads] at found
      | entry bytes owner id =>
          by_cases short : bytes < minimumSize
          · simp [scanSnapshotThreads, short] at found
          · have fits := Nat.le_of_not_gt short
            by_cases same : owner = pid
            · cases candidate with
              | none =>
                  simp [scanSnapshotThreads, short, same] at found
                  obtain ⟨entries, tail, eq, complete, only⟩ := ih (some id) found
                  refine ⟨.entry bytes owner id :: entries, tail, by simp [eq], ?_, ?_⟩
                  · simpa [completeEntry, fits] using complete
                  · simpa [ownedThread, same] using only
              | some old => simp [scanSnapshotThreads, short, same] at found
            · simp [scanSnapshotThreads, short, same] at found
              obtain ⟨entries, tail, eq, complete, only⟩ := ih candidate found
              refine ⟨.entry bytes owner id :: entries, tail, by simp [eq], ?_, ?_⟩
              · simpa [completeEntry, fits] using complete
              · simpa [ownedThread, same] using only

theorem a_short_entry_cannot_select_a_thread (minimumSize pid bytes owner thread : Nat)
    (short : bytes < minimumSize) (rest : List SnapshotReply) :
    findSnapshotThread minimumSize pid (.entry bytes owner thread :: rest) = .truncated := by
  simp [findSnapshotThread, scanSnapshotThreads, short]

theorem clean_end_and_one_match_are_sufficient (minimumSize pid thread : Nat)
    (candidate : Option Nat) (entries rest : List SnapshotReply)
    (complete : ∀ reply ∈ entries, completeEntry minimumSize reply)
    (only : candidate.toList ++ entries.filterMap (ownedThread pid) = [thread]) :
    scanSnapshotThreads minimumSize pid candidate (entries ++ .endOfList :: rest) =
      .selected thread := by
  induction entries generalizing candidate with
  | nil =>
      cases candidate with
      | none => simp at only
      | some id =>
          simp at only
          simp [scanSnapshotThreads, only]
  | cons reply remaining ih =>
      have headComplete := complete reply (by simp)
      have tailComplete : ∀ row ∈ remaining, completeEntry minimumSize row :=
        fun row present => complete row (List.mem_cons_of_mem _ present)
      cases reply with
      | endOfList | readError => simp [completeEntry] at headComplete
      | entry bytes owner id =>
          have fits : ¬bytes < minimumSize := Nat.not_lt.mpr headComplete
          by_cases same : owner = pid
          · cases candidate with
            | none =>
                have tailMatch : (some id).toList ++ remaining.filterMap (ownedThread pid) =
                    [thread] := by simpa [ownedThread, same] using only
                simpa [scanSnapshotThreads, fits, same] using ih (some id) tailComplete tailMatch
            | some old => simp [ownedThread, same] at only
          · have tailMatch : candidate.toList ++ remaining.filterMap (ownedThread pid) =
                [thread] := by simpa [ownedThread, same] using only
            simpa [scanSnapshotThreads, fits, same] using ih candidate tailComplete tailMatch

theorem absence_requires_end_of_list (minimumSize pid : Nat) (candidate : Option Nat)
    (replies : List SnapshotReply)
    (absent : scanSnapshotThreads minimumSize pid candidate replies = .notFound) :
    SnapshotReply.endOfList ∈ replies := by
  induction replies generalizing candidate with
  | nil => simp [scanSnapshotThreads] at absent
  | cons reply rest ih =>
      cases reply with
      | endOfList => simp
      | readError => simp [scanSnapshotThreads] at absent
      | entry bytes owner threadId =>
          by_cases short : bytes < minimumSize
          · simp [scanSnapshotThreads, short] at absent
          · by_cases same : owner = pid
            · cases candidate with
              | none =>
                  simp [scanSnapshotThreads, short, same] at absent
                  exact List.mem_cons_of_mem _ (ih (some threadId) absent)
              | some id => simp [scanSnapshotThreads, short, same] at absent
            · simp [scanSnapshotThreads, short, same] at absent
              exact List.mem_cons_of_mem _ (ih candidate absent)

theorem a_second_matching_entry_is_ambiguous (minimumSize pid first bytes threadId : Nat)
    (fits : minimumSize ≤ bytes) (rest : List SnapshotReply) :
    scanSnapshotThreads minimumSize pid (some first) (.entry bytes pid threadId :: rest) =
      .ambiguous := by
  simp [scanSnapshotThreads, Nat.not_lt.mpr fits]

def usableForeign (minimumSize pid : Nat) : SnapshotReply → Prop
  | .entry bytes owner _ => minimumSize ≤ bytes ∧ owner ≠ pid
  | _ => False

theorem complete_foreign_entries_preserve_a_later_read_failure (minimumSize pid : Nat)
    (candidate : Option Nat) (entries rest : List SnapshotReply)
    (foreign : ∀ reply ∈ entries, usableForeign minimumSize pid reply) :
    scanSnapshotThreads minimumSize pid candidate (entries ++ .readError :: rest) = .readFailed := by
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
          simp [scanSnapshotThreads, Nat.not_lt.mpr usable.1, usable.2, ih tailForeign]

end HoiminOracle.WindowsRootStartup
