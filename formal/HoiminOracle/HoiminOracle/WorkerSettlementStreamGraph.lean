import HoiminOracle.WorkerSettlementStreamProgress
import HoiminOracle.WorkerSettlementRecoveryGraph
import Lean.Data.Json
import Std.Data.HashMap

namespace HoiminOracle.WorkerSettlement
open Lean (Json toJson)
open ResultLifecycle (Status)

-- Both replay corpora use the same three process outcomes, no score gate
-- and the public summary order Killed, Survived, NotRun, Timeout.
def Team.State.counts (s : Team.State) : List Nat :=
  let counted := s.workers.flatMap (·.log.counts)
  [Status.killed, .survived, .notRun, .timeout].map counted.count

def Team.State.exitCode (s : Team.State) : Nat :=
  match s.cause with
  | some .cancel => 130
  | some .disk => 2
  | some .deadline => 4
  | none => if s.workers.any (fun w => w.log.counts.contains .timeout) then 4 else 0

namespace Stream.Graph

private def outcome (id : Nat) : Outcome :=
  match id % 3 with
  | 0 => .killed
  | 1 => .survived
  | _ => .timeout

private def status : Status → Json
  | .killed => .str "killed"
  | .survived => .str "survived"
  | .timeout => .str "timeout"
  | .notRun => .str "not_run"
  | .outOfMemory => .str "out_of_memory"
  | .processLimit => .str "process_limit"
  | .error => .str "error"

private def request (kind : String) (arg : Json) := Json.mkObj [(kind, arg)]

