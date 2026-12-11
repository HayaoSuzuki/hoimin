module SmokeArtifactSnapshot {
  type Digest = Unseen | Original | Replacement
  type Kind = Archive | LinuxArchive | Wheel | AbiWheel
  type Use = Extract | Elf | Metadata | Abi | Uvx | Pip | Execute | Report
  type Receipt = Standalone | Approved(Digest) | InvalidManifest | MissingAsset
  type FileKind = Regular | LinkedRegular | Fifo | Directory | Missing
  type Phase = Choosing | Ready | Copying | OpeningManifest | Authorizing | WaitingForWriter
    | Exercising | Done | Refused
  type State = {
    phase: Phase, kind: Kind, receipt: Receipt, source: Digest, assertionsEnabled: bool,
    artifactKind: FileKind, manifestKind: FileKind, manifestMatches: bool,
    openedArtifact: Digest, copied: Digest, openedManifestMatches: bool,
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
    assertionsEnabled: true,
    artifactKind: Regular, manifestKind: Regular, manifestMatches: true,
    openedArtifact: Unseen, copied: Unseen, openedManifestMatches: false,
    captured: Unseen, installed: Unseen, observed: [],
  }

  action chooseRuntime(kind: Kind, receipt: Receipt, assertionsEnabled: bool, check: bool): bool = all {
    s.phase == Choosing,
    s' = { ...s, kind: kind, receipt: receipt, assertionsEnabled: assertionsEnabled,
      phase: if (assertionsEnabled or not(check)) Ready else Refused },
  }

  action choose(kind: Kind, receipt: Receipt): bool = chooseRuntime(kind, receipt, true, true)

  action changeSource(digest: Digest): bool = all {
    s.phase.in(Set(Ready, Copying, Exercising)), digest != s.source,
    s' = { ...s, source: digest },
  }

  pure def regular(kind: FileKind): bool = kind.in(Set(Regular, LinkedRegular))

  action changeArtifactKind(kind: FileKind): bool = all {
    s.phase.in(Set(Ready, Copying)), kind != s.artifactKind,
    s' = { ...s, artifactKind: kind },
  }

  action changeManifest(kind: FileKind, matches: bool): bool = all {
    s.phase.in(Set(Ready, OpeningManifest, Authorizing)),
    kind != s.manifestKind or matches != s.manifestMatches,
    s' = { ...s, manifestKind: kind, manifestMatches: matches },
  }

  action openArtifact(blocking: bool): bool = all {
    s.phase == Ready,
    s' = if (regular(s.artifactKind) and s.source != Unseen) {
      ...s, openedArtifact: s.source, phase: Copying,
    } else {
      ...s, phase: if (blocking and s.artifactKind == Fifo) WaitingForWriter else Refused,
    },
  }

  action copyArtifact(reopen: bool): bool = all {
    s.phase == Copying,
    val copied = if (not(reopen)) s.openedArtifact
      else if (regular(s.artifactKind)) s.source
      else Unseen
    s' = if (copied == Unseen) { ...s, phase: Refused }
      else if (s.receipt == Standalone) { ...s, phase: Exercising, captured: copied, copied: copied }
      else { ...s, phase: OpeningManifest, copied: copied },
  }

  action openManifest(blocking: bool): bool = all {
    s.phase == OpeningManifest,
    s' = if (regular(s.manifestKind)) {
      ...s, openedManifestMatches: s.manifestMatches, phase: Authorizing,
    } else {
      ...s, phase: if (blocking and s.manifestKind == Fifo) WaitingForWriter else Refused,
    },
  }

  action authorizeManifest(requireApproval: bool, reopen: bool): bool = all {
    s.phase == Authorizing,
    val matches = if (reopen) regular(s.manifestKind) and s.manifestMatches else s.openedManifestMatches
    val approved = matches and s.receipt == Approved(s.copied)
    s' = if (approved or not(requireApproval)) { ...s, phase: Exercising, captured: s.copied }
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
  pure val fileKinds = Set(Regular, LinkedRegular, Fifo, Directory, Missing)
  action step = any {
    {
      nondet kind = Set(Archive, LinuxArchive, Wheel, AbiWheel).oneOf()
      nondet receipt = receipts.oneOf()
      nondet assertionsEnabled = Set(true, false).oneOf()
      chooseRuntime(kind, receipt, assertionsEnabled, true)
    },
    {
      nondet digest = Set(Original, Replacement, Unseen).oneOf()
      changeSource(digest)
    },
    { nondet kind = fileKinds.oneOf() changeArtifactKind(kind) },
    {
      nondet kind = fileKinds.oneOf()
      nondet matches = Set(true, false).oneOf()
      changeManifest(kind, matches)
    },
    openArtifact(false), copyArtifact(false), openManifest(false), authorizeManifest(true, false), observe(true),
  }

  action changedBeforeArchiveReportWithPolicy(useSnapshot: bool): bool = match s.phase {
    | Choosing => choose(Archive, Approved(Original))
    | Ready => openArtifact(false)
    | Copying => copyArtifact(false)
    | OpeningManifest => openManifest(false)
    | Authorizing => authorizeManifest(true, false)
    | Exercising =>
      if (s.observed.length() == 2 and s.source == Original) changeSource(Replacement)
      else observe(useSnapshot)
    | _ => s' = s
  }

  action changedBeforeReportStep = changedBeforeArchiveReportWithPolicy(true)
  action reopensArchiveForReportStep = changedBeforeArchiveReportWithPolicy(false)

  action changedBeforeSecondInstallStep = match s.phase {
    | Choosing => choose(AbiWheel, Approved(Original))
    | Ready => openArtifact(false)
    | Copying => copyArtifact(false)
    | OpeningManifest => openManifest(false)
    | Authorizing => authorizeManifest(true, false)
    | Exercising =>
      if (s.observed.length() == 3 and s.source == Original) changeSource(Replacement)
      else observe(true)
    | _ => s' = s
  }

  action artifactFifo(blocking: bool): bool = match s.phase {
    | Choosing => choose(Wheel, Approved(Original))
    | Ready => if (s.artifactKind != Fifo) changeArtifactKind(Fifo) else openArtifact(blocking)
    | _ => s' = s
  }
  action rejectsArtifactFifoStep = artifactFifo(false)
  action waitsForArtifactFifoStep = artifactFifo(true)

  action manifestFifo(blocking: bool): bool = match s.phase {
    | Choosing => choose(Archive, Approved(Original))
    | Ready => openArtifact(false)
    | Copying => copyArtifact(false)
    | OpeningManifest =>
        if (s.manifestKind != Fifo) changeManifest(Fifo, true) else openManifest(blocking)
    | _ => s' = s
  }
  action rejectsManifestFifoStep = manifestFifo(false)
  action waitsForManifestFifoStep = manifestFifo(true)

  action optimizedStartup(check: bool): bool =
    if (s.phase == Choosing) chooseRuntime(Wheel, Standalone, false, check)
    else s' = s

  action refusesOptimizedStartupStep = optimizedStartup(true)
  action ignoresValidationStartupStep = optimizedStartup(false)

  action replacedManifestStep = match s.phase {
    | Choosing => choose(Wheel, Approved(Original))
    | Ready => openArtifact(false)
    | Copying => copyArtifact(false)
    | OpeningManifest => openManifest(false)
    | Authorizing =>
        if (s.manifestKind != Fifo) changeManifest(Fifo, true) else authorizeManifest(true, false)
    | Exercising => observe(true)
    | _ => s' = s
  }

  val Safety = all {
    not(s.assertionsEnabled) implies
      (s.phase == Refused and s.openedArtifact == Unseen and s.copied == Unseen and s.observed == []),
    s.phase != WaitingForWriter,
    (s.receipt == Standalone) implies not(s.phase.in(Set(OpeningManifest, Authorizing))),
    (s.copied != Unseen) implies s.copied == s.openedArtifact,
    (s.captured != Unseen) implies
      (s.receipt == Standalone or (s.receipt == Approved(s.captured) and s.openedManifestMatches)),
    s.observed.indices().forall(index => s.observed[index]._2 == s.captured),
  }
}
