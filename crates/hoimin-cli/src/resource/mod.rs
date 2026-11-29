mod linux;
mod portable;
mod root_signal;
#[cfg(windows)]
mod suspended;
#[cfg(windows)]
mod windows;
#[cfg(any(windows, test))]
mod windows_exit_registry;
#[cfg(any(windows, test))]
mod windows_notifications;
#[cfg(any(windows, test))]
mod windows_startup;

use hoimin_core::{ProcessLimits, ResourceMode};
use std::ffi::OsString;
use tokio::process::{Child, Command};

#[cfg(target_os = "linux")]
pub use linux::probe_linux_cgroup_with_launcher;
pub use linux::{
    CgroupCapabilities, CgroupEventCounters, parse_cgroup_event_counters, probe_linux_cgroup,
    run_linux_launcher_from, select_linux_backend,
};
#[cfg(target_os = "linux")]
pub use linux::{LinuxBackend, PendingCgroupCleanup};
pub use portable::PortableBackend;
#[cfg(unix)]
pub(crate) use portable::signal_portable_group;
#[cfg(unix)]
pub(crate) use root_signal::UnixRootSignal;
pub(crate) use root_signal::{GroupSignalAuthority, root_is_unwaitable};
#[cfg(windows)]
pub use windows::WindowsBackend;

#[derive(Debug, thiserror::Error)]
pub enum ResourceError {
    #[error("portable resource limits require --allow-best-effort-memory: {0}")]
    BestEffortNotAllowed(String),
    #[error("{operation} failed: {source}")]
    Io {
        operation: &'static str,
        #[source]
        source: std::io::Error,
    },
    #[error("spawned process did not expose a process id")]
    MissingProcessId,
    #[error("run-wide hard resource backend is closed")]
    RunClosed,
    #[error("invalid Windows Job Object limit: {0}")]
    InvalidLimit(&'static str),
    #[error("invalid cgroup event data: {0}")]
    InvalidCgroupData(String),
    #[error(
        "invalid --max-memory: {requested} bytes; Linux cgroup hard limits require at least {page_size} bytes (one host page)"
    )]
    InvalidCgroupMemoryLimit { requested: u64, page_size: u64 },
    #[error("retryable cgroup cleanup failed for {path}: {source}")]
    CgroupCleanup {
        path: std::path::PathBuf,
        #[source]
        source: std::io::Error,
    },
    #[error("cgroup accounting failed: {accounting}; cleanup also failed: {cleanup}")]
    CgroupAccountingAndCleanup {
        accounting: Box<ResourceError>,
        cleanup: Box<ResourceError>,
    },
    #[error("cgroup operation failed: {operation}; cleanup also failed: {cleanup}")]
    CgroupOperationAndCleanup {
        operation: Box<ResourceError>,
        cleanup: Box<ResourceError>,
    },
    #[cfg(target_os = "linux")]
    #[error("cgroup setup cleanup remains pending: {reason}; last cleanup error: {cleanup}")]
    CgroupCleanupPending {
        reason: String,
        cleanup: Box<ResourceError>,
        pending: PendingCgroupCleanup,
    },
}

impl ResourceError {
    pub(crate) fn io(operation: &'static str, source: std::io::Error) -> Self {
        Self::Io { operation, source }
    }
}

fn validate_plan_resource_policy_for(
    allow_best_effort_memory: bool,
    best_effort_diagnostic: Option<&str>,
) -> Result<(), ResourceError> {
    if !allow_best_effort_memory && let Some(diagnostic) = best_effort_diagnostic {
        return Err(ResourceError::BestEffortNotAllowed(diagnostic.to_owned()));
    }
    Ok(())
}

pub(crate) fn validate_plan_resource_policy(
    allow_best_effort_memory: bool,
) -> Result<(), ResourceError> {
    #[cfg(target_os = "macos")]
    let diagnostic = Some(portable::MACOS_BEST_EFFORT_DIAGNOSTIC);
    #[cfg(not(target_os = "macos"))]
    let diagnostic = None;

    validate_plan_resource_policy_for(allow_best_effort_memory, diagnostic)
}

