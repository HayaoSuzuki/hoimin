import HoiminOracle.ReportExport

namespace HoiminOracle

private theorem admitted {α : Type} (b : Prop) [Decidable b] (x : Option α) (y : α) :
    (do guard b; x) = some y ↔ b ∧ x = some y := by
  by_cases h : b <;> simp [guard, h, failure]

namespace ReportStaging

-- No bound on the number of bytes, size of the reservation or number
-- of requests. Settlement moves only the written prefix to staging.
theorem settle (l : Limits) (s t : State) (written : Nat) (passed : Bool)
    (h : step l s (.settle written passed) = some t) :
    t.staged = s.staged + written ∧ t.pending = 0 ∧ written ≤ s.pending := by
  simp only [step, admitted] at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  rcases h with ⟨bounds, h⟩
  cases passed <;> split at h <;> simp at h <;> subst t <;>
    exact ⟨rfl, rfl, bounds.1.2⟩

theorem reservation (l : Limits) (s t : State) (n : Nat) (sample : Sample)
    (h : step l s (.reserve n sample) = some t) (reserved : t.pending > 0) :
    t.pending = n ∧ t.sample = sample ∧ sample.known = true ∧
    sample.owned + sample.pending + s.staged + n ≤ l.owned ∧
    sample.destinationPending + n + l.reserve ≤ sample.free := by
  simp only [step, admitted] at h
  simp at h
  obtain ⟨⟨⟨_, empty⟩, _⟩, h⟩ := h
  repeat' split at h
  all_goals simp at h; subst t; simp_all [State.fail, fits, available]

theorem transfer (l : Limits) (s t : State) (h : step l s .publish = some t) :
    s.pending = 0 ∧ 0 < s.staged ∧ t.staged = 0 ∧ t.published = s.staged := by
  simp only [step, admitted] at h
    <;> simp at h
  rcases h with ⟨⟨⟨_, hp⟩, hs⟩, rfl⟩
  exact ⟨hp, hs, rfl, rfl⟩

def bounded (l : Limits) (s : State) :=
  s.decoded ≤ l.decoded ∧ s.staged + s.pending + s.published ≤ l.stored ∧
  (s.phase = .writing → s.published = 0)

theorem preserve (l : Limits) (s t : State) (a : Action)
    (bound : bounded l s) (h : step l s a = some t) : bounded l t := by
  rcases bound with ⟨decoded, stored, empty⟩
  cases a with
  | settle n ok =>
    obtain ⟨count, pending, size⟩ := settle l s t n ok h
    simp only [step, admitted] at h
    cases ok <;> split at h <;> simp at h <;> obtain ⟨_, rfl⟩ := h <;>
      simp [bounded, State.fail, decoded] <;> try exact ⟨by omega, empty⟩
    all_goals omega
  | publish =>
    have hp := transfer l s t h
    simp only [step, admitted] at h
    <;> simp at h
    obtain ⟨_, rfl⟩ := h
    simp [bounded, decoded]
    omega
  | _ =>
    simp only [step, admitted] at h
    <;> simp at h
    obtain ⟨g, h⟩ := h
    repeat' split at h
    all_goals
      try simp at h
      subst t
      simp [bounded, State.fail, decoded] <;> try omega
    all_goals
      try have zero := empty g.1.1
      repeat' first | assumption | constructor | omega
    all_goals split <;> simp

theorem all_prefixes (l : Limits) (events : List Action) (s t : State) (bound : bounded l s)
    (run : events.foldlM (step l) s = some t) : bounded l t := by
  induction events generalizing s with
  | nil => simp at run; subst t; exact bound
  | cons a events ih =>
    cases h : step l s a with
    | none => simp [List.foldlM, h] at run
    | some u =>
      apply ih u (preserve l s u a bound h)
      simpa [List.foldlM, h] using run

theorem from_empty (l : Limits) (events : List Action) (t : State)
    (run : events.foldlM (step l) {} = some t) :
    t.decoded ≤ l.decoded ∧ t.staged + t.pending + t.published ≤ l.stored :=
  let bound := all_prefixes l events {} t (by simp [bounded]) run
  ⟨bound.1, bound.2.1⟩

