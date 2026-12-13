// Post-upload verification captures a wheel digest before the first request.
// The Lean replay covers the ordering across all three platform wheels.
module PyPIIndexVerification {
  type Digest = Unobserved | Original | Replacement
  type Phase = Capturing | Metadata | Download | Provenance | Finished
  type Result = Pending | Verified | InventoryMismatch | DownloadMismatch | SubjectMismatch
  type State = {
    phase: Phase, result: Result, retries: int, staged: Digest,
    firstRead: Digest, expected: Digest, reported: Digest, body: Digest, subject: Digest,
  }

  var s: State

  action init = s' = {
    phase: Capturing, result: Pending, retries: 0, staged: Original,
    firstRead: Unobserved, expected: Unobserved, reported: Unobserved,
    body: Unobserved, subject: Unobserved,
  }

  action replaceStaged(digest: Digest): bool = all {
    s.phase != Finished, digest != Unobserved, digest != s.staged,
    s' = { ...s, staged: digest },
  }

  action capture = all {
    s.phase == Capturing,
    s' = { ...s, phase: Metadata, firstRead: s.staged, expected: s.staged },
  }

  action metadataWithPolicy(digest: Digest, rehash: bool): bool = all {
    s.phase == Metadata, digest != Unobserved,
    val expected = if (rehash) s.staged else s.expected
    val observed = { ...s, expected: expected, reported: digest }
    s' = if (digest == expected) { ...observed, phase: Download }
      else { ...observed, phase: Finished, result: InventoryMismatch },
  }

  action metadata(digest: Digest): bool = metadataWithPolicy(digest, false)

  action downloadWithPolicy(digest: Digest, reread: bool): bool = all {
    s.phase == Download, digest != Unobserved,
    val expected = if (reread) s.staged else s.expected
    val observed = { ...s, body: digest }
    s' = if (digest == expected) { ...observed, phase: Provenance }
      else { ...observed, phase: Finished, result: DownloadMismatch },
  }

  action download(digest: Digest): bool = downloadWithPolicy(digest, false)

  action provenanceWithPolicy(digest: Digest, reread: bool): bool = all {
    s.phase == Provenance, digest != Unobserved,
    val expected = if (reread) s.staged else s.expected
    s' = { ...s, phase: Finished, subject: digest,
      result: if (digest == expected and digest == s.body) Verified else SubjectMismatch },
  }

  action provenance(digest: Digest): bool = provenanceWithPolicy(digest, false)

  // The retry timing and exhaustion rules are covered by PyPIPropagation.
  action retry404 = all {
    s.phase.in(Set(Metadata, Download, Provenance)), s.retries < 2,
    s' = { ...s, phase: Metadata, retries: s.retries + 1,
      reported: Unobserved, body: Unobserved, subject: Unobserved },
  }

  action step = {
    nondet digest = Set(Original, Replacement).oneOf()
    any { capture, replaceStaged(digest), metadata(digest), download(digest), provenance(digest), retry404 }
  }

  action replaceDuringDownloadStep =
    if (s.phase == Capturing) capture
    else if (s.phase == Metadata) metadata(Original)
    else if (s.staged == Original) replaceStaged(Replacement)
    else download(Replacement)

  action retryAfterReplacementWithPolicy(rehash: bool): bool =
    if (s.phase == Capturing) capture
    else if (s.phase == Metadata)
      if (s.retries == 0) metadata(Original) else metadataWithPolicy(Replacement, rehash)
    else if (s.phase == Download)
      download(if (s.retries == 0) Original else Replacement)
    else if (s.retries > 0) provenance(Replacement)
    else if (s.staged == Original) replaceStaged(Replacement)
    else retry404

  action retryAfterReplacementStep = retryAfterReplacementWithPolicy(false)
  action rehashesAfterRetryStep = retryAfterReplacementWithPolicy(true)

  action retryAfterMetadataMissing(rehash: bool): bool = match s.phase {
    | Capturing => capture
    | Metadata =>
      if (s.retries == 0) retry404
      else if (s.staged == Original) replaceStaged(Replacement)
      else metadataWithPolicy(Replacement, rehash)
    | Download => download(Replacement)
    | Provenance => provenance(Replacement)
    | Finished => s' = s
  }

  action rejectsReplacementAfterMissingMetadataStep = retryAfterMetadataMissing(false)
  action capturesAfterMissingMetadataStep = retryAfterMetadataMissing(true)

  val Safety = all {
    (s.phase != Capturing) implies (s.firstRead != Unobserved and s.expected == s.firstRead),
    (s.result == Verified) implies all {
      s.reported == s.firstRead, s.body == s.firstRead, s.subject == s.firstRead,
    },
  }
}
