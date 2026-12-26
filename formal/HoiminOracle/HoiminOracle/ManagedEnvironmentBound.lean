import HoiminOracle.ManagedEnvironmentInterruption
import HoiminOracle.EnvironmentRetryBounds

namespace HoiminOracle.ManagedEnvironment.Contention.Bound

open EnvironmentDisposal.Batch.Bounds (one_slot)

-- A request may submit, poll, claim, publish, release and leave.
-- Detaching early spends the same leave as collecting the result.
def remaining (j : Job) : Nat :=
  match j.phase with
  | .free => 6
  | .submitted => 5
  | .queued => 3 + j.waiting.toNat
  | .holding => 2 + j.waiting.toNat
  | .returning => 1 + j.waiting.toNat
  | .finished => j.waiting.toNat
  | .discarded => 0

-- Dropping before poll bypasses four steps. A queued cancellation
-- replaces three by one. A refused claim needs no publication.
def skipped (j : Job) : Nat :=
  if j.phase = .discarded then 4
  else if j.reply = .unstarted then 2
  else if j.reply = .unavailable then 1
  else 0

def credit (j : Job) : Nat := remaining j + skipped j

variable {k : Nat} {a : Fin k → Nat} {p q : State k} {cs : List (Command k)}
  {c : Command k} {x y : Job} {b : Bool} {s t : Slot} {op : Op}

def balance (p : State k) : Nat :=
  ((List.finRange k).map fun i => credit (p.jobs i)).sum + (!p.sealed).toNat

private theorem one (well : x.Well) (h : move b x s op = some (y, t)) :
    credit y + 1 = credit x := by
  have pending (phase : x.phase ≠ .returning ∧ x.phase ≠ .finished) :
      x.reply = .pending := by grind [Job.Well]
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨queued, eq⟩ := h
    have rep := pending (by simp [queued])
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;>
      simp [credit, remaining, skipped, queued, rep] <;> omega
  | leave =>
    simp [move] at h
    obtain ⟨wait, rfl, rfl⟩ := h
    cases phase : x.phase <;> simp [credit, remaining, skipped, phase, wait] <;>
      grind [Job.Well]
  | release =>
    simp [move] at h
    obtain ⟨back, rfl, rfl⟩ := h
    simp [credit, remaining, skipped, back]
    omega
  | publish good =>
    simp [move] at h
    obtain ⟨held, rfl, rfl⟩ := h
    have rep := pending (by simp [held])
    cases good <;> simp [credit, remaining, skipped, held, rep] <;> omega
  | _ =>
    simp [move] at h
    obtain ⟨phase, rfl, rfl⟩ := h
    have rep := pending (by simp [phase])
    simp [credit, remaining, skipped, phase, rep] <;> grind [Job.Well]

theorem step (well : ∀ i, (p.jobs i).Well) (h : next a p c = some q) :
    balance q + 1 = balance p := by
  cases c with
  | close =>
    simp [next] at h
    obtain ⟨openPool, rfl⟩ := h
    simp [balance, openPool]
  | act i op =>
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    unfold balance
    rw [Nat.add_right_comm]
    apply congrArg (· + (!p.sealed).toNat)
    apply one_slot _ _ i
    · simpa [replace] using one (well i) ok
    · intro j diff
      simp [replace, diff]

theorem conserved (well : ∀ i, (p.jobs i).Well) (h : run a p cs = some q) :
    balance q + cs.length = balance p := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj h; simp
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp h
    rw [List.length_cons, ← Nat.add_assoc,
      ih (well_run (a := a) (cs := [c]) well (by simp [run, head])) rest, step well head]

