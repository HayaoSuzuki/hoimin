// The field values are well typed. This model checks how their containing
// payload is represented as the report reader visits it.
module ReportPayloadShape {
  type Site = BaselineOutput | Executed | MutantOutput | Elapsed | Reused
  type Shape = Named | Positional | ShortPositional
  type Payload = { site: Site, shape: Shape }
  type Phase = Selecting | Checking | Accepted | Rejected
  type State = { phase: Phase, payloads: List[Payload], checked: int }

  var s: State

  pure val namedReport: List[Payload] = [
    { site: BaselineOutput, shape: Named },
    { site: Executed, shape: Named },
    { site: MutantOutput, shape: Named },
    { site: Elapsed, shape: Named },
    { site: Reused, shape: Named },
  ]

  pure def withShape(index: int, shape: Shape): List[Payload] =
    namedReport.slice(0, index).append({ ...namedReport.nth(index), shape: shape })
      .concat(namedReport.slice(index + 1, namedReport.length()))

  pure val possibleReports = Set(0, 1, 2, 3, 4).fold(Set(namedReport), (prior, index) =>
    prior.union(Set(Positional, ShortPositional).map(shape => withShape(index, shape))))

  pure def admitted(payload: Payload, acceptPositional: bool): bool =
    payload.shape == Named or (acceptPositional and
      payload.shape == Positional and payload.site != Elapsed)

  action init = s' = { phase: Selecting, payloads: [], checked: 0 }

  action selectReport(payloads: List[Payload]): bool = all {
    s.phase == Selecting,
    s' = { ...s, phase: Checking, payloads: payloads },
  }

  action inspect(acceptPositional: bool): bool = all {
    s.phase == Checking,
    s' = if (s.checked == s.payloads.length()) { ...s, phase: Accepted }
      else if (admitted(s.payloads.nth(s.checked), acceptPositional)) { ...s, checked: s.checked + 1 }
      else { ...s, phase: Rejected },
  }

  action finished = all {
    s.phase.in(Set(Accepted, Rejected)),
    s' = s,
  }

  action step = any {
    {
      nondet payloads = possibleReports.oneOf()
      selectReport(payloads)
    },
    inspect(false),
    finished,
  }

  action checkReport(payloads: List[Payload], acceptPositional: bool): bool = any {
    selectReport(payloads),
    inspect(acceptPositional),
    finished,
  }

  action namedReportStep = checkReport(namedReport, false)
  action positionalOutputStep = checkReport(withShape(2, Positional), false)
  action acceptsPositionalStep = checkReport(withShape(2, Positional), true)

  val Safety = all {
    s.checked <= s.payloads.length(),
    s.payloads.slice(0, s.checked).foldl(true, (valid, payload) => valid and payload.shape == Named),
    s.phase == Accepted implies s.checked == s.payloads.length(),
    if (s.phase == Rejected)
      s.checked < s.payloads.length() and s.payloads.nth(s.checked).shape != Named
    else true,
  }
}
