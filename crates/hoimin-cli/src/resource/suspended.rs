use std::io;
use std::mem::size_of;
use std::os::windows::process::CommandExt;

use tokio::process::{Child, Command};
use windows_sys::Win32::Foundation::HANDLE;
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
};
use windows_sys::Win32::System::JobObjects::AssignProcessToJobObject;
use windows_sys::Win32::System::Threading::{
    CREATE_SUSPENDED, GetProcessIdOfThread, OpenProcess, OpenThread,
    PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SET_QUOTA, PROCESS_TERMINATE, ResumeThread,
    THREAD_QUERY_LIMITED_INFORMATION, THREAD_SUSPEND_RESUME,
};

use super::{ResourceError, windows::OwnedHandle, windows_startup};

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
                    PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SET_QUOTA | PROCESS_TERMINATE,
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
    let mut entry = THREADENTRY32 {
        dwSize: u32::try_from(size_of::<THREADENTRY32>())
            .expect("Windows thread entry size fits u32"),
        ..Default::default()
    };
    // SAFETY: entry has the documented size and remains writable through enumeration.
    if unsafe { Thread32First(snapshot.raw(), &raw mut entry) } == 0 {
        return Err(ResourceError::io(
            "enumerate suspended process threads",
            io::Error::last_os_error(),
        ));
    }
    loop {
        if entry.th32OwnerProcessID == pid {
            return windows_startup::resume_owned_thread(
                pid,
                || open_resume_thread(entry.th32ThreadID),
                thread_process_id,
                |thread| {
                    // SAFETY: this is the same owned handle whose process ID was just checked.
                    let previous_suspend_count = unsafe { ResumeThread(thread.raw()) };
                    let result = windows_startup::resume_result(
                        previous_suspend_count,
                        io::Error::last_os_error,
                    );
                    #[cfg(test)]
                    eprintln!(
                        "native fixture resume: pid={pid}; thread={}; previous_suspend_count={previous_suspend_count}",
                        entry.th32ThreadID
                    );
                    result
                },
            );
        }
        // SAFETY: entry remains valid and has unchanged dwSize.
        if unsafe { Thread32Next(snapshot.raw(), &raw mut entry) } == 0 {
            break;
        }
    }
    Err(ResourceError::io(
        "find suspended primary thread",
        io::Error::new(
            io::ErrorKind::NotFound,
            "suspended primary thread not found",
        ),
    ))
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

    use windows_sys::Win32::System::Threading::GetCurrentThreadId;

    use super::{ResourceError, open_resume_thread, thread_process_id, windows_startup};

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
