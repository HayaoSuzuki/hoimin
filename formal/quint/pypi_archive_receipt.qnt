// The producer receipt identifies the ZIP delivered to each consumer.
module PyPIArchiveReceipt {
  type Phase = Pending | Prepared | Inspected | Finished
  type Archive = Original | Different
  type CatalogDigest = Matches | Missing | Mismatches
  type Selection = Blocked | Extracted(Archive)
  type State = { phase: Phase, receipt: bool, inspection: Selection, publication: Selection }

  var s: State
  action init = s' = {
    phase: Pending, receipt: false, inspection: Blocked, publication: Blocked,
  }

  action prepare(receipt: bool): bool = all {
    s.phase == Pending,
    s' = { ...s, phase: Prepared, receipt: receipt },
  }

  def admitArchive(bytes: Archive, catalog: CatalogDigest, requireReceipt: bool): Selection =
    if (catalog == Mismatches or (requireReceipt and (not(s.receipt) or bytes != Original)))
    Blocked else Extracted(bytes)

  action inspect(bytes: Archive, catalog: CatalogDigest): bool = all {
    s.phase == Prepared,
    s' = { ...s, phase: Inspected, inspection: admitArchive(bytes, catalog, true) },
  }

  action publish(bytes: Archive, catalog: CatalogDigest, requireReceipt: bool): bool = all {
    s.phase == Inspected,
    s' = { ...s, phase: Finished, publication:
      if (s.inspection == Blocked) Blocked else admitArchive(bytes, catalog, requireReceipt) },
  }

  action step = {
    nondet receipt = Bool.oneOf()
    nondet bytes = Set(Original, Different).oneOf()
    nondet catalog = Set(Matches, Missing, Mismatches).oneOf()
    any { prepare(receipt), inspect(bytes, catalog), publish(bytes, catalog, true), s' = s }
  }

  action changedArchiveStep(requireReceipt: bool): bool = match s.phase {
    | Pending => prepare(true)
    | Prepared => inspect(Original, Missing)
    | Inspected => publish(Different, Missing, requireReceipt)
    | Finished => s' = s
  }

  action rejectsDifferentArchiveStep = changedArchiveStep(true)
  action trustsCatalogDigestAloneStep = changedArchiveStep(false)

  val Safety = all {
    s.inspection != Blocked implies (s.receipt and s.inspection == Extracted(Original)),
    s.publication != Blocked implies (s.receipt and s.publication == s.inspection),
  }
}
