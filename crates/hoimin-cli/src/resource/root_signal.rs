#[cfg(unix)]
use std::{
    io,
    sync::{Arc, Mutex},
    task::Poll,
};

/// Permission to consider sending a numeric group signal. A worker still has
/// to verify that the root belongs to this process at the point of use.
#[derive(Debug)]
pub(crate) enum GroupSignalAuthority {
    None,
    #[cfg(unix)]
    Root(UnixRootSignal),
    #[cfg(all(test, unix))]
    Fixture,
    #[cfg(all(test, unix))]
    FixtureCheckInterrupted,
}

impl GroupSignalAuthority {
    #[cfg(test)]
    pub(crate) const fn for_tests() -> Self {
        #[cfg(unix)]
        {
            Self::Fixture
        }
        #[cfg(not(unix))]
        {
            Self::None
        }
    }

    #[cfg(unix)]
    pub(crate) fn with_group<T>(
        &self,
        expected: Option<i32>,
        signal: impl FnOnce() -> T,
    ) -> io::Result<Option<T>> {
        match self {
            Self::None => Ok(None),
            Self::Root(root) => {
                let expected = expected.and_then(|pid| u32::try_from(pid).ok());
                if expected != Some(root.pid) {
                    return Ok(None);
                }
                match root.with_current(signal) {
                    Err(error) if root_is_unwaitable(&error) => Ok(None),
                    outcome => outcome,
                }
            }
            #[cfg(test)]
            Self::Fixture => Ok(Some(signal())),
            #[cfg(test)]
            Self::FixtureCheckInterrupted => Err(io::Error::from_raw_os_error(libc::EINTR)),
        }
    }
}

#[cfg(unix)]
#[derive(Clone, Debug)]
pub(crate) struct UnixRootSignal {
    pid: u32,
    released: Arc<Mutex<bool>>,
}

#[cfg(unix)]
const MAX_OWNERSHIP_CHECK_ATTEMPTS: usize = 8;

#[cfg(unix)]
impl UnixRootSignal {
    pub(crate) fn new(pid: u32) -> Self {
        Self {
            pid,
            released: Arc::default(),
        }
    }

    pub(crate) fn release(&self) {
        let mut released = self
            .released
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *released = true;
    }

    pub(crate) fn poll_wait<T>(
        &self,
        poll: impl FnOnce() -> Poll<io::Result<T>>,
    ) -> Poll<io::Result<T>> {
        let mut released = self
            .released
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // A poll can reap the child and free its PID. Revoke authority under
        // the same guard used by the ownership check and signal.
        let result = poll();
        match &result {
            Poll::Ready(Ok(_)) => *released = true,
            Poll::Ready(Err(error)) if root_is_unwaitable(error) => *released = true,
            _ => (),
        }
        result
    }

    pub(crate) fn with_current<T>(&self, signal: impl FnOnce() -> T) -> io::Result<Option<T>> {
        self.with_current_checked(|| check_unix_root(self.pid), signal)
    }

    fn with_current_checked<T>(
        &self,
        mut check: impl FnMut() -> io::Result<()>,
        signal: impl FnOnce() -> T,
    ) -> io::Result<Option<T>> {
        let mut remaining = MAX_OWNERSHIP_CHECK_ATTEMPTS;
        loop {
            let mut released = self
                .released
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if *released {
                return Ok(None);
            }
            let error = match check() {
                Ok(()) => return Ok(Some(signal())),
                Err(error) => error,
            };
            if error.kind() == io::ErrorKind::Interrupted {
                remaining -= 1;
                if remaining != 0 {
                    // Give wait and release access to the guard before the next probe.
                    continue;
                }
            } else if root_is_unwaitable(&error) {
                *released = true;
            }
            return Err(error);
        }
    }
}

