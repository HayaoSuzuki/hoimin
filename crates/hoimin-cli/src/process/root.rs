use std::io;
use std::process::ExitStatus;

use tokio::process::Child;

use super::TerminatingRoot;

#[derive(PartialEq)]
enum RootSignal {
    Armed,
    Sent,
    Released,
}

pub(super) struct OwnedRoot {
    pub(super) child: Child,
    signal: RootSignal,
}

impl OwnedRoot {
    pub(super) fn new(child: Child) -> Self {
        Self {
            child,
            signal: RootSignal::Armed,
        }
    }

    pub(super) async fn wait(&mut self) -> io::Result<ExitStatus> {
        let result = self.child.wait().await;
        if result.is_ok() || result.as_ref().is_err_and(root_is_unwaitable) {
            self.signal = RootSignal::Released;
        }
        result
    }
}

impl TerminatingRoot for OwnedRoot {
    async fn wait_root(&mut self) -> io::Result<()> {
        self.wait().await.map(|_| ())
    }

    fn kill_root(&mut self) -> io::Result<()> {
        if self.signal == RootSignal::Released {
            return Ok(());
        }
        #[cfg(unix)]
        {
            let Some(pid) = self.child.id() else {
                self.signal = RootSignal::Released;
                return Ok(());
            };
            if let Err(error) = check_unix_root(pid) {
                if root_is_unwaitable(&error) {
                    self.signal = RootSignal::Released;
                }
                return Err(error);
            }
        }
        self.child.start_kill()?;
        self.signal = RootSignal::Sent;
        Ok(())
    }
}

impl Drop for OwnedRoot {
    fn drop(&mut self) {
        if self.signal == RootSignal::Armed {
            let _ = self.kill_root();
        }
    }
}

pub(super) fn root_is_unwaitable(error: &io::Error) -> bool {
    #[cfg(unix)]
    {
        error.raw_os_error() == Some(libc::ECHILD)
    }
    #[cfg(not(unix))]
    {
        let _ = error;
        false
    }
}

#[cfg(unix)]
fn check_unix_root(pid: u32) -> io::Result<()> {
    let pid = libc::id_t::try_from(u64::from(pid))
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    loop {
        let mut info = std::mem::MaybeUninit::<libc::siginfo_t>::zeroed();
        // SAFETY: pid is from our Child, info is writable, and WNOWAIT leaves any exit
        // status for the owned handle. Status contents are not needed for this check.
        let result = unsafe {
            libc::waitid(
                libc::P_PID,
                pid,
                info.as_mut_ptr(),
                libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            )
        };
        if result == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::process::Stdio;
    use std::time::Duration;

    use tokio::io::AsyncReadExt;
    use tokio::process::Command;

    use super::{OwnedRoot, RootSignal, TerminatingRoot, root_is_unwaitable};

    #[tokio::test]
    async fn externally_reaped_root_disarms_an_unchecked_handle() {
        let states = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/process_wait_authority_dropMissingStep_0.itf.json"
        ));
        let expected = &states.last().unwrap()["s"];
        let child = Command::new("/usr/bin/true").spawn().unwrap();
        let pid = i32::try_from(child.id().unwrap()).unwrap();
        let mut wait_status = 0;
        // SAFETY: pid identifies this fixture and status is writable.
        assert_eq!(unsafe { libc::waitpid(pid, &raw mut wait_status, 0) }, pid);
        let mut root = OwnedRoot::new(child);

        let error = root.kill_root().unwrap_err();

        assert!(root_is_unwaitable(&error));
        assert_eq!(
            root.signal == RootSignal::Armed,
            expected["dropSignals"] == true
        );
        assert!(root.signal == RootSignal::Released);
    }

    #[tokio::test]
    async fn dropping_an_owned_live_root_still_terminates_it() {
        let mut child = Command::new("/bin/sleep")
            .arg("20")
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut output = child.stdout.take().unwrap();

        drop(OwnedRoot::new(child));

        // The child's writer closes when the still-owned process is terminated.
        let mut data = Vec::new();
        let read = tokio::time::timeout(Duration::from_secs(3), output.read_to_end(&mut data))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(read, 0);
    }
}