#[derive(Clone, Debug)]
pub enum ResourceBackend {
    Portable(PortableBackend),
    #[cfg(target_os = "linux")]
    LinuxHard(LinuxBackend),
    #[cfg(windows)]
    Windows(WindowsBackend),
}

impl ResourceBackend {
    /// Describes the selected backend; permission to fall back does not determine its mode.
    #[must_use]
    pub fn resource_control(&self) -> hoimin_core::ResourceControl {
        let mechanism = match self {
            Self::Portable(_) => "portable",
            #[cfg(target_os = "linux")]
            Self::LinuxHard(_) => "linux_cgroup_v2",
            #[cfg(windows)]
            Self::Windows(_) => "windows_job_object",
        };
        hoimin_core::ResourceControl {
            mode: self.mode(),
            mechanism: mechanism.to_owned(),
        }
    }

    #[must_use]
    pub fn mode(&self) -> ResourceMode {
        match self {
            Self::Portable(backend) => backend.mode(),
            #[cfg(target_os = "linux")]
            Self::LinuxHard(backend) => backend.mode(),
            #[cfg(windows)]
            Self::Windows(backend) => backend.mode(),
        }
    }

    #[must_use]
    pub fn diagnostic(&self) -> Option<&str> {
        match self {
            Self::Portable(backend) => backend.diagnostic(),
            #[cfg(target_os = "linux")]
            Self::LinuxHard(backend) => backend.diagnostics().first().map(String::as_str),
            #[cfg(windows)]
            Self::Windows(_) => None,
        }
    }

    pub(crate) fn wrap_argv(&self, argv: Vec<OsString>) -> Vec<OsString> {
        match self {
            Self::Portable(_) => argv,
            #[cfg(target_os = "linux")]
            Self::LinuxHard(backend) => backend.wrap_argv(argv),
            #[cfg(windows)]
            Self::Windows(_) => argv,
        }
    }

    pub(crate) fn prepare(
        &self,
        command: &mut Command,
        limits: ProcessLimits,
    ) -> Result<ProcessSupervisor, ResourceError> {
        match self {
            Self::Portable(backend) => backend.prepare(command, limits),
            #[cfg(target_os = "linux")]
            Self::LinuxHard(backend) => backend.prepare(command, limits),
            #[cfg(windows)]
            Self::Windows(backend) => backend.prepare(command, limits),
        }
    }

    /// # Errors
    ///
    /// Returns an error when the active platform backend cannot release its resources.
    pub fn close(&self) -> Result<(), ResourceError> {
        match self {
            #[cfg(all(test, unix))]
            Self::Portable(backend) if backend.take_close_failure_for_tests() => {
                Err(ResourceError::io(
                    "close portable backend",
                    std::io::Error::other("injected portable close failure"),
                ))
            }
            Self::Portable(_) => Ok(()),
            #[cfg(target_os = "linux")]
            Self::LinuxHard(backend) => backend.close(),
            #[cfg(windows)]
            Self::Windows(backend) => backend.close(),
        }
    }
}

#[derive(Debug)]
pub(crate) enum ProcessSupervisor {
    Portable(portable::PortableSupervisor),
    #[cfg(target_os = "linux")]
    Linux(linux::LinuxSupervisor),
    #[cfg(windows)]
    Windows(windows::WindowsSupervisor),
}

impl ProcessSupervisor {
    #[cfg(unix)]
    pub(crate) fn attached_portable_group(&self) -> Option<i32> {
        match self {
            Self::Portable(supervisor) => supervisor.attached_process_group(),
            #[cfg(target_os = "linux")]
            Self::Linux(_) => None,
        }
    }

    pub(crate) fn disarm_root_signal(&mut self) {
        match self {
            Self::Portable(supervisor) => supervisor.record_root_reaped(),
            #[cfg(target_os = "linux")]
            Self::Linux(_) => {}
            #[cfg(windows)]
            Self::Windows(_) => {}
        }
    }

