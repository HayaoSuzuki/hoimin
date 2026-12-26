import HoiminOracle.EnvironmentHandoff
import HoiminOracle.EnvironmentRetry

namespace HoiminOracle.EnvironmentDisposal.Batch.Bounds

open EnvironmentHandoff

variable {n : Nat} {s t : Registry n} {c : Command n} {cs : List (Command n)}

-- Submission pays once for the entire batch. Local work counts only
-- launch and publication. Rejection before spawn discharges both.
def localCost : State → Nat
  | .owed | .registered => 2
  | .running => 1
  | _ => 0

def work (s : Registry n) :=
  ((List.finRange n).map fun i => localCost (s.slots i)).sum

def cutoff : Command n → Bool
  | .cutoff _ => true
  | _ => false

def localStep : Command n → Bool
  | .launch _ | .finish _ _ | .loseReceipt _ | .reject _ => true
  | _ => false

def rejection : Command n → Bool
  | .reject _ => true
  | _ => false

def overhead (c : Command n) := !(localStep c || cutoff c || c == .submit true)

private theorem slot_step (h : next s c = some t) (i : Fin n) :
    t.slots i = step (s.slots i) (Batch.project i c) :=
  projection (cs := [c]) (by simp [execute, h]) i

-- Only the first cutoff in a batch can change the pending bit from 0 to 1.
private theorem grant_step (h : next s c = some t) :
    (pending t).toNat + (c == .submit true).toNat ≤ (pending s).toNat + (cutoff c).toNat := by
  by_cases submit : c = .submit true
  · subst c
    have owed := ((submit_iff (s := s) true).mp (by simp [h])).2.2.2.2
    have clear : pending t = false := by
      simp [pending, List.mem_finRange]
      intro i
      rw [slot_step h]
      cases s.slots i <;> simp [Batch.project, step]
    simp [clear, owed, cutoff]
  have restored (before : pending s = false) (after : pending t) : cutoff c := by
    simp [pending, List.mem_finRange] at before after
    obtain ⟨i, returned⟩ := after
    rw [(return_iff_cutoff h i (before i)).mp returned]
    rfl
  have no : (c == .submit true) = false := by simp [submit]
  rw [no]
  cases b : pending s <;> cases a : pending t <;> cases d : cutoff c <;>
    first | decide | exact Bool.noConfusion ((restored b a).symm.trans d)

theorem grants (h : execute s cs = some t) :
    cs.count (.submit true) + (pending t).toNat ≤ (pending s).toNat + cs.countP cutoff := by
  induction cs generalizing s with
  | nil => simp [execute] at h; simp [h]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have one := grant_step first
    have tail := ih rest
    simp only [List.count_cons, List.countP_cons]
    cases h₁ : c == .submit true <;> cases h₂ : cutoff c <;> simp [h₁, h₂] at one ⊢ <;> omega

-- A single update can consume several local steps at once. This also
-- applies to the outer lifecycle before a disposal batch is constructed.
theorem one_slot (f g : Fin n → Nat) (i : Fin n) (d : Nat)
    (atId : g i + d = f i) (other : ∀ j, j ≠ i → g j = f j) :
    ((List.finRange n).map g).sum + d = ((List.finRange n).map f).sum := by
  have unique : (List.finRange n).Nodup := by
    rw [List.Nodup, List.pairwise_iff_getElem]
    intro j k _ _ lt
    simp only [List.getElem_finRange]
    intro eq
    have same : j = k := congrArg Fin.val eq
    omega
  have sum (xs : List (Fin n)) :
      (xs.map g).sum + xs.count i * d = (xs.map f).sum := by
    induction xs with
    | nil => simp
    | cons j xs ih =>
      by_cases same : j = i
      · subst j
        simp [Nat.add_mul]
        omega
      · simp [same, other j same]
        omega
  simpa [unique.count, List.mem_finRange] using sum (List.finRange n)

