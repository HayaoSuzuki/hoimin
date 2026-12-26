import HoiminOracle.EnvironmentOrphanStability

namespace HoiminOracle.EnvironmentDisposal.Orphan.Stream

open Batch Retry.Liveness EnvironmentHandoff

variable {n : Nat} {s t : Model n} {i : Fin n} {e : Event n}
variable {states : Nat → Model n} {inputs : Nat → Event n}

def Execution (states : Nat → Model n) (inputs : Nat → Event n) : Prop :=
  ∀ j, advance (states j) (inputs j) = some (states (j+1))

def ConstantAfter {α : Type} (f : Nat → α) : Prop :=
  ∃ k, ∀ j, k ≤ j → f j = f k

def reports (states : Nat → Model n) (name : Fin n → String) (j : Nat) :=
  Report.collect name (raw (states j))

theorem projection (h : Execution states inputs) :
    Retry.Liveness.Execution (fun j => (states j).retry) (fun j => encode (inputs j)) := by
  intro j
  obtain ⟨q, moved, next⟩ := Option.map_eq_some_iff.mp (h j)
  exact moved.trans (congrArg (fun p => some p.retry) next)

private theorem validAt (h : Execution states inputs) (initial : Sound (states 0)) (j : Nat) :
    Sound (states j) := by
  induction j with
  | zero => exact initial
  | succ j ih => exact sound ih (es := [inputs j]) (by simp [play, h j])

private theorem same (moved : advance s e = some t) (idle : changes (encode e) = false) :
    t.gone = s.gone := by
  obtain ⟨q, _, rfl⟩ := Option.map_eq_some_iff.mp moved
  cases e with
  | normal => rfl
  | disappear _ b => cases b <;> contradiction

-- A cutoff changes exactly one present row. Equality of ordered payloads
-- cannot hide the change, even if different handles have the same name.
theorem cutoff_changes (valid : Sound s)
    (moved : advance s (.normal (.batch (.cutoff i))) = some t) (name : Fin n → String) :
    Report.collect name (raw t) ≠ Report.collect name (raw s) := by
  have path : play s [.normal (.batch (.cutoff i))] = some t := by simp [play, moved]
  have one := projects path
  have before : s.retry.pool.slots i = .registered := by
    simp [log, Retry.commands, encode, execute, next, enabled] at one
    exact one.1
  have live : s.gone i = false := by
    have lost := valid i
    grind
  have prev : issue s i = some .awaitingReceipt := by simp [visible, live, snapshot, before, observe]
  have gone (j : Fin n) : t.gone j = s.gone j := by
    simpa using history path j
  have after : issue t i = some .deferred := by
    simp [visible, gone, live, snapshot, Batch.projection one, log, Retry.commands, encode, run,
      Batch.project, before, step, observe]
  have other (j : Fin n) (ne : j ≠ i) : issue t j = issue s j := by
    simp [visible, gone, snapshot, Batch.projection one, log, Retry.commands, encode, run,
      Batch.project, ne]
    cases s.retry.pool.slots j <;> rfl
  let rows (u : Model n) (xs : List (Fin n)) :=
    (xs.filterMap fun j => (issue u j).map fun x => (j, x)).map fun (j, x) => (name j, x)
  suffices ∀ xs, i ∈ xs → rows t xs ≠ rows s xs from
    this (List.finRange n) (List.mem_finRange i)
  intro xs mem
  induction xs with
  | nil => contradiction
  | cons j xs ih =>
    by_cases eq : j = i
    · subst j
      simp [rows, prev, after]
    have rest := ih ((List.mem_cons.mp mem).resolve_left (Ne.symm eq))
    cases report : issue s j <;> simpa [rows, other j eq, report] using rest

private theorem expires_case (late : expires (encode e)) :
    ∃ i, e = .normal (.batch (.cutoff i)) := by
  cases e with
  | disappear _ b => cases b <;> contradiction
  | normal ev =>
    cases ev with
    | batch c =>
      cases c with
      | cutoff i => exact ⟨i, rfl⟩
      | _ => contradiction
    | _ => contradiction

