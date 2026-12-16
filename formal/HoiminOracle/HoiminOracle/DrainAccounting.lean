import HoiminOracle.ChildLifecycle
import HoiminOracle.ReduceShutdownCleanupModel

namespace HoiminOracle.DrainAccounting

-- One slot per request ever registered (or still available). Retain
-- finished slots so the specification can read past failures directly.
inductive Slot where
  | idle | queued | prepared | spawned | watching | disposed
  | draining (owner reaped : Bool)
  | joined (owner reaped clean : Bool)
  | finished (owner reaped clean : Bool)
  deriving DecidableEq, Repr, BEq, ReflBEq, LawfulBEq

inductive Event where
  | register | prepare | spawn | watch | dispose
  | reap (ok : Bool) | join (ok : Bool) | finish
  deriving DecidableEq, Repr, BEq, ReflBEq, LawfulBEq

-- An owner contributes a second lifecycle registration. It can be
-- destroyed on a blocking thread even after the owned task returns.
def move : Slot → Event → Option Slot
  | .idle, .register => some .queued
  | .queued, .prepare => some .prepared
  | .prepared, .spawn => some .spawned
  | .spawned, .watch => some .watching
  | .watching, .dispose => some .disposed
  | .watching, .reap r => some (.draining true r)
  | .disposed, .reap r => some (.draining false r)
  | .draining true r, .dispose => some (.draining false r)
  | .draining b r, .join c => some (.joined b r c)
  | .joined true r c, .dispose => some (.joined false r c)
  | .joined b r c, .finish => some (.finished b r c)
  | .finished true r c, .dispose => some (.finished false r c)
  -- Early returns before preparation, spawn, or pipe registration.
  | .queued, .finish => some (.finished false true true)
  | .prepared, .finish => some (.finished true true true)
  | .spawned, .reap r => some (.joined true r true)
  | _, _ => none

structure Counters where
  tasks : Nat := 0
  processes : Nat := 0
  outputs : Nat := 0
  reapFailed : Bool := false
  joinFailed : Bool := false
  deriving DecidableEq, Repr, BEq, ReflBEq, LawfulBEq

def Slot.cost : Slot → Counters
  | .idle => {}
  | .queued => { tasks := 1 }
  | .prepared => { tasks := 2 }
  | .spawned => { tasks := 2, processes := 1 }
  | .watching => { tasks := 2, processes := 1, outputs := 1 }
  | .disposed => { tasks := 1, processes := 1, outputs := 1 }
  | .draining b r => ⟨1 + b.toNat, 0, 1, !r, false⟩
  | .joined b r c => ⟨1 + b.toNat, 0, 0, !r, !c⟩
  | .finished b r c => ⟨b.toNat, 0, 0, !r, !c⟩

def merge (x y : Counters) : Counters :=
  ⟨x.tasks + y.tasks, x.processes + y.processes, x.outputs + y.outputs,
   x.reapFailed || y.reapFailed, x.joinFailed || y.joinFailed⟩

def total : List Slot → Counters
  | [] => {}
  | s :: rest => merge s.cost (total rest)

def Counters.idle (x : Counters) : Bool :=
  x.tasks == 0 && x.processes == 0 && x.outputs == 0

-- At an expired poll, any pending work masks both observations. Backend
-- close has a separate outcome, even when both observations are false.
def Counters.report (x : Counters) : Bool × Bool :=
  if x.idle then (!x.reapFailed, !x.joinFailed) else (false, false)

def Counters.drain (x : Counters) (closed : Bool) : ReduceShutdownCleanup.Drain :=
  ⟨x.report.1, x.report.2, closed⟩

-- Concrete updates have no worker identity. Each completion guard
-- publishes its failure before releasing its counter.
def update (x : Counters) : Event → Counters
  | .register | .prepare => { x with tasks := x.tasks + 1 }
  | .spawn => { x with processes := x.processes + 1 }
  | .watch => { x with outputs := x.outputs + 1 }
  | .dispose | .finish => { x with tasks := x.tasks - 1 }
  | .reap r => { x with processes := x.processes - 1, reapFailed := x.reapFailed || !r }
  | .join c => { x with outputs := x.outputs - 1, joinFailed := x.joinFailed || !c }

-- The worker can be anywhere in the list. There is no worker bound.
inductive Walk : List Slot → List Event → List Slot → Prop where
  | nil (xs) : Walk xs [] xs
  | cons {left right : List Slot} {a b : Slot} {e : Event} {es ys}
      (first : move a e = some b) (rest : Walk (left ++ b :: right) es ys) :
      Walk (left ++ a :: right) (e :: es) ys

-- Ordinary successful attachment and synchronous supervisor disposal.
def ofChild : ChildLifecycle.Phase → Slot
  | .attaching | .outer | .attached => .spawned
  | .watching | .selected _ => .watching
  | .output _ r => .draining false r
  | .joined _ r c => .joined false r c
  | .settled _ r c => .finished false r c

def effects : ChildLifecycle.Change → List Event
  | .watch => [.watch]
  | .finishProcess r => [.dispose, .reap r]
  | .finishOutput c => [.join c]
  | .finishTask => [.finish]
  | _ => []

end HoiminOracle.DrainAccounting
