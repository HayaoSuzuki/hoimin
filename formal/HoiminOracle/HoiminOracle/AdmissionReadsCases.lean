import HoiminOracle.AdmissionReads

namespace HoiminOracle.AdmissionReads

structure Observation where
  point : Point
  externalHeld : Bool
  tokenHeld : Bool
  externalSet : Bool
  tokenSet : Bool
  expired : Bool
  deriving DecidableEq, BEq

def observe (r : Requests) (clock : Clock) (deadline : Nat) (p : Point) : Observation :=
  ⟨p, decide (Point.externalLock.index < p.index), decide (Point.tokenLock.index < p.index),
   published r p, stopped r p, decide (deadline ≤ clock p)⟩

def trace (r : Requests) (clock : Clock) (deadline : Nat) : List Observation :=
  (points.take (last r clock deadline).index).map (observe r clock deadline)

def cases : List (Requests × Nat) :=
  (List.range 7).flatMap fun external =>
    (List.range 7).flatMap fun token =>
      (List.range 8).map fun deadline => (⟨external, token⟩, deadline)

theorem listed (r : Requests) (d : Nat) :
    (r, d) ∈ cases ↔ r.external ≤ 6 ∧ r.token ≤ 6 ∧ d ≤ 7 := by
  cases r
  simp [cases]
  grind

-- Choose the first point at or beyond the deadline. Seven means
-- the clock remains open through the spawn call.
def boundary (c : Clock) (d : Nat) : Nat :=
  if d ≤ c .entryToken then 1
  else if d ≤ c .entryClock then 2
  else if d ≤ c .externalLock then 3
  else if d ≤ c .tokenLock then 4
  else if d ≤ c .finalClock then 5
  else if d ≤ c .spawn then 6 else 7

variable {c : Clock} {d : Nat}

theorem threshold (ordered : monotone c) (p : Point) :
    boundary c d ≤ p.index ↔ d ≤ c p := by
  have h₁ := ordered .entryToken .entryClock (by decide)
  have h₂ := ordered .entryClock .externalLock (by decide)
  have h₃ := ordered .externalLock .tokenLock (by decide)
  have h₄ := ordered .tokenLock .finalClock (by decide)
  have h₅ := ordered .finalClock .spawn (by decide)
  cases p <;> simp only [boundary, Point.index] <;> grind

theorem represented (ordered : monotone c) (r : Requests)
    (ext : r.external ≤ 6) (tok : r.token ≤ 6) (d : Nat) :
    ∃ k, (r, k) ∈ cases ∧ last r Point.index k = last r c d ∧
      trace r Point.index k = trace r c d := by
  have member : (r, boundary c d) ∈ cases := by
    apply (listed ..).mpr
    refine ⟨ext, tok, ?_⟩
    unfold boundary
    grind
  have final : last r Point.index (boundary c d) = last r c d := by
    simp only [last, checkEntry, checkSpawn, threshold ordered]
  have observations : observe r Point.index (boundary c d) = observe r c d := by
    funext p
    simp [observe, threshold ordered]
  exact ⟨_, member, final, by simp only [trace, final, observations]⟩

def sensitive : Bool :=
  last ⟨0, 2⟩ Point.index 2 == .entryClock &&
  last ⟨0, 2⟩ Point.index 3 == .tokenLock &&
  last ⟨3, 4⟩ Point.index 5 == .externalLock &&
  last ⟨4, 4⟩ Point.index 5 == .tokenLock &&
  last ⟨4, 5⟩ Point.index 5 == .finalClock &&
  last ⟨4, 5⟩ Point.index 6 == .spawn

theorem distinguishes : sensitive = true := by decide +kernel

def audit : Bool :=
  cases.length == 392 && cases.all fun (r, d) =>
    let data := trace r Point.index d
    data.length == (last r Point.index d).index && !data.isEmpty

end HoiminOracle.AdmissionReads
