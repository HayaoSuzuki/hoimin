// A partial or rejected copy remains in a private staging directory.
// Publishing an approved directory is one exclusive filesystem operation.
module PyPIDirectoryPublication {
  type Writer = A | B
  type Output = Missing | Foreign | Verified(Writer)
  type Phase = Idle | Copying | Partial | Copied | Approved | Done | Exited
  type State = { phases: Writer -> Phase, output: Output, firstOwner: Output }

  var s: State
  pure val writers = Set(A, B)

  action init = s' = { phases: writers.mapBy(_ => Idle), output: Missing, firstOwner: Missing }

  def canStart(writer: Writer): bool =
    s.phases.get(writer).in(Set(Idle, Done, Exited)) and s.output == Missing

  action start(writer: Writer): bool = all {
    canStart(writer),
    s' = { ...s, phases: s.phases.put(writer, Copying) },
  }

  action transfer(writer: Writer, before: Phase, after: Phase): bool = all {
    s.phases.get(writer) == before,
    s' = { ...s, phases: s.phases.put(writer, after) },
  }

  action review(writer: Writer, matches: bool): bool =
    transfer(writer, Copied, if (matches) Approved else Done)

  action occupy = all {
    s.output == Missing,
    s' = { ...s, output: Foreign, firstOwner: Foreign },
  }

  action publish(writer: Writer, overwrite: bool): bool = all {
    s.phases.get(writer) == Approved,
    val vacant = s.output == Missing
    s' = { ...s, phases: s.phases.put(writer, Done),
      output: if (vacant or overwrite) Verified(writer) else s.output,
      firstOwner: if (vacant) Verified(writer) else s.firstOwner },
  }

  action interrupt(writer: Writer): bool = all {
    s.phases.get(writer).in(Set(Copying, Partial, Copied, Approved, Done)),
    s' = { ...s, phases: s.phases.put(writer, Exited) },
  }

  action step = {
    nondet writer = writers.oneOf()
    nondet matches = Bool.oneOf()
    any {
      start(writer), transfer(writer, Copying, Partial), transfer(writer, Partial, Copied),
      review(writer, matches), occupy, publish(writer, false), interrupt(writer), s' = s,
    }
  }

  action publishAfterContender(overwrite: bool): bool = match s.phases.get(A) {
    | Idle => start(A)
    | Copying => transfer(A, Copying, Partial)
    | Partial => transfer(A, Partial, Copied)
    | Copied => review(A, true)
    | Approved => if (s.output == Missing) occupy else publish(A, overwrite)
    | _ => s' = s
  }

  action refusesLateContenderStep = publishAfterContender(false)
  action overwritesEmptyContenderStep = publishAfterContender(true)

  val Safety = s.output == s.firstOwner
}
