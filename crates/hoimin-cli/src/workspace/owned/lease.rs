//! Lock lifetime for an execution root and its cleanup.

use std::fs::{File, TryLockError};

/// One successful lease acquisition. Managed children share this guard via
/// Arc, and cleanup takes it by move. A Unix fork can keep the open file
/// description alive past the last managed holder, so close alone cannot
/// delimit ownership. If unlock fails, close remains the fallback.
#[cfg(unix)]
#[derive(Debug)]
pub(super) struct WorkspaceLease(File);

#[cfg(unix)]
impl std::ops::Deref for WorkspaceLease {
    type Target = File;

    fn deref(&self) -> &File {
        &self.0
    }
}

#[cfg(unix)]
impl Drop for WorkspaceLease {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

// Windows claims close and reopen the marker around a directory rename.
#[cfg(windows)]
pub(super) type WorkspaceLease = File;

/// Acquire the marker lock and bind its release to the returned guard.
pub(super) fn acquire(file: File) -> Result<WorkspaceLease, TryLockError> {
    file.try_lock()?;
    #[cfg(unix)]
    let file = WorkspaceLease(file);
    Ok(file)
}