theorem constant_iff (h : Execution states inputs) (initial : Sound (states 0))
    (name : Fin n → String) :
    ConstantAfter (reports states name) ↔ EventuallyNoCutoff (fun j => encode (inputs j)) := by
  constructor
  · rintro ⟨k, stable⟩
    refine ⟨k, fun j later => ?_⟩
    rw [← Bool.not_eq_true]
    intro late
    obtain ⟨i, eq⟩ := expires_case late
    have moved := h j
    rw [eq] at moved
    exact cutoff_changes (validAt h initial j) moved name
      ((stable (j+1) (by omega)).trans (stable j later).symm)
  · intro finite
    obtain ⟨k, level⟩ := plateau (projection h) finite
    refine ⟨k, fun j later => ?_⟩
    have gone : (states j).gone = (states k).gone := by
      induction later with
      | refl => rfl
      | @step j hj ih => exact (same (h j) (level j hj).1).trans ih
    simp [reports, Report.collect, Report.rows, raw, snapshot, gone, (level j later).2]

private theorem segment (h : Execution states inputs) {a b : Nat} (le : a ≤ b) :
    ∃ es, play (states a) es = some (states b) := by
  obtain ⟨d, rfl⟩ := Nat.exists_eq_add_of_le le
  induction d generalizing a with
  | zero => exact ⟨[], rfl⟩
  | succ d ih =>
    obtain ⟨es, path⟩ := ih (a := a+1) (by omega)
    refine ⟨inputs a :: es, ?_⟩
    rw [show a + (d+1) = a+1+d by omega]
    simp [play, h a, path]

theorem all_present (h : Execution states inputs) {k : Nat} (done : Settled (raw (states k))) :
    ∀ j, complete (states j) := by
  obtain ⟨settledAt, present⟩ := settled.mp done
  intro j i
  rcases Nat.le_total j k with before | after
  · obtain ⟨es, path⟩ := segment h before
    have prev := history path i
    simp [present i] at prev
    exact prev.1
  · obtain ⟨es, path⟩ := segment h after
    have stop : Inert (states k) := ⟨settledAt.2, .inr settledAt.1⟩
    rw [(fixed stop path).2.1, present i]

-- The extra condition is about callbacks. The first two conditions
-- already characterize settlement of the ownership projection.
theorem visible_iff (h : Execution states inputs) (initial : Sound (states 0))
    (name : Fin n → String) :
    (∃ k, Settled (raw (states k))) ↔
      Responsive (fun j => (states j).retry) (fun j => encode (inputs j)) ∧
      ConstantAfter (reports states name) ∧ ∀ j, complete (states j) := by
  have retry := reaches_iff (projection h)
  rw [constant_iff h initial name]
  constructor
  · rintro ⟨k, done⟩
    obtain ⟨responsive, finite⟩ := retry.mp ⟨k, (settled.mp done).1⟩
    exact ⟨responsive, finite, all_present h done⟩
  · rintro ⟨responsive, finite, present⟩
    obtain ⟨k, done⟩ := retry.mpr ⟨responsive, finite⟩
    exact ⟨k, settled.mpr ⟨done, present k⟩⟩

private theorem settled_of_clean (valid : Sound s) (ok : ∀ i, issue s i = none) :
    Settled s.retry.pool := by
  constructor
  · rw [← Bool.not_eq_true, pending_iff valid]
    simp [ok]
  · rw [← Bool.not_eq_true, live valid]
    simp [ok]

private theorem clean_of_settled (valid : Sound s) (done : Settled s.retry.pool)
    (ok : ∀ i, retained s i = none) (i : Fin n) : issue s i = none := by
  have present : s.gone i = false := by
    cases gone : s.gone i
    · rfl
    · simpa [retained, gone] using ok i
  have noDeferred (h : issue s i = some .deferred) : False := by
    have p := (pending_iff valid).mpr ⟨i, h⟩
    simp [done.1] at p
  have noWait (h : issue s i = some .awaitingReceipt) : False := by
    have p := (live valid).mpr ⟨i, h, present⟩
    simp [done.2] at p
  have kept := ok i
  cases val : issue s i with
  | none => rfl
  | some x =>
    cases x <;> simp [retained, present, val, Retry.retained] at kept
    · exact False.elim (noDeferred val)
    · exact False.elim (noWait val)

