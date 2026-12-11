// The release inventory binds the ID before the tag can be reassigned.
module ReleaseUploadIdentity {
  type Bound = Unavailable | Original | Replacement
  type Phase = Initial | Planned | Finished
  type State = { phase: Phase, tag: Bound, live: Set[Bound],
    selected: Bound, addressed: Bound, wrote: Bound }

  var s: State
  action init = s' = { phase: Initial, tag: Original, live: Set(Original),
    selected: Unavailable, addressed: Unavailable, wrote: Unavailable }

  action plan = all {
    s.phase == Initial,
    s.tag.in(s.live),
    s' = { ...s, phase: Planned, selected: s.tag },
  }

  action reassign(keepOriginal: bool): bool = all {
    s.phase == Planned,
    s' = { ...s, tag: Replacement, live:
      if (keepOriginal) Set(Original, Replacement) else Set(Replacement) },
  }

  action loseTag = all {
    s.phase == Planned,
    s' = { ...s, tag: Unavailable },
  }

  action upload(lookupTag: bool): bool = all {
    s.phase == Planned,
    val addressed = if (lookupTag) s.tag else s.selected
    s' = { ...s, phase: Finished, addressed: addressed,
      wrote: if (addressed.in(s.live)) addressed else Unavailable },
  }

  action step = {
    nondet keepOriginal = Bool.oneOf()
    any { plan, reassign(keepOriginal), loseTag, upload(false), s' = s }
  }

  action reassignedTagStep(lookupTag: bool): bool = match s.phase {
    | Initial => plan
    | Planned => if (s.tag == Original) reassign(false) else upload(lookupTag)
    | Finished => s' = s
  }

  action fixedIdStep = reassignedTagStep(false)
  action rereadsTagStep = reassignedTagStep(true)

  val Safety = all {
    s.phase == Finished implies s.addressed == s.selected,
    s.wrote != Unavailable implies s.wrote == s.selected,
  }
}
