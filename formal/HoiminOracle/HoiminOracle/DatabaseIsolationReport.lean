import HoiminOracle.MutationScoreExitPolicyProofs
import HoiminOracle.ReportSequenceModel
import Lean.Data.Json

namespace HoiminOracle.DatabaseIsolation.Report
open ReportSequence

-- Use the outcome carried on the wire to classify the probe. Expiry
-- takes precedence over the exit it recorded before going to sleep.
def executed (code : Int) (expired : Bool) : Outcome :=
  .executed (if expired then .timeout else if code == 0 then .exitZero else .exitNonzero) .complete

def score : Outcome → MutationScoreExitPolicy.Status := fun o =>
  match statusOfOutcome o with
  | .survived => .survived | .killed => .killed | .timeout => .timeout
  | .outOfMemory => .outOfMemory | .processLimit => .processLimit
  | .error => .error | .notRun => .notRun

structure Notice where
  id : MutantId
  outcome : Option Outcome := none
  deriving DecidableEq, Repr

def number : MutantId → Nat
  | .alpha => 1 | .beta => 2

def kind (n : Notice) : EventKind :=
  match n.outcome with
  | none => .mutantStarted n.id (number n.id)
  | some o => .mutantFinished n.id (number n.id) o

-- Canonicalize increasing event numbers. Gaps from stderr are harmless.
def events (baseline : Bool) (ns : List Notice) : List ArchiveEvent :=
  [.report ⟨.first, 1, .runStarted⟩] ++
    (if baseline then [.baseline .first 2] else []) ++
    (ns.zipIdx.map fun (n, i) => .report ⟨.first, i + 3, kind n⟩) ++
    [.report ⟨.first, ns.length + 3, .runFinished⟩]

-- These two-candidate probes use one worker in selection order or
-- block each command until its peer is running. A failed creation has
-- no notices. A failed reset can close just the first announcement.
def orders (overlap : Bool) : List Outcome → List (List Notice)
  | [] => [[]]
  | [a] => [[⟨.alpha, none⟩, ⟨.alpha, some a⟩]]
  | [a, b] =>
    let x : Notice := ⟨.alpha, none⟩
    let y : Notice := ⟨.beta, none⟩
    let u : Notice := ⟨.alpha, some a⟩
    let v : Notice := ⟨.beta, some b⟩
    if overlap then [[x,y,u,v], [x,y,v,u], [y,x,u,v], [y,x,v,u]]
    else [[x,u,y,v]]
  | _ => []

variable {overlap baseline : Bool} {os : List Outcome} {ns : List Notice}

private theorem pair {xs : List Notice} {x y : Notice} :
    xs.Perm [x, y] ↔ xs = [x, y] ∨ xs = [y, x] := by
  constructor
  · intro h
    cases xs with
    | nil => simp at h
    | cons z tail =>
      have head := h.subset (List.mem_cons_self (a := z) (l := tail))
      simp at head
      rcases head with rfl | rfl
      · exact .inl (congrArg _ h.cons_inv.eq_singleton)
      · exact .inr (congrArg _ (h.trans (.swap _ _ [])).cons_inv.eq_singleton)
  · rintro (rfl | rfl)
    · exact .refl _
    · exact .swap _ _ []

-- The barrier permits exactly two independent permutations. A serialized
-- pair is valid for the generic report reader but impossible here.
theorem overlap_iff (a b : Outcome) :
    ns ∈ orders true [a, b] ↔
      (ns.take 2).Perm [⟨.alpha, none⟩, ⟨.beta, none⟩] ∧
      (ns.drop 2).Perm [⟨.alpha, some a⟩, ⟨.beta, some b⟩] := by
  simp only [orders, ite_true, List.mem_cons, List.not_mem_nil, or_false, pair]
  constructor
  · rintro (rfl | rfl | rfl | rfl) <;> simp
  · rintro ⟨x | x, y | y⟩ <;>
      rw [← List.take_append_drop 2 ns, x, y] <;> simp

theorem archived (before : os ≠ [] → baseline = true) (schedule : ns ∈ orders overlap os) :
    archiveSequenceAccepted (events baseline ns) = true := by
  match os with
  | [] =>
    simp [orders] at schedule
    subst ns
    cases baseline <;> rfl
  | [_] =>
    rw [before (by simp)]
    simp [orders] at schedule
    subst ns
    rfl
  | [_, _] =>
    rw [before (by simp)]
    cases overlap <;> simp [orders] at schedule
    · subst ns; rfl
    · rcases schedule with rfl | rfl | rfl | rfl <;> rfl
  | _ :: _ :: _ :: _ => simp [orders] at schedule

theorem returned (schedule : ns ∈ orders overlap os) :
    (ns.filterMap Notice.outcome).Perm os := by
  match os with
  | [] | [_] => simp [orders] at schedule; subst ns; exact .refl _
  | [_, _] =>
    cases overlap <;> simp [orders] at schedule
    · subst ns; exact .refl _
    · rcases schedule with rfl | rfl | rfl | rfl <;>
        first | exact .refl _ | exact .swap _ _ []
  | _ :: _ :: _ :: _ => simp [orders] at schedule

theorem same_summary (schedule : ns ∈ orders overlap os) (flags : MutationScoreExitPolicy.RunFlags) :
    MutationScoreExitPolicy.observe ((ns.filterMap Notice.outcome).map score) flags =
      MutationScoreExitPolicy.observe (os.map score) flags :=
  MutationScoreExitPolicy.observation_order_invariant ((returned schedule).map score) flags

def orderJson (overlap : Bool) (os : List Outcome) : Lean.Json :=
  Lean.toJson ((orders overlap os).map fun ns => ns.map fun n =>
    (if n.outcome.isSome then "mutant_finished" else "mutant_started", number n.id))

end HoiminOracle.DatabaseIsolation.Report
