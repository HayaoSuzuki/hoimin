use cap_std::fs::{Dir, File};
use std::{io, sync::Arc};

#[cfg(unix)]
use cap_fs_ext::{DirExt, OsMetadataExt};

pub(super) struct PublishedArtifact {
    directory: Arc<Dir>,
    name: &'static str,
    // Keep the published inode live even if another process removes its last name.
    file: File,
}

impl PublishedArtifact {
    pub(super) fn new(directory: Arc<Dir>, name: &'static str, file: File) -> Self {
        Self {
            directory,
            name,
            file,
        }
    }

    pub(super) fn name(&self) -> &'static str {
        self.name
    }

    #[cfg(unix)]
    pub(super) fn rollback(self) -> io::Result<()> {
        let original = self.file.metadata()?;
        let expected = (original.dev(), original.ino());
        match is_owned_file(&self.directory, self.name, expected) {
            Ok(true) => {}
            Ok(false) => return Ok(()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        }
        let claim = RollbackDirectory::create(&self.directory)?;
        #[cfg(test)]
        crate::io_faults::check("reduce.artifact.rollback.after_inspect")?;
        match self
            .directory
            .rename(self.name, &claim.directory, self.name)
        {
            Ok(()) => claim.finish(self.name, expected),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error),
        }
    }

    #[cfg(windows)]
    pub(super) fn rollback(self) -> io::Result<()> {
        let expected = crate::workspace::file_identity_io(&self.file)?;
        #[cfg(test)]
        crate::io_faults::check("reduce.artifact.rollback.after_inspect")?;
        match crate::workspace::remove_entry_io_checked(
            self.directory.as_ref(),
            self.name.as_ref(),
            expected,
        ) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

#[cfg(unix)]
fn is_owned_file(directory: &Dir, name: &str, expected: (u64, u64)) -> io::Result<bool> {
    let metadata = directory.symlink_metadata(name)?;
    Ok(metadata.is_file() && (metadata.dev(), metadata.ino()) == expected)
}

#[cfg(unix)]
const ROLLBACK_PREFIX: &str = ".hoimin-rollback-";

#[cfg(unix)]
struct RollbackDirectory<'a> {
    parent: &'a Dir,
    name: String,
    identity: (u64, u64),
    directory: Dir,
}

#[cfg(unix)]
impl<'a> RollbackDirectory<'a> {
    fn create(parent: &'a Dir) -> io::Result<Self> {
        let name = format!("{ROLLBACK_PREFIX}{}", uuid::Uuid::new_v4());
        rustix::fs::mkdirat(parent, &name, rustix::fs::Mode::from_raw_mode(0o700))?;
        let metadata = parent.symlink_metadata(&name)?;
        crate::workspace::verify_current_user_owned_metadata(&metadata)?;
        if !metadata.is_dir() || metadata.mode() & 0o077 != 0 {
            return Err(io::Error::other(
                "rollback staging directory is not private",
            ));
        }
        let identity = (metadata.dev(), metadata.ino());
        let directory = parent.open_dir_nofollow(&name)?;
        let opened = directory.dir_metadata()?;
        if (opened.dev(), opened.ino()) != identity {
            return Err(io::Error::other(
                "rollback staging directory changed while opening",
            ));
        }
        Ok(Self {
            parent,
            name,
            identity,
            directory,
        })
    }

    fn finish(&self, name: &str, expected: (u64, u64)) -> io::Result<()> {
        // Verify the moved entry in the private directory, where a public rename
        // cannot swap another file into the slot before removal.
        let owned = is_owned_file(&self.directory, name, expected);
        if matches!(owned, Ok(true)) {
            return self
                .directory
                .remove_file(name)
                .map_err(|error| self.retained(name, &error));
        }
        restore(&self.directory, self.parent, name).map_err(|error| self.retained(name, &error))?;
        owned.map(drop)
    }

    fn retained(&self, name: &str, error: &io::Error) -> io::Error {
        io::Error::new(
            error.kind(),
            format!("{error}; file retained at {}/{name}", self.name),
        )
    }
}

#[cfg(unix)]
impl Drop for RollbackDirectory<'_> {
    fn drop(&mut self) {
        if let Ok(metadata) = self.parent.symlink_metadata(&self.name)
            && metadata.is_dir()
            && (metadata.dev(), metadata.ino()) == self.identity
        {
            // A failed restore can leave someone else's entry here. This removes
            // only an empty staging directory.
            let _ = self.parent.remove_dir(&self.name);
        }
    }
}

#[cfg(unix)]
fn restore(from: &Dir, to: &Dir, name: &str) -> io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        use rustix::{
            fs::{RenameFlags, renameat_with},
            io::Errno,
        };
        match renameat_with(from, name, to, name, RenameFlags::NOREPLACE) {
            Ok(()) => return Ok(()),
            Err(Errno::NOSYS | Errno::INVAL | Errno::OPNOTSUPP) => {}
            Err(error) => return Err(error.into()),
        }
    }
    if !from.symlink_metadata(name)?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "exclusive restore is unavailable",
        ));
    }
    from.hard_link(name, to, name)?;
    from.remove_file(name)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn quint_diff_rollback_keeps_both_files_if_restoration_collides() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/reduce_diff_rollback_restoreCollisionStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let output = tempfile::tempdir().unwrap();
        let parent = Dir::open_ambient_dir(output.path(), cap_std::ambient_authority()).unwrap();
        let name = "proposal.diff";
        parent.write("moved.diff", b"session diff").unwrap();
        let original = parent.open("moved.diff").unwrap();
        let metadata = original.metadata().unwrap();
        let identity = (metadata.dev(), metadata.ino());
        let claim = RollbackDirectory::create(&parent).unwrap();
        parent.write(name, b"replacement").unwrap();
        parent.rename(name, &claim.directory, name).unwrap();
        parent.write(name, b"new occupant").unwrap();

        let error = claim.finish(name, identity).unwrap_err();
        let retained = format!("{}/{name}", claim.name);
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert!(error.to_string().contains(&retained));
        drop(claim);

        assert_eq!(expected["publicEntry"]["tag"], "NewOccupant");
        assert_eq!(expected["captured"]["tag"], "Replacement");
        assert_eq!(expected["retained"], true);
        assert_eq!(parent.read(name).unwrap(), b"new occupant");
        assert_eq!(parent.read(retained).unwrap(), b"replacement");
        assert_eq!(parent.read("moved.diff").unwrap(), b"session diff");
    }
}
