import HoiminOracle.AnalysisDiagnosticProofs

namespace HoiminOracle.AnalysisDiagnostics.Scan

-- Zero-based target index. A successful report represents the whole FIFO
-- exchange up to and including its handoff. Deadline here interrupts the
-- analysis request, before the report arrives.
inductive Phase | analyzing | reading | verifying | expired
  deriving Repr, DecidableEq

structure Cursor where
  index : Nat := 0
  phase : Phase := .analyzing
  truncated : Bool := false
  deriving Repr, DecidableEq

inductive Action
  | report (index : Nat) (spool : Spool) (truncated : Bool)
  | deadline
  deriving Repr, DecidableEq

def Cursor.count (s : Cursor) : Nat :=
  match s.phase with
  | .analyzing | .expired => s.index
  | .reading | .verifying => s.index + 1

def input (total : Nat) (mode : Selection) (k : Nat) (sp : Spool) (tr : Bool)
    (warnings : List Nat := []) : Input :=
  ⟨mode, decide (k + 1 < total), sp, tr, warnings⟩

def release (k : Nat) (tr : Bool) : Request → Cursor
  | .nextFile => { index := k + 1 }
  | .read => ⟨k, .reading, tr⟩
  | .verify => ⟨k, .verifying, tr⟩

def step (total : Nat) (mode : Selection) (s : Cursor) : Action → Option (Cursor × Reply)
  | .deadline =>
    if s.phase = .analyzing then some ({ s with phase := .expired }, .accepted) else none
  | .report k sp tr =>
    if k > s.index then none
    else if k < s.count then some (s, .duplicate)
    else if s.phase = .expired then some (s, .late)
    else match handoff (input total mode k sp tr) with
    | .error err => some (s, .invalid err)
    | .ok req => some (release k tr req, .accepted)

variable {total k : Nat} {mode : Selection} {sp : Spool} {tr : Bool} {r : Request}

theorem next_iff :
    handoff (input total mode k sp tr) = .ok .nextFile ↔
    k + 1 < total ∧ sp = .absent ∧ tr = false := by
  cases mode <;> cases sp <;> cases tr <;> simp [input, handoff]

-- The summary erases all diagnostics, even repeated messages. They affect
-- exit status, which this cursor does not attempt to summarize.
theorem fifo_release (warnings : List Nat) :
    Reached (input total mode k sp tr warnings) (.released r)
      warnings (List.range warnings.length) ↔
    handoff (input total mode k sp tr) = .ok r := by
  constructor
  · exact fun path => (handoff_order path).1
  · exact fun ok => can_release (i := input total mode k sp tr warnings) ok

def recordTarget : Action → Reply → List Nat
  | .report n _ _, .accepted => [n]
  | _, _ => []

inductive Path (total : Nat) (mode : Selection) : Cursor → List Nat → Prop
  | start : 0 < total → Path total mode {} []
  | next {s ids a t reply} :
    Path total mode s ids → step total mode s a = some (t, reply) →
      Path total mode t (ids ++ recordTarget a reply)

variable {s t : Cursor} {ids : List Nat} {a : Action} {reply : Reply}

private theorem preserve (bound : s.index < total) (prefixIds : ids = List.range s.count)
    (ran : step total mode s a = some (t, reply)) :
    t.index < total ∧ ids ++ recordTarget a reply = List.range t.count := by
  subst ids
  cases a with
  | deadline =>
    simp only [step] at ran
    split at ran
    · rename_i live
      cases ran
      simp [Cursor.count, live, recordTarget, bound]
    · contradiction
  | report n spool cut =>
    simp only [step] at ran
    split at ran
    · contradiction
    · rename_i notFuture
      split at ran
      · cases ran
        simp [recordTarget, bound]
      · rename_i notDone
        have current : n = s.index ∧ s.count = s.index := by
          have ge : s.index ≤ s.count := by
            unfold Cursor.count
            split <;> omega
          omega
        split at ran
        · cases ran
          simp [recordTarget, bound]
        · split at ran
          · cases ran
            simp [recordTarget, bound]
          · rename_i req ok
            cases ran
            have nextBound : req = .nextFile → n + 1 < total := by
              intro isNext
              rw [isNext] at ok
              exact (next_iff.mp ok).1
            rw [current.2]
            cases req <;>
              simp [release, recordTarget, Cursor.count, List.range_succ, current.1, bound]
            simpa [current.1] using nextBound rfl

theorem Path.prefixIds (path : Path total mode s ids) :
    s.index < total ∧ ids = List.range s.count := by
  induction path with
  | start pos => exact ⟨pos, rfl⟩
  | next _ ran ih => exact preserve ih.1 ih.2 ran

theorem completed_duplicate (path : Path total mode s ids) (done : k ∈ ids) :
    step total mode s (.report k sp tr) = some (s, .duplicate) := by
  rw [path.prefixIds.2, List.mem_range] at done
  have before : k ≤ s.index := by
    unfold Cursor.count at done
    split at done <;> omega
  simp [step, before, done]

theorem expired_current (expired : s.phase = .expired) :
    step total mode s (.report s.index sp tr) = some (s, .late) := by
  simp [step, Cursor.count, expired]


-- Connect the multi-target cursor directly to the queue proof for one
-- completed report. Interruptions inside that queue never reach a release.
theorem report_iff (live : s.phase = .analyzing) (warnings : List Nat) :
    step total mode s (.report s.index sp tr) = some (t, .accepted) ↔
      ∃ request, t = release s.index tr request ∧
        Reached (input total mode s.index sp tr warnings) (.released request)
          warnings (List.range warnings.length) := by
  simp only [fifo_release, step, Cursor.count, live, Nat.lt_irrefl, ite_false]
  cases ok : handoff (input total mode s.index sp tr) with
  | error err => simp
  | ok request => simp [eq_comm]

theorem rejection_preserves (ran : step total mode s a = some (t, reply))
    (no : reply ≠ .accepted) : t = s := by
  cases a <;> simp only [step] at ran
  all_goals
    repeat' split at ran
    all_goals cases ran <;> first | rfl | contradiction


end HoiminOracle.AnalysisDiagnostics.Scan