end ReportStaging

namespace ReportPublication

theorem installed (s t : State) (file : Nat) (passed : Bool)
    (h : step s (.publish file passed) = some t) (ok : t.result = .saved) :
    s.phase = .checked ∧ s.destination = .vacant ∧ file = 1 ∧ passed = true ∧
    t.destination = .published 1 s.report.data ∧ t.temporary = false := by
  simp only [step, admitted] at h
    <;> simp at h
  rcases h with ⟨phase, h⟩
  split at h <;> try split at h
  all_goals simp at h; subst t; simp_all [State.fail]

theorem checked (s t : State) (evidence : Readback)
    (h : step s (.read evidence) = some t) (ok : t.phase = .checked) :
    s.phase = .synced ∧ evidence = s.good ∧ s.report.finalEvent = true ∧
    t.readback = evidence := by
  simp only [step, admitted] at h
  rcases h with ⟨phase, h⟩
  split at h <;> simp at h <;> subst t <;> simp_all [State.fail]

end ReportPublication

namespace ReportExport

theorem waiting (s t : State) (cancel : Bool)
    (h : step s (.stopWaiting cancel) = some t) :
    s.operation = .installing ∧ t.operation = s.operation ∧
    t.output = s.output ∧ t.budget = s.budget ∧
    t.unconfirmed = some (if cancel || s.output.report.code == 130 then 130 else 2) := by
  simp only [step, admitted] at h
  simp at h
  obtain ⟨⟨op, _⟩, rfl⟩ := h
  simp [op]

theorem cleanup_wait (s t : State) (cancel : Bool)
    (h : step s (.stopDuringCleanup cancel) = some t) :
    s.operation = .idle ∧ s.unconfirmed = none ∧ s.output.command = none ∧
    (s.alias = .owned ∨ (s.output.temporary = true ∧ s.budget.phase = .failed)) ∧
    t.output = s.output ∧ t.budget = s.budget ∧ t.alias = s.alias ∧
    t.unconfirmed = some (if cancel || s.output.report.code == 130 then 130 else 2) := by
  simp only [step, admitted] at h
  simp at h
  grind

theorem removal_wait (s t : State) (cancel : Bool)
    (h : step s (.stopDuringRemoval cancel) = some t) :
    s.operation = .idle ∧ s.unconfirmed = none ∧ s.output.command = none ∧
    s.output.temporary = false ∧ s.alias = .absent ∧ s.budget.staged = 0 ∧
    s.budget.pending = 0 ∧ t.output = s.output ∧ t.budget = s.budget ∧ t.alias = s.alias ∧
    t.unconfirmed = some (if cancel || s.output.report.code == 130 then 130 else 2) := by
  simp only [step, admitted] at h
  simp at h
  grind

theorem after_stopped_read (s : State) (accepted : Bool) (read : s.operation = .reading)
    (done : s.output.phase = .finished) :
    step s (.finishRead accepted) = some { s with operation := .idle } := by
  simp [step, read, done, guard]

theorem install_receipt (s t : State) (passed link : Bool)
    (h : step s (.finishInstall passed link) = some t) (ok : t.output.result = .saved) :
    s.operation = .installing ∧ s.output.destination = .vacant ∧
    t.unconfirmed = s.unconfirmed ∧ t.budget.published = s.budget.staged ∧
    t.budget.staged = 0 ∧ t.alias = (if link then .owned else .absent) := by
  simp only [step, admitted] at h
  simp [Option.bind_eq_some_iff] at h
  obtain ⟨op, output, publish, h⟩ := h
  split at h
  · rename_i admitted
    simp [Option.bind_eq_some_iff] at h
    obtain ⟨budget, move, rfl⟩ := h
    obtain ⟨_, _, released, bytes⟩ := ReportStaging.transfer _ _ _ move
    simp [op, admitted.1, admitted.2, released, bytes]
  · rename_i rejected
    simp at h
    subst t
    obtain ⟨_, vacant, _, passed, _⟩ := ReportPublication.installed _ _ _ _ publish ok
    exact absurd ⟨passed, vacant⟩ rejected

end ReportExport
end HoiminOracle
