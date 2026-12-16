import HoiminOracle.SharedAdmissionGraph

namespace HoiminOracle.SharedAdmission.Graph

structure Node where
  state : Frame
  edges : Array (Op × Nat)

-- All successors must have greater indices. Every read, signal step
-- or expiration consumes exactly one of the remaining operations.
def explore : Array Node := Id.run do
  let mut frames := #[frame 1 {}]
  let mut rows := #[]
  for i in [:975] do
    let some f := frames[i]? | break
    let mut edges := #[]
    for op in ops do
      let some next := move f op | continue
      let target := frames.idxOf next
      if target == frames.size then frames := frames.push next
      edges := edges.push (op, target)
    rows := rows.push (Node.mk f edges)
  return rows

def settled (f : Frame) : Bool :=
  !(active f.first || active f.second) && f.owner == .free &&
    f.external != .waiting && f.token != .waiting

theorem all_ops (op : Op) : op ∈ ops := by cases op <;> simp [ops]

def audit : Bool := Id.run do
  let graph := explore
  unless graph.size == 974 do return false
  let mut edges := 0
  let mut sinks := 0
  for i in [:graph.size] do
    let some row := graph[i]? | return false
    unless row.edges.isEmpty == settled row.state do return false
    if row.edges.isEmpty then sinks := sinks + 1
    unless (row.edges.toList.map Prod.fst) ==
      ops.filter (fun op => (move row.state op).isSome) do return false
    for (op, target) in row.edges do
      let some next := graph[target]? | return false
      unless i < target && move row.state op == some next.state do return false
      edges := edges + 1
  return edges == 2327 && sinks == 116

-- A second worker sees the token stop on entry. The first can
-- instead report entry expiry because its earlier read succeeded.
def splitEntry := [Action.read 0 .entryToken, .request .token, .publish .token,
  .advance 1, .read 1 .entryToken, .read 0 .entryClock]

-- A worker already past the final check may call spawn after expiry.
-- The other worker cannot take the lock until the first one releases it.
def overlap := [Action.read 0 .entryToken, .read 1 .entryToken,
  .read 1 .entryClock, .read 0 .entryClock, .read 0 .externalLock,
  .read 0 .tokenLock, .read 0 .finalClock, .request .external, .advance 1]

def sensitive : Bool := Id.run do
  let some split := run 1 {} splitEntry | return false
  let some held := run 1 {} overlap | return false
  let some cancelled := run 1 held [.read 0 .spawn, .publish .external,
    .read 1 .externalLock] | return false
  let some expired := run 1 held [.read 0 .spawn, .read 1 .externalLock,
    .read 1 .tokenLock, .read 1 .finalClock, .publish .external] | return false
  return split.task 0 == .done .entryClock && split.task 1 == .done .entryToken &&
    (step 1 held (.read 1 .externalLock)).isNone &&
    (step 1 held (.publish .external)).isNone &&
    cancelled.task 0 == .done .spawn && cancelled.task 1 == .done .externalLock &&
    expired.task 0 == .done .spawn && expired.task 1 == .done .finalClock

theorem distinguishes : sensitive = true := by decide +kernel

end HoiminOracle.SharedAdmission.Graph
