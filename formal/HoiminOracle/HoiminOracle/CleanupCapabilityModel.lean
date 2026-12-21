import Std

namespace HoiminOracle.CleanupCapability

inductive Strategy where
  | retained
  | postInspection
  deriving BEq, ReflBEq, LawfulBEq, DecidableEq, Repr

inductive Binding where
  | owned
  | outsideLink
  deriving BEq, ReflBEq, LawfulBEq, DecidableEq, Repr

inductive Phase where
  | idle
  | inspected
  | bound
  | complete
  | rejected
  deriving BEq, ReflBEq, LawfulBEq, DecidableEq, Repr

inductive Event where
  | inspect
  | bind
  | swap
  | effect
  deriving BEq, ReflBEq, LawfulBEq, DecidableEq, Repr

structure State where
  strategy : Strategy
  binding : Binding := .owned
  phase : Phase := .idle
  observedOwned : Bool := false
  handleBound : Bool := false
  ownedWritable : Bool := false
  outsideWritable : Bool := false
  deriving BEq, ReflBEq, LawfulBEq, DecidableEq, Repr

def State.initial (strategy : Strategy) : State :=
  { strategy, handleBound := strategy == .retained }

def inspectState (state : State) : State :=
  if state.phase == .idle then
    { state with
      phase := .inspected
      observedOwned := state.binding == .owned }
  else state

def bindState (state : State) : State :=
  if state.phase != .inspected then state
  else if !state.observedOwned then { state with phase := .complete }
  else match state.strategy with
    | .retained => { state with phase := .bound }
    | .postInspection =>
        if state.binding == .owned then
          { state with phase := .bound, handleBound := true }
        else { state with phase := .rejected }

def effectState (state : State) : State :=
  if state.phase == .bound && state.handleBound then
    { state with phase := .complete, ownedWritable := true }
  else state

def step (state : State) : Event → State
  | .inspect => inspectState state
  | .bind => bindState state
  | .swap => { state with binding := .outsideLink }
  | .effect => effectState state

def brokenBindState (state : State) : State :=
  if state.phase != .inspected then state
  else if state.observedOwned then { state with phase := .bound }
  else { state with phase := .complete }

def brokenEffectState (state : State) : State :=
  if state.phase != .bound then state
  else match state.binding with
    | .owned => { state with phase := .complete, ownedWritable := true }
    | .outsideLink =>
        { state with phase := .complete, outsideWritable := true }

def brokenStep (state : State) : Event → State
  | .inspect => inspectState state
  | .bind => brokenBindState state
  | .swap => { state with binding := .outsideLink }
  | .effect => brokenEffectState state

def runWith (next : State → Event → State) : State → List Event → State
  | state, [] => state
  | state, event :: rest => runWith next (next state event) rest

def run (strategy : Strategy) (events : List Event) : State :=
  runWith step (State.initial strategy) events

def brokenRun (strategy : Strategy) (events : List Event) : State :=
  runWith brokenStep (State.initial strategy) events

end HoiminOracle.CleanupCapability

namespace HoiminOracle.JanitorInspectionLease

inductive Owner where
  | none | inspection | removal | pendingRemoval
  deriving DecidableEq

structure Lease where
  owner : Owner
  locked : Bool
  inherited : Bool

def canInspect (lease : Lease) : Bool := !lease.locked

def closeInspection (lease : Lease) (explicitUnlock : Bool) : Lease :=
  if lease.owner = .inspection then
    { lease with owner := .none, locked := lease.locked && lease.inherited && !explicitUnlock }
  else lease

def handOff (lease : Lease) : Option Lease :=
  if lease.owner = .inspection ∧ lease.locked = true then
    some { lease with owner := .removal }
  else none

theorem a_preserved_root_can_be_inspected_again (lease : Lease)
    (inspecting : lease.owner = .inspection) :
    canInspect (closeInspection lease true) = true := by
  simp [canInspect, closeInspection, inspecting]

