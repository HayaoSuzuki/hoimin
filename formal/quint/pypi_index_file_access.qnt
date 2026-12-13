module PyPIIndexFileAccess {
  type Phase = Download | Provenance | Signature | Bundle | BuildIdentity | Finished | Waiting
  type Predicate = Build | Publish
  type Entry = Vacant | Linked | Regular | Fifo
  type Digest = Approved | Replacement
  type Result = Pending | Verified | Occupied | NonRegular | Mismatch | InvalidProof
  type State = { phase: Phase, result: Result, retries: int, signatures: Set[Predicate],
    identityChecked: bool, peerChanged: bool }

  var s: State

  pure val required = Set(Build, Publish)
  pure val digests = Set(Approved, Replacement)
  pure val destinations = Set(Vacant, Linked)
  pure val sources = Set(Regular, Fifo)

  action init = s' = { phase: Download, result: Pending, retries: 0, signatures: Set(),
    identityChecked: false, peerChanged: false }

  action downloadWithPolicy(entry: Entry, digest: Digest, exclusive: bool): bool = all {
    s.phase == Download and entry.in(destinations),
    s' = if (entry == Linked and exclusive) { ...s, phase: Finished, result: Occupied }
      else if (digest != Approved) { ...s, phase: Finished, result: Mismatch,
        peerChanged: s.peerChanged or entry == Linked }
      else { ...s, phase: Provenance, peerChanged: s.peerChanged or entry == Linked },
  }

  action download(entry: Entry, digest: Digest): bool = downloadWithPolicy(entry, digest, true)

  action provenance(valid: bool): bool = all {
    s.phase == Provenance,
    s' = if (valid) { ...s, phase: Signature }
      else { ...s, phase: Finished, result: InvalidProof },
  }

  action signatureWithPolicy(predicate: Predicate, entry: Entry, digest: Digest,
    valid: bool, nonblocking: bool): bool = all {
    s.phase == Signature and predicate.in(required.exclude(s.signatures)) and entry.in(sources),
    val signatures = s.signatures.union(Set(predicate))
    s' = if (entry == Fifo and not(nonblocking)) { ...s, phase: Waiting }
      else if (entry == Fifo) { ...s, phase: Finished, result: NonRegular }
      else if (digest != Approved) { ...s, phase: Finished, result: Mismatch }
      else if (not(valid)) { ...s, phase: Finished, result: InvalidProof }
      else if (predicate == Build) { ...s, signatures: signatures, phase: Bundle }
      else if (s.identityChecked) { ...s, signatures: signatures, phase: Finished, result: Verified }
      else { ...s, signatures: signatures },
  }

  action signature(predicate: Predicate, entry: Entry, digest: Digest, valid: bool): bool =
    signatureWithPolicy(predicate, entry, digest, valid, true)

  action bundleWithPolicy(entry: Entry, exclusive: bool): bool = all {
    s.phase == Bundle and entry.in(destinations),
    s' = if (entry == Linked and exclusive) { ...s, phase: Finished, result: Occupied }
      else { ...s, phase: BuildIdentity, peerChanged: s.peerChanged or entry == Linked },
  }

  action bundle(entry: Entry): bool = bundleWithPolicy(entry, true)

  action buildIdentity(valid: bool): bool = all {
    s.phase == BuildIdentity,
    s' = if (not(valid)) { ...s, phase: Finished, result: InvalidProof }
      else if (s.signatures == required) { ...s, identityChecked: true, phase: Finished, result: Verified }
      else { ...s, identityChecked: true, phase: Signature },
  }

  // A 404 discards the scratch files and keeps the approved digest.
  action retry404 = all {
    s.phase.in(Set(Download, Provenance)) and s.retries < 2,
    s' = { ...s, phase: Download, retries: s.retries + 1 },
  }

  action step = match s.phase {
    | Download => {
      nondet entry = destinations.oneOf()
      nondet digest = digests.oneOf()
      any { download(entry, digest), retry404 }
    }
    | Provenance => {
      nondet valid = Bool.oneOf()
      any { provenance(valid), retry404 }
    }
    | Signature => {
      nondet predicate = required.exclude(s.signatures).oneOf()
      nondet entry = sources.oneOf()
      nondet digest = digests.oneOf()
      nondet valid = Bool.oneOf()
      signature(predicate, entry, digest, valid)
    }
    | Bundle => {
      nondet entry = destinations.oneOf()
      bundle(entry)
    }
    | BuildIdentity => {
      nondet valid = Bool.oneOf()
      buildIdentity(valid)
    }
    | _ => s' = s
  }

  action secondSignaturePipe(nonblocking: bool): bool = match s.phase {
    | Download => download(Vacant, Approved)
    | Provenance => provenance(true)
    | Signature => if (s.identityChecked) signatureWithPolicy(Publish, Fifo, Approved, true, nonblocking)
      else signature(Build, Regular, Approved, true)
    | Bundle => bundle(Vacant)
    | BuildIdentity => buildIdentity(true)
    | _ => s' = s
  }

  action secondSignaturePipeStep = secondSignaturePipe(true)
  action waitsOnSecondSignatureStep = secondSignaturePipe(false)

  action occupiedBundle(exclusive: bool): bool = match s.phase {
    | Download => download(Vacant, Approved)
    | Provenance => provenance(true)
    | Signature => if (s.signatures.size() == 0) signature(Build, Regular, Approved, true)
      else signature(Publish, Regular, Approved, true)
    | Bundle => bundleWithPolicy(Linked, exclusive)
    | BuildIdentity => buildIdentity(true)
    | _ => s' = s
  }

  action occupiedBundleStep = occupiedBundle(true)
  action truncatesBundleStep = occupiedBundle(false)

  val Safety = all {
    s.phase != Waiting,
    not(s.peerChanged),
    (s.phase == Finished) iff s.result != Pending,
    s.identityChecked implies s.signatures.contains(Build),
    s.result == Verified implies s.signatures == required and s.identityChecked,
    s.phase.in(Set(Download, Provenance)) implies s.signatures == Set() and not(s.identityChecked),
  }
}
