// Two representative builders suffice to interleave a rerun with a retained
// dependency. The Lean replays follow all three real platform jobs.
module ReleaseArtifactHandoff {
  type Reply = Accepted | StoredWithoutReply | MissingOutput | Refused
  type State = {
    attempt: int, tried: Set[int], succeeded: Set[int], receipts: int -> int,
    names: Set[int], available: Set[int], collision: bool,
    assembled: Set[int], expectedInputs: Set[int], downloaded: int, expectedDownload: int,
  }
  var s: State

  pure val builders = Set(1, 2)
  pure val validation = 3
  pure val jobs = builders.union(Set(validation))
  pure def artifactId(job: int, attempt: int): int = 10 * attempt + job

  action init = s' = {
    attempt: 1, tried: Set(), succeeded: Set(), receipts: jobs.mapBy(_ => 0),
    names: Set(), available: Set(), collision: false, assembled: Set(), expectedInputs: Set(),
    downloaded: 0, expectedDownload: 0,
  }

  pure def upload(base: State, job: int, reply: Reply, fixedName: bool): State = {
    val id = artifactId(job, base.attempt)
    // Names are unique within this workflow run. A fixed name shares one key
    // across attempts. An acknowledged upload is the only source of an ID.
    val key = if (fixedName) job else id
    val conflict = base.names.contains(key)
    val visible = not(conflict) and reply != Refused
    val succeeded = visible and reply.in(Set(Accepted, MissingOutput))
    { ...base,
      tried: base.tried.union(Set(job)),
      names: if (visible) base.names.union(Set(key)) else base.names,
      available: if (visible) base.available.union(Set(id)) else base.available,
      succeeded: if (succeeded) base.succeeded.union(Set(job)) else base.succeeded.exclude(Set(job)),
      receipts: base.receipts.put(job, if (visible and reply == Accepted) id else 0),
      collision: base.collision or conflict,
    }
  }

  action buildWithName(job: int, reply: Reply, fixedName: bool): bool = all {
    builders.contains(job), not(s.tried.contains(job)), not(s.tried.contains(validation)),
    s' = upload(s, job, reply, fixedName),
  }

  action build(job: int, reply: Reply): bool = buildWithName(job, reply, false)

  action beginNextAttempt = all {
    s.attempt == 1, s.tried != Set(),
    s' = { ...s, attempt: 2, tried: Set(), downloaded: 0, expectedDownload: 0 },
  }

  action expire(id: int): bool = all {
    s.available.contains(id),
    s' = { ...s, available: s.available.exclude(Set(id)) },
  }

  action validateWithPolicy(reply: Reply, allowPartial: bool): bool = all {
    not(s.tried.contains(validation)), builders.subseteq(s.succeeded),
    val expected = builders.map(job => s.receipts.get(job))
    val found = expected.intersect(s.available)
    val ready = found.size() == builders.size() or (allowPartial and found != Set())
    s' = if (ready) upload({ ...s, assembled: found, expectedInputs: expected }, validation, reply, false)
      else { ...s, tried: s.tried.union(Set(validation)), succeeded: s.succeeded.exclude(Set(validation)),
        receipts: s.receipts.put(validation, 0) },
  }

  action validateBuilds(reply: Reply): bool = validateWithPolicy(reply, false)

  action consumeWithPolicy(useCurrentAttempt: bool): bool = all {
    s.succeeded.contains(validation),
    val expected = s.receipts.get(validation)
    val requested = if (useCurrentAttempt) artifactId(validation, s.attempt) else expected
    s' = { ...s, expectedDownload: expected,
      downloaded: if (s.available.contains(requested)) requested else 0 },
  }

  action consume = consumeWithPolicy(false)

  pure val replies = Set(Accepted, StoredWithoutReply, MissingOutput, Refused)
  action step = any {
    {
      nondet job = builders.oneOf()
      nondet reply = replies.oneOf()
      build(job, reply)
    },
    { nondet reply = replies.oneOf() validateBuilds(reply) },
    { nondet id = s.available.oneOf() expire(id) },
    beginNextAttempt, consume,
  }

  action partialRerunStep =
    if (s.attempt == 1)
      if (not(s.tried.contains(1))) build(1, Accepted)
      else if (not(s.tried.contains(2))) build(2, StoredWithoutReply)
      else beginNextAttempt
    else if (not(s.tried.contains(2))) build(2, Accepted)
    else if (not(s.tried.contains(validation))) validateBuilds(Accepted)
    else consume

  action expiresSelectedArtifactStep =
    if (not(s.tried.contains(1))) build(1, Accepted)
    else if (not(s.tried.contains(2))) build(2, Accepted)
    else if (s.available.contains(12)) expire(12)
    else validateBuilds(Accepted)

  action reusesArtifactNamesStep =
    if (s.tried.contains(1)) beginNextAttempt
    else buildWithName(1, StoredWithoutReply, true)

  action acceptsPartialDownloadsStep =
    if (not(s.tried.contains(1))) build(1, Accepted)
    else if (not(s.tried.contains(2))) build(2, Accepted)
    else if (s.available.contains(12)) expire(12)
    else validateWithPolicy(Accepted, true)

  val Safety = all {
    not(s.collision),
    (s.assembled != Set()) implies
      (s.assembled == s.expectedInputs and s.assembled.size() == builders.size()),
    (s.downloaded != 0) implies s.downloaded == s.expectedDownload,
  }
}
