// Smoke, attestation and publication check the validation job's archive receipt.
module ValidatedReleaseArchive {
  type Job = ArchiveSmoke | LinuxAbi | Attest | Publish
  type Archive = Missing | Validated | OtherWithManifest | StaleManifest
  type Status = Pending | Rejected | Accepted(Archive)
  type State = { prepared: bool, receipt: bool, observed: Job -> Status }

  pure val jobs = Set(ArchiveSmoke, LinuxAbi, Attest, Publish)
  var s: State

  action init = s' = { prepared: false, receipt: false, observed: jobs.mapBy(_ => Pending) }

  action prepare(receipt: bool): bool = all {
    not(s.prepared),
    s' = { ...s, prepared: true, receipt: receipt },
  }

  def succeeded(job: Job): bool = match s.observed.get(job) {
    | Accepted(_) => true
    | _ => false
  }

  def dependenciesSucceeded(job: Job): bool = match job {
    | ArchiveSmoke => true
    | LinuxAbi => true
    | Attest => succeeded(ArchiveSmoke) and succeeded(LinuxAbi)
    | Publish => succeeded(Attest)
  }

  def observe(archive: Archive, requireReceipt: bool): Status =
    if (archive.in(Set(Missing, StaleManifest)) or
        (requireReceipt and (not(s.receipt) or archive != Validated)))
    Rejected else Accepted(archive)

  action receive(job: Job, archive: Archive, requireReceipt: bool): bool = all {
    s.prepared,
    s.observed.get(job) == Pending,
    dependenciesSucceeded(job),
    s' = { ...s, observed: s.observed.put(job, observe(archive, requireReceipt)) },
  }

  action step = {
    nondet receipt = Bool.oneOf()
    nondet job = jobs.oneOf()
    nondet archive = Set(Missing, Validated, OtherWithManifest, StaleManifest).oneOf()
    any { prepare(receipt), receive(job, archive, true), s' = s }
  }

  action differentArchiveStep(requireReceipt: bool): bool =
    if (not(s.prepared)) prepare(true)
    else if (not(succeeded(ArchiveSmoke))) receive(ArchiveSmoke, Validated, true)
    else if (not(succeeded(LinuxAbi))) receive(LinuxAbi, Validated, true)
    else if (not(succeeded(Attest))) receive(Attest, Validated, true)
    else if (s.observed.get(Publish) == Pending) receive(Publish, OtherWithManifest, requireReceipt)
    else s' = s

  action refusesAfterAttestationStep = differentArchiveStep(true)
  action trustsEmbeddedManifestStep = differentArchiveStep(false)

  val Safety = all {
    jobs.forall(job => succeeded(job) implies (s.receipt and s.observed.get(job) == Accepted(Validated))),
    succeeded(Attest) implies (succeeded(ArchiveSmoke) and succeeded(LinuxAbi)),
    succeeded(Publish) implies s.observed.get(Publish) == s.observed.get(Attest),
  }
}
