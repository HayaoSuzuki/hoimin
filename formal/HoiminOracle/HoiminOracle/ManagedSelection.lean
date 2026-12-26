import HoiminOracle.ManagedEnvironmentPreflight

namespace HoiminOracle.ManagedEnvironment.ManagedSelection

open Preflight

inductive Name where
  | plain | database | queue | missing
  deriving DecidableEq, Repr

inductive Phase where
  | planning | planned | verified | loaded | copied | validated | published | admitted | rejected | active | closing | closed
  deriving DecidableEq, Repr

inductive File where
  | project | hook | seed
  deriving DecidableEq, Repr

structure Changes where
  project : Bool := false
  hook : Bool := false
  seed : Bool := false
  deriving DecidableEq, Repr

def toggle (v : Changes) : File → Changes
  | .project => { v with project := !v.project }
  | .hook => { v with hook := !v.hook }
  | .seed => { v with seed := !v.seed }

def digest (changed : Bool) : String := if changed then "new" else "old"

def records (v : Changes) : Inputs.Records :=
  [("hook.py", digest v.hook), project (digest v.project), ("seed.sql", digest v.seed)]

def snapshot (v : Changes) : Snapshot :=
  { entries := records v, required := (records {}).map Prod.fst }

def selector : Name → Option String
  | .plain => none
  | .database => some "database"
  | .queue => some "queue"
  | .missing => some "missing"

def read (v : Changes) : ReadProject := fun n =>
  if n == "database" || n == "queue" then some (digest v.project, records v) else none

def binding (n : Name) : Binding := ⟨(selector n).getD "", digest false, records {}⟩

def verify (n : Name) (v : Changes) : Bool :=
  verifyEnvironment (read v) (if n == .plain then .plain else .managed (binding n))

def load (n : Name) (p : Bool) : Bool :=
  n == .plain || reload (records {}) (some (digest p))

def check (n : Name) (v copy : Changes) : Bool :=
  n == .plain || preflight (records {}) (some (records v)) (snapshot copy)

structure State where
  phase : Phase := .planning
  name : Name := .plain
  conflict : Bool := false
  changed : Changes := {}
  verified : Changes := {}
  projectAtReload : Bool := false
  copied : Changes := {}
  live : Changes := {}
  publication : Changes := {}
  reserved : Bool := false
  reaped : Bool := false
  output : Bool := false
  submitted : Bool := false

inductive Command where
  | plan (name : Name) | conflict | change (file : File)
  | verify | reload | capture | preflight | publish | originals | cancelCopy | reserve | close | reap | drain | dispose
  deriving DecidableEq, Repr

def next (s : State) : Command → Option State
  | .plan n => if s.phase = .planning then
      some { s with name := n, phase := if (selectEnvironment (read {}) (selector n)).isSome
        then .planned else .rejected } else none
  | .conflict => if s.phase = .planning then
      some { s with
        name := .database, conflict := true,
        phase := if consistent 0 [1,0] then .planned else .rejected } else none
  | .change f =>
    if s.phase = .planned ∨ s.phase = .verified ∨ s.phase = .loaded ∨
        s.phase = .copied ∨ s.phase = .validated ∨ s.phase = .published
    then some { s with changed := toggle s.changed f } else none
  | .verify => if s.phase = .planned then
      some { s with
        verified := s.changed,
        phase := if verify s.name s.changed then .verified else .rejected } else none
  | .reload => if s.phase = .verified then
      some { s with
        projectAtReload := s.changed.project,
        phase := if load s.name s.changed.project then .loaded else .rejected } else none
  | .capture => if s.phase = .loaded then
      some { s with copied := s.changed, phase := .copied } else none
  | .preflight => if s.phase = .copied then
      some { s with
        live := s.changed
        phase := if check s.name s.changed s.copied then .validated else .rejected }
    else none
  | .publish => if s.phase = .validated then
      some { s with
        publication := s.changed
        phase := if s.changed = s.copied then .published else .rejected }
    else none
  | .originals => if s.phase = .published then
      some { s with phase := if s.changed = s.copied then .admitted else .rejected }
    else none
  | .cancelCopy => if s.phase = .published then some { s with phase := .closing }
    else none
  | .reserve => if s.phase = .admitted ∧ s.name ≠ .plain then
      some { s with phase := .active, reserved := true } else none
  | .close => if s.phase = .admitted ∨ s.phase = .active then
      some { s with phase := .closing } else none
  | .reap => if s.phase = .closing ∧ !s.reaped then some { s with reaped := true } else none
  | .drain => if s.phase = .closing ∧ !s.output then some { s with output := true } else none
  | .dispose => if s.phase = .closing ∧ s.reaped ∧ s.output then
      some { s with phase := .closed, submitted := s.reserved } else none

