use std::io;
use std::process::ExitStatus;

use tokio::process::{Child, Command};

use crate::resource::{GroupSignalAuthority, root_is_unwaitable};
#[cfg(unix)]
use crate::resource::{UnixRootSignal, signal_portable_group};

use super::TerminatingRoot;

#[derive(PartialEq)]
enum RootSignal {
    Armed,
    Sent,
    Released,
}

pub(crate) struct OwnedRoot {
    pub(crate) child: Child,
    signal: RootSignal,
    #[cfg(unix)]
    authority: Option<UnixRootSignal>,
    #[cfg(unix)]
    fallback_group: Option<i32>,
}

impl OwnedRoot {
    pub(crate) fn spawn(command: &mut Command) -> io::Result<Self> {
        command.kill_on_drop(false).spawn().map(Self::new)
    }

    pub(super) fn new(child: Child) -> Self {
        Self {
            #[cfg(unix)]
            authority: child.id().map(UnixRootSignal::new),
            child,
            signal: RootSignal::Armed,
            #[cfg(unix)]
            fallback_group: None,
        }
    }

    pub(crate) async fn wait(&mut self) -> io::Result<ExitStatus> {
        #[cfg(unix)]
        let result = if let Some(authority) = &self.authority {
            let mut wait = std::pin::pin!(self.child.wait());
            std::future::poll_fn(|cx| authority.poll_wait(|| wait.as_mut().poll(cx))).await
        } else {
            self.child.wait().await
        };
        #[cfg(not(unix))]
        let result = self.child.wait().await;
        if result.is_ok() || result.as_ref().is_err_and(root_is_unwaitable) {
            self.signal = RootSignal::Released;
        }
        result
    }

    pub(crate) fn start_kill(&mut self) -> io::Result<()> {
        self.signal(false, true)
    }

    #[cfg(unix)]
    pub(super) fn set_fallback_group(&mut self, group: Option<i32>) {
        self.fallback_group = group;
    }

    fn release_signals(&mut self) {
        self.signal = RootSignal::Released;
        #[cfg(unix)]
        if let Some(authority) = &self.authority {
            authority.release();
        }
    }

    fn signal(&mut self, group: bool, root: bool) -> io::Result<()> {
        if self.signal == RootSignal::Released {
            return Ok(());
        }
        #[cfg(unix)]
        let outcome = if let Some(authority) = &self.authority {
            authority.with_current(|| {
                if group && let Some(group) = self.fallback_group {
                    let _ = signal_portable_group(group);
                }
                if root {
                    self.child.start_kill()
                } else {
                    Ok(())
                }
            })
        } else {
            Ok(None)
        };
        #[cfg(not(unix))]
        let outcome = {
            let _ = group;
            Ok(Some(if root {
                self.child.start_kill()
            } else {
                Ok(())
            }))
        };

        match outcome {
            Ok(Some(result)) => {
                result?;
                if root {
                    self.signal = RootSignal::Sent;
                }
                Ok(())
            }
            Ok(None) => {
                self.release_signals();
                Ok(())
            }
            Err(error) => {
                if root_is_unwaitable(&error) {
                    self.release_signals();
                }
                Err(error)
            }
        }
    }
}

impl TerminatingRoot for OwnedRoot {
    async fn wait_root(&mut self) -> io::Result<()> {
        self.wait().await.map(|_| ())
    }

    fn group_signal_authority(&self) -> GroupSignalAuthority {
        #[cfg(unix)]
        if let Some(authority) = &self.authority {
            return GroupSignalAuthority::Root(authority.clone());
        }
        GroupSignalAuthority::None
    }

    fn kill_root(&mut self) -> io::Result<()> {
        self.start_kill()
    }
}

impl Drop for OwnedRoot {
    fn drop(&mut self) {
        #[cfg(unix)]
        let group_armed = self.fallback_group.is_some();
        #[cfg(not(unix))]
        let group_armed = false;
        let root_armed = self.signal == RootSignal::Armed;
        if root_armed || group_armed {
            let _ = self.signal(group_armed, root_armed);
        }
        // Tokio can reap the child as it destroys its handle.
        self.release_signals();
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::process::Stdio;
    use std::time::Duration;

    use tokio::io::AsyncReadExt;
    use tokio::process::Command;

    use super::{OwnedRoot, RootSignal, TerminatingRoot, root_is_unwaitable};
    use crate::resource::{GroupSignalAuthority, PortableBackend, ResourceBackend, ResourceError};

    #[tokio::test]
    async fn owned_root_wait_revokes_queued_group_authority() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/process_reap_signal_order_signalThenReapStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "read request; exit 0"])
            .stdin(Stdio::piped());
        let mut root = OwnedRoot::spawn(&mut command).unwrap();
        let authority = root.group_signal_authority();
        let pid = i32::try_from(root.child.id().unwrap()).ok();

        assert_eq!(authority.with_group(pid, || ()).unwrap(), Some(()));
        assert!(root.wait().await.unwrap().success());
        assert_eq!(
            authority.with_group(pid, || ()).unwrap().is_none(),
            expected["released"] == true
        );
    }

    #[tokio::test]
    async fn interrupted_group_check_preserves_portable_termination_retry() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/process_ownership_interrupts_interruptedStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "read request; exit 0"])
            .stdin(Stdio::piped());
        let limits = hoimin_core::ProcessLimits {
            timeout: Duration::from_secs(3),
            max_output_bytes: 64,
            max_memory_bytes: 64 * 1024 * 1024,
            max_processes: 8,
        };
        let mut supervisor = ResourceBackend::Portable(PortableBackend::for_tests())
            .prepare(&mut command, limits)
            .unwrap();
        let mut root = OwnedRoot::spawn(&mut command).unwrap();
        supervisor.attach(&root.child).unwrap();

        let error = supervisor
            .terminate(&GroupSignalAuthority::FixtureCheckInterrupted)
            .unwrap_err();
        assert!(
            matches!(error, ResourceError::Io { source, .. } if source.kind() == std::io::ErrorKind::Interrupted)
        );
        assert_eq!(
            supervisor.attached_portable_group().is_none(),
            expected["revoked"] == true
        );
        let quiescent = supervisor
            .terminate(&root.group_signal_authority())
            .unwrap();
        assert_eq!(
            supervisor
                .terminate(&GroupSignalAuthority::FixtureCheckInterrupted)
                .unwrap(),
            quiescent
        );

        assert!(!root.wait().await.unwrap().success());
    }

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