theorem exact_length (h : run a {} cs = some p) :
    balance p + cs.length = 6 * k + 1 := by
  rw [conserved (by simp [Job.Well]) h]
  simp [balance, credit, remaining, skipped, List.map_const', List.sum_replicate_nat, Nat.mul_comm]

theorem bound (h : run a {} cs = some p) : cs.length ≤ 6 * k + 1 := by
  have := exact_length h
  omega

def Complete (p : State k) : Prop :=
  p.sealed ∧ ∀ i, (p.jobs i).phase = .finished ∧ (p.jobs i).waiting = false ∧
    ((p.jobs i).reply = .reusable ∨ (p.jobs i).reply = .retired)

private theorem zero (well : x.Well) : credit x = 0 ↔
    x.phase = .finished ∧ x.waiting = false ∧ (x.reply = .reusable ∨ x.reply = .retired) := by
  cases phase : x.phase <;> simp [credit, remaining, skipped, phase] <;>
    cases rep : x.reply <;> simp <;> grind [Job.Well]

theorem exhausted (well : ∀ i, (p.jobs i).Well) : balance p = 0 ↔ Complete p := by
  simp [balance, Complete, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange, zero (well _),
    and_comm]

theorem longest (h : run a {} cs = some p) : cs.length = 6 * k + 1 ↔ Complete p := by
  rw [← exhausted (well_formed h)]
  have := exact_length h
  omega

-- Attain the bound for every assignment, including a single shared
-- worker. Finish each request successfully before polling the next.
private def serial (i : Fin k) : List (Command k) :=
  [.act i .submit, .act i .poll, .act i .claim, .act i (.publish true), .act i .release,
    .act i .leave]

private theorem batch (a : Fin k → Nat) (ids : List (Fin k)) (unique : ids.Nodup)
    (openPool : p.sealed = false) (unused : ∀ i ∈ ids, p.jobs i = {})
    (ready : ∀ w, p.slots w = .unused ∨ p.slots w = .dirty) :
    ∃ q, run a p (ids.flatMap serial ++ [.close]) = some q := by
  induction ids generalizing p with
  | nil => simp [run, next, openPool]
  | cons i ids ih =>
    obtain ⟨fresh, rest⟩ := List.nodup_cons.mp unique
    have free := unused i (by simp)
    have can := Admission.reservation_iff.mpr ⟨openPool, ready (a i)⟩
    obtain ⟨slot, claim⟩ := Option.isSome_iff_exists.mp can
    rw [openPool] at claim
    have first : ∃ q, run a p (serial i) = some q ∧ q.sealed = false ∧
        (∀ j, j ≠ i → q.jobs j = p.jobs j) ∧
        (∀ w, q.slots w = .unused ∨ q.slots w = .dirty) := by
      simp [serial, run, next, move, replace, openPool, free, claim]
      constructor
      · intro j diff
        simp [diff]
      · intro w
        by_cases same : w = a i
        · simp [same]
        · simpa [same] using ready w
    obtain ⟨q, path, stop, jobs, slots⟩ := first
    have freeRest (j : Fin k) (mem : j ∈ ids) : q.jobs j = {} := by
      rw [jobs j (fun eq => fresh (eq ▸ mem))]
      exact unused j (by simp [mem])
    obtain ⟨t, tail⟩ := ih rest stop freeRest slots
    exact ⟨t, by simpa only [List.flatMap_cons, List.append_assoc] using append_run path tail⟩

theorem tight (a : Fin k → Nat) :
    ∃ cs p, run a {} cs = some p ∧ cs.length = 6 * k + 1 ∧ Complete p := by
  have ids : (List.finRange k).Nodup := by
    rw [List.Nodup, List.pairwise_iff_getElem]
    intro i j _ _ lt
    simp only [List.getElem_finRange]
    exact fun eq => (Nat.ne_of_lt lt) (congrArg Fin.val eq)
  obtain ⟨p, path⟩ := batch (p := {}) a _ ids rfl (by simp) (by simp)
  refine ⟨_, p, path, ?_⟩
  rw [← longest path, and_self]
  simp [List.length_flatMap, serial, List.map_const', List.sum_replicate_nat, Nat.mul_comm]

end HoiminOracle.ManagedEnvironment.Contention.Bound

namespace HoiminOracle.ManagedEnvironment.Contention.Interruption

variable {k n : Nat} {a : Fin k → Nat} {p q r : Model k} {xs ys : List (Input k)}

theorem append_execute (head : execute a p xs = some q) (tail : execute a q ys = some r) :
    execute a p (xs ++ ys) = some r := by
  induction xs generalizing p with
  | nil => obtain rfl := Option.some.inj head; exact tail
  | cons x xs ih =>
    obtain ⟨_, one, rest⟩ := Option.bind_eq_some_iff.mp head
    simp [execute, one, ih rest]

-- Interrupting the owner combines logical retirement and release.
-- The ghost flags count exactly how often these steps were combined.
def losses (n : Nat) (p : Model k) :=
  ((List.finRange n).map fun j => (p.lost j.val).toNat).sum

private theorem one_loss {x : Input k} (targets : ∀ i, a i < n)
    (start : execute a {} xs = some p) (ok : advance a p x = some q) :
    losses n p + (encode x).length = losses n q + 1 := by
  cases x with
  | normal c =>
    obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp ok
    rfl
  | interrupt i =>
    simp [advance] at ok
    obtain ⟨held, rfl⟩ := ok
    have fresh : p.lost (a i) = false := by
      cases old : p.lost (a i) with
      | false => rfl
      | true => exact False.elim (((loss_iff start (a i)).mp old).2 i ⟨rfl, held⟩)
    have inc : losses n p + 1 = losses n (lostTask p i (a i)) := by
      apply EnvironmentDisposal.Batch.Bounds.one_slot _ _ ⟨a i, targets i⟩
      · simp [lostTask, fresh]
      · intro j neq
        have diff : j.val ≠ a i := fun h => neq (Fin.ext h)
        simp [lostTask, diff]
    rw [← inc]
    rfl

private theorem length_delta (targets : ∀ i, a i < n)
    (start : execute a {} xs = some p) (path : execute a p ys = some q) :
    losses n p + (ys.flatMap encode).length = losses n q + ys.length := by
  induction ys generalizing xs p with
  | nil => obtain rfl := Option.some.inj path; rfl
  | cons x ys ih =>
    obtain ⟨_, head, rest⟩ := Option.bind_eq_some_iff.mp path
    have one := one_loss targets start head
    have tail := ih (append_execute (ys := [x]) start (by simp [execute, head])) rest
    simp only [List.flatMap_cons, List.length_append, List.length_cons]
    omega

theorem exact_length (targets : ∀ i, a i < n) (path : execute a {} xs = some p) :
    Bound.balance p.raw + losses n p + xs.length = 6 * k + 1 := by
  have proj : Bound.balance p.raw + (xs.flatMap encode).length = 6 * k + 1 :=
    Bound.exact_length (p := view p) (from_empty path).1
  have size := length_delta targets (xs := []) rfl path
  have start : losses n ({} : Model k) = 0 := by simp [losses, List.sum_eq_zero_iff_forall_eq_nat]
  omega

theorem bound (path : execute a {} xs = some p) : xs.length ≤ 6 * k + 1 := by
  have size : xs.length ≤ (xs.flatMap encode).length := by
    clear path
    induction xs with
    | nil => simp
    | cons x xs ih =>
      simp only [List.flatMap_cons, List.length_append, List.length_cons]
      cases x <;> simp only [encode, List.length_cons, List.length_nil] <;> omega
  exact Nat.le_trans size (Bound.bound (from_empty path).1)

theorem longest (targets : ∀ i, a i < n) (path : execute a {} xs = some p) :
    xs.length = 6 * k + 1 ↔ Bound.Complete p.raw ∧ ∀ w, w < n → p.lost w = false := by
  have none : losses n p = 0 ↔ ∀ w, w < n → p.lost w = false := by
    simp [losses, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange, Fin.forall_iff]
  have well : ∀ i, (p.raw.jobs i).Well := well_formed (p := view p) (from_empty path).1
  rw [← Bound.exhausted well, ← none]
  have := exact_length targets path
  omega

theorem normal_path {cs : List (Command k)} {t : State k} (h : run a p.raw cs = some t) :
    execute a p (cs.map Input.normal) = some { p with raw := t } := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj h; rfl
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp h
    simpa only [List.map_cons, execute, advance, head, Option.map_some, Option.bind_some] using
      ih (p := { p with raw := u }) rest

theorem tight (a : Fin k → Nat) :
    ∃ xs p, execute a {} xs = some p ∧ xs.length = 6 * k + 1 ∧ Bound.Complete p.raw := by
  obtain ⟨cs, t, path, size, done⟩ := Bound.tight a
  exact ⟨_, _, normal_path (p := {}) path, by simpa using size, done⟩

end HoiminOracle.ManagedEnvironment.Contention.Interruption
