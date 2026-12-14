// The parent and draft leases are available. No other process changes
// either inventory between attempts. A restart forgets both validations.
module ReleaseLegacyChecksum {
  type Nested = Absent | Empty | Marker | Partial | Unmarked | Invalid
  type Phase = Start | Inspect | Removing | BadOuter | MissingMarker | BadEntry | Cleared
  type State = { phase: Phase, initial: Nested, nested: Nested, badOuter: bool, asset: bool }
  var s: State

  action init = s' = { phase: Start, initial: Absent, nested: Absent, badOuter: false, asset: true }

  action openDraft(nested: Nested, bad: bool): bool = all {
    s.phase == Start,
    s' = { ...s, phase: Inspect, initial: nested, nested: nested, badOuter: bad },
  }

  action inspect = all {
    s.phase == Inspect,
    s' = { ...s, phase: if (s.badOuter) BadOuter else match s.nested {
      | Unmarked => MissingMarker
      | Invalid => BadEntry
      | _ => Removing
    } },
  }

  // Each unlink or rmdir commits separately. A cut immediately after
  // the operation leaves the next process to inspect the remaining files.
  action removeOne(restart: bool, markerFirst: bool): bool = all {
    s.phase == Removing,
    s' = if (s.nested == Absent) { ...s, asset: false, phase: Cleared }
      else { ...s, phase: if (restart) Inspect else Removing, nested: match s.nested {
        | Partial => if (markerFirst) Unmarked else Marker
        | Marker => Empty
        | Empty => Absent
        | _ => s.nested
      } },
  }

  action step = match s.phase {
    | Start => {
        nondet bad = Set(false, true).oneOf()
        nondet inventory = Set(Absent, Empty, Marker, Partial, Unmarked, Invalid).oneOf()
        openDraft(inventory, bad)
      }
    | Inspect => inspect
    | Removing => any { removeOne(true, false), removeOne(false, false) }
    | Cleared => s' = s
    | _ => s' = { ...s, phase: Inspect }
  }

  action schedule(markerFirst: bool): bool = match s.phase {
    | Start => openDraft(Partial, false)
    | Inspect => inspect
    | Removing => removeOne(true, markerFirst)
    | _ => s' = s
  }

  action retryStep = schedule(false)
  action removesMarkerFirstStep = schedule(true)

  val refused = s.badOuter or s.initial.in(Set(Unmarked, Invalid))
  val Safety = all {
    refused implies (s.nested == s.initial and s.asset and s.phase != Removing),
    not(refused) implies (match s.initial {
      | Partial => s.nested.in(Set(Partial, Marker, Empty, Absent))
      | Marker => s.nested.in(Set(Marker, Empty, Absent))
      | Empty => s.nested.in(Set(Empty, Absent))
      | _ => s.nested == Absent
    }),
    (not(s.asset) iff s.phase == Cleared),
    s.phase == Cleared implies s.nested == Absent,
    s.phase == BadOuter implies s.badOuter,
    s.phase == MissingMarker implies (not(s.badOuter) and s.initial == Unmarked),
    s.phase == BadEntry implies (not(s.badOuter) and s.initial == Invalid),
  }
}
