import HoiminOracle.EnvironmentReachability
import HoiminOracle.EnvironmentReport

namespace HoiminOracle.EnvironmentDisposal.Orphan

open Batch

-- A registered task can disappear without invoking its publication
-- callback. Keep the ordinary retry machine for ownership only. For this
-- projection a disappearance consumes the same authority as a rejection
-- before launch, or a lost receipt after launch. Neither is a Rust report.
structure Model (n : Nat) where
  retry : Retry.Model n := {}
  gone : Fin n → Bool := fun _ => false

inductive Event (n : Nat) where
  | normal (event : Retry.Event n)
  | disappear (id : Fin n) (launched : Bool)
  deriving DecidableEq, Repr

variable {n : Nat}

def encode : Event n → Retry.Event n
  | .normal e => e
  | .disappear i false => .batch (.reject i)
  | .disappear i true => .batch (.loseReceipt i)

def advance (s : Model n) (e : Event n) : Option (Model n) :=
  (Retry.advance s.retry (encode e)).map fun t => {
    retry := t
    gone := match e with
      | .normal _ => s.gone
      | .disappear i _ => fun j => j == i || s.gone j }

def play (s : Model n) : List (Event n) → Option (Model n)
  | [] => some s
  | e :: es => (advance s e).bind fun t => play t es

def log (es : List (Event n)) := Retry.commands (es.map encode)

def Sound (s : Model n) : Prop :=
  ∀ i, s.gone i → s.retry.pool.slots i = .rejected ∨ s.retry.pool.slots i = .lost

-- The map visible to errors() retains AwaitingReceipt. It has no new
-- terminal error, even when this task can never publish a receipt.
def raw (s : Model n) : Registry n :=
  let slot (i : Fin n) : State :=
    if s.gone i then
      if s.retry.pool.slots i == .lost then .running else .registered
    else s.retry.pool.slots i
  { s.retry.pool with slots := slot }

def issue (s : Model n) (i : Fin n) := snapshot (raw s) i

variable {s t u : Model n} {e : Event n} {es : List (Event n)} {i : Fin n}

theorem refines (h : play s es = some t) :
    Retry.run s.retry (es.map encode) = some t.retry := by
  induction es generalizing s with
  | nil => obtain rfl := Option.some.inj h; rfl
  | cons e es ih =>
    obtain ⟨_, head, tail⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨_, moved, rfl⟩ := Option.map_eq_some_iff.mp head
    simp only [List.map_cons, Retry.run, moved, Option.bind_some]
    exact ih tail

theorem projects (h : play s es = some t) :
    execute s.retry.pool (log es) = some t.retry.pool :=
  Retry.refines (refines h)

theorem history (h : play s es = some t) (i : Fin n) :
    t.gone i ↔ s.gone i ∨ ∃ launched, Event.disappear i launched ∈ es := by
  induction es generalizing s with
  | nil => obtain rfl := Option.some.inj h; simp
  | cons e es ih =>
    obtain ⟨_, head, tail⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp head
    rw [ih tail]
    cases e <;> simp <;> grind

private theorem stays (h : play s es = some t)
    (prior : s.retry.pool.slots i = .rejected ∨ s.retry.pool.slots i = .lost) :
    t.retry.pool.slots i = s.retry.pool.slots i := by
  rw [projection (projects h)]
  rcases prior with r | r
  · rw [r, rejected_stable]
  · rw [r, lost_stable]

private theorem consumes {launched : Bool}
    (head : advance s (.disappear i launched) = some t) :
    s.retry.pool.slots i = (if launched then .running else .registered) ∧
    t.retry.pool.slots i = (if launched then .lost else .rejected) := by
  have one := projects (s := s) (t := t) (es := [.disappear i launched]) (by simp [play, head])
  have eq := projection one i
  cases launched <;>
    simp [log, Retry.commands, encode, execute, next, enabled] at one <;>
    simp [log, Retry.commands, encode, Batch.project, run, one.1, step] at eq ⊢ <;> exact eq

private theorem preserve (valid : Sound s) (h : advance s e = some t) : Sound t := by
  intro i gone
  have one : play s [e] = some t := by simp [play, h]
  rcases (history one i).mp gone with old | ⟨launched, mem⟩
  · rw [stays one (valid i old)]
    exact valid i old
  · obtain rfl := List.mem_singleton.mp mem
    rw [(consumes h).2]
    cases launched <;> simp

