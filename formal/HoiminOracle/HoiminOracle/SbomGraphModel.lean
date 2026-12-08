namespace HoiminOracle.SbomGraph

structure Row where
  ref : String
  edges : List String
  deriving DecidableEq, Repr

def outgoing (ref : String) : List Row → List String
  | [] => []
  | row :: rest => if row.ref = ref then row.edges else outgoing ref rest

inductive Reachable (rows : List Row) (root : String) : String → Prop
  | start : Reachable rows root root
  | follow {src dst : String} : Reachable rows root src → dst ∈ outgoing src rows → Reachable rows root dst

structure Work where
  pending : List String
  seen : List String
  deriving DecidableEq, Repr

/-- The head represents the end of Python's stack. A vertex is expanded only
the first time it is popped, so cycles can add duplicate pending entries. -/
def step (rows : List Row) (work : Work) : Work :=
  match work.pending with
  | [] => work
  | ref :: rest =>
    if ref ∈ work.seen then ⟨rest, work.seen⟩
    else ⟨(outgoing ref rows).reverse ++ rest, ref :: work.seen⟩

def remainingEdges (seen : List String) : List Row → Nat
  | [] => 0
  | row :: rest => (if row.ref ∈ seen then 0 else row.edges.length) + remainingEdges seen rest

def potential (rows : List Row) (work : Work) : Nat :=
  work.pending.length + remainingEdges work.seen rows

private theorem expand_cost_le (rows : List Row) (seen : List String) (ref : String)
    (fresh : ref ∉ seen) :
    remainingEdges (ref :: seen) rows + (outgoing ref rows).length ≤ remainingEdges seen rows := by
  induction rows with
  | nil => simp [remainingEdges, outgoing]
  | cons row rest ih =>
    by_cases same : row.ref = ref
    · simp [remainingEdges, outgoing, same, fresh]
      omega
    · simp [remainingEdges, outgoing, same, List.mem_cons]
      omega

theorem step_decreases (rows : List Row) (work : Work) (pending : work.pending ≠ []) :
    potential rows (step rows work) < potential rows work := by
  obtain ⟨todo, seen⟩ := work
  cases todo with
  | nil => contradiction
  | cons ref rest =>
    by_cases visited : ref ∈ seen
    · simp [step, potential, visited]
    · have budget := expand_cost_le rows seen ref visited
      simp [step, potential, visited]
      omega

def run (rows : List Row) : Nat → Work → Work
  | 0, work => work
  | fuel + 1, work =>
    if work.pending.isEmpty then work else run rows fuel (step rows work)

theorem enough_fuel_exhausts_pending (rows : List Row) (fuel : Nat) (work : Work)
    (bound : potential rows work ≤ fuel) : (run rows fuel work).pending = [] := by
  induction fuel generalizing work with
  | zero =>
    simp only [potential, Nat.le_zero] at bound
    have empty : work.pending.length = 0 := by omega
    simpa [run] using List.length_eq_zero_iff.mp empty
  | succ fuel ih =>
    by_cases empty : work.pending = []
    · simp [run, empty]
    · have drop := step_decreases rows work empty
      have stepBound : potential rows (step rows work) ≤ fuel := by omega
      simpa [run, empty] using ih (step rows work) stepBound

private structure Invariant (rows : List Row) (root : String) (work : Work) : Prop where
  rootCovered : root ∈ work.seen ∨ root ∈ work.pending
  sound : ∀ ref, ref ∈ work.seen ∨ ref ∈ work.pending → Reachable rows root ref
  edgesCovered : ∀ src ∈ work.seen, ∀ dst ∈ outgoing src rows, dst ∈ work.seen ∨ dst ∈ work.pending

private theorem step_preserves (rows : List Row) (root : String) (work : Work)
    (before : Invariant rows root work) : Invariant rows root (step rows work) := by
  obtain ⟨todo, seen⟩ := work
  cases todo with
  | nil => exact before
  | cons ref rest =>
    by_cases visited : ref ∈ seen
    · simp only [step, visited, ↓reduceIte]
      have cover (node : String) (old : node ∈ seen ∨ node ∈ ref :: rest) : node ∈ seen ∨ node ∈ rest := by
        rcases old with held | pending
        · exact Or.inl held
        · rcases List.mem_cons.mp pending with rfl | held
          · exact Or.inl visited
          · exact Or.inr held
      refine ⟨cover root before.rootCovered, ?_, ?_⟩
      · intro node known
        exact before.sound node (known.imp_right (List.mem_cons_of_mem _))
      · intro src source dst edge
        exact cover dst (before.edgesCovered src source dst edge)
    · simp only [step, visited, ↓reduceIte]
      have cover (node : String) (old : node ∈ seen ∨ node ∈ ref :: rest) :
          node ∈ ref :: seen ∨ node ∈ (outgoing ref rows).reverse ++ rest := by
        rcases old with held | pending
        · exact Or.inl (List.mem_cons_of_mem _ held)
        · rcases List.mem_cons.mp pending with rfl | held
          · exact Or.inl (by simp)
          · exact Or.inr (List.mem_append.mpr (Or.inr held))
      refine ⟨cover root before.rootCovered, ?_, ?_⟩
      · intro node known
        rcases known with held | pending
        · rcases List.mem_cons.mp held with rfl | member
          · exact before.sound _ (Or.inr (by simp))
          · exact before.sound _ (Or.inl member)
        · rcases List.mem_append.mp pending with following | held
          · exact .follow (before.sound ref (Or.inr (by simp))) (by simpa using following)
          · exact before.sound _ (Or.inr (List.mem_cons_of_mem _ held))
      · intro src source dst edge
        rcases List.mem_cons.mp source with rfl | held
        · exact Or.inr (List.mem_append.mpr (Or.inl (by simpa using edge)))
        · exact cover dst (before.edgesCovered src held dst edge)

