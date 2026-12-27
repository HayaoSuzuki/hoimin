import ReleaseOracle.ReleaseArtifactHandoffModel

namespace ReleaseOracle.ReleaseArtifactHandoff.LegacyChecksum

-- An abandoned assembly draft still contains an asset. Its own marker
-- and both leases are valid. Invalid groups all malformed marked entries.
inductive Nested | absent | empty | marker | payload | unmarked | invalid
  deriving DecidableEq, Repr

inductive Cut | payload | marker | directory | finish
  deriving DecidableEq, Repr

inductive Result | badOuter | missingMarker | badEntry | interrupted | cleared
  deriving DecidableEq, Repr

abbrev Attempt := Bool → Nested → Cut → Result × Nested

-- A cut fires only when the corresponding entry actually existed.
-- Only cleared allows the caller to remove the surrounding draft.
def attempt (badOuter : Bool) (n : Nested) (cut : Cut) : Result × Nested :=
  if badOuter then (.badOuter, n)
  else if n == .unmarked then (.missingMarker, n)
  else if n == .invalid then (.badEntry, n)
  else if n == .payload && cut == .payload then (.interrupted, .marker)
  else if (n == .payload || n == .marker) && cut == .marker then (.interrupted, .empty)
  else if n != .absent && cut == .directory then (.interrupted, .absent)
  else (.cleared, .absent)

-- An actual sequence of exits after successful filesystem operations.
-- Requests for a cut on a missing entry cannot produce an exit.
inductive Exits (badOuter : Bool) : Nested → List Cut → Nested → Prop
  | nil (n) : Exits badOuter n [] n
  | cons {n cut next cuts last} :
      attempt badOuter n cut = (.interrupted, next) →
      Exits badOuter next cuts last → Exits badOuter n (cut :: cuts) last

def remaining : Nested → Nat
  | .payload => 3
  | .marker => 2
  | .empty => 1
  | _ => 0

def stage (badOuter : Bool) (n : Nested) : AssemblyRecovery.Stage :=
  if badOuter || n == .invalid || n == .unmarked then .foreign
  else if n == .absent then .partialCopy else .checksumDraft

def resolve (result : Result) (output : AssemblyRecovery.Output) :
    Option (AssemblyRecovery.Decision × AssemblyRecovery.State) :=
  if result == .interrupted then none
  else if result != .cleared then some (.foreignStage, { stage := .foreign, output })
  else if output == .absent then some (.assembled, { stage := .absent, output := .installed })
  else some (.destinationExists, { stage := .absent, output })

theorem foreign_untouched (bad : Bool) (n : Nested) (cut : Cut)
    (foreign : stage bad n = .foreign) :
    (attempt bad n cut).2 = n ∧
    (attempt bad n cut).1 = (if bad then .badOuter else
      if n = .unmarked then .missingMarker else .badEntry) := by
  cases bad <;> cases n <;> first | exact ⟨rfl, rfl⟩ | contradiction

private theorem exit_progress {bad : Bool} {n next : Nested} {cut : Cut}
    (exit : attempt bad n cut = (.interrupted, next)) :
    remaining next < remaining n ∧ attempt bad next .finish = attempt bad n .finish := by
  cases bad <;> cases n <;> cases cut <;> simp [attempt] at exit
  all_goals subst next <;> decide

theorem Exits.progress {bad : Bool} {n last : Nested} {cuts : List Cut}
    (exits : Exits bad n cuts last) :
    cuts.length + remaining last ≤ remaining n ∧
    attempt bad last .finish = attempt bad n .finish := by
  induction exits with
  | nil => simp
  | cons exit _ ih =>
    obtain ⟨less, stable⟩ := exit_progress exit
    refine ⟨?_, ih.2.trans stable⟩
    simp only [List.length_cons]
    omega

theorem Exits.bound {bad : Bool} {n last : Nested} {cuts : List Cut}
    (exits : Exits bad n cuts last) : cuts.length ≤ 3 := by
  have h := exits.progress.1
  have : remaining n ≤ 3 := by cases n <;> decide
  omega

theorem three_exits : Exits false .payload [.payload, .marker, .directory] .absent :=
  .cons (next := .marker) rfl (.cons (next := .empty) rfl (.cons rfl (.nil _)))

-- The surrounding draft is never replaced during this sequence. After
-- the final restart, observing the subsequent output check agrees with
-- one uninterrupted assembly retry on the original stage.
theorem Exits.retry_matches {bad : Bool} {n last : Nested} {cuts : List Cut}
    (exits : Exits bad n cuts last) (output : AssemblyRecovery.Output) :
    resolve (attempt bad last .finish).1 output =
      some (AssemblyRecovery.retry { stage := stage bad n, output }) := by
  rw [exits.progress.2]
  cases bad <;> cases n <;> cases output <;> rfl

end ReleaseOracle.ReleaseArtifactHandoff.LegacyChecksum