theorem sound (valid : Sound s) (h : play s es = some t) : Sound t := by
  induction es generalizing s with
  | nil => obtain rfl := Option.some.inj h; exact valid
  | cons _ _ ih =>
    obtain ⟨_, head, tail⟩ := Option.bind_eq_some_iff.mp h
    exact ih (preserve valid head) tail

theorem reachable (path : play {} es = some t) : Sound t :=
  sound (by simp [Sound]) path

theorem unchanged (valid : Sound s) (h : advance s (.disappear i b) = some t) :
    (raw s).slots i = (raw t).slots i ∧ issue s i = some .awaitingReceipt ∧
      issue t i = some .awaitingReceipt := by
  obtain ⟨before, after⟩ := consumes h
  have gone := (history (s := s) (t := t) (es := [.disappear i b]) (by simp [play, h]) i).mpr
    (.inr ⟨b, by simp⟩)
  have fresh : s.gone i = false := by
    have old := valid i
    cases b <;> simp at before <;> grind
  cases b <;> simp [raw, issue, snapshot, fresh, gone, before, after, observe]

theorem visible (s : Model n) (i : Fin n) :
    issue s i = if s.gone i then some .awaitingReceipt else snapshot s.retry.pool i := by
  cases h : s.gone i <;> simp [issue, raw, snapshot, h]
  split <;> rfl

theorem waiting (s : Model n) (i : Fin n) :
    issue s i = some .awaitingReceipt ↔
      s.gone i ∨ s.retry.pool.slots i = .registered ∨ s.retry.pool.slots i = .running := by
  rw [visible]
  cases h : s.gone i <;> simp [awaiting_iff]

theorem live (valid : Sound s) :
    busy s.retry.pool ↔ ∃ i, issue s i = some .awaitingReceipt ∧ s.gone i = false := by
  rw [busy_iff_awaiting]
  simp only [awaiting_iff, waiting]
  constructor
  · rintro ⟨i, h⟩
    have prev := valid i
    exact ⟨i, .inr h, by grind⟩
  · rintro ⟨i, h, now⟩
    exact ⟨i, h.resolve_left (by simp [now])⟩

theorem deferred (valid : Sound s) (i : Fin n) :
    issue s i = some .deferred ↔ s.retry.pool.slots i = .owed := by
  have prior := valid i
  rw [visible]
  cases h : s.gone i
  · cases eq : s.retry.pool.slots i <;> simp [snapshot, eq, observe]
    rename_i o
    rcases o with ⟨t, c⟩
    cases t <;> cases c <;> simp <;> split <;> simp
  · simp; grind

theorem pending_iff (valid : Sound s) :
    pending s.retry.pool ↔ ∃ i, issue s i = some .deferred := by
  simp [pending, List.mem_finRange, deferred valid]

theorem grant (valid : Sound s) (funded : Bool) :
    (advance s (.normal (.batch (.submit funded)))).isSome ↔
    Retry.intact s.retry ∧ s.retry.pool.owner = .ready ∧ quiet s.retry.pool ∧ funded ∧
      (∀ i, issue s i = some .awaitingReceipt → s.gone i) ∧
      ∃ i, issue s i = some .deferred := by
  have idle : busy s.retry.pool = false ↔
      ∀ i, issue s i = some .awaitingReceipt → s.gone i := by
    rw [← Bool.not_eq_true, live valid]
    simp
  simp only [advance, encode, Option.isSome_map, Retry.submit_iff, idle, pending_iff valid]

theorem after_loss (valid : Sound s) (h : play s es = some t) (lost : s.gone i) :
    t.gone i ∧ issue t i = some .awaitingReceipt ∧
    registrations i s.retry.pool (log es) = 0 ∧ (log es).count (.launch i) = 0 := by
  have gone := (history h i).mpr (.inl lost)
  have path := projects h
  have eq := stays h (valid i lost)
  have launch := starts path i
  rw [eq] at launch
  refine ⟨gone, by simp [visible, gone], ?_, by omega⟩
  have never : ∀ {p q : Registry n} {cs : List (Command n)}, execute p cs = some q →
      (p.slots i = .rejected ∨ p.slots i = .lost) → .cutoff i ∉ cs := by
    intro p q cs hp initial
    induction cs generalizing p with
    | nil => simp
    | cons c cs ih =>
      obtain ⟨v, first, rest⟩ := Option.bind_eq_some_iff.mp hp
      have one : execute p [c] = some v := by simp [execute, first]
      have nextState : v.slots i = .rejected ∨ v.slots i = .lost := by
        rcases initial with bad | gone
        · exact .inl (rejected_suffix one i bad).1
        · exact .inr (missing_persists one i gone)
      have tail := ih rest nextState
      have notCutoff : Command.cutoff i ≠ c := by
        rintro rfl
        simp [next, enabled] at first
        grind
      exact List.not_mem_cons_of_ne_of_not_mem notCutoff tail
  have count := registration_balance path i
  rw [eq, List.count_eq_zero.mpr (never path (valid i lost))] at count
  omega

