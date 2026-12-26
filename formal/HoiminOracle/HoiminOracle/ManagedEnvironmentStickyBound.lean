import HoiminOracle.ManagedEnvironmentSticky
import HoiminOracle.ManagedEnvironmentBound

namespace HoiminOracle.ManagedEnvironment.Contention.Sticky.Sample

open EnvironmentDisposal.Batch.Bounds (one_slot)

-- Restrict the general proof to the alphabet used by environment_sticky.
-- Every reserved test supplies a complete non-cancelled receipt. Observe
-- the first publication of each failure while work can still occur.
variable {k : Nat}

def settled (p : State k) : Bool :=
  p.sealed && (List.finRange k).all fun i =>
    ((p.jobs i).phase == .finished || (p.jobs i).phase == .discarded) &&
      !(p.jobs i).waiting

def enabled (m : Monitor k) : Input k → Bool
  | .request (.act _ .cancelQueued) => false
  | .request (.act i .claim) => m.checks i == .pending
  | .request (.act i (.publish ok)) =>
    match m.checks i with
    | .both r => ok == Completion.reusable (Completion.test r .mutant (.exit 0) .complete)
    | _ => false
  | .supervisor (.reap false) => !m.counters.reapFailed && !settled m.registry
  | .supervisor (.join false) => !m.counters.joinFailed && !settled m.registry
  | .supervisor _ => false
  | _ => true

def step (a : Fin k → Nat) (m : Monitor k) (x : Input k) :=
  if enabled m x then advance a m x else none

def play (a : Fin k → Nat) (m : Monitor k) : List (Input k) → Option (Monitor k)
  | [] => some m
  | x :: xs => (step a m x).bind fun n => play a n xs

def unread : Check → Nat
  | .pending => 2
  | .first _ => 1
  | .both _ => 0

def remaining (m : Monitor k) :=
  ((List.finRange k).map fun i => unread (m.checks i)).sum +
    ((!m.counters.reapFailed).toNat + (!m.counters.joinFailed).toNat)

variable {m n : Monitor k} {a : Fin k → Nat} {x : Input k} {xs : List (Input k)}

theorem refines (path : play a m xs = some n) : execute a m xs = some n := by
  induction xs generalizing m with
  | nil => exact path
  | cons x xs ih =>
    obtain ⟨_, h, tail⟩ := Option.bind_eq_some_iff.mp path
    simp [step] at h
    simp [execute, h.2, ih tail]

private theorem saved {p : Monitor k} {c : Command k}
    (ok : enabled m (.request c)) (h : checked m c = some p) : remaining p = remaining m := by
  cases c with
  | close => obtain rfl := Option.some.inj h; rfl
  | act i op =>
    cases op with
    | claim =>
      obtain rfl := Option.some.inj h
      have eq : m.checks i = .pending := by simpa [enabled] using ok
      have same : write m i .pending = m := by
        rw [← eq]
        simp [write, show (fun j => if j = i then m.checks i else m.checks j) =
          m.checks from funext fun j => by split <;> simp_all]
      rw [same]
    | publish good =>
      cases good <;> simp [checked] at h <;> grind
    | _ => obtain rfl := Option.some.inj h; rfl

private theorem load {i : Fin k} {u : Check} (h : unread u + 1 = unread (m.checks i)) :
    remaining (write m i u) + 1 = remaining m := by
  unfold remaining
  rw [Nat.add_right_comm]
  apply congrArg (· + ((!m.counters.reapFailed).toNat + (!m.counters.joinFailed).toNat))
  apply one_slot _ _ i
  · simpa [write] using h
  · intro j diff
    simp [write, diff]

private theorem delta (h : step a m x = some n) :
    remaining n + 1 = remaining m + (project x).toList.length := by
  simp [step] at h
  obtain ⟨valid, ok⟩ := h
  cases x with
  | request c =>
    obtain ⟨_, check, more⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨_, _, eq⟩ := Option.bind_eq_some_iff.mp more
    obtain rfl := Option.some.inj eq
    have same := saved valid check
    exact congrArg (· + 1) same
  | supervisor e =>
    obtain rfl := Option.some.inj ok
    cases e
    case' reap good => cases good
    case' join good => cases good
    all_goals simp [enabled] at valid
    all_goals simp [remaining, DrainAccounting.update, valid, project] <;> omega
  | reap i =>
    simp [advance] at ok
    obtain ⟨⟨_, v⟩, rfl⟩ := ok
    exact load (m := m) (i := i) (u := .first _) (by simp [v, unread])
  | output i =>
    cases v : m.checks i <;> simp [advance, v] at ok
    obtain ⟨_, rfl⟩ := ok
    exact load (m := m) (i := i) (u := .both _) (by simp [v, unread])

private theorem balance (path : play a m xs = some n) :
    remaining n + xs.length = remaining m + (xs.filterMap project).length := by
  induction xs generalizing m with
  | nil => obtain rfl := Option.some.inj path; simp
  | cons x xs ih =>
    obtain ⟨_, head, tail⟩ := Option.bind_eq_some_iff.mp path
    have change := delta head
    have rest := ih tail
    cases h : project x <;> simp [h] at change ⊢ <;> omega