private theorem work_step (h : next s c = some t) :
    work t + (localStep c).toNat + (rejection c).toNat = work s := by
  have ok : enabled s c := by simpa [next] using congrArg Option.isSome h
  rw [Nat.add_assoc]
  unfold work
  cases c with
  | cutoff i | reject i | launch i | finish i _ | loseReceipt i =>
    simp [enabled] at ok
    apply one_slot _ _ i
    · simp [slot_step h, Batch.project, ok, step, localCost, localStep, rejection]
    · intro j diff
      simp [slot_step h, Batch.project, diff, step]
  | _ =>
    simp only [localStep, rejection, Bool.toNat_false, Nat.add_zero]
    congr 2
    funext i
    rw [slot_step h]
    cases s.slots i <;> simp [Batch.project, step, localCost] <;> grind [step, localCost]

theorem balance (h : execute s cs = some t) :
    work t + cs.countP localStep + cs.countP rejection = work s := by
  induction cs generalizing s with
  | nil => simp [execute] at h; simp [h]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have one := work_step first
    have tail := ih rest
    simp only [List.countP_cons]
    cases h₁ : localStep c <;> cases h₂ : rejection c <;> simp [h₁, h₂] at one ⊢ <;> omega

theorem zero_iff : work s = 0 ↔ Settled s := by
  simp [work, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange, Settled, pending, busy]
  constructor
  · intro done
    constructor <;> intro i <;> have h := done i <;> cases e : s.slots i <;>
      simp [e, localCost] at h ⊢
  · rintro ⟨noneOwed, idle⟩ i
    have a := noneOwed i
    have b := idle i
    cases e : s.slots i <;> simp [e, localCost] at a b ⊢

private theorem length_eq (cs : List (Command n)) :
    cs.length = cs.count (.submit true) + cs.countP localStep + cs.countP cutoff +
      cs.countP overhead := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    simp only [List.length_cons, List.count_cons, List.countP_cons]
    cases c <;> simp [overhead, localStep, cutoff] <;> grind

-- A cutoff costs one step plus at most one later batch. This holds
-- for every accepted prefix, including timeouts and arbitrary polls.
theorem prefix_bound (h : execute s cs = some t) :
    work t + (pending t).toNat + cs.length + cs.countP rejection ≤
      work s + (pending s).toNat + 2 * cs.countP cutoff + cs.countP overhead := by
  have a := grants h
  have b := balance h
  rw [length_eq cs]
  omega

private theorem max_work (s : Registry n) : work s ≤ 2 * n := by
  have bound (xs : List (Fin n)) :
      (xs.map fun i => localCost (s.slots i)).sum ≤ 2 * xs.length := by
    induction xs with
    | nil => simp
    | cons i xs ih =>
      simp only [List.map_cons, List.sum_cons, List.length_cons]
      have head : localCost (s.slots i) ≤ 2 := by cases s.slots i <;> simp [localCost]
      omega
  simpa [work] using bound (List.finRange n)

theorem settled_by (h : execute s cs = some t)
    {cutoffs idle : Nat} (hc : cs.countP cutoff ≤ cutoffs) (hi : cs.countP overhead ≤ idle)
    (enough : 2 * n + 1 + 2 * cutoffs + idle ≤ cs.length) : Settled t := by
  have bound := prefix_bound h
  have initial := max_work s
  have credit : (pending s).toNat ≤ 1 := by cases pending s <;> decide
  apply zero_iff.mp
  omega

-- After loss the next grant is impossible. Each additional cutoff
-- costs exactly its own step, even across changes of owner.
theorem after_loss {a b : Retry.Model n} {es : List (Retry.Event n)}
    (lost : Retry.intact a = false) (h : Retry.run a es = some b) :
    let xs := Retry.commands es
    work b.pool + xs.length + xs.countP rejection =
      work a.pool + xs.countP cutoff + xs.countP overhead := by
  have none := List.count_eq_zero_of_not_mem (Retry.no_resubmit lost h)
  have paid := balance (Retry.refines h)
  dsimp only
  rw [length_eq, none]
  omega

end HoiminOracle.EnvironmentDisposal.Batch.Bounds