theorem closing_alone_can_preserve_an_inherited_lock (lease : Lease)
    (inspecting : lease.owner = .inspection) (locked : lease.locked = true)
    (inherited : lease.inherited = true) :
    canInspect (closeInspection lease false) = false := by
  simp [canInspect, closeInspection, inspecting, locked, inherited]

theorem handoff_retains_the_locked_file_description (lease : Lease) (transferred : Lease)
    (accepted : handOff lease = some transferred) :
    transferred.owner = .removal ∧ transferred.locked = true ∧
      transferred.inherited = lease.inherited := by
  by_cases held : lease.owner = .inspection ∧ lease.locked = true
  · simp [handOff, held] at accepted
    rw [← accepted]
    exact ⟨rfl, rfl, rfl⟩
  · simp [handOff, held] at accepted

theorem inspection_scope_cannot_release_the_removal_lock (lease : Lease)
    (removing : lease.owner = .removal) :
    closeInspection lease true = lease := by
  simp [closeInspection, removing]

def queueRemoval (lease : Lease) : Lease :=
  if lease.owner = .removal then { lease with owner := .pendingRemoval } else lease

def closeRemoval (lease : Lease) (explicitUnlock : Bool) : Lease :=
  if lease.owner = .removal ∨ lease.owner = .pendingRemoval then
    { lease with owner := .none, locked := lease.locked && lease.inherited && !explicitUnlock }
  else lease

theorem pending_removal_retains_the_same_lock (lease : Lease)
    (removing : lease.owner = .removal) :
    (queueRemoval lease).owner = .pendingRemoval ∧
      (queueRemoval lease).locked = lease.locked ∧
      (queueRemoval lease).inherited = lease.inherited := by
  simp [queueRemoval, removing]

theorem abandoned_removal_admits_a_new_scan (lease : Lease)
    (removing : lease.owner = .removal ∨ lease.owner = .pendingRemoval) :
    canInspect (closeRemoval lease true) = true := by
  simp [closeRemoval, removing, canInspect]

theorem closing_abandoned_removal_alone_can_leave_a_lock (lease : Lease)
    (removing : lease.owner = .removal ∨ lease.owner = .pendingRemoval)
    (locked : lease.locked = true) (inherited : lease.inherited = true) :
    canInspect (closeRemoval lease false) = false := by
  simp [closeRemoval, removing, locked, inherited, canInspect]

end HoiminOracle.JanitorInspectionLease

namespace HoiminOracle.ManagedLease

/-- The releasing reference is present in addition to these other managed
    references. Inherited descriptors share the kernel lock but own no work. -/
def lockedAfterDrop (others : Nat) (inherited explicitUnlock : Bool) : Bool :=
  let last := others == 0
  let unlocked := last && explicitUnlock
  !unlocked && (!last || inherited)

theorem final_drop_allows_inspection (inherited : Bool) :
    lockedAfterDrop 0 inherited true = false := by
  simp [lockedAfterDrop]

theorem close_only_blocks_inspection : lockedAfterDrop 0 true false = true := by
  rfl

theorem surviving_borrower_is_protected (others : Nat) (inherited : Bool) :
    lockedAfterDrop (others + 1) inherited true = true := by
  simp [lockedAfterDrop]

/-- A transfer moves the unique managed reference into removal without closing it. -/
def transfer (children : Nat) (inherited : Bool) : Option JanitorInspectionLease.Lease :=
  if children = 0 then some ⟨.removal, true, inherited⟩ else none

theorem transfer_requires_exclusive_ownership (children : Nat) (inherited : Bool)
    (lease : JanitorInspectionLease.Lease) (accepted : transfer children inherited = some lease) :
    children = 0 ∧ lease.owner = .removal ∧ lease.locked = true ∧ lease.inherited = inherited := by
  unfold transfer at accepted
  split at accepted <;> simp_all
  subst lease
  exact ⟨rfl, rfl, rfl⟩

end HoiminOracle.ManagedLease
