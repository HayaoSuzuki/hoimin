import HoiminOracle.WorkerSettlementRecoveryInterruptAdmission
import HoiminOracle.CleanupDiskStopModel

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission

open HoiminOracle.ProjectedDiskStop (Primary Report record)
abbrev Error := HoiminOracle.ProjectedDiskStop.Failure

-- Only accepted effect failures and monitor observations can contribute
-- disk evidence. Failure identities distinguish code and message.
inductive Note
  | failure (error : Error)
  | monitor (sample : Primary)

def observe : Note → Option Report → Option Report
  | .failure f, r => record f r
  | .monitor sample, r => r.or (some ⟨sample, []⟩)

def collect : Option Report → List Note → Option Report
  | r, [] => r
  | r, n :: ns => collect (observe n r) ns

def errors : List Note → List Error
  | [] => []
  | .monitor _ :: ns => errors ns
  | .failure f :: ns => f :: errors ns

-- A later sample, including a confirmed limit during cleanup, cannot
-- turn a projection into a byte measurement or change a pending ID.
theorem cleanup (id : Nat) (f : Error) (sample : Primary) :
    let c : HoiminOracle.CleanupDiskStop.Cleanup := ⟨some id, some (.projected f), false⟩
    HoiminOracle.CleanupDiskStop.observe c (some sample) = c ∧
    HoiminOracle.CleanupDiskStop.finish c id = some ⟨none, some (.projected f), true⟩ ∧
    (Primary.projected f).observation = none := by
  simp [HoiminOracle.CleanupDiskStop.observe, HoiminOracle.CleanupDiskStop.finish,
    Primary.observation]

theorem evidence (f : Error) (notes : List Note) (seen : List Error)
    (unique : seen.Nodup) (fresh : f ∉ seen) :
    ∃ tail : List Error,
      collect (some ⟨.projected f, seen⟩) notes = some ⟨.projected f, tail⟩ ∧
      seen <+: tail ∧ tail.Nodup ∧
      ∀ x, x ∈ tail ↔ x ∈ seen ∨ (x ≠ f ∧ x ∈ errors notes) := by
  induction notes generalizing seen with
  | nil => exact ⟨seen, rfl, List.prefix_refl _, unique, by simp [errors]⟩
  | cons n ns ih =>
    cases n with
    | monitor sample => exact ih seen unique fresh
    | failure g =>
      simp only [collect, observe, record, Primary.projected.injEq, errors]
      split
      next present =>
        obtain ⟨tail, eq, pref, nd, mem⟩ := ih seen unique fresh
        refine ⟨tail, eq, pref, nd, fun x => ?_⟩
        rw [mem, List.mem_cons]
        rcases present with rfl | old <;> grind
      next new =>
        obtain ⟨different, absent⟩ := not_or.mp new
        have nodup : (seen ++ [g]).Nodup := by
          simp [List.nodup_append, unique]
          exact fun _ mem eq => absent (eq ▸ mem)
        obtain ⟨tail, eq, pref, nd, mem⟩ := ih (seen ++ [g]) nodup (by simp [fresh, different])
        refine ⟨tail, eq, (List.prefix_append _ _).trans pref, nd, fun x => ?_⟩
        simp only [mem, List.mem_append, List.mem_cons]
        grind

theorem from_refusal (f : Error) (notes : List Note)
    (initialReport : record f none = some ⟨.projected f, []⟩) :
    ∃ tail : List Error, collect (record f none) notes = some ⟨.projected f, tail⟩ ∧
      tail.Nodup ∧ ∀ x, x ∈ tail ↔ x ≠ f ∧ x ∈ errors notes := by
  obtain ⟨tail, eq, _, nd, mem⟩ := evidence f notes [] (by simp) (by simp)
  exact ⟨tail, initialReport ▸ eq, nd, by simpa using mem⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission
