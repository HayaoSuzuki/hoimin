import HoiminOracle.BudgetCompletion

namespace HoiminOracle.TopBudgetProjection.Gate.Overlap.Completions
open HoiminOracle.Completion (Command Journal Ledger Result Slot Represents run run_refines validate)

abbrev Operations := List (Command × Result)

def handoff (base : Nat) : Operations := [
  (.issue .output, .issued), (.issue .reset, .issued),
  (.complete (base + 1) (.success .reset), .ok), (.issue .budget, .issued)]

def operations (base : Nat) (g : Gate.State) (e : Event) (dest : Gate.State)
    (reply : Gate.Reply) : Operations :=
  let retire := (Command.retire, Result.retiredAll)
  match e with
  | .output => [(.complete base (.success .output), replyResult reply)]
  | .budget .ack => [(.complete (base + 3) (.success .output), replyResult reply)]
  | .budget (.observe _) =>
    let op := (Command.complete (base + 2) (.success .budget), replyResult reply)
    match reply, dest with
    | .accepted, .warning _ => [op, (.issue .output, .issued)]
    | _, _ => [op]
  | .budget (.stop .baselineFailure) => [(.complete base .failure, .ok), retire]
  | .budget (.stop .failure) =>
    let id := match g with
      | .observing => base + 2
      | _ => base + 3
    [(.complete id .failure, .ok), retire]
  | .budget (.stop .cancel) | .budget (.stop .deadline) => [retire]

def agrees (base : Nat) (j : Journal) (ops : Operations) (dest : State) : Prop :=
  let after := run Journal.step j (ops.map Prod.fst)
  after.2 = ops.map Prod.snd ∧ tracks base dest after.1 = true

theorem handoff_agrees {base : Nat} (room : base + 4 ≤ HoiminOracle.Completion.limit) :
    agrees base (.seed base) (handoff base) ⟨.observing, false⟩ := by
  have h0 : base ≠ HoiminOracle.Completion.limit := by omega
  have h1 : base + 1 ≠ HoiminOracle.Completion.limit := by omega
  have h2 : base + 2 ≠ HoiminOracle.Completion.limit := by omega
  simp [agrees, handoff, run, Journal.step, Journal.seed, Journal.issue, Journal.classify,
    Journal.finish, tracks, validate, warning, observation, baseline, h0, h1, h2]
  omega

private theorem observe_agrees {base n : Nat} {j : Journal} {emitted : Bool} (i : Input)
    (room : base + 4 ≤ HoiminOracle.Completion.limit)
    (h : tracks base ⟨.observing, emitted⟩ j = true) :
    let next := if shortfall i n then Gate.State.warning n else .analyzing n false
    agrees base j (operations base .observing (.budget (.observe n)) next .accepted)
      ⟨next, emitted⟩ := by
  have h3 : base + 3 ≠ HoiminOracle.Completion.limit := by omega
  simp [tracks, observation, warning] at h
  obtain ⟨⟨⟨⟨out, reset⟩, obs⟩, ack⟩, next⟩ := h
  cases shortfall i n <;>
    simp [agrees, operations, replyResult, run, Journal.step, Journal.issue, Journal.finish,
      Journal.classify, validate, tracks, observation, warning, out, reset, obs, ack,
      next, h3, baseline]

private theorem stop_agrees {base : Nat} {j : Journal} {emitted : Bool} (reason : Stop)
    (m : Option Nat)
    (enabled : reason = .baselineFailure → emitted = false)
    (h : tracks base (match m with
      | none => ⟨.observing, emitted⟩
      | some n => ⟨.warning n, emitted⟩) j = true) :
    let g := match m with | none => Gate.State.observing | some n => .warning n
    let dest := Gate.State.stopped reason m
    agrees base j (operations base g (.budget (.stop reason)) dest .accepted)
      ⟨dest, emitted⟩ := by
  cases m <;> simp [tracks, observation, warning, baseline] at h <;>
    obtain ⟨⟨⟨⟨out, reset⟩, obs⟩, ack⟩, next⟩ := h
  all_goals
    cases reason <;> cases emitted <;>
      simp_all [agrees, operations, run, Journal.step, Journal.finish, Journal.retire,
        Journal.classify, validate, Slot.retire, tracks, observation, warning, baseline, closed]

private theorem ack_agrees {base n : Nat} {j : Journal} {emitted : Bool}
    (h : tracks base ⟨.warning n, emitted⟩ j = true) :
    agrees base j (operations base (.warning n) (.budget .ack) (.analyzing n true) .accepted)
      ⟨.analyzing n true, emitted⟩ := by
  simp [tracks, observation, warning] at h
  obtain ⟨⟨⟨⟨out, reset⟩, obs⟩, ack⟩, next⟩ := h
  simp [agrees, operations, replyResult, run, Journal.step, Journal.finish,
    Journal.classify, validate, tracks, observation, warning, baseline, out, reset, obs, ack, next]