-- The project is observed separately at reload. The working copy and
-- live inputs are independent observations even when they later agree.
def Evidence (s : State) : Prop :=
  match s.phase with
  | .planning | .planned | .rejected => True
  | .verified => verify s.name s.verified
  | .loaded | .copied => verify s.name s.verified ∧ load s.name s.projectAtReload
  | .validated =>
    verify s.name s.verified ∧ load s.name s.projectAtReload ∧ check s.name s.live s.copied
  | .published | .closing | .closed =>
    verify s.name s.verified ∧ load s.name s.projectAtReload ∧ check s.name s.live s.copied ∧
      s.publication = s.copied
  | .admitted | .active =>
    verify s.name s.verified ∧ load s.name s.projectAtReload ∧ check s.name s.live s.copied ∧
      s.publication = s.copied ∧ s.changed = s.copied

theorem preserve {s t : State} {c : Command} (ok : Evidence s) (h : next s c = some t) :
    Evidence t := by
  cases c <;> simp only [next] at h <;> split at h <;> try contradiction
  all_goals
    rename_i cond
    try split at h <;> cases Option.some.inj h <;> simp_all [Evidence]
  all_goals
    cases Option.some.inj h
    simp only [Evidence] at ok ⊢
    first
    | rcases cond with a | a | a | a | a | a <;> simp [a] at ok ⊢ <;> assumption
    | rcases cond with a | a <;> simp [a] at ok ⊢ <;> grind
    | simp [cond.1] at ok ⊢ <;> assumption
    | simp [cond] at ok ⊢ <;> assumption

inductive Reachable : State → Prop where
  | initial : Reachable {}
  | step {s t : State} {c : Command} : Reachable s → next s c = some t → Reachable t

theorem evidence {s : State} (h : Reachable s) : Evidence s := by
  induction h with
  | initial => trivial
  | step _ moved ih => exact preserve ih moved

-- Even a plain run must pass the post-materialization comparison.
theorem publication_iff {s : State} (h : s.phase = .validated) :
    next s .publish = some { s with phase := .published, publication := s.changed } ↔
      s.changed = s.copied := by
  by_cases same : s.changed = s.copied <;> simp [next, h, same]

theorem originals_iff {s : State} (h : s.phase = .published) :
    next s .originals = some { s with phase := .admitted } ↔ s.changed = s.copied := by
  by_cases same : s.changed = s.copied <;> simp [next, h, same]

theorem admitted_originals {s : State} (h : Reachable s) (a : s.phase = .admitted) :
    s.publication = s.copied ∧ s.changed = s.copied := by
  have ok := evidence h
  simp [Evidence, a] at ok
  exact ok.2.2.2

theorem reservation {s t : State} (h : Reachable s) (step : next s .reserve = some t) :
    first (binding s.name) (read s.verified) (some (digest s.projectAtReload))
      (some (records s.live)) (snapshot s.copied) (some (snapshot s.publication).toContents)
        (some (snapshot s.changed).toContents) false =
        some .creating ∧ t.reserved := by
  have ok := evidence h
  simp only [next] at step
  split at step
  · rename_i guard
    cases Option.some.inj step
    simp [Evidence, guard.1, verify, load, check, guard.2] at ok
    simp only [first, ok.1, show (binding s.name).inputs = records {} from rfl, ok.2.1, ok.2.2.1,
      ok.2.2.2.1, ok.2.2.2.2, decide_true]
    exact ⟨rfl, trivial⟩
  · contradiction

theorem rejected_terminal (s : State) (h : s.phase = .rejected) (c : Command) :
    next s c = none := by
  cases c <;> simp [next, h]

theorem disposal_iff (s : State) : (next s .dispose).isSome ↔
    s.phase = .closing ∧ s.reaped ∧ s.output := by
  simp [next]

theorem disposal_count {s t : State} (h : next s .dispose = some t) :
    t.submitted = s.reserved ∧ ∀ c, next t c = none := by
  simp only [next] at h
  split at h
  · cases Option.some.inj h
    exact ⟨rfl, fun c => by cases c <;> simp [next]⟩
  · contradiction

private theorem records_clean (v : Changes) : records v = records {} → v = {} := by
  obtain ⟨p,h,s⟩ := v
  cases p <;> cases h <;> cases s <;> decide

