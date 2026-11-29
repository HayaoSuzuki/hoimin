use std::io;
use std::mem::{offset_of, size_of};
use std::os::windows::process::CommandExt;

use tokio::process::{Child, Command};
use windows_sys::Win32::Foundation::{ERROR_NO_MORE_FILES, HANDLE};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
};
use windows_sys::Win32::System::JobObjects::AssignProcessToJobObject;
use windows_sys::Win32::System::Threading::{
    CREATE_SUSPENDED, GetProcessIdOfThread, OpenProcess, OpenThread,
    PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SET_QUOTA, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE,
    ResumeThread, THREAD_QUERY_LIMITED_INFORMATION, THREAD_SUSPEND_RESUME,
};

use super::windows_startup::{self, SnapshotThread};
use super::{ResourceError, windows::OwnedHandle};

pub(super) fn configure(command: &mut Command) {
    command.as_std_mut().creation_flags(CREATE_SUSPENDED);
}

pub(super) struct SuspendedChild {
    pid: u32,
    process: OwnedHandle,
}

impl SuspendedChild {
    pub(super) fn open(child: &Child) -> Result<Self, ResourceError> {
        let pid = child.id().ok_or(ResourceError::MissingProcessId)?;
        // SAFETY: pid comes from the just-spawned child and the handle is owned on success.
        let process = OwnedHandle::new(
            unsafe {
                OpenProcess(
                    PROCESS_QUERY_LIMITED_INFORMATION
                        | PROCESS_SET_QUOTA
                        | PROCESS_SYNCHRONIZE
                        | PROCESS_TERMINATE,
                    0,
                    pid,
                )
            },
            "open suspended root process",
        )?;
        Ok(Self { pid, process })
    }

    pub(super) fn pid(&self) -> u32 {
        self.pid
    }

    pub(super) fn assign(&self, job: HANDLE, operation: &'static str) -> Result<(), ResourceError> {
        // SAFETY: job and process are live handles with assignment rights.
        if unsafe { AssignProcessToJobObject(job, self.process.raw()) } == 0 {
            Err(ResourceError::io(operation, io::Error::last_os_error()))
        } else {
            Ok(())
        }
    }

    pub(super) fn resume(&self) -> Result<(), ResourceError> {
        resume_primary_thread(self.pid)
    }

    pub(super) fn into_process_handle(self) -> OwnedHandle {
        self.process
    }
}

pub(super) fn resume_primary_thread(pid: u32) -> Result<(), ResourceError> {
    // SAFETY: snapshot handle is validated and owned by the guard.
    let snapshot = OwnedHandle::new(
        unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) },
        "snapshot suspended process threads",
    )?;
    let thread_id = find_primary_thread(&snapshot, pid)?;
    windows_startup::resume_owned_thread(
        pid,
        || open_resume_thread(thread_id),
        thread_process_id,
        |thread| {
            // SAFETY: this is the same owned handle whose process ID was just checked.
            let previous_suspend_count = unsafe { ResumeThread(thread.raw()) };
            let result =
                windows_startup::resume_result(previous_suspend_count, io::Error::last_os_error);
            #[cfg(test)]
            eprintln!(
                "native fixture resume: pid={pid}; thread={thread_id}; previous_suspend_count={previous_suspend_count}"
            );
            result
        },
    )
}

fn find_primary_thread(snapshot: &OwnedHandle, pid: u32) -> Result<u32, ResourceError> {
    let entry_size =
        u32::try_from(size_of::<THREADENTRY32>()).expect("Windows thread entry size fits u32");
    // The owner field follows the thread ID and both are DWORDs.
    let minimum_size =
        u32::try_from(offset_of!(THREADENTRY32, th32OwnerProcessID) + size_of::<u32>())
            .expect("Windows thread owner field end fits u32");
    let end_code = i32::try_from(ERROR_NO_MORE_FILES).expect("Windows error code fits i32");
    let mut first = true;
    windows_startup::find_snapshot_thread(pid, minimum_size, || {
        let mut entry = THREADENTRY32 {
            dwSize: entry_size,
            ..Default::default()
        };
        let is_first = std::mem::take(&mut first);
        // SAFETY: the snapshot is owned and the full entry buffer is initialized and writable.
        let success = unsafe {
            if is_first {
                Thread32First(snapshot.raw(), &raw mut entry)
            } else {
                Thread32Next(snapshot.raw(), &raw mut entry)
            }
        };
        if success != 0 {
            return Ok(Some(SnapshotThread {
                bytes_written: entry.dwSize,
                owner_pid: entry.th32OwnerProcessID,
                thread_id: entry.th32ThreadID,
            }));
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(end_code) {
            Ok(None)
        } else {
            Err(error)
        }
    })
}

fn open_resume_thread(thread_id: u32) -> Result<OwnedHandle, ResourceError> {
    // SAFETY: OpenThread validates the numeric ID and returns an owned handle on success.
    OwnedHandle::new(
        unsafe {
            OpenThread(
                THREAD_SUSPEND_RESUME | THREAD_QUERY_LIMITED_INFORMATION,
                0,
                thread_id,
            )
        },
        "open suspended primary thread",
    )
}

fn thread_process_id(thread: &OwnedHandle) -> io::Result<u32> {
    // SAFETY: the owned handle is live and was opened with thread query rights.
    let pid = unsafe { GetProcessIdOfThread(thread.raw()) };
    if pid == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(pid)
    }
}

#[cfg(test)]
mod tests {
    use std::io;

    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, TH32CS_SNAPPROCESS,
    };
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;

    use super::{
        OwnedHandle, ResourceError, find_primary_thread, open_resume_thread, thread_process_id,
        windows_startup,
    };

    #[test]
    fn a_snapshot_without_thread_rows_returns_not_found() {
        // SAFETY: this requests a process-only snapshot and transfers its owned handle.
        let snapshot = OwnedHandle::new(
            unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) },
            "create process-only snapshot",
        )
        .unwrap();
        let result = find_primary_thread(&snapshot, std::process::id());
        assert!(matches!(
            result,
            Err(ResourceError::Io { operation: "find suspended primary thread", source })
                if source.kind() == io::ErrorKind::NotFound
        ));
    }

    #[test]
    fn a_live_thread_from_a_different_process_is_not_resumed() {
        // SAFETY: this query returns the running test thread's ID without affecting it.
        let thread_id = unsafe { GetCurrentThreadId() };
        let pid = std::process::id();
        let different_pid = if pid == 1 { 2 } else { 1 };
        let result = windows_startup::resume_owned_thread(
            different_pid,
            || open_resume_thread(thread_id),
            |thread| {
                let owner = thread_process_id(thread)?;
                assert_eq!(owner, pid);
                Ok(owner)
            },
            |_| panic!("must never resume a thread from a different process"),
        );
        assert!(matches!(
            result,
            Err(ResourceError::Io { source, .. }) if source.kind() == io::ErrorKind::InvalidData
        ));
    }
}