    pub(crate) fn attach(&mut self, child: &Child) -> Result<(), ResourceError> {
        match self {
            Self::Portable(supervisor) => supervisor.attach(child),
            #[cfg(target_os = "linux")]
            Self::Linux(supervisor) => supervisor.attach(child),
            #[cfg(windows)]
            Self::Windows(supervisor) => supervisor.attach(child),
        }
    }

    pub(crate) fn terminate(
        &mut self,
        authority: &GroupSignalAuthority,
    ) -> Result<bool, ResourceError> {
        #[cfg(not(unix))]
        let _ = authority;
        match self {
            #[cfg(unix)]
            Self::Portable(supervisor) => {
                if let Some(quiescent) = supervisor.termination_result() {
                    return Ok(quiescent);
                }
                let group = supervisor.attached_process_group();
                authority
                    .with_group(group, || supervisor.terminate(true))
                    .map_err(|error| {
                        ResourceError::io("verify portable process group ownership", error)
                    })?
                    .unwrap_or_else(|| supervisor.terminate(false))
            }
            #[cfg(not(unix))]
            Self::Portable(supervisor) => supervisor.terminate(false),
            #[cfg(target_os = "linux")]
            Self::Linux(supervisor) => supervisor.terminate(authority).map(|()| true),
            #[cfg(windows)]
            Self::Windows(supervisor) => supervisor.terminate(),
        }
    }

    pub(crate) fn terminate_after_failed_attachment(&mut self) -> Result<bool, ResourceError> {
        match self {
            #[cfg(unix)]
            Self::Portable(supervisor) => supervisor.terminate_after_failed_attachment(),
            #[cfg(any(target_os = "linux", not(unix)))]
            _ => self.terminate(&GroupSignalAuthority::None),
        }
    }

    pub(crate) fn refresh_tree_quiescence_after_root_reap(
        &mut self,
    ) -> Result<bool, ResourceError> {
        match self {
            Self::Portable(supervisor) => supervisor.refresh_tree_quiescence_after_root_reap(),
            #[cfg(target_os = "linux")]
            Self::Linux(supervisor) => Ok(supervisor.tree_cleanup_completed()),
            #[cfg(windows)]
            Self::Windows(supervisor) => supervisor.refresh_tree_quiescence_after_root_reap(),
        }
    }

    #[cfg_attr(
        target_os = "macos",
        allow(
            clippy::unnecessary_wraps,
            reason = "macOS has only the infallible portable supervisor, while Linux and Windows retain the shared fallible classification API"
        )
    )]
    pub(crate) fn classify(
        &mut self,
        termination: hoimin_core::ProcessTermination,
    ) -> Result<hoimin_core::ProcessTermination, ResourceError> {
        match self {
            Self::Portable(supervisor) => supervisor.classify(termination),
            #[cfg(target_os = "linux")]
            Self::Linux(supervisor) => supervisor.classify(termination),
            #[cfg(windows)]
            Self::Windows(supervisor) => supervisor.classify(termination),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{ResourceError, validate_plan_resource_policy_for};

    const DIAGNOSTIC: &str = "macOS uses process groups; max-memory is not enforced";

    #[test]
    fn plan_policy_rejects_unapproved_best_effort_memory() {
        let error = validate_plan_resource_policy_for(false, Some(DIAGNOSTIC)).unwrap_err();

        assert!(matches!(&error, ResourceError::BestEffortNotAllowed(_)));
        assert_eq!(
            error.to_string(),
            "portable resource limits require --allow-best-effort-memory: \
             macOS uses process groups; max-memory is not enforced"
        );
    }

    #[test]
    fn plan_policy_accepts_explicit_best_effort_memory() {
        assert!(validate_plan_resource_policy_for(true, Some(DIAGNOSTIC)).is_ok());
    }

    #[test]
    fn plan_policy_leaves_hard_platforms_unchanged() {
        assert!(validate_plan_resource_policy_for(false, None).is_ok());
    }
}