private theorem output_agrees {base : Nat} {j : Journal} {s : State}
    (enabled : s.outputReply = .accepted) (h : tracks base s j = true) :
    agrees base j (operations base s.gate .output s.gate .accepted) { s with emitted := true } := by
  have pending : baseline s = .pending .output := by
    cases s with
    | mk g b =>
      cases b <;> cases g <;> simp [State.outputReply, baseline] at enabled ⊢
      rename_i r _
      cases r <;> contradiction
  simp only [tracks, Bool.and_eq_true, beq_iff_eq, pending] at h
  obtain ⟨⟨⟨⟨out, reset⟩, obs⟩, ack⟩, next⟩ := h
  simp [agrees, operations, replyResult, run, Journal.step, Journal.finish,
    Journal.classify, validate, tracks, baseline, out, reset, obs, ack, next]

private theorem accepted_agrees {base : Nat} {i : Input} {j : Journal}
    {s t : State} {e : Event} (room : base + 4 ≤ HoiminOracle.Completion.limit)
    (h : tracks base s j = true) (ran : step i s e = some (t, .accepted)) :
    agrees base j (operations base s.gate e t.gate .accepted) t := by
  cases e with
  | output =>
    simp only [step, Option.some.injEq, Prod.mk.injEq] at ran
    rw [← ran.1, ran.2]
    exact output_agrees ran.2 h
  | budget input =>
    have enabled : input = .stop .baselineFailure → s.emitted = false := by
      intro eq
      subst input
      cases he : s.emitted
      · rfl
      · simp [step, State.outputReply, he] at ran
    obtain ⟨proj, emitted⟩ := project_budget ran
    obtain ⟨g, b⟩ := s
    obtain ⟨dest, c⟩ := t
    dsimp only at proj emitted enabled ⊢
    subst c
    have never : ∀ r, rejected r ≠ .accepted := by
      intro r
      cases r <;> decide
    unfold Gate.step at proj
    split at proj
    · cases proj
      exact observe_agrees i room h
    · cases proj
      exact stop_agrees _ none (fun eq => enabled (by rw [eq])) h
    · cases proj
      exact ack_agrees h
    · rename_i n _
      cases proj
      exact stop_agrees _ (some n) (fun eq => enabled (by rw [eq])) h
    all_goals simp [never] at proj

private theorem refused_agrees {base : Nat} {i : Input} {l : Ledger} {j : Journal}
    {s : State} {e : Event} {reply : Gate.Reply}
    (valid : Represents l j) (h : tracks base s j = true)
    (ran : step i s e = some (s, reply)) (refused : reply ≠ .accepted) :
    agrees base j (operations base s.gate e s.gate reply) s := by
  have callbackUsed : ∃ id r, callback base e = some (id, r) := by
    cases e with
    | output => exact ⟨_, _, rfl⟩
    | budget input =>
      cases input with
      | observe _ | ack => exact ⟨_, _, rfl⟩
      | stop reason =>
        have proj := (project_budget ran).1
        cases hs : s.gate <;> simp [hs, Gate.step] at proj
  obtain ⟨id, r, cb⟩ := callbackUsed
  have classify := callback_agreement valid h ran cb
  rw [valid.classify] at classify
  have ops : operations base s.gate e s.gate reply =
      [(.complete id r, replyResult reply)] := by
    cases e with
    | output => cases cb; rfl
    | budget input =>
      cases input with
      | observe _ => cases cb; cases reply <;> first | contradiction | rfl
      | ack => cases cb; rfl
      | stop _ => contradiction
  rw [ops]
  cases reply <;> first | contradiction |
    simp [agrees, run, Journal.step, classify, replyResult, h]

-- The initial and inductive cases use the same executable translation as
-- the graph generator. Each step also checks the entire list of replies.
def simulates (base : Nat) (l : Ledger) (j : Journal) (ops : Operations) (dest : State) : Prop :=
  let ledger := run Ledger.step l (ops.map Prod.fst)
  let journal := run Journal.step j (ops.map Prod.fst)
  Represents ledger.1 journal.1 ∧ tracks base dest journal.1 = true ∧ ledger.2 = ops.map Prod.snd

private theorem lift_agreement {base : Nat} {l : Ledger} {j : Journal} {ops : Operations}
    {dest : State} (valid : Represents l j) (a : agrees base j ops dest) :
    simulates base l j ops dest := by
  obtain ⟨after, replies⟩ := run_refines (ops.map Prod.fst) valid
  exact ⟨after, a.2, replies.trans a.1⟩

theorem simulate_handoff {base : Nat} (positive : 0 < base)
    (room : base + 4 ≤ HoiminOracle.Completion.limit) :
    simulates base (.seed base) (.seed base) (handoff base) ⟨.observing, false⟩ :=
  lift_agreement (Represents.seed positive (by omega)) (handoff_agrees room)

theorem simulate_step {i : Input} {s t : State} {e : Event} {reply : Gate.Reply}
    {base : Nat} {l : Ledger} {j : Journal} {before : List Restoration.Event}
    {events : List Gate.Event} (room : base + 4 ≤ HoiminOracle.Completion.limit)
    (path : Reached i before s events) (valid : Represents l j)
    (h : tracks base s j = true) (ran : step i s e = some (t, reply)) :
    simulates base l j (operations base s.gate e t.gate reply) t := by
  apply lift_agreement valid
  by_cases ok : reply = .accepted
  · subst reply
    exact accepted_agrees room h ran
  · have same := progress path ran
    rw [ite_eq_right ok] at same
    subst t
    exact refused_agrees valid h ran ok

end HoiminOracle.TopBudgetProjection.Gate.Overlap.Completions
