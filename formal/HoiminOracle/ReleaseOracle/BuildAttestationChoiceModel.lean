/- A malformed candidate represents a bundle or statement decoding failure.
A decoded subject that cannot match the expected record shape is represented
by absent subjects. Equal ranks represent identical serialized attestations,
ordered lexicographically. An authenticated candidate passed both staging
checks. -/
namespace ReleaseOracle.BuildAttestationChoice

structure Subject where
  filename : Nat
  digest : Nat
  deriving DecidableEq, Repr

inductive Candidate
  | malformed
  | bundle (subjects : Option (List Subject)) (rank : Nat) (authenticated : Bool)
  deriving DecidableEq, Repr

inductive Failure
  | malformed
  | authentication
  | missingOriginal
  deriving DecidableEq, Repr

def inspect (expected : Subject) : Candidate → Except Failure (Option Nat)
  | .malformed => .error .malformed
  | .bundle subjects rank authenticated =>
    if subjects = some [expected] then
      if authenticated then .ok (some rank) else .error .authentication
    else .ok none

def collect (expected : Subject) : List Candidate → Except Failure (List Nat)
  | [] => .ok []
  | candidate :: rest =>
    match inspect expected candidate with
    | .error failure => .error failure
    | .ok ranked =>
      match collect expected rest with
      | .error failure => .error failure
      | .ok tail => .ok (ranked.toList ++ tail)

def choose (expected : Subject) (candidates : List Candidate) : Except Failure Nat :=
  match collect expected candidates with
  | .error failure => .error failure
  | .ok all =>
    match all.min? with
    | none => .error .missingOriginal
    | some rank => .ok rank

/-- A bundle for the copied bytes can authenticate that subject without
    establishing that its digest equals the one checked before copying. -/
theorem changed_digest_with_a_matching_bundle (checked copied : Subject)
    (changed : checked.digest ≠ copied.digest) (rank : Nat) :
    let candidates := [Candidate.bundle (some [copied]) rank true]
    choose copied candidates = .ok rank ∧ choose checked candidates = .error .missingOriginal := by
  have different : copied ≠ checked := by
    intro same
    exact changed (congrArg Subject.digest same.symm)
  simp [choose, collect, inspect, different]

theorem collect_success (expected : Subject) (candidates : List Candidate) (ranks : List Nat)
    (collected : collect expected candidates = .ok ranks) :
    (∀ candidate ∈ candidates, ∃ rank, inspect expected candidate = .ok rank) ∧
      (∀ rank, rank ∈ ranks ↔ ∃ candidate ∈ candidates, inspect expected candidate = .ok (some rank)) := by
  induction candidates generalizing ranks with
  | nil =>
    simp [collect] at collected
    subst ranks
    simp
  | cons head rest ih =>
    cases inspected : inspect expected head with
    | error failure => simp [collect, inspected] at collected
    | ok first =>
      cases tail : collect expected rest with
      | error failure => simp [collect, inspected, tail] at collected
      | ok restRanks =>
        have checked := ih restRanks tail
        have ranksEq : first.toList ++ restRanks = ranks := by
          simpa [collect, inspected, tail] using collected
        subst ranks
        constructor
        · intro candidate member
          rcases List.mem_cons.mp member with rfl | h
          · exact ⟨first, inspected⟩
          · exact checked.1 candidate h
        · intro rank
          constructor
          · intro member
            rcases List.mem_append.mp member with h | h
            · have atHead : first = some rank := by
                cases first with
                | none => simp at h
                | some stored =>
                  have eq : rank = stored := by simpa using h
                  simp [eq]
              exact ⟨head, List.mem_cons_self .., atHead ▸ inspected⟩
            · obtain ⟨candidate, member, authentic⟩ := (checked.2 rank).mp h
              exact ⟨candidate, List.mem_cons_of_mem _ member, authentic⟩
          · rintro ⟨candidate, member, authentic⟩
            apply List.mem_append.mpr
            rcases List.mem_cons.mp member with rfl | h
            · left
              have atHead := Except.ok.inj (inspected.symm.trans authentic)
              simp [atHead]
            · right
              exact (checked.2 rank).mpr ⟨candidate, h, authentic⟩