theorem exact_length (path : play a {} xs = some n) :
    Bound.balance n.registry + remaining n + xs.length = 8 * k + 3 := by
  have normal := Bound.exact_length (projection (refines path))
  have extra := balance path
  have start : remaining ({} : Monitor k) = 2 * k + 2 := by
    simp [remaining, unread, List.map_const', List.sum_replicate_nat, Nat.mul_comm]
  omega

theorem bound (path : play a {} xs = some n) : xs.length ≤ 8 * k + 3 := by
  have := exact_length path
  omega

theorem longest (path : play a {} xs = some n) :
    xs.length = 8 * k + 3 ↔ Bound.Complete n.registry ∧
      (∀ i, ∃ r, n.checks i = .both r) ∧ n.counters.reapFailed ∧ n.counters.joinFailed := by
  have used (c : Check) : unread c = 0 ↔ ∃ r, c = .both r := by cases c <;> simp [unread]
  have done : remaining n = 0 ↔ (∀ i, ∃ r, n.checks i = .both r) ∧
      n.counters.reapFailed ∧ n.counters.joinFailed := by
    simp [remaining, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange, used]
  rw [← Bound.exhausted (well_formed (projection (refines path))), ← done]
  have := exact_length path
  omega

private def serve (i : Fin k) : List (Input k) :=
  [.request (.act i .submit), .request (.act i .poll), .request (.act i .claim),
   .reap i, .output i, .request (.act i (.publish true)), .request (.act i .release),
   .request (.act i .leave)]

private def finish (k : Nat) : List (Input k) :=
  [.supervisor (.reap false), .supervisor (.join false), .request .close]

private theorem append_play {ys : List (Input k)} {p : Monitor k}
    (h : play a m xs = some n) (tail : play a n ys = some p) :
    play a m (xs ++ ys) = some p := by
  induction xs generalizing m with
  | nil => obtain rfl := Option.some.inj h; exact tail
  | cons x xs ih =>
    obtain ⟨_, head, rest⟩ := Option.bind_eq_some_iff.mp h
    simp [play, head, ih rest]

private theorem serial (a : Fin k → Nat) (ids : List (Fin k)) (uniq : ids.Nodup)
    (openPool : m.registry.sealed = false) (clean : m.counters = {})
    (unused : ∀ i ∈ ids, m.registry.jobs i = {} ∧ m.checks i = .pending)
    (ready : ∀ w, m.registry.slots w = .unused ∨ m.registry.slots w = .dirty) :
    ∃ n, play a m (ids.flatMap serve ++ finish k) = some n := by
  induction ids generalizing m with
  | nil =>
    simp [play, step, finish, enabled, advance, settled, checked, next, clean,
      openPool, DrainAccounting.update]
  | cons i ids ih =>
    obtain ⟨fresh, rest⟩ := List.nodup_cons.mp uniq
    obtain ⟨free, pending⟩ := unused i (by simp)
    have can := Admission.reservation_iff.mpr ⟨openPool, ready (a i)⟩
    obtain ⟨slot, claim⟩ := Option.isSome_iff_exists.mp can
    rw [openPool] at claim
    have first : ∃ n, play a m (serve i) = some n ∧ n.registry.sealed = false ∧
        n.counters = {} ∧
        (∀ j, j ≠ i → n.registry.jobs j = m.registry.jobs j ∧ n.checks j = m.checks j) ∧
        (∀ w, n.registry.slots w = .unused ∨ n.registry.slots w = .dirty) := by
      have pass : Completion.reusable (Completion.test ⟨false, false⟩ .mutant
          (.exit 0) .complete) = true := rfl
      simp [serve, play, step, enabled, advance, checked, accepts, write, next, move,
        replace, free, pending, clean, openPool, claim, pass]
      constructor
      · intro j diff
        simp [diff]
      · intro w
        by_cases same : w = a i
        · simp [same]
        · simpa [same] using ready w
    obtain ⟨n, path, stillOpen, good, jobs, slots⟩ := first
    have freeRest (j : Fin k) (mem : j ∈ ids) : n.registry.jobs j = {} ∧ n.checks j = .pending := by
      obtain ⟨job, check⟩ := jobs j (fun h => fresh (h ▸ mem))
      rw [job, check]
      exact unused j (by simp [mem])
    obtain ⟨p, tail⟩ := ih rest stillOpen good freeRest slots
    exact ⟨p, by simpa only [List.flatMap_cons, List.append_assoc] using append_play path tail⟩

-- A failure can be published by a peer even after the last worker
-- finishes. Both observations are still possible before sealing.
theorem tight (a : Fin k → Nat) :
    ∃ xs n, play a {} xs = some n ∧ xs.length = 8 * k + 3 := by
  have unique : (List.finRange k).Nodup := by
    rw [List.Nodup, List.pairwise_iff_getElem]
    intro i j _ _ lt
    simp only [List.getElem_finRange]
    exact fun eq => (Nat.ne_of_lt lt) (congrArg Fin.val eq)
  obtain ⟨n, path⟩ := serial (m := {}) a _ unique rfl rfl (by simp) (by simp)
  refine ⟨_, n, path, ?_⟩
  simp [List.length_flatMap, serve, finish, List.map_const', List.sum_replicate_nat, Nat.mul_comm]

end HoiminOracle.ManagedEnvironment.Contention.Sticky.Sample
