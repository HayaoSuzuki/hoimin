// The field values are well typed. This model checks how their containing
// payload is represented as the report reader visits it.
module ReportPayloadShape {
  type Site = BaselineOutput | Executed | MutantOutput | Elapsed | Reused
    | OutcomeTag | TerminationTag | BaselineTerminationTag | OutputState | ReuseStatus
    | ReportedStatus | ControlledMode | BaselineMode | MutantMode
  type Shape = Named | Positional | ShortPositional | VariantName | NullObject | TaggedPayload | BarePayloadTag
  type Payload = { site: Site, shape: Shape }
  type Substitution = { index: int, shape: Shape }
  type Report = NamedReport | ChangedRecord(Substitution) | VariantReport(Payload)
  type Phase = Selecting | Checking | Accepted | Rejected
  type State = { phase: Phase, report: Report, checked: int }

  var s: State

  pure val namedReport: List[Payload] = [
    { site: BaselineOutput, shape: Named },
    { site: Executed, shape: Named },
    { site: MutantOutput, shape: Named },
    { site: Elapsed, shape: Named },
    { site: Reused, shape: Named },
  ]

  pure def withShape(index: int, shape: Shape): Report =
    ChangedRecord({ index: index, shape: shape })

  pure def payloads(report: Report): List[Payload] = match report {
    | NamedReport => namedReport
    | ChangedRecord(change) => namedReport.slice(0, change.index)
        .append({ ...namedReport.nth(change.index), shape: change.shape })
        .concat(namedReport.slice(change.index + 1, namedReport.length()))
    | VariantReport(payload) => [namedReport.nth(0), payload]
  }

  pure def variantReport(site: Site, shape: Shape): Report = VariantReport({ site: site, shape: shape })
  pure val payloadTags = Set(OutcomeTag, TerminationTag, BaselineTerminationTag)
  pure val stringOnlySites = Set(OutputState, ReuseStatus, ReportedStatus, ControlledMode, BaselineMode, MutantMode)
  pure val variantReports =
    stringOnlySites.fold(Set(), (prior, site) =>
      prior.union(Set(VariantName, NullObject).map(shape => variantReport(site, shape))))
    .union(payloadTags.fold(Set(), (prior, site) =>
      prior.union(Set(VariantName, NullObject, TaggedPayload, BarePayloadTag)
        .map(shape => variantReport(site, shape)))))

  pure val possibleReports = Set(0, 1, 2, 3, 4).fold(Set(NamedReport), (prior, index) =>
    prior.union(Set(Positional, ShortPositional).map(shape => withShape(index, shape))))
    .union(variantReports)

  pure def canonicalPayload(payload: Payload): bool =
    if (payload.site.in(payloadTags))
      payload.shape.in(Set(VariantName, TaggedPayload))
    else if (payload.site.in(stringOnlySites)) payload.shape == VariantName
    else payload.shape == Named

  pure def admitted(payload: Payload, acceptPositional: bool, acceptUnitObject: bool): bool =
    canonicalPayload(payload) or
      (acceptPositional and payload.shape == Positional and payload.site != Elapsed) or
      (acceptUnitObject and payload.shape == NullObject)

  action init = s' = { phase: Selecting, report: NamedReport, checked: 0 }

  action selectReport(report: Report): bool = all {
    s.phase == Selecting,
    s' = { ...s, phase: Checking, report: report },
  }

  action inspect(acceptPositional: bool, acceptUnitObject: bool): bool = all {
    s.phase == Checking,
    val inputs = payloads(s.report)
    s' = if (s.checked == inputs.length()) { ...s, phase: Accepted }
      else if (admitted(inputs.nth(s.checked), acceptPositional, acceptUnitObject)) { ...s, checked: s.checked + 1 }
      else { ...s, phase: Rejected },
  }

  action finished = all {
    s.phase.in(Set(Accepted, Rejected)),
    s' = s,
  }

  action step = any {
    {
      nondet report = possibleReports.oneOf()
      selectReport(report)
    },
    inspect(false, false),
    finished,
  }

  action checkReport(report: Report, acceptPositional: bool, acceptUnitObject: bool): bool = any {
    selectReport(report),
    inspect(acceptPositional, acceptUnitObject),
    finished,
  }

  action namedReportStep = checkReport(NamedReport, false, false)
  action positionalOutputStep = checkReport(withShape(2, Positional), false, false)
  action acceptsPositionalStep = checkReport(withShape(2, Positional), true, false)
  action unitObjectStep = checkReport(variantReport(OutputState, NullObject), false, false)
  action acceptsUnitObjectStep = checkReport(variantReport(OutputState, NullObject), false, true)

  val Safety = {
    val inputs = payloads(s.report)
    all {
      s.checked <= inputs.length(),
      inputs.slice(0, s.checked).foldl(true, (valid, payload) => valid and canonicalPayload(payload)),
      s.phase == Accepted implies s.checked == inputs.length(),
      if (s.phase == Rejected)
        s.checked < inputs.length() and not(canonicalPayload(inputs.nth(s.checked)))
      else true,
    }
  }
}
