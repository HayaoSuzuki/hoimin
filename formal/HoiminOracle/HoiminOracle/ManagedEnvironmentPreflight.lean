import HoiminOracle.ManagedEnvironmentInputs
import HoiminOracle.ManagedEnvironmentAdmission

namespace HoiminOracle.ManagedEnvironment.Preflight

open Inputs

-- Each record is the path and digest of one file. The prepared input
-- list includes the parsed project record for a managed run.
def project (digest : String) : Record := ("pyproject.toml", digest)

def reload (prepared : Records) (parsed : Option String) : Bool :=
  parsed.any fun digest => prepared.contains (project digest)

theorem reload_iff {xs prepared : Records} {digest : String} (parsed : Option String)
    (bound : Inputs.run [] (xs ++ [project digest]) = .ok prepared) :
    reload prepared parsed ↔ parsed = some digest := by
  obtain ⟨sorted, mem⟩ := run_spec (by simp [Sorted]) bound
  have saved : project digest ∈ prepared := (mem _).mpr (by simp)
  cases parsed with
  | none => simp [reload]
  | some actual =>
    simp only [reload, Option.any_some, List.contains_iff_mem, Option.some.injEq]
    constructor
    · intro h
      exact congrArg Prod.snd (agrees_of_sorted sorted _ h _ saved rfl)
    · rintro rfl
      exact saved

-- Canonical manifest order. The finite projection holds directory and
-- size observations fixed. The general gate compares them independently.
structure Contents where
  entries : Records
  directories : List String := []
  sizes : List Nat := []
  deriving DecidableEq

structure Snapshot extends Contents where
  -- Paths matching an include pattern in this snapshot, after glob resolution.
  matched : List String := []
  required : List String := []

def copied (prepared : Records) (s : Snapshot) : Bool :=
  (s.entries.all fun x =>
    !(s.matched.contains x.1 || (prepared.map Prod.fst).contains x.1) ||
      prepared.contains x) &&
  s.required.all fun p => (s.entries.map Prod.fst).contains p

def Valid (prepared : Records) (s : Snapshot) : Prop :=
  (∀ x ∈ s.entries, x.1 ∈ s.matched ∨ x.1 ∈ prepared.map Prod.fst → x ∈ prepared) ∧
    ∀ p ∈ s.required, p ∈ s.entries.map Prod.fst

theorem copied_iff (prepared : Records) (s : Snapshot) :
    copied prepared s ↔ Valid prepared s := by
  simp [copied, Valid]
  grind

def preflight (prepared : Records) (live : Option Records) (s : Snapshot) : Bool :=
  live == some prepared && copied prepared s

theorem preflight_iff (prepared : Records) (live : Option Records) (s : Snapshot) :
    preflight prepared live s ↔ live = some prepared ∧ Valid prepared s := by
  simp [preflight, copied_iff]

-- With all other setup successful and the first ticket polled, these
-- observations precede the registry's atomic reserve/seal decision.
def first (b : Binding) (verified : ReadProject) (parsed : Option String)
    (live : Option Records) (s : Snapshot) (publication originals : Option Contents)
    (sealed : Bool) : Option Slot :=
  if verifyEnvironment verified (.managed b) && reload b.inputs parsed &&
      preflight b.inputs live s && decide (publication = some s.toContents) &&
      decide (originals = some s.toContents)
  then Admission.reserve .unused sealed else none

theorem first_iff {b : Binding} {xs : Records} (verified : ReadProject)
    (parsed : Option String) (live : Option Records) (s : Snapshot)
    (publication originals : Option Contents) (sealed : Bool)
    (bound : Inputs.run [] (xs ++ [project b.project]) = .ok b.inputs) :
    (first b verified parsed live s publication originals sealed).isSome ↔
      verified b.name = some (b.project, b.inputs) ∧ parsed = some b.project ∧
      live = some b.inputs ∧ Valid b.inputs s ∧ publication = some s.toContents ∧
      originals = some s.toContents ∧ sealed = false := by
  unfold first
  split <;> rename_i h <;>
    simp only [Bool.and_eq_true, verify_iff_bound, reload_iff parsed bound, preflight_iff,
      decide_eq_true_eq] at h <;>
    simp [Admission.reservation_iff] <;> grind

-- In particular, restoring the live file cannot erase an observed
-- mismatch in the workspace that will be used to launch the worker.
theorem stale_copy {prepared : Records} {s : Snapshot} {x y : Record}
    (sorted : Sorted prepared) (before : x ∈ prepared) (after : y ∈ s.entries)
    (path : x.1 = y.1) (diff : x.2 ≠ y.2) (live : Option Records) :
    preflight prepared live s = false := by
  apply Bool.eq_false_iff.mpr
  intro accepted
  have valid := ((preflight_iff ..).mp accepted).2
  have seen := valid.1 y after (.inr (List.mem_map.mpr ⟨x, before, path⟩))
  exact diff (congrArg Prod.snd (agrees_of_sorted sorted x before y seen path))

end HoiminOracle.ManagedEnvironment.Preflight
