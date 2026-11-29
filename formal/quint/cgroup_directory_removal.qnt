module CgroupDirectoryRemovalSpec {
  const IGNORE_MISSING_FILE: bool
  type Stage = Fresh | Listed | Finished
  type Directory = Present | Removed | Unknown
  type Membership = EmptyFile | LiveMembers | MissingFile | Unreadable
  type Outcome = Pending | Empty | Populated | ReadError | ExistenceError
  type State = { stage: Stage, directory: Directory, membership: Membership, outcome: Outcome }
  var s: State

  action init = s' = { stage: Fresh, directory: Present, membership: EmptyFile, outcome: Pending }
  action enumerate = all { s.stage == Fresh, s' = { ...s, stage: Listed } }

  action inspect(membership: Membership, directory: Directory): bool = all {
    s.stage == Listed,
    val outcome = match membership {
      | EmptyFile => Empty
      | LiveMembers => Populated
      | Unreadable => ReadError
      | MissingFile => if (IGNORE_MISSING_FILE or directory == Removed) Empty else
          (if (directory == Unknown) ExistenceError else ReadError)
    }
    s' = { stage: Finished, directory: directory, membership: membership, outcome: outcome },
  }

  action vanishedStep = any { enumerate, inspect(MissingFile, Removed) }
  action missingFileStep = any { enumerate, inspect(MissingFile, Present) }
  action membersStep = any { enumerate, inspect(LiveMembers, Present) }
  action existenceErrorStep = any { enumerate, inspect(MissingFile, Unknown) }
  action step = any {
    enumerate,
    all {
      nondet membership = Set(EmptyFile, LiveMembers, MissingFile, Unreadable).oneOf()
      nondet directory = Set(Present, Removed, Unknown).oneOf()
      inspect(membership, directory),
    },
  }

  val Safety = s.stage != Finished or all {
    (s.membership == MissingFile and s.outcome == Empty) implies s.directory == Removed,
    (s.membership == MissingFile and s.directory == Removed) implies s.outcome == Empty,
    s.membership == Unreadable implies s.outcome == ReadError,
    s.membership == LiveMembers implies s.outcome == Populated,
  }
}

module CgroupDirectoryRemoval { import CgroupDirectoryRemovalSpec(IGNORE_MISSING_FILE=false).* }
module CgroupDirectoryRemovalIgnoresMissing { import CgroupDirectoryRemovalSpec(IGNORE_MISSING_FILE=true).* }