pub(crate) fn root_is_unwaitable(error: &std::io::Error) -> bool {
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
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::{io, process::Stdio, sync::TryLockError, task::Poll};

    use tokio::process::Command;

    use super::{GroupSignalAuthority, UnixRootSignal};

    #[rstest::rstest]
    #[case::exhausted(include_str!("../../../../formal/quint/traces/process_ownership_interrupts_interruptedStep_0.itf.json"), None)]
    #[case::sent(include_str!("../../../../formal/quint/traces/process_ownership_interrupts_thenSentStep_0.itf.json"), None)]
    #[case::missing(include_str!("../../../../formal/quint/traces/process_ownership_interrupts_thenMissingStep_0.itf.json"), Some(libc::ECHILD))]
    #[case::failed(include_str!("../../../../formal/quint/traces/process_ownership_interrupts_thenFailedStep_0.itf.json"), Some(libc::EACCES))]
    fn unix_root_ownership_checks_follow_quint_interrupt_policy(
        #[case] trace: &str,
        #[case] final_errno: Option<i32>,
    ) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let expected_attempts = crate::quint_itf::number(&expected["attempts"]);
        let interruptions = if expected["outcome"]["tag"] == "Interrupted" {
            expected_attempts
        } else {
            1
        };
        let authority = UnixRootSignal::new(1);
        let mut attempts = 0;
        let result = authority.with_current_checked(
            || {
                assert!(matches!(
                    authority.released.try_lock(),
                    Err(TryLockError::WouldBlock)
                ));
                attempts += 1;
                if attempts <= interruptions {
                    return Err(io::Error::from_raw_os_error(libc::EINTR));
                }
                final_errno.map_or(Ok(()), |errno| Err(io::Error::from_raw_os_error(errno)))
            },
            || {
                assert!(matches!(
                    authority.released.try_lock(),
                    Err(TryLockError::WouldBlock)
                ));
            },
        );
        let outcome = match result {
            Ok(Some(())) => "Sent",
            Err(error) if error.raw_os_error() == Some(libc::ECHILD) => "Missing",
            Err(error) if error.kind() == io::ErrorKind::Interrupted => "Interrupted",
            Err(error) if error.raw_os_error() == Some(libc::EACCES) => "Failed",
            other => panic!("unexpected ownership check result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(attempts, expected_attempts);
        assert_eq!(
            *authority.released.try_lock().unwrap(),
            expected["revoked"] == true
        );
    }

    #[test]
    fn unix_root_wait_polls_follow_quint_authority() {
        let cases = [
            (
                Poll::Pending,
                include_str!(
                    "../../../../formal/quint/traces/process_reap_signal_order_pendingStep_0.itf.json"
                ),
            ),
            (
                Poll::Ready(Err(io::Error::from(io::ErrorKind::Interrupted))),
                include_str!(
                    "../../../../formal/quint/traces/process_reap_signal_order_retryableStep_0.itf.json"
                ),
            ),
            (
                Poll::Ready(Ok(())),
                include_str!(
                    "../../../../formal/quint/traces/process_reap_signal_order_reapedStep_0.itf.json"
                ),
            ),
            (
                Poll::Ready(Err(io::Error::from_raw_os_error(libc::ECHILD))),
                include_str!(
                    "../../../../formal/quint/traces/process_reap_signal_order_unwaitableStep_0.itf.json"
                ),
            ),
        ];

        for (result, trace) in cases {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let authority = UnixRootSignal::new(1);
            let mut guarded = false;
            let _ = authority.poll_wait(|| {
                guarded = matches!(authority.released.try_lock(), Err(TryLockError::WouldBlock));
                result
            });

            assert!(guarded, "root wait and group signal must share the guard");
            assert_eq!(
                *authority.released.try_lock().unwrap(),
                expected["released"] == true
            );
        }
    }

    #[tokio::test]
    async fn releasing_the_owner_revokes_all_queued_authority() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/process_group_dispatch_releasedWhileQueuedStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let mut child = Command::new("/bin/sh")
            .args(["-c", "read request"])
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let pid = child.id().unwrap();
        let group = i32::try_from(pid).unwrap();
        let authority = UnixRootSignal::new(pid);
        let queued = GroupSignalAuthority::Root(authority.clone());

        assert_eq!(queued.with_group(Some(group), || true).unwrap(), Some(true));
        assert_eq!(
            queued.with_group(group.checked_add(1), || true).unwrap(),
            None
        );
        authority.release();
        let still_allowed = queued.with_group(Some(group), || true).unwrap();

        assert!(child.try_wait().unwrap().is_none());
        child.kill().await.unwrap();
        assert_eq!(still_allowed.is_some(), expected["sent"] == true);
    }
}
