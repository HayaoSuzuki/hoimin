import HoiminOracle.ProcessOutputProofs

namespace HoiminOracle.ProcessOutput.Spool

-- The first sink error has been published. The pipe tasks can still be
-- running, and the collector cannot return success after this observation.
inductive Published
  | write
  | refused (reason : AdmissionRefusal)
  deriving DecidableEq

def Published.diagnostic : Published → JoinDiagnostic
  | .write => .spool
  | .refused reason => .admission reason

inductive Finish
  | returned | joinFailed | expired
  deriving DecidableEq

structure History where
  published : Published
  stdout : OutputOutcome
  stderr : OutputOutcome
  finish : Finish
  processFailed : Bool
  deriving DecidableEq

def History.drain (h : History) : Drain :=
  ⟨h.stdout, h.stderr, if h.finish = .expired then .closeTimedOut else .failed⟩

def History.selected (h : History) : Option JoinDiagnostic :=
  match h.drain.code with
  | .clean => none
  | .timeout => some .closeTimeout
  | .failed .collector =>
    some (if h.finish = .joinFailed then .join else h.published.diagnostic)
  | .failed _ => some .pipe

def History.merged (h : History) : List JoinDiagnostic :=
  preserveObservedSpool (some h.published.diagnostic) h.selected

-- The process result can suppress ordinary I/O errors. A refusal keeps
-- its diagnostics and appends the process failure, if present.
def History.final (h : History) : List JoinDiagnostic :=
  if h.processFailed then
    match h.merged with
    | .admission _ :: _ => h.merged ++ [.process]
    | _ => [.process]
  else h.merged

def History.pipeFailed (h : History) : Bool := h.stdout == .failed || h.stderr == .failed

theorem selection (h : History) :
    h.selected = some (if h.pipeFailed then .pipe else
      match h.finish with
      | .returned => h.published.diagnostic
      | .joinFailed => .join
      | .expired => .closeTimeout) := by
  rcases h with ⟨p, a, b, f, proc⟩
  cases a <;> cases b <;> cases f <;> rfl

theorem merged_once (h : History) :
    h.merged.count h.published.diagnostic = 1 ∧ h.merged.length ≤ 2 := by
  unfold History.merged
  rw [selection]
  cases h.published with
  | write => cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel

theorem refusal_agrees_with_admission (h : History) (reason : AdmissionRefusal)
    (published : h.published = .refused reason) :
    h.final = mutantJoinDiagnostics (some reason) h.selected h.processFailed := by
  unfold History.final History.merged
  rw [published]
  cases h.processFailed <;> simp [Published.diagnostic, preserveObservedSpool,
    mutantJoinDiagnostics, preferRecordedRefusal]

theorem published_survives (h : History) :
    h.final.count h.published.diagnostic =
      if h.published = .write ∧ h.processFailed = true then 0 else 1 := by
  unfold History.final History.merged
  rw [selection]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

theorem always_fatal (h : History) :
    h.final ≠ [] ∧ h.final ≠ [.closeTimeout] := by
  unfold History.final History.merged
  rw [selection]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

-- A pipe failure can hide any collector result. A simultaneous process
-- failure can also hide all ordinary output diagnostics.
def decode (errors : List JoinDiagnostic) : Option Bool :=
  if .pipe ∈ errors ∨ errors = [.process] then none
  else some (decide (.closeTimeout ∉ errors))

private theorem decode_exact (h : History) :
    decode h.final =
      if h.pipeFailed || (decide (h.published = .write) && h.processFailed) then none
      else some h.drain.joined := by
  unfold History.final History.merged
  rw [selection]
  simp only [History.drain, Drain.joined]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

private theorem hidden_finish (h : History) (f : Finish) (hidden : decode h.final = none) :
    { h with finish := f }.final = h.final := by
  rw [decode_exact] at hidden
  unfold History.final History.merged
  rw [selection, selection]
  simp only [show ({ h with finish := f } : History).pipeFailed = h.pipeFailed from rfl]
  cases pipe : h.pipeFailed <;> cases pub : h.published <;>
    cases proc : h.processFailed <;> simp_all
  cases f <;> cases h.finish <;> rfl

theorem join_known_iff (h : History) :
    (∀ e : History, e.final = h.final → e.drain.joined = h.drain.joined) ↔
      .pipe ∉ h.final ∧ h.final ≠ [.process] := by
  constructor
  · intro known
    rw [← not_or]
    intro missing
    have hidden : decode h.final = none := if_pos missing
    have yes := known _ (hidden_finish h .returned hidden)
    have no := known _ (hidden_finish h .expired hidden)
    exact Bool.false_ne_true (no.trans yes.symm)
  · intro visible
    have unique (e : History) (same : e.final = h.final) :
        decode h.final = some e.drain.joined := by
      have present : decode h.final ≠ none := by simp [decode, visible.1, visible.2]
      rw [← same, decode_exact] at present ⊢
      split <;> simp_all
    intro e same
    exact Option.some.inj ((unique e same).symm.trans (unique h rfl))

def histories : List History :=
  [Published.write, .refused .ownedLimit, .refused .filesystemReserve].flatMap fun p =>
    outputOutcomes.flatMap fun a => outputOutcomes.flatMap fun b =>
      [Finish.returned, .joinFailed, .expired].flatMap fun f =>
        [false, true].map fun proc => ⟨p, a, b, f, proc⟩

def sensitivity : Bool :=
  let write : History := ⟨.write, .complete, .complete, .expired, false⟩
  let limit := { write with published := .refused .ownedLimit, stdout := .failed, processFailed := true }
  let duplicate := { write with finish := .returned }
  let masked := { write with processFailed := true }
  let lost := preserveObservedSpool none write.selected
  let reversed := limit.merged.reverse ++ [.process]
  let repeated := duplicate.merged ++ [duplicate.published.diagnostic]
  let leaked := masked.merged ++ [.process]
  let guessed := some (decide (.closeTimeout ∉ limit.final))
  decide (write.merged ≠ lost) && decide (limit.final ≠ reversed) &&
    decide (duplicate.merged ≠ repeated) && decide (masked.final ≠ leaked) &&
    decide (decode limit.final ≠ guessed)

theorem sensitivity_passes : sensitivity = true := by decide +kernel

end HoiminOracle.ProcessOutput.Spool