theorem empty_iff (h : Execution states inputs) (initial : Sound (states 0))
    (name : Fin n → String) :
    (∃ k, reports states name k = []) ↔
      Responsive (fun j => (states j).retry) (fun j => encode (inputs j)) ∧
      ConstantAfter (reports states name) ∧ ∀ j i, retained (states j) i = none := by
  have retry := reaches_iff (projection h)
  rw [constant_iff h initial name]
  constructor
  · rintro ⟨k, empty⟩
    have ok : ∀ i, issue (states k) i = none := Report.empty_iff.mp empty
    have settledAt := settled_of_clean (validAt h initial k) ok
    obtain ⟨responsive, finite⟩ := retry.mp ⟨k, settledAt⟩
    refine ⟨responsive, finite, fun j i => ?_⟩
    obtain ⟨es, path⟩ := segment h (Nat.le_max_left k j)
    have stop : Inert (states k) := ⟨settledAt.2, .inr settledAt.1⟩
    have clear := ((frozen stop path name).2.2.1 i).trans (ok i)
    obtain ⟨_, fromJ⟩ := segment h (Nat.le_max_right k j)
    apply Classical.byContradiction
    intro fixed
    exact fixed ((unavoidable (validAt h initial j) fromJ fixed).symm.trans clear)
  · rintro ⟨responsive, finite, kept⟩
    obtain ⟨k, done⟩ := retry.mpr ⟨responsive, finite⟩
    exact ⟨k, Report.empty_iff.mpr (clean_of_settled (validAt h initial k) done (kept k))⟩

private def cycle (j : Nat) : Model 1 := { retry := cycleState j }

-- A caller sampling only one snapshot per grant cycle always sees
-- deferred. Every cycle still includes a changed report and a cutoff.
theorem sparse (name : Fin 1 → String) :
    Execution cycle (fun j => .normal (cycleEvent j)) ∧
    Responsive cycleState cycleEvent ∧
    (∀ j, reports cycle name (4*j) = [(name 0, .deferred)]) ∧
    ¬ConstantAfter (reports cycle name) := by
  obtain ⟨run, moves, infinite⟩ := expiry_example
  have exec : Execution cycle (fun j => .normal (cycleEvent j)) := by
    intro j
    simp [cycle, advance, encode, run j]
  refine ⟨exec, moves, fun j => ?_, fun stable =>
    infinite ((constant_iff exec (by simp [Sound, cycle]) name).mp stable)⟩
  unfold reports cycle cycleState
  rw [show 4*j % 4 = 0 by omega]
  rfl

private def loss : List (Event 1) := [.normal (.batch (.submit true)), .disappear 0 false]
private def first : Model 1 := { retry := { pool := start 1 } }
private def missing := (play first loss).getD {}

-- A stopped task can satisfy the progress condition forever. No physical
-- receipt can arrive, even when the owner keeps checking the registry.
theorem lost_callback (name : Fin 1 → String) :
    play first loss = some missing ∧
    Execution (fun _ => missing) (fun _ => .normal (.batch .poll)) ∧
    Settled missing.retry.pool ∧ ¬Settled (raw missing) ∧
    Report.collect name (raw missing) = [(name 0, .awaitingReceipt)] := by
  refine ⟨rfl, fun _ => ?_, ⟨rfl, rfl⟩, fun done => ?_, rfl⟩
  · have poll := (poll_iff (s := missing.retry.pool) (t := missing.retry.pool)).mpr
      ⟨by decide, rfl⟩
    simp [advance, encode, Retry.advance, poll]
  · exact Bool.false_ne_true ((settled.mp done).2 0).symm

end HoiminOracle.EnvironmentDisposal.Orphan.Stream
