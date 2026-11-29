namespace HoiminOracle.CgroupMemberTraversal

inductive Event where
  | directory (id : Nat) | otherEntry | expanded | invalidEntry

structure Traversal where
  visited : List Nat
  pending : Nat
  expanded : Nat
  stopped : Bool

def advance (before : Traversal) (admitted : Bool) (event : Event) : Traversal :=
  if before.stopped || !admitted then { before with stopped := true }
  else match event with
    | .directory id => { before with visited := before.visited ++ [id], pending := before.pending + 1 }
    | .otherEntry => before
    | .expanded =>
      match before.pending with
      | 0 => before
      | remaining + 1 => { before with pending := remaining, expanded := before.expanded + 1 }
    | .invalidEntry => { before with stopped := true }

theorem admitted_directory_is_visited_before_later_work (before : Traversal) (id : Nat)
    (running : before.stopped = false) :
    (advance before true (.directory id)).visited = before.visited ++ [id] := by
  simp [advance, running]

theorem expired_admission_never_starts_a_visit (before : Traversal) (event : Event) :
    (advance before false event).visited = before.visited := by
  simp [advance]

theorem invalid_entry_never_starts_a_visit (before : Traversal) (admitted : Bool) :
    (advance before admitted .invalidEntry).visited = before.visited := by
  simp [advance]

theorem retired_directory_releases_its_pending_slot (before : Traversal) (remaining : Nat)
    (running : before.stopped = false) (queued : before.pending = remaining + 1) :
    (advance before true .expanded).pending = remaining := by
  simp [advance, running, queued]

theorem queue_represents_unexpanded_directories (before : Traversal) (admitted : Bool) (event : Event)
    (invariant : before.pending + before.expanded = before.visited.length) :
    (advance before admitted event).pending + (advance before admitted event).expanded =
      (advance before admitted event).visited.length := by
  unfold advance
  split
  · exact invariant
  · cases event with
    | directory id => simp; omega
    | otherEntry => exact invariant
    | invalidEntry => exact invariant
    | expanded =>
      cases h : before.pending with
      | zero => simpa [h] using invariant
      | succ remaining => simp; omega

end HoiminOracle.CgroupMemberTraversal