private def owned (s : State) (i id : Nat) : Except String Json := do
  let some w := s.team.workers[id]? | throw "missing worker journal"
  match w.phase with
  | .applying => return request "apply" (toJson (i,id))
  | .starting | .reuseStart .. | .drainStart => return request "start" (toJson id)
  | .reuseFinish h _ => return request "reuse" (toJson (id, status h.status))
  | .drainFinish .notRun => return request "finish" (toJson (id, status .notRun))
  | .running => return request "run" (toJson (i,id))
  | .persisting o => return request "save" (.arr #[toJson i, toJson id, status o.status])
  | .finishing o => return request "finish" (toJson (id, status o.status))
  | .resetting _ => return request "reset" (toJson i)
  | _ => throw s!"stale slot {i} at {repr w.phase}"

private def draining (s : State) : Except String Json := do
  let some id := (Team.queue s.team.workers).head? | throw "empty drain"
  let some w := s.team.workers[id]? | throw "missing drain journal"
  match w.phase with
  | .drainStart | .reuseStart .. => return request "start" (toJson id)
  | .reuseFinish h _ => return request "reuse" (toJson (id, status h.status))
  | .drainFinish r => return request "finish" (toJson (id, status r.status))
  | _ => throw s!"invalid drain phase {repr w.phase}"

private def requests (s : State) : Except String (Array (Json × Input)) := do
  let global := fun r => #[(r, Input.global)]
  match s.team.mode with
  | .active =>
    let mut rs := #[]
    for (slot, i) in s.slots.zipIdx do
      match slot with
      | .idle => continue
      | .reading => rs := rs.push (request "read" (toJson i), .reply i .killed)
      | .lookup id => rs := rs.push (request "lookup" (toJson (i,id)), .reply i .killed)
      | .busy id => rs := rs.push (← owned s i id, .reply i (outcome id))
    return rs
  | .draining => return global (← draining s)
  | .eof => return global (request "read" (toJson 0))
  | .diagnostic => return global (.str "diagnostic")
  | .verify => return global (.str "verify")
  | .cleanup => return global (.str "cleanup")
  | .report => return global (.str "report")
  | .closeSession => return global (.str "close")
  | .done => return #[]

-- Recovery never consumes an unread record. Generate each sequence
-- from the exact active journals and share identical public sequences.
private def recovery (p : Plan) (s : State) (kind : Failure.Kind) : Except String Json := do
  let mut a := Failure.start p.session s kind
  let mut rows := #[]
  for _ in [:Failure.cost p.session s kind] do
    let effect ← match Failure.request a with
      | .drain => draining { s with team := { s.team with workers := a.workers } }
      | .diagnostic => pure (.str "diagnostic")
      | .cleanup => pure (.str "cleanup")
      | .report => pure (.str "report")
      | .closeSession => pure (.str "close")
      | _ => throw s!"unexpected failure gate: {repr a}"
    rows := rows.push (effect, Team.State.counts { workers := a.workers })
    let some b := Failure.respond p.session a | throw "missing recovery reply"
    a := b
  unless Failure.request a == .done && (Failure.respond p.session a).isNone do
    throw s!"incomplete failure recovery: {repr a}"
  return Json.mkObj [("replies", toJson rows), ("counts", toJson (Team.State.counts { workers := a.workers }))]

private structure Recoveries where
  paths : Array Json := #[]
  seen : Std.HashMap String Nat := ∅

private def intern (rs : Recoveries) (path : Json) : Recoveries × Nat :=
  let key := path.compress
  if let some i := rs.seen[key]? then (rs, i)
  else (⟨rs.paths.push path, rs.seen.insert key rs.paths.size⟩, rs.paths.size)

-- Each source lists its original pending slots in the same order as
-- the success edges. A true bit means RetiredEffect, false DuplicateEffect.
private def failures (p : Plan) (s : State) (slots : Array Nat) (rs : Recoveries) :
    Except String (Recoveries × Json) := do
  let (rs, ordinary) := intern rs (← recovery p s .effect)
  let (next, delivery) ← if slots.any (Failure.output s) then do
      let (extra, i) := intern rs (← recovery p s .delivery)
      pure (extra, some i)
    else pure (rs, none)
  let mut edges := #[]
  for i in slots do
    unless Failure.enabled s i .effect do throw "unavailable failure request"
    let mut retired := #[]
    for j in slots do
      let some verdict := Failure.retry s i j | throw "missing old callback"
      retired := retired.push (verdict == .retired)
    let io := if Failure.enabled s i .delivery then delivery else none
    edges := edges.push (Json.mkObj [("ordinary", toJson ordinary),
      ("delivery", toJson io), ("retired", toJson retired)])
  return (next, toJson edges)

-- Hashes only select a bucket. The map compares full states, including
-- journals and pending lookup identities, before sharing successors.
private instance : Hashable State where
  hash s := hash (s.slots.map (fun slot => match slot with
      | .idle => 0 | .reading => 1 | .lookup id => 2*id+2 | .busy id => 2*id+3),
    s.team.workers.map fun w => (w.stage, w.log.starts, w.log.finishes.length, w.log.counts.length))

private structure Index where
  states : Array State
  seen : Std.HashMap State Nat

private def edge (p : Plan) (index : Index) (s : State) (cmd : Input) :
    Except String (Index × Nat) := do
  let some t := transition p s cmd | throw s!"no reply for {repr cmd} in {repr s}"
  if let some id := index.seen[t]? then return (index, id)
  let id := index.states.size
  return (⟨index.states.push t, index.seen.insert t id⟩, id)

-- Each row carries every pending effect paired with its successor.
-- Stops have a separate successor for each cause, in cause-code order.
private def graph (p : Plan) : Except String (Json × Nat × Nat × Nat) := do
  let mut states : Index := ⟨#[initial p], (∅ : Std.HashMap State Nat).insert (initial p) 0⟩
  let mut table : Array Json := #[]
  let mut nodes := #[]
  let mut recoveryTable : Recoveries := {}
  let mut replies := 0
  let mut stops := 0
  for index in [:10000] do
    let some s := states.states[index]? | break
    let mut pending := #[]
    let mut slots := #[]
    for (effect, cmd) in ← requests s do
      if let .reply i _ := cmd then slots := slots.push i
      let key := table.idxOf effect
      if key == table.size then table := table.push effect
      let (next, target) ← edge p states s cmd
      states := next
      pending := pending.push (key, target)
    if pending.isEmpty && s.team.mode != .done then throw s!"deadlock: {repr s}"
    if s.team.mode == .done && s.team.workers.length != p.total then throw "missing candidate"
    let mut interrupted := #[]
    let mut extra := []
    if s.team.mode == .active then
      unless slots.size == pending.size do throw "expected one slot per active reply"
      let (rs, edges) ← failures p s slots recoveryTable
      recoveryTable := rs
      extra := [("failures", edges)]
      for cause in [Team.Cause.cancel, .deadline, .disk] do
        let (next, target) ← edge p states s (.stop cause)
        states := next
        interrupted := interrupted.push (target, stopCost p s cause)
    -- Reaching the cap only marks the run incomplete when a further
    -- candidate is delivered. A stop keeps its own exit precedence.
    let exit := if s.team.cause.isNone && p.maxMutants.any (· < s.team.workers.length)
      then 4 else s.team.exitCode
    nodes := nodes.push (Json.mkObj (extra ++ [("pending", toJson pending), ("stops", toJson interrupted),
      ("counts", toJson s.team.counts), ("exit", toJson exit)]))
    replies := replies + pending.size
    stops := stops + interrupted.size
  unless nodes.size == states.states.size do throw "incomplete stream graph"
  let options := p.maxMutants.toList.map (fun limit => ("max_mutants", toJson limit)) ++
    (if p.stored.isEmpty then [] else [("stored", toJson (p.stored.map (·.map status)))])
  let control ← Recovery.Graph.table p.session (2 * min p.jobs p.total)
  let doc := Json.mkObj (options ++ [("control", control),
    ("session", toJson p.session), ("jobs", toJson p.jobs),
    ("outcomes", toJson ((List.range p.total).map fun id => status (outcome id).status)),
    ("recoveries", .arr recoveryTable.paths), ("requests", .arr table), ("nodes", .arr nodes)])
  return (doc, nodes.size, replies, stops)

private def plans : List Plan :=
  let ordinary := [(2,0), (1,4), (2,3), (2,4), (3,2), (3,4)].flatMap fun (jobs, total) =>
    [false, true].map fun session => ({ session, jobs, total } : Plan)
  ordinary ++ [
    { session := true, jobs := 1, total := 8, stored := [
      none, some .killed, some .survived, some .timeout, some .outOfMemory,
      some .processLimit, some .error, some .notRun] },
    { session := true, jobs := 1, total := 1, stored := [some .killed] },
    { session := true, jobs := 1, total := 3,
      stored := [some .survived, some .killed, some .survived] },
    { session := true, jobs := 2, total := 3,
      stored := [some .killed, some .survived, some .killed] },
    { session := true, jobs := 2, total := 4,
      stored := [none, some .survived, some .timeout, some .killed] },
    { session := false, jobs := 2, total := 4, maxMutants := some 2 },
    { session := true, jobs := 2, total := 3, maxMutants := some 1,
      stored := [some .survived, some .killed, some .timeout] },
    { session := true, jobs := 3, total := 4, maxMutants := some 3,
      stored := [some .error, some .killed, some .survived, some .killed] },
    { session := true, jobs := 2, total := 2, maxMutants := some 2,
      stored := [some .killed, none] }]

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  for p in plans do
    let (doc, n, replies, stops) ← IO.ofExcept (graph p)
    output := output ++ doc.compress ++ "\n"
    IO.println s!"jobs={p.jobs}, total={p.total}, session={p.session}, cap={p.maxMutants}: {n} states, {replies} replies, {stops} stops"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker stream corpus: {path}"
    return 1
  return 0

end Stream.Graph
end HoiminOracle.WorkerSettlement
