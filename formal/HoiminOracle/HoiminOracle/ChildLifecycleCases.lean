import HoiminOracle.ChildLifecycleProofs

namespace HoiminOracle.ChildLifecycle

inductive Stop | never | blocked | watching | output | late
  deriving Repr, DecidableEq, BEq

inductive Clock | openRun | beforeSpawn | shared | localLimit
  deriving Repr, DecidableEq, BEq

structure Schedule where
  external : Bool
  stop : Stop
  clock : Clock
  detached : Bool
  deriving Repr, DecidableEq, BEq

def bits := [false, true]

def schedules : List Schedule :=
  bits.flatMap fun external =>
  [Stop.never, .blocked, .watching, .output, .late].flatMap fun stop =>
  [Clock.openRun, .beforeSpawn, .shared, .localLimit].flatMap fun clock =>
  bits.map fun detached => ⟨external, stop, clock, detached⟩

def polls : List (Bool × Ready) :=
  bits.flatMap fun token =>
  bits.flatMap fun output =>
  bits.flatMap fun timer =>
  bits.map fun wait => (token, ⟨output, timer, wait⟩)

theorem covers_schedule (c : Schedule) : c ∈ schedules := by
  rcases c with ⟨e, s, t, w⟩
  refine List.mem_flatMap.mpr ⟨e, by cases e <;> decide, ?_⟩
  refine List.mem_flatMap.mpr ⟨s, by cases s <;> simp, ?_⟩
  refine List.mem_flatMap.mpr ⟨t, by cases t <;> simp, ?_⟩
  exact List.mem_map.mpr ⟨w, by cases w <;> decide, rfl⟩

theorem covers_poll (token : Bool) (r : Ready) : (token, r) ∈ polls := by
  rcases r with ⟨o, t, w⟩
  cases token <;> cases o <;> cases t <;> cases w <;> decide

def runLimit := 4

def Schedule.localLimit (c : Schedule) : Nat :=
  if c.clock == .localLimit then 2 else 8

def Schedule.atSpawn (c : Schedule) : Nat :=
  if c.clock == .beforeSpawn then 5 else 0

def Schedule.atWatch (c : Schedule) : Nat :=
  if c.clock == .shared then 5 else if c.clock == .localLimit then 3 else 0

def Schedule.quick (c : Schedule) : Bool :=
  c.clock == .openRun && (c.stop == .never || c.stop == .late)

def sample (c : Schedule) : Option (List State) := do
  let init ← start runLimit 0 [.read 0 .entryToken, .read 0 .entryClock,
    .read 0 .externalLock, .read 0 .tokenLock, .read 0 .finalClock, .advance c.atSpawn]
  let owned := { init with waiting := !c.detached }
  let blocked ← run runLimit owned (
    (if c.external then [.shared (.request .external)] else []) ++
    (if c.stop == .blocked then [.shared (.request .token)] else []))
  let outer ← run runLimit blocked ([.child .releaseToken] ++
    (if c.stop == .blocked then [.shared (.publish .token)] else []))
  let attached ← run runLimit outer ([.child .releaseExternal] ++
    (if c.external then [.shared (.publish .external)] else []))
  let watching ← run runLimit attached (
    [.child .watch, .shared (.advance c.atWatch)] ++
    (if c.stop == .watching then [.shared (.request .token), .shared (.publish .token)] else []))
  let ready : Ready := ⟨c.stop == .output,
    decide (min runLimit c.localLimit ≤ watching.gates.now), c.quick⟩
  let selected ← run runLimit watching ([.child (.poll ready)] ++
    (if c.stop == .late then [.shared (.request .token), .shared (.publish .token)] else []))
  let output ← step runLimit selected (.child (.finishProcess true))
  let joined ← step runLimit output (.child (.finishOutput true))
  let settled ← step runLimit joined (.child .finishTask)
  return [blocked, outer, attached, watching, selected, output, joined, settled]

def audit : Bool := Id.run do
  unless schedules.length == 80 && schedules.eraseDups.length == 80 && polls.length == 16 do
    return false
  let mut counts := (0, 0, 0)
  for c in schedules do
    let some [first, outer, attached, watching, selected, output, joined, settled] := sample c
      | return false
    unless first.phase.locks == (true, true) && outer.phase.locks == (true, false) &&
        attached.phase.locks == (false, false) && watching.phase == .watching &&
        joined.report == (false, false) && settled.report == (true, true) &&
        settled.waiting == !c.detached do return false
    let some w := selected.phase.winner | return false
    unless output.phase == .output w true && settled.phase == .settled w true true do
      return false
    counts := match w with
      | .cancelled => (counts.1 + 1, counts.2.1, counts.2.2)
      | .timeout => (counts.1, counts.2.1 + 1, counts.2.2)
      | .exited => (counts.1, counts.2.1, counts.2.2 + 1)
  return counts == (48, 24, 8)

def sensitive : Bool := Id.run do
  let some [blocked, outer, _, watching, selected, output, joined, _] :=
    sample ⟨true, .blocked, .shared, false⟩ | return false
  let rejected := [(blocked, Event.shared (.publish .token)),
    (outer, .shared (.publish .external)), (outer, .shared (.read 1 .externalLock)),
    (watching, .child (.finishProcess true)), (selected, .child (.poll {})),
    (output, .child .finishTask), (joined, .child (.finishOutput true))]
  unless rejected.all (fun (s, e) => (step runLimit s e).isNone) do return false
  for reap in bits do
    for clean in bits do
      let some t := run runLimit selected [.detach, .child (.finishProcess reap),
          .child (.finishOutput clean), .child .finishTask] | return false
      unless t.report == (reap, clean) && t.phase.winner == some .cancelled do return false
  return true

end HoiminOracle.ChildLifecycle
