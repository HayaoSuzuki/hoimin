use std::io;
use std::process::ExitStatus;

use tokio::process::Child;

#[cfg(unix)]
use crate::resource::signal_portable_group;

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
    #[cfg(unix)]
    fallback_group: Option<i32>,
}

impl OwnedRoot {
    pub(super) fn new(child: Child) -> Self {
        Self {
            child,
            signal: RootSignal::Armed,
            #[cfg(unix)]
            fallback_group: None,
        }
    }

    pub(super) async fn wait(&mut self) -> io::Result<ExitStatus> {
        let result = self.child.wait().await;
        if result.is_ok() || result.as_ref().is_err_and(root_is_unwaitable) {
            self.signal = RootSignal::Released;
        }
        result
    }

    #[cfg(unix)]
    pub(super) fn set_fallback_group(&mut self, group: Option<i32>) {
        self.fallback_group = group;
    }

    fn check_signal_authority(&mut self) -> io::Result<bool> {
        if self.signal == RootSignal::Released {
            return Ok(false);
        }
        #[cfg(unix)]
        {
            let Some(pid) = self.child.id() else {
                self.signal = RootSignal::Released;
                return Ok(false);
            };
            if let Err(error) = check_unix_root(pid) {
                if root_is_unwaitable(&error) {
                    self.signal = RootSignal::Released;
                }
                return Err(error);
            }
        }
        Ok(true)
    }

    fn signal_root(&mut self) -> io::Result<()> {
        self.child.start_kill()?;
        self.signal = RootSignal::Sent;
        Ok(())
    }
}

impl TerminatingRoot for OwnedRoot {
    async fn wait_root(&mut self) -> io::Result<()> {
        self.wait().await.map(|_| ())
    }

    fn may_signal_group(&mut self) -> bool {
        matches!(self.check_signal_authority(), Ok(true))
    }

    fn kill_root(&mut self) -> io::Result<()> {
        if self.check_signal_authority()? {
            self.signal_root()?;
        }
        Ok(())
    }
}

impl Drop for OwnedRoot {
    fn drop(&mut self) {
        #[cfg(unix)]
        let group_armed = self.fallback_group.is_some();
        #[cfg(not(unix))]
        let group_armed = false;
        let root_armed = self.signal == RootSignal::Armed;
        if (root_armed || group_armed) && matches!(self.check_signal_authority(), Ok(true)) {
            #[cfg(unix)]
            if let Some(group) = self.fallback_group {
                let _ = signal_portable_group(group);
            }
            if root_armed {
                let _ = self.signal_root();
            }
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
    use crate::resource::{PortableBackend, ResourceBackend};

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

    #[tokio::test]
    async fn root_owner_terminates_the_portable_group_after_supervisor_destruction() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/process_group_fallback_liveGroupStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "sleep 20 & printf r; wait"])
            .stdout(Stdio::piped());
        let mut supervisor = ResourceBackend::Portable(PortableBackend::for_tests())
            .prepare(
                &mut command,
                hoimin_core::ProcessLimits {
                    timeout: Duration::from_secs(3),
                    max_output_bytes: 64,
                    max_memory_bytes: 64 * 1024 * 1024,
                    max_processes: 8,
                },
            )
            .unwrap();
        let mut root = OwnedRoot::new(command.spawn().unwrap());
        supervisor.attach(&root.child).unwrap();
        root.set_fallback_group(supervisor.attached_portable_group());
        let mut output = root.child.stdout.take().unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(3), output.read_u8())
                .await
                .unwrap()
                .unwrap(),
            b'r'
        );

        drop(supervisor);
        let ended_on_supervisor_drop =
            tokio::time::timeout(Duration::from_millis(50), output.read_u8())
                .await
                .is_ok();
        drop(root);
        let ended_on_root_drop =
            tokio::time::timeout(Duration::from_secs(3), output.read_u8()).await;

        assert_eq!(
            ended_on_supervisor_drop,
            expected["supervisorSignals"] == true
        );
        assert_eq!(ended_on_root_drop.is_ok(), expected["groupSignal"] == true);
        assert_eq!(
            ended_on_root_drop.unwrap().unwrap_err().kind(),
            std::io::ErrorKind::UnexpectedEof
        );
    }
}
