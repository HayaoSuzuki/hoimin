import HoiminOracle.DatabaseIsolationModel
import HoiminOracle.ManagedEnvironmentPool

namespace HoiminOracle.ManagedEnvironment.Isolation

open DatabaseIsolation (Cell initial replace)

-- A private cell is virtual until creation succeeds. Only the seeded
-- event of a reset restores it. Destruction retires it for local reads
-- independently of whether the external service confirms removal.
def aligned (s : Slot) (c : Cell) : Prop :=
  match s with
  | .unused | .creating | .ready => c = initial
  | .dirty | .resetting => c.phase = .dirty
  | .running => c.phase = .reading c.row
  | .retired | .destroying | .done | .leaked => c.phase = .retired

def change (c : Cell) (writer : Nat) : Event → Option Cell
  | .seeded => if c.phase = .dirty then DatabaseIsolation.next c .restore else some c
  | .launch => DatabaseIsolation.next c (.start writer)
  | .pass | .kill | .outOfMemory | .processLimit => DatabaseIsolation.next c .finish
  | .timeout => DatabaseIsolation.next c .timeout
  | .failed => DatabaseIsolation.next c .fail
  | .reaped | .destroy => DatabaseIsolation.next c .cancel
  | _ => some c

variable {s t : Slot} {c d : Cell} {e : Event} {es : List Event} {g : Gate}

theorem corresponds (valid : aligned s c) (move : step g s e = some t) (writer : Nat) :
    ∃ d, change c writer e = some d ∧ aligned t d := by
  unfold step at move
  split at move <;> simp at move <;> subst t <;>
    simp [aligned] at valid <;>
    simp [change, DatabaseIsolation.next, valid, initial, aligned]

-- The public probe commits before sleeping on timeout. Labels identify
-- commands, not workers. They need not be assigned in completion order.
structure Receipt where
  writer : Nat
  before : Nat
  after : Nat
  deriving Repr, DecidableEq

def clean (writer : Nat) : Receipt := ⟨writer, 0, writer⟩

def read (c : Cell) (writer : Nat) (d : Cell) : Receipt := ⟨writer, c.row, d.row⟩

theorem observed (valid : aligned s c) (move : step g s .launch = some t)
    (writer : Nat) (commit : change c writer .launch = some d) :
    read c writer d = clean writer := by
  have ready : s = .ready := by cases s <;> cases g <;> simp [step] at move ⊢
  subst s
  change c = initial at valid
  subst c
  simp [change, initial, DatabaseIsolation.next] at commit
  subst d
  rfl

-- Interleaved updates on other workers preserve this readback even
-- when they complete, reset and commit again before the reader runs.
theorem readback (p : DatabaseIsolation.Pool) (i writer code : Nat)
    (updates : List (Nat × Cell)) (privateCells : ∀ u ∈ updates, u.1 ≠ i)
    (valid : aligned s (p i)) (move : step g s .launch = some t)
    (commit : change (p i) writer .launch = some d) :
    let after := updates.foldl (fun q u => replace q u.1 u.2) (replace p i d)
    read (p i) writer (after i) = clean writer ∧
    DatabaseIsolation.verdict writer (p i).row (after i).row code =
      DatabaseIsolation.classify code := by
  dsimp only
  rw [DatabaseIsolation.frame i _ _ privateCells]
  have eq := observed valid move writer commit
  simp only [read, clean, Receipt.mk.injEq] at eq
  simp [replace, DatabaseIsolation.verdict, DatabaseIsolation.probeCode, read, clean, eq]

-- Consume exactly one writer label for each launch, including writes
-- before a timeout. No preparation step or destroy consumes a label.
def replay (c : Cell) (writers : List Nat) : List Event → Option (Cell × List Receipt)
  | [] => if writers.isEmpty then some (c, []) else none
  | e :: es => do
    let d ← change c (writers.headD 0) e
    if e = .launch then
      let writer :: rest := writers | none
      let (last, rows) ← replay d rest es
      return (last, read c writer d :: rows)
    else replay d writers es