theorem chosen_is_verified_minimum (expected : Subject) (candidates : List Candidate) (rank : Nat)
    (chosen : choose expected candidates = .ok rank) :
    (∀ candidate ∈ candidates, ∃ result, inspect expected candidate = .ok result) ∧
      (∃ candidate ∈ candidates, inspect expected candidate = .ok (some rank)) ∧
      (∀ candidate ∈ candidates, ∀ other, inspect expected candidate = .ok (some other) → rank ≤ other) := by
  cases validated : collect expected candidates with
  | error failure => simp [choose, validated] at chosen
  | ok ranks =>
    cases minimal : ranks.min? with
    | none => simp [choose, validated, minimal] at chosen
    | some best =>
      have same : best = rank := by simpa [choose, validated, minimal] using chosen
      subst best
      have checked := collect_success expected candidates ranks validated
      have least := List.min?_eq_some_iff.mp minimal
      refine ⟨checked.1, (checked.2 rank).mp least.1, ?_⟩
      intro candidate member other authentic
      exact least.2 other ((checked.2 other).mpr ⟨candidate, member, authentic⟩)

private theorem collect_when_all_checks_succeed (expected : Subject) (candidates : List Candidate)
    (checked : ∀ candidate ∈ candidates, ∃ rank, inspect expected candidate = .ok rank) :
    ∃ ranks, collect expected candidates = .ok ranks := by
  induction candidates with
  | nil => exact ⟨[], rfl⟩
  | cons head tail ih =>
    obtain ⟨first, inspected⟩ := checked head (List.mem_cons_self ..)
    obtain ⟨later, collected⟩ := ih (fun candidate present =>
      checked candidate (List.mem_cons_of_mem head present))
    exact ⟨first.toList ++ later, by simp [collect, inspected, collected]⟩

theorem successful_choice_independent_of_candidate_order (expected : Subject)
    (candidates reordered : List Candidate) (rank : Nat)
    (same : ∀ candidate, candidate ∈ candidates ↔ candidate ∈ reordered)
    (chosen : choose expected candidates = .ok rank) :
    choose expected reordered = .ok rank := by
  obtain ⟨checked, found, minimum⟩ := chosen_is_verified_minimum expected candidates rank chosen
  obtain ⟨ranks, collected⟩ := collect_when_all_checks_succeed expected reordered
    (fun candidate present => checked candidate ((same candidate).mpr present))
  have represented := (collect_success expected reordered ranks collected).2
  obtain ⟨candidate, present, matching⟩ := found
  have minimal : ranks.min? = some rank := by
    apply List.min?_eq_some_iff.mpr
    refine ⟨(represented rank).mpr ⟨candidate, (same candidate).mp present, matching⟩, ?_⟩
    intro other member
    obtain ⟨sample, belongs, authentic⟩ := (represented other).mp member
    exact minimum sample ((same sample).mpr belongs) other authentic
  simp [choose, collected, minimal]

theorem invalid_matching_candidate_blocks_choice (expected : Subject) (candidates : List Candidate)
    (bad : .bundle (some [expected]) badRank false ∈ candidates) (rank : Nat) :
    choose expected candidates ≠ .ok rank := by
  intro selected
  obtain ⟨result, checked⟩ := (chosen_is_verified_minimum expected candidates rank selected).1 _ bad
  simp [inspect] at checked

theorem malformed_candidate_blocks_choice (expected : Subject) (candidates : List Candidate)
    (bad : Candidate.malformed ∈ candidates) (rank : Nat) :
    choose expected candidates ≠ .ok rank := by
  intro selected
  obtain ⟨result, checked⟩ := (chosen_is_verified_minimum expected candidates rank selected).1 _ bad
  simp [inspect] at checked

end ReleaseOracle.BuildAttestationChoice
