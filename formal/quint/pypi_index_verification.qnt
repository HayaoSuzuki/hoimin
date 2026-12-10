// A representative wheel's digest must survive every index request and retry.
// The Lean replay covers the ordering across all three platform wheels.
module PyPIIndexVerification {
  type Digest = Unobserved | Original | Replacement
  type Phase = Metadata | Download | Provenance | Finished
  type Result = Pending | Verified | InventoryMismatch | DownloadMismatch | SubjectMismatch
  type State = {
    phase: Phase, result: Result, retries: int, staged: Digest,
    firstRead: Digest, expected: Digest, reported: Digest, body: Digest, subject: Digest,
  }

  var s: State

  action init = s' = {
    phase: Metadata, result: Pending, retries: 0, staged: Original,
    firstRead: Unobserved, expected: Unobserved, reported: Unobserved,
    body: Unobserved, subject: Unobserved,
  }

  action replaceStaged(digest: Digest): bool = all {
    s.phase != Finished, digest != Unobserved, digest != s.staged,
    s' = { ...s, staged: digest },
  }

  action metadataWithPolicy(digest: Digest, rehash: bool): bool = all {
    s.phase == Metadata, digest != Unobserved,
    val firstRead = if (s.firstRead == Unobserved) s.staged else s.firstRead
    val expected = if (s.expected == Unobserved or rehash) s.staged else s.expected
    val observed = { ...s, firstRead: firstRead, expected: expected, reported: digest }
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
    s.phase != Finished, s.retries < 2,
    s' = { ...s, phase: Metadata, retries: s.retries + 1,
      reported: Unobserved, body: Unobserved, subject: Unobserved },
  }

  action step = {
    nondet digest = Set(Original, Replacement).oneOf()
    any { replaceStaged(digest), metadata(digest), download(digest), provenance(digest), retry404 }
  }

  action replaceDuringDownloadStep =
    if (s.phase == Metadata) metadata(Original)
    else if (s.staged == Original) replaceStaged(Replacement)
    else download(Replacement)

  action retryAfterReplacementWithPolicy(rehash: bool): bool =
    if (s.phase == Metadata)
      if (s.retries == 0) metadata(Original) else metadataWithPolicy(Replacement, rehash)
    else if (s.phase == Download)
      download(if (s.retries == 0) Original else Replacement)
    else if (s.retries > 0) provenance(Replacement)
    else if (s.staged == Original) replaceStaged(Replacement)
    else retry404

  action retryAfterReplacementStep = retryAfterReplacementWithPolicy(false)
  action rehashesAfterRetryStep = retryAfterReplacementWithPolicy(true)

  val Safety = (s.result == Verified) implies all {
    s.firstRead != Unobserved, s.reported == s.firstRead,
    s.body == s.firstRead, s.subject == s.firstRead,
  }
}