private theorem run_preserves (rows : List Row) (root : String) (fuel : Nat) (work : Work)
    (before : Invariant rows root work) : Invariant rows root (run rows fuel work) := by
  induction fuel generalizing work with
  | zero => exact before
  | succ fuel ih =>
    unfold run
    split
    · exact before
    · exact ih _ (step_preserves rows root work before)

def visit (rows : List Row) (root : String) : List String :=
  (run rows (potential rows ⟨[root], []⟩) ⟨[root], []⟩).seen

theorem initial_budget_is_one_plus_edge_count (rows : List Row) (root : String) :
    potential rows ⟨[root], []⟩ = 1 + (rows.map (fun row => row.edges.length)).sum := by
  have atStart : remainingEdges [] rows = (rows.map (fun row => row.edges.length)).sum := by
    induction rows with
    | nil => rfl
    | cons row rest ih => simp [remainingEdges, ih]
  simp [potential, atStart]

theorem visit_iff_reachable (rows : List Row) (root ref : String) :
    ref ∈ visit rows root ↔ Reachable rows root ref := by
  let initial : Work := ⟨[root], []⟩
  let fuel := potential rows initial
  have before : Invariant rows root initial := by
    refine ⟨by simp [initial], ?_, by simp [initial]⟩
    intro node present
    have same : node = root := by simpa [initial] using present
    subst node
    exact .start
  have after := run_preserves rows root fuel initial before
  have empty := enough_fuel_exhausts_pending rows fuel initial (Nat.le_refl _)
  constructor
  · intro found
    exact after.sound ref (Or.inl found)
  · intro reached
    induction reached with
    | start => simpa [visit, initial, fuel, empty] using after.rootCovered
    | follow _ edge ih => simpa [visit, initial, fuel, empty] using after.edgesCovered _ ih _ edge

structure Component where
  ref : String
  name : String
  version : String
  cargoIdentity : Bool := true
  nested : List String := []
  vendorOK : Bool := true

structure Graph where
  root : Component
  components : List Component
  rows : List Row

inductive Outcome
  | wrongRoot | emptyGraph | duplicateComponent | missingIdentity | duplicateRow
  | wrongNodes | badEdge | unreachable | wrongMember (member : String) | wrongVendorCount
  | badVendor | accepted
  deriving DecidableEq, Repr

def members := ["hoimin-budget-math", "hoimin-core", "hoimin-python"]

def sameRefs (left right : List String) : Bool := left.all right.contains && right.all left.contains

def validEdges (refs : List String) (row : Row) : Bool := decide row.edges.Nodup && row.edges.all refs.contains

/-- Nested components contribute their recursively collected references to
the uniqueness check. Only the root and top-level components are graph nodes. -/
def validate (document : Graph) (version : String) : Outcome :=
  let root := document.root
  let top := root :: document.components
  let refs := top.map Component.ref
  let rowRefs := document.rows.map Row.ref
  if root.name != "hoimin-cli" || root.version != version then .wrongRoot
  else if document.components.isEmpty then .emptyGraph
  else if !(decide (top.flatMap (fun c => c.ref :: c.nested)).Nodup) then .duplicateComponent
  else if !(top.all (fun c => !c.version.isEmpty && c.cargoIdentity)) then .missingIdentity
  else if !(decide rowRefs.Nodup) then .duplicateRow
  else if !sameRefs rowRefs refs then .wrongNodes
  else if !(document.rows.all (validEdges refs)) then .badEdge
  else if !sameRefs (visit document.rows root.ref) refs then .unreachable
  else match members.find? (fun name =>
    match document.components.filter (fun c => c.name == name) with
    | [member] => member.version != version
    | _ => true) with
    | some member => .wrongMember member
    | none => match document.components.filter (fun c => c.name == "ruff_python_parser") with
      | [vendor] => if vendor.vendorOK then .accepted else .badVendor
      | _ => .wrongVendorCount

theorem accepted_direct_refs_are_reachable (document : Graph) (version ref : String)
    (admitted : validate document version = .accepted)
    (member : ref ∈ document.root.ref :: document.components.map Component.ref) :
    Reachable document.rows document.root.ref ref := by
  have covered : sameRefs (visit document.rows document.root.ref)
      (document.root.ref :: document.components.map Component.ref) = true := by
    by_cases allReached : sameRefs (visit document.rows document.root.ref)
        (document.root.ref :: document.components.map Component.ref)
    · exact allReached
    · simp [validate, allReached] at admitted
      repeat (first | contradiction | split at admitted)
  have found := List.all_eq_true.mp (Bool.and_eq_true_iff.mp covered).2 ref member
  exact (visit_iff_reachable _ _ _).mp (List.contains_iff_mem.mp found)

end HoiminOracle.SbomGraph
