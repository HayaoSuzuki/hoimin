namespace ReleaseOracle.ReleaseMaintenance

inductive ReleaseLookup
  | malformed | absent | found (identity : Nat × Bool)
  deriving DecidableEq

-- After one create request only a valid empty lookup permits another read.
def confirmCreated : List ReleaseLookup → ReleaseLookup
  | [] => .absent
  | .absent :: rest => confirmCreated rest
  | observed :: _ => observed

theorem delayedVisibility (n : Nat) (identity : Nat × Bool) (rest : List ReleaseLookup) :
    confirmCreated (List.replicate n .absent ++ .found identity :: rest) =
      .found identity := by
  induction n with
  | zero => rfl
  | succ n ih => simpa [List.replicate_succ, confirmCreated] using ih

theorem invalidLookupStops (rest : List ReleaseLookup) :
    confirmCreated (.malformed :: rest) = .malformed := rfl

-- The adapter checks the release inventory, tag commit and workflow run.
-- All times are UTC seconds. No artifact creation time enters this decision.
def weekSeconds : Nat := 604800

def retireArchive (intermediate successful matching : Bool)
    (published : Option Nat) (now : Nat) : Bool :=
  match published with
  | none => false
  | some t => intermediate && successful && matching && decide (t + weekSeconds ≤ now)

theorem unpublished_retained (i s m : Bool) (now : Nat) :
    retireArchive i s m none now = false := rfl

theorem cleanup_after_publication (i s m : Bool) (t now : Nat) :
    retireArchive i s m (some t) now = true ↔
      i ∧ s ∧ m ∧ t + weekSeconds ≤ now := by
  simp only [retireArchive, Bool.and_eq_true, decide_eq_true_eq, and_assoc]

def retireCache (mergeRef merged : Bool) : Bool := mergeRef && merged

theorem no_unmerged_cache_removal (mergeRef : Bool) : retireCache mergeRef false = false := by
  simp [retireCache]

end ReleaseOracle.ReleaseMaintenance
