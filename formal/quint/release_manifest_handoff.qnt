// The ZIP receipt identifies stored archive bytes. The manifest receipt is
// issued by assembly before the archive is uploaded or unpacked.
module ReleaseManifestHandoff {
  type Manifest = Approved | Replacement
  type Payload = Coherent(Manifest) | StaleManifest | MissingArchive
  type Receipt = ManifestDigest(Manifest) | MissingReceipt | MalformedReceipt
  type Phase = Assembling | Assembled | Uploaded | Unpacked | Accepted | Failed
  type State = {
    phase: Phase, approved: Manifest, receipt: Receipt, staged: Payload,
    zipReceipt: Payload, downloaded: Payload,
  }

  var s: State
  pure val bundles = Set(Coherent(Approved), Coherent(Replacement), StaleManifest)
  pure val sides = Set(MissingReceipt, MalformedReceipt)

  action init = s' = {
    phase: Assembling, approved: Approved, receipt: MissingReceipt,
    staged: MissingArchive, zipReceipt: MissingArchive, downloaded: MissingArchive,
  }

  action assemble(manifest: Manifest, installed: bool): bool = all {
    s.phase == Assembling,
    s' = if (installed)
      { ...s, phase: Assembled, approved: manifest, receipt: ManifestDigest(manifest),
        staged: Coherent(manifest) }
    else { ...s, phase: Failed },
  }

  action replaceStaged(payload: Payload): bool = all {
    s.phase.in(Set(Assembled, Unpacked)), s.staged != payload, bundles.contains(payload),
    s' = { ...s, staged: payload },
  }

  action loseReceipt(receipt: Receipt): bool = all {
    s.phase.in(Set(Assembled, Uploaded, Unpacked)), sides.contains(receipt), s.receipt != receipt,
    s' = { ...s, receipt: receipt },
  }

  action upload = all {
    s.phase == Assembled,
    s' = { ...s, phase: Uploaded, zipReceipt: s.staged },
  }

  action unpack(payload: Payload): bool = all {
    s.phase == Uploaded,
    s' = if (payload == s.zipReceipt)
      { ...s, phase: Unpacked, downloaded: payload, staged: payload }
    else { ...s, phase: Failed },
  }

  action consume(requireReceipt: bool): bool = all {
    s.phase == Unpacked,
    val verified = match s.staged {
      | Coherent(manifest) => not(requireReceipt) or s.receipt == ManifestDigest(manifest)
      | _ => false
    }
    s' = { ...s, phase: if (verified) Accepted else Failed },
  }

  action step = any {
    {
      nondet manifest = Set(Approved, Replacement).oneOf()
      nondet ok = Set(false, true).oneOf()
      assemble(manifest, ok)
    },
    { nondet payload = bundles.oneOf() replaceStaged(payload) },
    { nondet receipt = sides.oneOf() loseReceipt(receipt) },
    upload,
    { nondet payload = bundles.union(Set(MissingArchive)).oneOf() unpack(payload) },
    consume(true),
  }

  action replacementAfterUnpackWithPolicy(requireReceipt: bool): bool = match s.phase {
    | Assembling => assemble(Approved, true)
    | Assembled => upload
    | Uploaded => unpack(Coherent(Approved))
    | Unpacked =>
      if (s.staged == Coherent(Approved)) replaceStaged(Coherent(Replacement))
      else consume(requireReceipt)
    | _ => s' = s
  }

  action replacedAfterUnpackStep = replacementAfterUnpackWithPolicy(true)
  action trustsLocalManifestStep = replacementAfterUnpackWithPolicy(false)

  action replacedBeforeUploadStep = match s.phase {
    | Assembling => assemble(Approved, true)
    | Assembled =>
      if (s.staged == Coherent(Approved)) replaceStaged(Coherent(Replacement)) else upload
    | Uploaded => unpack(Coherent(Replacement))
    | Unpacked => consume(true)
    | _ => s' = s
  }

  val Safety = all {
    (s.phase == Assembling) implies s.receipt == MissingReceipt,
    (s.phase == Accepted) implies all {
      s.downloaded == s.zipReceipt, s.downloaded != MissingArchive,
      s.receipt == ManifestDigest(s.approved), s.staged == Coherent(s.approved),
    },
  }
}
