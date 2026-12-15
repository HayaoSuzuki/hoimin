import HoiminOracle.WorkerSettlementTeam

namespace HoiminOracle.WorkerSettlement.Stream

-- Physical workers are reusable. The Team list holds one permanent
-- journal per delivered candidate, indexed by its spool position.
inductive Slot
  | idle | reading | lookup (id : Nat) | busy (id : Nat)
  deriving Repr, DecidableEq

structure State where
  slots : List Slot
  team : Team.State := Team.initial 0
  deriving Repr, DecidableEq

structure Plan where
  session : Bool
  jobs : Nat
  total : Nat
  maxMutants : Option Nat := none
  stored : List (Option ResultLifecycle.Status) := []
  deriving Repr, DecidableEq

inductive Input
  | reply (worker : Nat) (outcome : Outcome)
  | stop (cause : Team.Cause)
  | global
  deriving Repr, DecidableEq

-- If all slots are occupied, idxOf returns the length and set is a no-op.
def schedule (slots : List Slot) (exhausted : Bool) : List Slot :=
  if exhausted || slots.contains .reading then slots
  else slots.set (slots.idxOf .idle) .reading

def initial (p : Plan) : State :=
  let empty := p.total == 0
  { slots := schedule (List.replicate p.jobs .idle) empty
    team := { workers := [], exhausted := empty, mode := if empty then .verify else .active } }

def resume (s : State) (slots : List Slot) (ws : List Team.Worker) (exhausted : Bool) : State :=
  { slots := schedule slots exhausted
    team := { s.team with
      workers := ws, exhausted, mode := if exhausted && ws.all Team.Worker.closed then .verify else .active } }

-- Ordinary selection delivers candidates in spool order. Admission
-- consumes a position before any lookup, including on a later hit.
def Plan.admitted (p : Plan) (id : Nat) : Bool :=
  p.maxMutants.all (fun limit => id < limit)

def Plan.lookup (p : Plan) (id : Nat) : Bool :=
  p.session && p.admitted id

def Plan.cached (p : Plan) (id : Nat) : Option Hit :=
  if p.lookup id then reuse (p.stored[id]?.join) else none

def Plan.fresh (p : Plan) (id : Nat) : Team.Worker :=
  if p.admitted id then { phase := .applying } else { phase := .drainStart }

-- A read owns its worker until the reply. The first free worker can be
-- different from the one that requested the read.
def load (p : Plan) (s : State) (i : Nat) : State :=
  let ws := s.team.workers
  if ws.length < p.total then
    let next := if p.lookup ws.length then Slot.lookup ws.length else .busy ws.length
    resume s (s.slots.set i next) (ws ++ [p.fresh ws.length]) false
  else resume s (s.slots.set i .idle) ws true

def work (p : Plan) (s : State) (i id : Nat) (o : Outcome) : Option State := do
  let ws ← Team.update p.session (.ack o false) s.team.workers id
  let w ← ws[id]?
  let slots := if w.closed then s.slots.set i .idle else s.slots
  return resume s slots ws s.team.exhausted

def seed (h : Hit) : Team.Worker :=
  { phase := .reuseStart h false, log := { hits := [h] } }

-- Only the response to an outstanding lookup installs a durable row.
-- Stopping before the response leaves an unexecuted candidate.
def resolve (p : Plan) (s : State) (i id : Nat) : Option State :=
  let slots := s.slots.set i (.busy id)
  match p.cached id with
  | none => some { s with slots }
  | some h =>
    if s.team.workers[id]? = some { phase := .applying } then
      some (resume s slots (s.team.workers.set id (seed h)) s.team.exhausted)
    else none

def reply (p : Plan) (s : State) (i : Nat) (o : Outcome) : Option State :=
  match s.slots[i]? with
  | some .reading => some (load p s i)
  | some (.lookup id) => resolve p s i id
  | some (.busy id) => work p s i id o
  | _ => none

def delegated (p : Plan) (s : State) (cmd : Team.Command) : Option State := do
  let team ← Team.transition p.session s.team cmd
  return { slots := List.replicate p.jobs .idle, team }

-- Stopping retires physical requests. Drain the delivered prefix in
-- sequence order, then read and report each remaining body on worker 0.
def follow (p : Plan) (s : State) : Option State :=
  let ws := s.team.workers
  if s.team.mode == .eof && ws.length < p.total then
    some { s with team := { s.team with
      workers := ws ++ [{ phase := .drainStart }], mode := .draining } }
  else if s.team.mode == .draining then do
    let id ← (Team.queue ws).head?
    delegated p s (.drain id)
  else delegated p s .global

def transition (p : Plan) (s : State) : Input → Option State
  | .reply i o => if s.team.mode == .active then reply p s i o else none
  | .stop cause => if s.team.mode == .active then delegated p s (.stop cause) else none
  | .global => follow p s

inductive Reached (p : Plan) : State → Prop
  | start : Reached p (initial p)
  | next {s t e} : Reached p s → transition p s e = some t → Reached p t

end HoiminOracle.WorkerSettlement.Stream
