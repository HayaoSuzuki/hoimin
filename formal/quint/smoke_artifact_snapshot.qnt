module SmokeArtifactSnapshot {
  type Digest = Unseen | Original | Replacement
  type Kind = Archive | LinuxArchive | Wheel | AbiWheel
  type Use = Extract | Elf | Metadata | Abi | Uvx | Pip | Execute | Report
  type Receipt = Standalone | Approved(Digest) | InvalidManifest | MissingAsset
  type Phase = Choosing | Ready | Exercising | Done | Refused
  type State = {
    phase: Phase, kind: Kind, receipt: Receipt, source: Digest,
    captured: Digest, installed: Digest, observed: List[(Use, Digest)],
  }

  var s: State

  pure def pipeline(kind: Kind): List[Use] = match kind {
    | Archive => [Extract, Execute, Report]
    | LinuxArchive => [Extract, Elf, Execute, Report]
    | Wheel => [Metadata, Uvx, Pip, Execute, Report]
    | AbiWheel => [Metadata, Abi, Uvx, Pip, Execute, Report]
  }

  action init = s' = {
    phase: Choosing, kind: Archive, receipt: Standalone, source: Original,
    captured: Unseen, installed: Unseen, observed: [],
  }

  action choose(kind: Kind, receipt: Receipt): bool = all {
    s.phase == Choosing,
    s' = { ...s, kind: kind, receipt: receipt, phase: Ready },
  }

  action changeSource(digest: Digest): bool = all {
    s.phase.in(Set(Ready, Exercising)), digest != s.source,
    s' = { ...s, source: digest },
  }

  action capture(requireApproval: bool): bool = all {
    s.phase == Ready,
    val approved = s.receipt == Standalone or s.receipt == Approved(s.source)
    val available = s.source != Unseen and (approved or not(requireApproval))
    s' = if (available) { ...s, captured: s.source, phase: Exercising }
      else { ...s, phase: Refused },
  }

  action observe(useSnapshot: bool): bool = all {
    s.phase == Exercising,
    val uses = pipeline(s.kind)
    val operation = uses[s.observed.length()]
    val candidate = if (useSnapshot) s.captured else s.source
    val digest = if (operation.in(Set(Elf, Execute))) s.installed else candidate
    val installed = if (operation.in(Set(Extract, Pip))) digest else s.installed
    val seen = s.observed.append((operation, digest))
    s' = { ...s, installed: installed, observed: seen,
      phase: if (seen.length() == uses.length()) Done else Exercising },
  }

  pure val receipts = Set(Standalone, Approved(Original), Approved(Replacement), InvalidManifest, MissingAsset)
  action step = any {
    {
      nondet kind = Set(Archive, LinuxArchive, Wheel, AbiWheel).oneOf()
      nondet receipt = receipts.oneOf()
      choose(kind, receipt)
    },
    {
      nondet digest = Set(Original, Replacement, Unseen).oneOf()
      changeSource(digest)
    },
    capture(true), observe(true),
  }

  action changedBeforeArchiveReportWithPolicy(useSnapshot: bool): bool = match s.phase {
    | Choosing => choose(Archive, Approved(Original))
    | Ready => capture(true)
    | Exercising =>
      if (s.observed.length() == 2 and s.source == Original) changeSource(Replacement)
      else observe(useSnapshot)
    | _ => s' = s
  }

  action changedBeforeReportStep = changedBeforeArchiveReportWithPolicy(true)
  action reopensArchiveForReportStep = changedBeforeArchiveReportWithPolicy(false)

  action changedBeforeSecondInstallStep = match s.phase {
    | Choosing => choose(AbiWheel, Approved(Original))
    | Ready => capture(true)
    | Exercising =>
      if (s.observed.length() == 3 and s.source == Original) changeSource(Replacement)
      else observe(true)
    | _ => s' = s
  }

  val Safety = all {
    (s.captured != Unseen) implies (s.receipt == Standalone or s.receipt == Approved(s.captured)),
    s.observed.indices().forall(index => s.observed[index]._2 == s.captured),
  }
}