private theorem snapshot_clean (v : Changes) : copied (records {}) (snapshot v) → v = {} := by
  obtain ⟨p,h,s⟩ := v
  cases p <;> cases h <;> cases s <;> decide

theorem observed_clean {s t : State} (h : Reachable s) (step : next s .reserve = some t) :
    (s.name = .database ∨ s.name = .queue) ∧ s.verified = {} ∧ s.projectAtReload = false ∧
      s.copied = {} ∧ s.live = {} ∧ s.publication = {} ∧ s.changed = {} := by
  have ok := evidence h
  simp only [next] at step
  split at step
  · rename_i g
    simp [Evidence, g.1, verify, load, check, g.2, verify_iff_bound, preflight] at ok
    obtain ⟨verified, loaded, ⟨live, copy⟩, published, originals⟩ := ok
    have name : s.name = .database ∨ s.name = .queue := by
      cases hn : s.name <;> simp [hn, read, binding, selector] at verified g ⊢
    have saved : records s.verified = records {} := by
      rcases name with hn | hn <;> simp [hn, read, binding, selector] at verified <;> exact verified.2
    have p : s.projectAtReload = false := by
      cases hp : s.projectAtReload
      · rfl
      · rw [hp] at loaded
        exact absurd loaded (by decide)
    have savedCopy := snapshot_clean _ copy
    exact ⟨name, records_clean _ saved, p, savedCopy, records_clean _ live,
      published.trans savedCopy, originals.trans savedCopy⟩
  · contradiction

-- Counting commands separately from the Boolean state rules out
-- silently overwriting a previous reservation or submitting it twice.
def Ownership (s : State) : Prop :=
  match s.phase with
  | .active => s.reserved ∧ s.name ≠ .plain ∧ !s.submitted
  | .closing => (s.reserved → s.name ≠ .plain) ∧ !s.submitted
  | .closed => (s.reserved → s.name ≠ .plain) ∧ s.submitted = s.reserved ∧ s.reaped ∧ s.output
  | _ => !s.reserved ∧ !s.submitted

theorem ownership_step {s t : State} {c : Command} (ok : Ownership s) (h : next s c = some t) :
    Ownership t ∧ t.reserved.toNat = s.reserved.toNat + (if c = .reserve then 1 else 0) := by
  cases c <;> simp only [next] at h <;> split at h <;> try contradiction
  all_goals
    rename_i cond
    try split at h <;> cases Option.some.inj h <;> simp_all [Ownership]
  all_goals
    cases Option.some.inj h
    first
    | rcases cond with a | a | a | a | a | a <;> simp_all [Ownership]
    | rcases cond with a | a <;> simp_all [Ownership]
    | simp [Ownership, cond.1] at ok ⊢ <;> simp_all
    | simp_all [Ownership]

def run (s : State) : List Command → Option State
  | [] => some s
  | c :: cs => (next s c).bind fun t => run t cs

theorem run_reachable {s t : State} {cs : List Command}
    (start : Reachable s) (path : run s cs = some t) : Reachable t := by
  induction cs generalizing s with
  | nil => simp [run] at path; exact path ▸ start
  | cons c cs ih =>
    cases h : next s c with
    | none => simp [run, h] at path
    | some u => exact ih (.step start h) (by simpa [run, h] using path)

theorem accounting {s t : State} {cs : List Command}
    (ok : Ownership s) (path : run s cs = some t) :
    Ownership t ∧ t.reserved.toNat = s.reserved.toNat + cs.count .reserve := by
  induction cs generalizing s with
  | nil => simp [run] at path; subst t; simp [ok]
  | cons c cs ih =>
    cases h : next s c with
    | none => simp [run, h] at path
    | some u =>
      obtain ⟨own, count⟩ := ownership_step ok h
      obtain ⟨fin, total⟩ := ih own (by simpa [run, h] using path)
      exact ⟨fin, by simp [total, count, List.count_cons]; omega⟩

theorem closed_count {t : State} {cs : List Command} (path : run {} cs = some t)
    (closed : t.phase = .closed) :
    t.submitted.toNat = cs.count .reserve ∧ cs.count .reserve ≤ 1 ∧
      (t.name = .plain → cs.count .reserve = 0) ∧ t.reaped ∧ t.output := by
  obtain ⟨own, count⟩ := accounting (by simp [Ownership]) path
  simp [Ownership, closed] at own
  simp at count
  cases h : t.reserved <;> simp_all <;> omega

end HoiminOracle.ManagedEnvironment.ManagedSelection