private theorem final_slot {b : Bool} (h : play s es = some t)
    (mem : Event.disappear i b ∈ es) :
    t.retry.pool.slots i = (if b then .lost else .rejected) := by
  induction es generalizing s with
  | nil => contradiction
  | cons e es ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    rcases List.mem_cons.mp mem with rfl | later
    · have slot := (consumes first).2
      rw [stays rest (by rw [slot]; split <;> simp), slot]
    · exact ih rest later

-- The same report can correspond to either launch count. Only the
-- observed position of the interruption distinguishes them.
theorem accounting (h : play {} es = some t) (lost : t.gone i) :
    issue t i = some .awaitingReceipt ∧
    registrations i {} (log es) = (log es).count (.cutoff i) + 1 ∧
    ∀ b : Bool, Event.disappear i b ∈ es ↔ (log es).count (.launch i) = b.toNat := by
  have path := projects h
  have count := starts path i
  have credit := registration_balance path i
  obtain ⟨b, mem⟩ := ((history h i).mp lost).resolve_left (by simp)
  have atEnd := final_slot h mem
  have events : ∀ c, Event.disappear i c ∈ es ↔ c = b := by
    intro c
    constructor
    · intro other
      have endEq := final_slot h other
      cases b <;> cases c <;> grind
    · rintro rfl; exact mem
  refine ⟨by simp [visible, lost], ?_, fun c => ?_⟩
  · cases b <;> simp [atEnd, Batch.held] at credit <;> exact credit
  · rw [events]
    cases b <;> cases c <;> simp [atEnd, started] at count ⊢ <;> omega

theorem payload (valid : Sound s) (h : play s es = some t) (lost : s.gone i)
    {name : Fin n → String} (unique : Report.Distinct name) (value : Issue) :
    (name i, value) ∈ Report.collect name (raw t) ↔ value = .awaitingReceipt := by
  have report := (after_loss valid h lost).2.1
  rw [Report.contains_iff]
  constructor
  · rintro ⟨j, eq, observed⟩
    obtain rfl := unique j i eq
    exact Option.some.inj (observed.symm.trans report)
  · rintro rfl
    exact ⟨i, rfl, report⟩

-- Losing the first task changes the grant decision for a deferred peer
-- without changing either reported issue.
private def pair : List (Event 2) :=
  [.normal (.batch .acquire), .normal (.batch .reap), .normal (.batch .drain),
   .normal (.batch (.submit true)), .normal (.batch .leave), .normal (.batch (.cutoff 1)),
   .normal (.batch .acquire)]

private def heldPair := (play {} pair).getD {}
private def missing := (advance heldPair (.disappear 0 false)).getD {}
private def retryPeer := (advance missing (.normal (.batch (.submit true)))).getD {}

theorem identical_reports :
    play {} pair = some heldPair ∧ advance heldPair (.disappear 0 false) = some missing ∧
    (∀ i, issue heldPair i = issue missing i) ∧
    busy heldPair.retry.pool ∧ busy missing.retry.pool = false ∧
    advance heldPair (.normal (.batch (.submit true))) = none ∧
    advance missing (.normal (.batch (.submit true))) = some retryPeer ∧
    issue retryPeer 0 = some .awaitingReceipt ∧ retryPeer.gone 0 ∧
    issue retryPeer 1 = some .awaitingReceipt ∧ retryPeer.gone 1 = false := by
  refine ⟨rfl, rfl, ?_, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  intro i
  rcases i with ⟨_ | _ | i, lt⟩
  · rfl
  · rfl
  · omega

end HoiminOracle.EnvironmentDisposal.Orphan
