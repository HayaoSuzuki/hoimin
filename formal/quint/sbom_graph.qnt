// The root and direct components are dependency nodes. Nested components
// participate in reference uniqueness, including when they have no graph row.
module SbomGraph {
  type Row = { ref: int, edges: List[int] }
  type Graph = { rootOK: bool, top: List[int], nested: List[int], rows: List[Row],
    identitiesOK: bool, membersOK: bool, vendorCount: int, vendorOK: bool }
  type Phase = Idle | CheckComponents | CheckRows | CheckEdges | Walk | CheckMembers | Done
  type Result = Unobserved | WrongRoot | EmptyGraph | DuplicateComponent | MissingIdentity |
    DuplicateRow | WrongNodes | BadEdge | Unreachable | WrongMember | WrongVendorCount | BadVendor | Accepted
  type State = { graph: Graph, phase: Phase, result: Result, pending: List[int], seen: Set[int], pops: int }

  var s: State

  pure def distinct(items: List[a]): Set[a] = items.indices().map(i => items.nth(i))
  pure def row(ref: int, edges: List[int]): Row = { ref: ref, edges: edges }
  pure val base: Graph = { rootOK: true, top: [0, 1, 2, 3], nested: [],
    rows: [row(0, [1, 2]), row(1, [3]), row(2, [3]), row(3, [])],
    identitiesOK: true, membersOK: true, vendorCount: 1, vendorOK: true }
  pure val cycle = { ...base, rows: base.rows.replaceAt(3, row(3, [0])) }
  pure val detachedCycle = { ...base, top: base.top.append(4), rows: base.rows.append(row(4, [4])) }
  pure val nestedOnly = { ...base, nested: [4, 5] }
  pure val nestedRow = { ...nestedOnly, rows: base.rows.append(row(4, [])) }
  pure val nestedCollision = { ...nestedOnly, nested: [4, 2] }
  pure val badEdge = { ...base, rows: base.rows.replaceAt(1, row(1, [8])) }
  pure val duplicateEdge = { ...base, rows: base.rows.replaceAt(1, row(1, [3, 3])) }
  pure val duplicateRow = { ...base, rows: base.rows.append(row(1, [])) }

  action init = s' = { graph: base, phase: Idle, result: Unobserved, pending: [], seen: Set(), pops: 0 }

  action begin(graph: Graph): bool = all {
    s.phase == Idle and graph.top.length() >= 1 and graph.top.nth(0) == 0,
    s' = { ...s, graph: graph, phase: CheckComponents },
  }

  pure def componentResult(graph: Graph): Result = {
    val allRefs = graph.top.concat(graph.nested)
    if (not(graph.rootOK)) WrongRoot
    else if (graph.top.length() == 1) EmptyGraph
    else if (distinct(allRefs).size() != allRefs.length()) DuplicateComponent
    else if (not(graph.identitiesOK)) MissingIdentity
    else Accepted
  }

  pure def rowRefs(graph: Graph): Set[int] = graph.rows.indices().map(i => graph.rows.nth(i).ref)

  pure def rowResult(graph: Graph): Result =
    if (rowRefs(graph).size() != graph.rows.length()) DuplicateRow
    else if (rowRefs(graph) != distinct(graph.top)) WrongNodes
    else Accepted

  pure def validEdges(graph: Graph): bool = graph.rows.indices().forall(i => {
    val edges = graph.rows.nth(i).edges
    distinct(edges).size() == edges.length() and distinct(edges).subseteq(distinct(graph.top))
  })

  pure def memberResult(graph: Graph): Result =
    if (not(graph.membersOK)) WrongMember
    else if (graph.vendorCount != 1) WrongVendorCount
    else if (not(graph.vendorOK)) BadVendor
    else Accepted

  pure def report(state: State, result: Result, nextPhase: Phase): State =
    if (result == Accepted) { ...state, phase: nextPhase }
    else { ...state, phase: Done, result: result }

  pure def extensions(graph: Graph, known: Set[int]): Set[int] = graph.rows.foldl(known, (reached, entry) =>
    if (known.contains(entry.ref)) reached.union(distinct(entry.edges)) else reached)

  pure def referenceReach(graph: Graph): Set[int] = graph.top.foldl(Set(0),
    (known, _) => extensions(graph, known))

  pure def edgeBudget(graph: Graph): int = 1 + graph.rows.foldl(0, (total, entry) => total + entry.edges.length())

  pure def referenceResult(graph: Graph): Result = {
    val components = componentResult(graph)
    val rows = rowResult(graph)
    if (components != Accepted) components
    else if (rows != Accepted) rows
    else if (not(validEdges(graph))) BadEdge
    else if (referenceReach(graph) != distinct(graph.top)) Unreachable
    else memberResult(graph)
  }

  action advance(rejectRepeat: bool): bool = all {
    not(s.phase.in(Set(Idle, Done))),
    s' = match s.phase {
      | CheckComponents => report(s, componentResult(s.graph), CheckRows)
      | CheckRows => report(s, rowResult(s.graph), CheckEdges)
      | CheckEdges => report({ ...s, pending: [0] }, if (validEdges(s.graph)) Accepted else BadEdge, Walk)
      | Walk => {
        if (s.pending.length() == 0) report(s,
          if (s.seen == distinct(s.graph.top)) Accepted else Unreachable, CheckMembers)
        else {
          val last = s.pending.length() - 1
          val ref = s.pending.nth(last)
          val popped = { ...s, pending: s.pending.slice(0, last), pops: s.pops + 1 }
          if (s.seen.contains(ref))
            (if (rejectRepeat) { ...popped, phase: Done, result: BadEdge } else popped)
          else {
            val edges = s.graph.rows.foldl([], (found, entry) => if (entry.ref == ref) entry.edges else found)
            { ...popped, pending: popped.pending.concat(edges), seen: s.seen.union(Set(ref)) }
          }
        }
      }
      | CheckMembers => { ...s, phase: Done, result: memberResult(s.graph) }
      | _ => s
    },
  }

  pure val cases = Set(base, cycle, detachedCycle, nestedOnly, nestedRow, nestedCollision,
    badEdge, duplicateEdge, duplicateRow, { ...base, rootOK: false },
    { ...base, top: [0] }, { ...base, identitiesOK: false },
    { ...base, rows: base.rows.slice(0, 3) }, { ...base, membersOK: false },
    { ...base, vendorCount: 2 }, { ...base, vendorOK: false })

  action step = if (s.phase == Idle) {
    nondet graph = cases.oneOf()
    begin(graph)
  } else advance(false)

  action scenario(graph: Graph): bool = if (s.phase == Idle) begin(graph) else advance(false)
  action reachableCycleStep = scenario(cycle)
  action detachedCycleStep = scenario(detachedCycle)
  action nestedOnlyStep = scenario(nestedOnly)
  action nestedRowStep = scenario(nestedRow)
  action nestedCollisionStep = scenario(nestedCollision)

  action rejectsVisitedStep = if (s.phase == Idle) begin(cycle) else advance(true)

  val Safety = all {
    s.pops <= edgeBudget(s.graph),
    (s.phase == Walk) implies s.seen.union(distinct(s.pending)).subseteq(referenceReach(s.graph)),
    (s.phase == Done) implies s.result == referenceResult(s.graph),
    (s.result == Accepted) implies (s.pending.length() == 0 and s.seen == distinct(s.graph.top)),
  }
}