theorem exact_receipts (path : Trace s es t) (valid : aligned s c) (writers : List Nat) :
    ∃ d, aligned t d ∧ replay c writers es =
      if writers.length = es.count .launch then some (d, writers.map clean) else none := by
  induction path generalizing c writers with
  | nil =>
    refine ⟨c, valid, ?_⟩
    cases writers <;> simp [replay]
  | @cons s u t g e es move _ ih =>
    obtain ⟨d, commit, synced⟩ := corresponds valid move (writers.headD 0)
    by_cases launch : e = .launch
    · subst e
      obtain ⟨last, ok, tail⟩ := ih synced writers.tail
      refine ⟨last, ok, ?_⟩
      cases writers with
      | nil => rw [replay, commit]; simp
      | cons w ws =>
        have matchRow := observed valid move w commit
        simp only [List.tail_cons] at tail
        rw [replay, commit]
        by_cases enough : ws.length = es.count .launch <;> simp [tail, matchRow, enough]
    · obtain ⟨last, ok, tail⟩ := ih synced writers
      refine ⟨last, ok, ?_⟩
      rw [replay, commit]
      simpa [launch, List.count_cons] using tail

theorem per_worker {n : Nat} {cs : List Pool.Command} {p : Pool.State}
    (path : Pool.run n {} cs = some p) (i : Nat) (writers : List Nat) :
    ∃ d, aligned (p.slots i) d ∧ replay initial writers (Pool.project i cs) =
      if writers.length = (Pool.project i cs).count .launch then
        some (d, writers.map clean) else none :=
  exact_receipts (Pool.projection path i) rfl writers

theorem receipt_count (path : Trace s es t) (valid : aligned s c) (writers : List Nat) :
    (replay c writers es).isSome ↔ writers.length = es.count .launch := by
  obtain ⟨_, _, eq⟩ := exact_receipts path valid writers
  rw [eq]
  split <;> simp_all

-- Number the fixture's writes by candidate, starting with the baseline.
-- The worker histories assign the labels. Their runtime interleaving is
-- irrelevant once each cell is private and restored before launch.
def receipts (first : Nat) : List (List Event) → Option (List Receipt)
  | [] => some []
  | events :: rest => do
    let count := events.count .launch
    let (_, rows) ← replay initial (List.range' first count) events
    let more ← receipts (first + count) rest
    return rows ++ more

theorem complete {groups : List (List Event)}
    (accepted : ∀ events ∈ groups, ∃ last, Trace .unused events last) (first : Nat) :
    receipts first groups =
      some ((List.range' first (groups.flatten.count .launch)).map clean) := by
  induction groups generalizing first with
  | nil => simp [receipts]
  | cons events rest ih =>
    obtain ⟨last, path⟩ := accepted events (by simp)
    obtain ⟨_, _, result⟩ := exact_receipts path (c := initial) rfl
      (List.range' first (events.count .launch))
    rw [ite_eq_left (by simp)] at result
    have tail := ih (fun es mem => accepted es (by simp [mem])) (first + events.count .launch)
    simp [receipts, result, tail, ← List.map_append]

-- A successful hook is a promise from the project. Keeping a timed-out
-- writer's row while marking the cell ready invalidates that promise.
theorem stale_timeout :
    let running : Cell := ⟨.reading 1, 1⟩
    let dirty : Cell := ⟨.dirty, 1⟩
    let stale : Cell := ⟨.ready, dirty.row⟩
    let written : Cell := ⟨.reading 2, 2⟩
    change running 1 .timeout = some dirty ∧
    change dirty 2 .reset = some dirty ∧ change dirty 2 .seeded = some initial ∧
    change stale 2 .launch = some written ∧ read stale 2 written ≠ clean 2 ∧
    DatabaseIsolation.verdict 2 stale.row written.row 0 ≠ DatabaseIsolation.classify 0 := by
  decide

-- Even with a good seed the intervening write must target another
-- resource. Names in this example represent physical cells.
theorem aliased_peer :
    let ours : Cell := ⟨.reading 2, 2⟩
    let peer : Cell := ⟨.reading 3, 3⟩
    let after := replace (replace (fun _ => initial) 0 ours) 0 peer
    change initial 2 .launch = some ours ∧ change initial 3 .launch = some peer ∧
    read initial 2 (after 0) ≠ clean 2 ∧
    DatabaseIsolation.verdict 2 initial.row (after 0).row 0 ≠ DatabaseIsolation.classify 0 := by
  decide

end HoiminOracle.ManagedEnvironment.Isolation
