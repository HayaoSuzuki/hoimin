use cap_std::fs::Dir;
use std::{
    ffi::OsString,
    io,
    path::Path,
    sync::{Arc, Mutex, mpsc},
};
use tokio::{runtime::Handle, time::Instant};

#[cfg(any(target_os = "linux", target_os = "macos"))]
use cap_fs_ext::{DirExt, MetadataExt};

#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(super) const OUTPUT_STAGE_PREFIX: &str = ".hoimin-output-";

pub(super) struct OutputDirectory {
    parent: Dir,
    destination: OsString,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    staged: Option<StagedDirectory>,
}

pub(super) struct PreparedOutputDirectory {
    directory: Arc<Mutex<Option<OutputDirectory>>>,
    _release: mpsc::Sender<()>,
    deadline: Instant,
}

impl PreparedOutputDirectory {
    pub(super) fn new(directory: OutputDirectory, deadline: Instant) -> io::Result<Self> {
        let directory = Arc::new(Mutex::new(Some(directory)));
        let worker_owner = Arc::clone(&directory);
        let (release, released) = mpsc::channel();
        let runtime = Handle::current();
        // Keep unread staging names on a blocking worker through runtime shutdown.
        std::thread::Builder::new()
            .name("hoimin-reduce-output-cleanup".to_owned())
            .spawn(move || {
                let _entered = runtime.enter();
                while let Err(mpsc::RecvTimeoutError::Timeout) =
                    released.recv_timeout(deadline.saturating_duration_since(Instant::now()))
                {
                    if Instant::now() >= deadline {
                        break;
                    }
                }
                let directory = worker_owner
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                drop(directory);
            })?;
        Ok(Self {
            directory,
            _release: release,
            deadline,
        })
    }

    pub(super) fn publish<R>(self, publish: impl FnOnce(&mut OutputDirectory) -> R) -> Option<R> {
        let mut directory = self
            .directory
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if Instant::now() >= self.deadline {
            return None;
        }
        directory.as_mut().map(publish)
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
struct StagedDirectory {
    name: String,
    identity: (u64, u64),
    directory: Option<Dir>,
}

impl OutputDirectory {
    pub(super) fn prepare(path: &Path, check: impl Fn() -> io::Result<()>) -> io::Result<Self> {
        #[cfg(test)]
        crate::io_faults::check("reduce.output.prepare")?;
        check()?;
        let parent = Dir::open_ambient_dir(
            path.parent()
                .ok_or_else(|| io::Error::other("missing output parent"))?,
            cap_std::ambient_authority(),
        )?;
        let destination = path
            .file_name()
            .ok_or_else(|| io::Error::other("missing output name"))?
            .to_owned();
        let output = Self {
            parent,
            destination,
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            staged: None,
        };
        check()?;
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        let output = output.stage(&check)?;
        #[cfg(test)]
        crate::io_faults::check("reduce.output.ready")?;
        check()?;
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            let staged = output.staged.as_ref().expect("prepared output directory");
            if !staged.owns_entry(&output.parent)? {
                return Err(io::Error::other("staged output directory was replaced"));
            }
            check()?;
        }
        Ok(output)
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn stage(mut self, check: &impl Fn() -> io::Result<()>) -> io::Result<Self> {
        let name = format!("{OUTPUT_STAGE_PREFIX}{}", uuid::Uuid::new_v4());
        self.parent.create_dir(&name)?;
        let metadata = self.parent.symlink_metadata(&name)?;
        if !metadata.is_dir() {
            return Err(io::Error::other("staged output directory was replaced"));
        }
        crate::workspace::verify_current_user_owned_metadata(&metadata)?;
        let identity = (metadata.dev(), metadata.ino());
        self.staged = Some(StagedDirectory {
            name,
            identity,
            directory: None,
        });
        check()?;
        let staged = self.staged.as_mut().expect("new staging entry");
        let directory = self.parent.open_dir_nofollow(&staged.name)?;
        let opened = directory.dir_metadata()?;
        if (opened.dev(), opened.ino()) != identity {
            return Err(io::Error::other(
                "staged output directory changed while opening",
            ));
        }
        staged.directory = Some(directory);
        Ok(self)
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub(super) fn publish(&mut self) -> io::Result<Dir> {
        use rustix::fs::{RenameFlags, renameat_with};

        let staged = self.staged.as_ref().expect("prepared output directory");
        renameat_with(
            &self.parent,
            &staged.name,
            &self.parent,
            &self.destination,
            RenameFlags::NOREPLACE,
        )?;
        // The descriptor was opened while the directory had its staging name.
        Ok(self
            .staged
            .take()
            .and_then(|staged| staged.directory)
            .expect("open staging directory"))
    }

    #[cfg(windows)]
    pub(super) fn publish(&mut self) -> io::Result<Dir> {
        use crate::source_file::windows::{NativeSharePolicy, open_relative};
        use windows_sys::Wdk::Storage::FileSystem::{
            FILE_CREATE, FILE_DIRECTORY_FILE, FILE_OPEN_REPARSE_POINT, FILE_SYNCHRONOUS_IO_NONALERT,
        };
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_TRAVERSE, SYNCHRONIZE,
        };

        // Exclusive native creation returns the newly created directory's handle.
        open_relative(
            &self.parent,
            &self.destination,
            FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | FILE_TRAVERSE | SYNCHRONIZE,
            FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
            NativeSharePolicy::Shared,
            FILE_CREATE,
        )
        .map(Dir::from_std_file)
    }

    #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
    pub(super) fn publish(&mut self) -> io::Result<Dir> {
        use cap_fs_ext::DirExt;

        self.parent.create_dir(&self.destination)?;
        self.parent.open_dir_nofollow(&self.destination)
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl StagedDirectory {
    fn owns_entry(&self, parent: &Dir) -> io::Result<bool> {
        let metadata = parent.symlink_metadata(&self.name)?;
        Ok(metadata.is_dir() && (metadata.dev(), metadata.ino()) == self.identity)
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl Drop for OutputDirectory {
    fn drop(&mut self) {
        if let Some(staged) = &self.staged
            && matches!(staged.owns_entry(&self.parent), Ok(true))
        {
            let _ = crate::io_faults::checked_io!(
                "reduce.output.discard",
                self.parent.remove_dir(&staged.name)
            );
        }
    }
}
