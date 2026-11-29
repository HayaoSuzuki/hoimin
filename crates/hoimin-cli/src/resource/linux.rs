use std::ffi::OsString;
#[cfg(any(target_os = "linux", test))]
use std::path::PathBuf;
#[cfg(any(target_os = "linux", all(test, unix)))]
use std::{io, path::Path, time::Duration};

#[cfg(any(target_os = "linux", test))]
use hoimin_core::ProcessTermination;
use hoimin_core::RunLimits;

use super::{PortableBackend, ResourceBackend, ResourceError};

#[cfg(any(target_os = "linux", test))]
const INTERNAL_LAUNCHER_ARG: &str = "--hoimin-internal-cgroup-launch";
#[cfg(any(target_os = "linux", test))]
const MEMORY_VIOLATION: u8 = 1;
#[cfg(any(target_os = "linux", test))]
const PROCESS_VIOLATION: u8 = 2;
#[cfg(any(target_os = "linux", test))]
const BOTH_VIOLATIONS: u8 = 3;

#[cfg(any(target_os = "linux", test))]
fn normalized_memory_limit(
    limit: u64,
    page_size: u64,
    page_counter_max_pages: u64,
) -> Result<u64, ResourceError> {
    if page_size == 0 {
        return Err(ResourceError::InvalidCgroupData(
            "system page size must be positive".into(),
        ));
    }
    let max_finite_pages = page_counter_max_pages
        .checked_sub(1)
        .filter(|pages| *pages > 0)
        .ok_or_else(|| {
            ResourceError::InvalidCgroupData("cgroup page counter has no finite range".into())
        })?;
    let max_finite_bytes = max_finite_pages.checked_mul(page_size).ok_or_else(|| {
        ResourceError::InvalidCgroupData("finite cgroup memory limit overflowed u64".into())
    })?;
    if limit < page_size {
        return Err(ResourceError::InvalidCgroupMemoryLimit {
            requested: limit,
            page_size,
        });
    }
    Ok((limit - limit % page_size).min(max_finite_bytes))
}

#[cfg(target_os = "linux")]
pub(crate) use platform::LinuxSupervisor;
#[cfg(target_os = "linux")]
pub use platform::{LinuxBackend, PendingCgroupCleanup};

#[derive(Clone, Debug)]
pub enum CgroupCapabilities {
    #[cfg(target_os = "linux")]
    Available(LinuxBackend),
    #[cfg(target_os = "linux")]
    CleanupPending(PendingCgroupCleanup),
    Unavailable(String),
}

#[must_use]
pub fn probe_linux_cgroup(limits: &RunLimits) -> CgroupCapabilities {
    #[cfg(target_os = "linux")]
    {
        platform::LinuxBackend::probe(limits)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = limits;
        CgroupCapabilities::Unavailable("cgroup v2 hard limits require Linux".into())
    }
}

#[cfg(target_os = "linux")]
#[must_use]
pub fn probe_linux_cgroup_with_launcher(
    limits: &RunLimits,
    launcher: OsString,
) -> CgroupCapabilities {
    platform::LinuxBackend::probe_with_launcher(limits, launcher)
}

#[allow(
    clippy::needless_pass_by_value,
    reason = "the Linux launcher consumes its iterator while non-Linux targets discard it"
)]
pub fn run_linux_launcher_from<I, T>(args: I) -> Option<i32>
where
    I: IntoIterator<Item = T>,
    T: Into<OsString>,
{
    #[cfg(target_os = "linux")]
    {
        platform::run_launcher(args)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = args;
        None
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CgroupEventCounters {
    pub memory_max: u64,
    pub oom: u64,
    pub oom_kill: u64,
    pub oom_group_kill: u64,
    pub pids_max: u64,
}

/// # Errors
///
/// Returns an error when hard cgroup limits are unavailable and best-effort memory is disallowed,
/// or when pending cgroup cleanup cannot complete.
pub fn select_linux_backend(
    capabilities: CgroupCapabilities,
    allow_best_effort_memory: bool,
) -> Result<ResourceBackend, ResourceError> {
    match capabilities {
        #[cfg(target_os = "linux")]
        CgroupCapabilities::Available(backend) => Ok(ResourceBackend::LinuxHard(backend)),
        #[cfg(target_os = "linux")]
        CgroupCapabilities::CleanupPending(pending) => {
            let reason = pending.reason().to_owned();
            match pending.retry_cleanup() {
                Ok(()) if allow_best_effort_memory => Ok(ResourceBackend::Portable(
                    PortableBackend::with_diagnostic(reason),
                )),
                Ok(()) => Err(ResourceError::BestEffortNotAllowed(reason)),
                Err(cleanup) => Err(ResourceError::CgroupCleanupPending {
                    reason,
                    cleanup: Box::new(cleanup),
                    pending,
                }),
            }
        }
        CgroupCapabilities::Unavailable(reason) => {
            if !allow_best_effort_memory {
                return Err(ResourceError::BestEffortNotAllowed(reason));
            }
            Ok(ResourceBackend::Portable(PortableBackend::with_diagnostic(
                reason,
            )))
        }
    }
}

/// # Errors
///
/// Returns an error when either cgroup event file is malformed or contains a non-numeric value.
pub fn parse_cgroup_event_counters(
    memory_events: &[u8],
    pids_events: &[u8],
) -> Result<CgroupEventCounters, ResourceError> {
    parse_event_counters(memory_events, pids_events, false)
}

fn parse_event_counters(
    memory_events: &[u8],
    pids_events: &[u8],
    require_terminal_counters: bool,
) -> Result<CgroupEventCounters, ResourceError> {
    let memory = parse_named_counters(memory_events)?;
    let pids = parse_named_counters(pids_events)?;
    if require_terminal_counters {
        for (file, key, counters) in [
            ("memory.events", "oom_kill", &memory),
            ("pids.events", "max", &pids),
        ] {
            if counters
                .iter()
                .filter(|(name, _)| *name == key.as_bytes())
                .count()
                != 1
            {
                return Err(ResourceError::InvalidCgroupData(format!(
                    "expected exactly one {key} counter in {file}"
                )));
            }
        }
    }
    Ok(CgroupEventCounters {
        memory_max: value(&memory, b"max"),
        oom: value(&memory, b"oom"),
        oom_kill: value(&memory, b"oom_kill"),
        oom_group_kill: value(&memory, b"oom_group_kill"),
        pids_max: value(&pids, b"max"),
    })
}

fn parse_named_counters(input: &[u8]) -> Result<Vec<(&[u8], u64)>, ResourceError> {
    input
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
        .map(|line| {
            let mut fields = line.split(u8::is_ascii_whitespace);
            let name = fields.next().unwrap_or_default();
            let raw_value = fields.next().ok_or_else(|| {
                ResourceError::InvalidCgroupData(String::from_utf8_lossy(line).into_owned())
            })?;
            if name.is_empty() || fields.any(|field| !field.is_empty()) {
                return Err(ResourceError::InvalidCgroupData(
                    String::from_utf8_lossy(line).into_owned(),
                ));
            }
            let raw_value = std::str::from_utf8(raw_value).map_err(|_| {
                ResourceError::InvalidCgroupData(String::from_utf8_lossy(line).into_owned())
            })?;
            let value = raw_value.parse::<u64>().map_err(|_| {
                ResourceError::InvalidCgroupData(String::from_utf8_lossy(line).into_owned())
            })?;
            Ok((name, value))
        })
        .collect()
}

fn value(counters: &[(&[u8], u64)], name: &[u8]) -> u64 {
    counters
        .iter()
        .find_map(|(candidate, value)| (*candidate == name).then_some(*value))
        .unwrap_or_default()
}

#[cfg(any(target_os = "linux", test))]
fn violations_since(before: CgroupEventCounters, after: CgroupEventCounters) -> u8 {
    let memory = after.oom_kill > before.oom_kill;
    let processes = after.pids_max > before.pids_max;
    match (memory, processes) {
        (false, false) => 0,
        (true, false) => MEMORY_VIOLATION,
        (false, true) => PROCESS_VIOLATION,
        (true, true) => BOTH_VIOLATIONS,
    }
}

#[cfg(any(target_os = "linux", test))]
fn classify_violations(termination: ProcessTermination, violations: u8) -> ProcessTermination {
    let memory = violations & MEMORY_VIOLATION != 0;
    let processes = violations & PROCESS_VIOLATION != 0;
    match (memory, processes) {
        (false, false) => termination,
        (true, false | true) => ProcessTermination::OutOfMemory,
        (false, true) => ProcessTermination::ProcessLimit,
    }
}

#[cfg(any(target_os = "linux", test))]
fn wrap_launcher_argv(launcher: OsString, argv: Vec<OsString>) -> Vec<OsString> {
    let mut wrapped = Vec::with_capacity(argv.len() + 2);
    wrapped.push(launcher);
    wrapped.push(OsString::from(INTERNAL_LAUNCHER_ARG));
    wrapped.extend(argv);
    wrapped
}

#[cfg(any(target_os = "linux", test))]
#[derive(Clone, Debug, Eq, PartialEq)]
struct UnifiedMount {
    root: PathBuf,
    mountpoint: PathBuf,
    memory_local_events: bool,
    pids_local_events: bool,
}

#[cfg(any(target_os = "linux", test))]
impl UnifiedMount {
    fn require_subtree_events(&self) -> Result<(), ResourceError> {
        let options = match (self.memory_local_events, self.pids_local_events) {
            (false, false) => return Ok(()),
            (true, false) => "memory_localevents",
            (false, true) => "pids_localevents",
            (true, true) => "memory_localevents,pids_localevents",
        };
        Err(ResourceError::InvalidCgroupData(format!(
            "cgroup2 mount {} uses {options}; hard limits require subtree event accounting",
            self.mountpoint.display(),
        )))
    }
}

#[cfg(test)]
fn find_unified_mount(mountinfo: &[u8]) -> Result<UnifiedMount, ResourceError> {
    find_unified_mounts(mountinfo)?
        .into_iter()
        .next()
        .ok_or_else(|| {
            ResourceError::InvalidCgroupData("no cgroup2 mount in /proc/self/mountinfo".into())
        })
}

#[cfg(any(target_os = "linux", test))]
fn find_unified_mounts(mountinfo: &[u8]) -> Result<Vec<UnifiedMount>, ResourceError> {
    let mut mounts = Vec::new();
    for line in mountinfo.split(|byte| *byte == b'\n') {
        let Some(separator) = line.windows(3).position(|window| window == b" - ") else {
            continue;
        };
        let before = &line[..separator];
        let mut filesystem = line[separator + 3..].split(|byte| *byte == b' ');
        if filesystem.next() != Some(&b"cgroup2"[..]) {
            continue;
        }
        let mut fields = before.split(|byte| *byte == b' ');
        let root = fields
            .nth(3)
            .ok_or_else(|| ResourceError::InvalidCgroupData("mountinfo root".into()))?;
        let mountpoint = fields
            .next()
            .ok_or_else(|| ResourceError::InvalidCgroupData("mountinfo mount point".into()))?;
        let super_options = filesystem
            .nth(1)
            .filter(|options| !options.is_empty())
            .ok_or_else(|| {
                ResourceError::InvalidCgroupData("mountinfo superblock options".into())
            })?;
        let mut memory_local_events = false;
        let mut pids_local_events = false;
        for option in super_options.split(|byte| *byte == b',') {
            match option {
                b"memory_localevents" => memory_local_events = true,
                b"pids_localevents" => pids_local_events = true,
                _ => {}
            }
        }
        mounts.push(UnifiedMount {
            root: unescape_mount_field(root).and_then(path_from_bytes)?,
            mountpoint: unescape_mount_field(mountpoint).and_then(path_from_bytes)?,
            memory_local_events,
            pids_local_events,
        });
    }
    Ok(mounts)
}

#[cfg(any(target_os = "linux", test))]
fn resolve_unified_cgroup(
    mount: &UnifiedMount,
    current: &std::path::Path,
) -> Result<PathBuf, ResourceError> {
    use std::path::Component;

    for path in [&mount.root, &mount.mountpoint, current] {
        if !path.has_root()
            || path.components().any(|component| {
                !matches!(
                    component,
                    Component::Prefix(_) | Component::RootDir | Component::Normal(_)
                )
            })
        {
            return Err(ResourceError::InvalidCgroupData(format!(
                "unsafe cgroup path {}",
                path.display()
            )));
        }
    }
    let relative = current.strip_prefix(&mount.root).map_err(|_| {
        ResourceError::InvalidCgroupData(format!(
            "current cgroup {} is outside mounted root {}",
            current.display(),
            mount.root.display()
        ))
    })?;
    Ok(mount.mountpoint.join(relative))
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn select_cgroup_parent<'a>(
    mountpoint: &Path,
    member: &'a Path,
    configured: Option<&'a Path>,
) -> Result<&'a Path, ResourceError> {
    let Some(parent) = configured else {
        return Ok(member);
    };
    if !parent.starts_with(mountpoint) || member.parent() != Some(parent) {
        return Err(ResourceError::InvalidCgroupData(format!(
            "HOIMIN_CGROUP_ROOT {} must be the direct parent of {} within the cgroup2 mount",
            parent.display(),
            member.display(),
        )));
    }
    Ok(parent)
}

#[cfg(any(target_os = "linux", all(test, unix)))]
#[derive(Clone, Copy)]
struct RequiredControllers {
    memory: bool,
    pids: bool,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
impl RequiredControllers {
    fn from_snapshot(snapshot: &[u8]) -> Self {
        let mut controllers = Self {
            memory: false,
            pids: false,
        };
        for token in snapshot.split(u8::is_ascii_whitespace) {
            match token {
                b"memory" => controllers.memory = true,
                b"pids" => controllers.pids = true,
                _ => (),
            }
        }
        controllers
    }

    fn missing(self) -> Option<&'static str> {
        match (self.memory, self.pids) {
            (false, _) => Some("memory"),
            (_, false) => Some("pids"),
            (true, true) => None,
        }
    }

    fn enable_command(self) -> Option<&'static str> {
        match (self.memory, self.pids) {
            (false, false) => Some("+memory +pids"),
            (false, true) => Some("+memory"),
            (true, false) => Some("+pids"),
            (true, true) => None,
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn enable_required_controllers_with(
    read_available: impl FnOnce() -> io::Result<Vec<u8>>,
    mut read_enabled: impl FnMut() -> io::Result<Vec<u8>>,
    mut write_enabled: impl FnMut(&str) -> io::Result<()>,
    diagnostics: &mut Vec<String>,
) -> Result<(), ResourceError> {
    let available = read_available()
        .map_err(|error| ResourceError::io("read delegated cgroup controllers", error))?;
    if let Some(controller) = RequiredControllers::from_snapshot(&available).missing() {
        return Err(ResourceError::InvalidCgroupData(format!(
            "delegated cgroup lacks {controller} controller"
        )));
    }
    let mut enabled = read_enabled()
        .map_err(|error| ResourceError::io("read delegated subtree controllers", error))?;
    let mut accepted_commands = Vec::new();
    let mut corrected = false;
    loop {
        if let Some(command) = RequiredControllers::from_snapshot(&enabled).enable_command() {
            write_enabled(command).map_err(|error| {
                diagnostics.push(format!(
                    "failed enabling delegated controllers with `{command}`; existing subtree_control is `{}`",
                    String::from_utf8_lossy(&enabled)
                ));
                ResourceError::io("enable delegated cgroup controllers", error)
            })?;
            accepted_commands.push(command);
        }
        enabled = read_enabled()
            .map_err(|error| ResourceError::io("verify delegated subtree controllers", error))?;
        let Some(controller) = RequiredControllers::from_snapshot(&enabled).missing() else {
            diagnostics.extend(accepted_commands.into_iter().map(|command| {
                format!("enabled delegated subtree controllers with `{command}`; the parent setting is intentionally retained")
            }));
            return Ok(());
        };
        if corrected {
            return Err(ResourceError::InvalidCgroupData(format!(
                "delegated subtree did not enable {controller}"
            )));
        }
        corrected = true;
    }
}

#[cfg(any(target_os = "linux", test))]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum CleanupStrategy {
    KernelRecursiveKill,
    VerifiedLiveGroupThenMembershipPidLoop,
    VerifiedMembershipPidLoop,
}

#[cfg(any(target_os = "linux", test))]
#[derive(Debug)]
struct StartedCgroupCleanup {
    strategy: CleanupStrategy,
    group_error: Option<ResourceError>,
    confirmed_empty: bool,
}

#[cfg(any(target_os = "linux", test))]
#[derive(Debug)]
enum MemberSweepOutcome {
    Scanned,
    ConfirmedEmpty,
}

#[cfg(any(target_os = "linux", test))]
fn confirm_cgroup_member_sweep(
    sweep: Result<(), ResourceError>,
    confirm: impl FnOnce() -> Result<Option<bool>, ResourceError>,
) -> Result<MemberSweepOutcome, ResourceError> {
    let Err(scan_error) = sweep else {
        return Ok(MemberSweepOutcome::Scanned);
    };
    match confirm() {
        Ok(Some(true)) => Ok(MemberSweepOutcome::ConfirmedEmpty),
        Ok(Some(false) | None) => Err(scan_error),
        Err(inspection) => Err(include_prior_cgroup_error(Some(scan_error), inspection)),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn probe_migrated_cgroup_with<Handle>(
    migrate: impl FnOnce() -> Result<(), ResourceError>,
    kill_subtree: impl FnOnce() -> io::Result<()>,
    descriptor: Option<&Handle>,
    kill_member: impl FnOnce(&Handle) -> io::Result<()>,
) -> Result<(), ResourceError> {
    migrate()?;
    let Err(subtree_error) = kill_subtree() else {
        return Ok(());
    };
    let member_failure = if let Some(handle) = descriptor {
        let Err(error) = kill_member(handle) else {
            return Ok(());
        };
        format!("pidfd signal failed: {error}")
    } else {
        "no probe pidfd was captured".to_owned()
    };
    Err(ResourceError::InvalidCgroupData(format!(
        "delegated cgroup termination has no verified route (cgroup.kill failed: {subtree_error}, {member_failure})"
    )))
}

#[cfg(any(target_os = "linux", test))]
fn cleanup_strategy(cgroup_kill_succeeded: bool, live_root_owned: bool) -> CleanupStrategy {
    if cgroup_kill_succeeded {
        CleanupStrategy::KernelRecursiveKill
    } else if live_root_owned {
        CleanupStrategy::VerifiedLiveGroupThenMembershipPidLoop
    } else {
        CleanupStrategy::VerifiedMembershipPidLoop
    }
}

#[cfg(any(target_os = "linux", test))]
fn begin_cgroup_member_cleanup<KernelGroupKill, ProcessGroupKill, SignalMembers>(
    live_root_pid: Option<i32>,
    kernel_group_kill: KernelGroupKill,
    process_group_kill: ProcessGroupKill,
    signal_members: SignalMembers,
) -> Result<StartedCgroupCleanup, ResourceError>
where
    KernelGroupKill: FnOnce() -> Result<bool, ResourceError>,
    ProcessGroupKill: FnOnce(i32) -> Result<(), CgroupPopulationError>,
    SignalMembers: FnOnce() -> Result<MemberSweepOutcome, ResourceError>,
{
    let strategy = cleanup_strategy(kernel_group_kill()?, live_root_pid.is_some());
    let group_error = if strategy == CleanupStrategy::VerifiedLiveGroupThenMembershipPidLoop {
        match process_group_kill(live_root_pid.expect("strategy requires a live pid")) {
            Ok(()) => None,
            Err(CgroupPopulationError::Operation(error)) => Some(error),
            Err(CgroupPopulationError::Deadline(error)) => return Err(error),
        }
    } else {
        None
    };
    let confirmed_empty = if strategy == CleanupStrategy::KernelRecursiveKill {
        false
    } else {
        match signal_members() {
            Ok(sweep) => matches!(sweep, MemberSweepOutcome::ConfirmedEmpty),
            Err(cleanup) => return Err(include_prior_cgroup_error(group_error, cleanup)),
        }
    };
    Ok(StartedCgroupCleanup {
        strategy,
        group_error,
        confirmed_empty,
    })
}

#[cfg(any(target_os = "linux", test))]
fn finish_cgroup_member_cleanup<SignalMembers, CgroupTreeEmpty, WaitForCleanup>(
    started: StartedCgroupCleanup,
    mut signal_members: SignalMembers,
    mut cgroup_tree_empty: CgroupTreeEmpty,
    mut wait_for_cleanup: WaitForCleanup,
) -> Result<(), ResourceError>
where
    SignalMembers: FnMut() -> Result<MemberSweepOutcome, ResourceError>,
    CgroupTreeEmpty: FnMut() -> Result<bool, ResourceError>,
    WaitForCleanup: FnMut() -> Result<(), ResourceError>,
{
    if started.confirmed_empty {
        return Ok(());
    }
    let result = (|| loop {
        if cgroup_tree_empty()? {
            return Ok(());
        }
        if started.strategy != CleanupStrategy::KernelRecursiveKill
            && matches!(signal_members()?, MemberSweepOutcome::ConfirmedEmpty)
        {
            return Ok(());
        }
        wait_for_cleanup()?;
    })();
    result.map_err(|cleanup| include_prior_cgroup_error(started.group_error, cleanup))
}

#[cfg(any(target_os = "linux", test))]
fn include_prior_cgroup_error(
    prior_error: Option<ResourceError>,
    cleanup: ResourceError,
) -> ResourceError {
    match prior_error {
        Some(operation) => ResourceError::CgroupOperationAndCleanup {
            operation: Box::new(operation),
            cleanup: Box::new(cleanup),
        },
        None => cleanup,
    }
}

#[cfg(any(target_os = "linux", test))]
fn run_cleanup_after_accounting<F>(
    accounting: Option<ResourceError>,
    cleanup: F,
) -> Result<(), ResourceError>
where
    F: FnOnce() -> Result<(), ResourceError>,
{
    let cleanup = cleanup();
    match (accounting, cleanup) {
        (None, cleanup) => cleanup,
        (Some(accounting), Ok(())) => Err(accounting),
        (Some(accounting), Err(cleanup)) => Err(ResourceError::CgroupAccountingAndCleanup {
            accounting: Box::new(accounting),
            cleanup: Box::new(cleanup),
        }),
    }
}

#[cfg(any(target_os = "linux", test))]
#[derive(Debug)]
enum CgroupPopulationError {
    Operation(ResourceError),
    Deadline(ResourceError),
}

#[cfg(any(target_os = "linux", test))]
impl From<ResourceError> for CgroupPopulationError {
    fn from(error: ResourceError) -> Self {
        Self::Operation(error)
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
impl CgroupPopulationError {
    fn into_resource_error(self) -> ResourceError {
        match self {
            Self::Operation(error) | Self::Deadline(error) => error,
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn signal_verified_member<Handle, OpenPidfd, ReadMembership, SendSignal>(
    cgroup: &Path,
    pid: u32,
    open_pidfd: OpenPidfd,
    read_membership: ReadMembership,
    send_signal: SendSignal,
    check_budget: impl Fn(&Path) -> Result<(), ResourceError>,
) -> Result<(), CgroupPopulationError>
where
    OpenPidfd: FnOnce(i32) -> io::Result<Handle>,
    ReadMembership: FnOnce(&Path, u32) -> Result<bool, CgroupPopulationError>,
    SendSignal: FnOnce(&Handle) -> io::Result<()>,
{
    let numeric_pid = i32::try_from(pid)
        .map_err(|_| cleanup_error(cgroup, io::Error::other("cgroup pid overflow")))?;
    let handle = match open_pidfd(numeric_pid) {
        Ok(handle) => handle,
        Err(error) if error.raw_os_error() == Some(libc::ESRCH) => return Ok(()),
        Err(error) => return Err(cleanup_error(cgroup, error).into()),
    };
    check_budget(cgroup).map_err(CgroupPopulationError::Deadline)?;
    if !read_membership(cgroup, pid)? {
        return Ok(());
    }
    check_budget(cgroup).map_err(CgroupPopulationError::Deadline)?;
    match send_signal(&handle) {
        Ok(()) => Ok(()),
        Err(error) if error.raw_os_error() == Some(libc::ESRCH) => Ok(()),
        Err(error) => Err(cleanup_error(cgroup, error).into()),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
mod control_file;
#[cfg(any(target_os = "linux", all(test, unix)))]
mod directory_entry;
#[cfg(any(target_os = "linux", all(test, unix)))]
mod membership;

#[cfg(any(target_os = "linux", all(test, unix)))]
fn cleanup_error(path: &Path, source: io::Error) -> ResourceError {
    ResourceError::CgroupCleanup {
        path: path.to_owned(),
        source,
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
type CgroupVisitor<'a> = dyn FnMut(&Path) -> Result<(), ResourceError> + 'a;

#[cfg(any(target_os = "linux", all(test, unix)))]
fn scan_cgroup_members(
    walk: impl FnOnce(&mut CgroupVisitor<'_>) -> Result<(), ResourceError>,
    check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    mut read_members: impl FnMut(&Path) -> Result<Vec<u32>, CgroupPopulationError>,
    mut signal_member: impl FnMut(&Path, u32) -> Result<(), CgroupPopulationError>,
) -> Result<(), ResourceError> {
    let mut first_error = None;
    let scanned = walk(&mut |cgroup| {
        check_budget(cgroup)?;
        let members = match read_members(cgroup) {
            Ok(members) => members,
            Err(CgroupPopulationError::Operation(error)) => {
                first_error.get_or_insert(error);
                return Ok(());
            }
            Err(CgroupPopulationError::Deadline(error)) => return Err(error),
        };
        for pid in members {
            check_budget(cgroup)?;
            match signal_member(cgroup, pid) {
                Ok(()) => {}
                Err(CgroupPopulationError::Operation(error)) => {
                    first_error.get_or_insert(error);
                }
                Err(CgroupPopulationError::Deadline(error)) => return Err(error),
            }
        }
        Ok(())
    });
    match scanned {
        Ok(()) => first_error.map_or(Ok(()), Err),
        Err(error) => Err(include_prior_cgroup_error(first_error, error)),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn cgroup_group_signal_result(path: &Path, result: io::Result<()>) -> Result<(), ResourceError> {
    if let Err(error) = result
        && !matches!(
            error.raw_os_error(),
            Some(libc::ESRCH | libc::EINVAL | libc::ENOSYS)
        )
    {
        return Err(cleanup_error(path, error));
    }
    Ok(())
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn signal_cgroup_group<Handle>(
    path: &Path,
    pid: i32,
    descriptor: &Handle,
    read_membership: impl FnOnce(&Path, u32) -> Result<bool, CgroupPopulationError>,
    check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    try_signal: impl FnOnce(&Handle) -> Result<(), CgroupPopulationError>,
) -> Result<(), CgroupPopulationError> {
    check_budget(path).map_err(CgroupPopulationError::Deadline)?;
    let pid = u32::try_from(pid)
        .map_err(|_| cleanup_error(path, io::Error::other("invalid live root pid")))?;
    if !read_membership(path, pid)? {
        return Ok(());
    }
    check_budget(path).map_err(CgroupPopulationError::Deadline)?;
    try_signal(descriptor)
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn resume_launcher_with<Handle>(
    pid: i32,
    descriptor: Option<&Handle>,
    resume_descriptor: impl FnOnce(&Handle) -> io::Result<()>,
    confirm_numeric: impl FnOnce(i32) -> Result<(), ResourceError>,
    resume_numeric: impl FnOnce(i32) -> io::Result<()>,
) -> Result<(), ResourceError> {
    let result = if let Some(descriptor) = descriptor {
        resume_descriptor(descriptor)
    } else {
        confirm_numeric(pid)?;
        resume_numeric(pid)
    };
    result.map_err(|error| ResourceError::io("continue attached cgroup launcher", error))
}

#[cfg(any(target_os = "linux", all(test, unix)))]
#[derive(Clone, Copy)]
enum LauncherStopCheck {
    Wait,
    Recheck,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn check_launcher_stop_with(
    mode: LauncherStopCheck,
    mut observe: impl FnMut() -> Result<bool, ResourceError>,
    mut wait_before_retry: impl FnMut() -> bool,
) -> Result<(), ResourceError> {
    loop {
        match observe() {
            Ok(true) => return Ok(()),
            Ok(false) if matches!(mode, LauncherStopCheck::Recheck) => {
                return Err(ResourceError::InvalidCgroupData(
                    "cgroup launcher is no longer stopped".into(),
                ));
            }
            Ok(false) => {}
            Err(ResourceError::Io { source, .. })
                if source.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
        if !wait_before_retry() {
            return Err(ResourceError::io(
                "wait for stopped cgroup launcher",
                io::Error::new(io::ErrorKind::TimedOut, "launcher stop timed out"),
            ));
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn probe_exit_observed<T>(observation: io::Result<Option<T>>) -> io::Result<bool> {
    match observation {
        Ok(status) => Ok(status.is_some()),
        Err(error) if super::root_is_unwaitable(&error) => Ok(true),
        Err(error) => Err(error),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn bounded_probe_reap_with(
    mut observe: impl FnMut() -> io::Result<bool>,
    mut descriptor_wait: Option<impl FnMut(Duration) -> io::Result<bool>>,
    remaining: impl Fn() -> Duration,
    mut pause: impl FnMut(Duration),
) -> io::Result<()> {
    let timed_out = || io::Error::new(io::ErrorKind::TimedOut, "migration probe reap timed out");
    if observe()? {
        return Ok(());
    }
    loop {
        let left = remaining();
        if left.is_zero() {
            return Err(timed_out());
        }
        let expired = if let Some(wait) = &mut descriptor_wait {
            match wait(left) {
                Ok(ready) => {
                    descriptor_wait = None;
                    !ready
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    descriptor_wait = None;
                    continue;
                }
            }
        } else {
            pause(left.min(Duration::from_millis(5)));
            false
        };
        // The descriptor reports exit readiness. The child handle still owns reaping.
        if observe()? {
            return Ok(());
        }
        if expired {
            return Err(timed_out());
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn migration_probe_reap_result(
    signal: io::Result<()>,
    reap: io::Result<()>,
) -> Result<(), ResourceError> {
    reap.map_err(|reap_error| match signal {
        Err(error) if error.raw_os_error() != Some(libc::ESRCH) => {
            ResourceError::io("kill cgroup migration probe", error)
        }
        _ => ResourceError::io("reap cgroup migration probe", reap_error),
    })
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn observe_launcher_with_pidfd<Handle>(
    descriptor: Option<&Handle>,
    wait_descriptor: impl FnOnce(&Handle) -> Result<bool, ResourceError>,
    mut check_descriptor: impl FnMut(&Handle) -> Result<(), ResourceError>,
    wait_numeric: impl FnOnce() -> Result<bool, ResourceError>,
) -> Result<bool, ResourceError> {
    let Some(descriptor) = descriptor else {
        return wait_numeric();
    };
    let stopped = match wait_descriptor(descriptor) {
        Ok(stopped) => stopped,
        Err(ResourceError::Io { source, .. })
            if matches!(source.raw_os_error(), Some(libc::EINVAL | libc::ENOSYS)) =>
        {
            // Linux 5.3 can open a pidfd but cannot wait on it. Check the captured
            // child on each side of the numeric observation when using that ABI.
            check_descriptor(descriptor)?;
            wait_numeric()?
        }
        Err(error) => return Err(error),
    };
    check_descriptor(descriptor)?;
    Ok(stopped)
}

#[cfg(any(target_os = "linux", test))]
fn unescape_mount_field(input: &[u8]) -> Result<Vec<u8>, ResourceError> {
    let mut output = Vec::with_capacity(input.len());
    let mut index = 0;
    while index < input.len() {
        if input[index] != b'\\' {
            output.push(input[index]);
            index += 1;
            continue;
        }
        if index + 3 >= input.len()
            || input[index + 1] > b'3'
            || !input[index + 1..=index + 3]
                .iter()
                .all(|byte| matches!(byte, b'0'..=b'7'))
        {
            return Err(ResourceError::InvalidCgroupData(
                "invalid mountinfo escape".into(),
            ));
        }
        let value = (input[index + 1] - b'0') * 64
            + (input[index + 2] - b'0') * 8
            + (input[index + 3] - b'0');
        output.push(value);
        index += 4;
    }
    Ok(output)
}

#[cfg(any(target_os = "linux", test))]
fn remove_cgroup_dir(path: &std::path::Path) -> Result<(), ResourceError> {
    match std::fs::remove_dir(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(source) => Err(ResourceError::CgroupCleanup {
            path: path.to_owned(),
            source,
        }),
    }
}

#[cfg(all(any(target_os = "linux", test), unix))]
#[allow(
    clippy::unnecessary_wraps,
    reason = "The parser shares a fallible interface with platform-specific path decoding."
)]
fn path_from_bytes(bytes: Vec<u8>) -> Result<PathBuf, ResourceError> {
    use std::os::unix::ffi::OsStringExt;

    Ok(PathBuf::from(OsString::from_vec(bytes)))
}

#[cfg(any(target_os = "linux", test))]
mod lifecycle;

#[cfg(target_os = "linux")]
mod platform {
    use std::collections::VecDeque;
    use std::ffi::{OsStr, OsString};
    use std::fs;
    use std::io;
    use std::os::fd::OwnedFd;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::Ordering;
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use hoimin_core::{ProcessLimits, ProcessTermination, ResourceMode, RunLimits};
    use tokio::process::{Child, Command};
    use uuid::Uuid;

    #[cfg(test)]
    use super::CgroupEventCounters;
    use super::directory_entry::is_owned_directory;
    #[cfg(test)]
    use super::lifecycle::RootEntry;
    use super::lifecycle::{LinuxRunCgroup, RootCgroup, RootSignal, RunState, read_events};
    use super::{
        CgroupCapabilities, CgroupPopulationError, CgroupVisitor, INTERNAL_LAUNCHER_ARG,
        LauncherStopCheck, begin_cgroup_member_cleanup, bounded_probe_reap_with,
        cgroup_group_signal_result, check_launcher_stop_with, classify_violations, cleanup_error,
        confirm_cgroup_member_sweep, control_file, enable_required_controllers_with,
        find_unified_mounts, finish_cgroup_member_cleanup, membership, migration_probe_reap_result,
        normalized_memory_limit, observe_launcher_with_pidfd, parse_named_counters,
        path_from_bytes, probe_exit_observed, probe_migrated_cgroup_with, remove_cgroup_dir,
        resolve_unified_cgroup, resume_launcher_with, scan_cgroup_members, select_cgroup_parent,
        signal_cgroup_group, signal_verified_member, wrap_launcher_argv,
    };
    use crate::resource::root_signal::GroupProbeError;
    use crate::resource::{GroupSignalAuthority, ProcessSupervisor, ResourceError};

    const CONTROL_WAIT: Duration = Duration::from_secs(1);
    const CGROUP2_SUPER_MAGIC: libc::c_long = 0x6367_7270;

    #[derive(Clone, Debug)]
    pub struct PendingCgroupCleanup {
        inner: Arc<PendingCleanupInner>,
        reason: Arc<str>,
    }

    #[allow(
        clippy::missing_errors_doc,
        clippy::must_use_candidate,
        reason = "These methods are public only within the private Linux cgroup backend module."
    )]
    impl PendingCgroupCleanup {
        fn new(paths: Vec<PathBuf>, reason: String, child: Option<MigrationProbeChild>) -> Self {
            Self {
                inner: Arc::new(PendingCleanupInner {
                    paths,
                    state: Mutex::new(PendingCleanupState {
                        child,
                        cleaned: false,
                    }),
                }),
                reason: reason.into(),
            }
        }

        pub fn reason(&self) -> &str {
            &self.reason
        }

        pub fn retry_cleanup(&self) -> Result<(), ResourceError> {
            self.inner.cleanup()
        }
    }

    #[derive(Debug)]
    struct PendingCleanupInner {
        paths: Vec<PathBuf>,
        state: Mutex<PendingCleanupState>,
    }

    #[derive(Debug)]
    struct PendingCleanupState {
        child: Option<MigrationProbeChild>,
        cleaned: bool,
    }

    impl PendingCleanupInner {
        fn cleanup(&self) -> Result<(), ResourceError> {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !state.cleaned {
                settle_probe_cleanup(&self.paths, &mut state.child, |path| {
                    cleanup_cgroup(path, None)
                })?;
                state.cleaned = true;
            }
            Ok(())
        }
    }

    impl Drop for PendingCleanupInner {
        fn drop(&mut self) {
            let _ = self.cleanup();
        }
    }

    #[derive(Clone, Debug)]
    pub struct LinuxBackend {
        run: Arc<LinuxRunCgroup>,
        launcher: OsString,
    }

    #[allow(
        clippy::missing_errors_doc,
        clippy::must_use_candidate,
        reason = "These methods are public only within the private Linux cgroup backend module."
    )]
    impl LinuxBackend {
        pub fn probe(limits: &RunLimits) -> CgroupCapabilities {
            match std::env::current_exe() {
                Ok(launcher) => Self::probe_with_launcher(limits, launcher.into_os_string()),
                Err(error) => CgroupCapabilities::Unavailable(format!(
                    "locate hoimin launcher failed: {error}"
                )),
            }
        }

        pub fn probe_with_launcher(limits: &RunLimits, launcher: OsString) -> CgroupCapabilities {
            let mut diagnostics = Vec::new();
            let result = Self::probe_with_diagnostics(limits, launcher, &mut diagnostics);
            match result {
                Ok(backend) => CgroupCapabilities::Available(backend),
                Err(ResourceError::CgroupCleanupPending { pending, .. }) => {
                    CgroupCapabilities::CleanupPending(pending)
                }
                Err(error) => {
                    diagnostics.push(error.to_string());
                    CgroupCapabilities::Unavailable(diagnostics.join("; "))
                }
            }
        }

        fn probe_with_diagnostics(
            _limits: &RunLimits,
            launcher: OsString,
            diagnostics: &mut Vec<String>,
        ) -> Result<Self, ResourceError> {
            let mountinfo = fs::read("/proc/self/mountinfo")
                .map_err(|error| ResourceError::io("read cgroup mountinfo", error))?;
            let current = current_unified_path(
                &fs::read("/proc/self/cgroup")
                    .map_err(|error| ResourceError::io("read current unified cgroup", error))?,
            )?;
            let configured = std::env::var_os("HOIMIN_CGROUP_ROOT");
            let parent =
                resolve_run_parent(&mountinfo, &current, configured.as_deref().map(Path::new))?;
            enable_required_controllers(&parent, diagnostics)?;

            let run_path = create_unique_child(&parent, "hoimin")?;
            let setup = (|| {
                read_events(&run_path)?;
                enable_required_controllers(&run_path, diagnostics)?;
                verify_migration(&run_path, &launcher)?;
                Ok(LinuxRunCgroup {
                    path: run_path.clone(),
                    diagnostics: diagnostics.clone(),
                    state: Mutex::new(RunState::default()),
                    close_gate: Mutex::new(()),
                })
            })();
            let run = match setup {
                Ok(run) => run,
                Err(error) => {
                    if matches!(&error, ResourceError::CgroupCleanupPending { .. }) {
                        return Err(error);
                    }
                    if let Err(cleanup) = cleanup_cgroup(&run_path, None) {
                        let reason = format!(
                            "cgroup setup failed: {error}; recursive cleanup for {} is pending",
                            run_path.display()
                        );
                        let pending =
                            PendingCgroupCleanup::new(vec![run_path], reason.clone(), None);
                        return Err(ResourceError::CgroupCleanupPending {
                            reason,
                            cleanup: Box::new(cleanup),
                            pending,
                        });
                    }
                    return Err(error);
                }
            };
            Ok(Self {
                run: Arc::new(run),
                launcher,
            })
        }

        pub fn mode(&self) -> ResourceMode {
            ResourceMode::Hard
        }

        pub fn diagnostics(&self) -> &[String] {
            &self.run.diagnostics
        }

        #[doc(hidden)]
        pub fn run_cgroup_path_for_tests(&self) -> PathBuf {
            self.run.path.clone()
        }

        pub(crate) fn wrap_argv(&self, argv: Vec<OsString>) -> Vec<OsString> {
            wrap_launcher_argv(self.launcher.clone(), argv)
        }

        pub(crate) fn prepare(
            &self,
            _command: &mut Command,
            limits: ProcessLimits,
        ) -> Result<ProcessSupervisor, ResourceError> {
            self.run.prepare_root(limits)
        }

        pub fn close(&self) -> Result<(), ResourceError> {
            self.run.close()
        }
    }

    impl LinuxRunCgroup {
        fn prepare_root(
            self: &Arc<Self>,
            limits: ProcessLimits,
        ) -> Result<ProcessSupervisor, ResourceError> {
            let mut diagnostics = Vec::new();
            let (root, signal) = self.prepare_root_with(
                limits.max_processes,
                || system_memory_limit(limits.max_memory_bytes).map(|_| ()),
                |parent| create_unique_child(parent, "root"),
                |path| write_memory_limit(path, limits.max_memory_bytes, &mut diagnostics),
                write_exact_limit,
                remove_cgroup_dir,
            )?;
            Ok(ProcessSupervisor::Linux(LinuxSupervisor {
                run: Arc::clone(self),
                root,
                signal,
                attached: None,
                terminated: false,
            }))
        }

        fn attach_root(
            &self,
            root: &RootCgroup,
            signal: &Arc<RootSignal>,
            child: &Child,
        ) -> Result<AttachedRoot, ResourceError> {
            let (pid, descriptor) = self.attach_root_with(
                root,
                signal,
                child.id(),
                pin_stopped_launcher,
                |path, pid, descriptor| {
                    require_stopped_launcher(pid, descriptor.as_ref())?;
                    fs::write(path, pid.to_string())
                        .map_err(|error| ResourceError::io("attach stopped root to cgroup", error))
                },
                |pid, descriptor| resume_stopped_launcher(pid, descriptor.as_ref()),
            )?;
            Ok(AttachedRoot { pid, descriptor })
        }

        fn classify_root(
            &self,
            root: &RootCgroup,
            signal: &RootSignal,
            termination: ProcessTermination,
        ) -> Result<ProcessTermination, ResourceError> {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            Self::refresh_root_events(&mut state, root.id)?;
            let violations = signal.violations.load(Ordering::Acquire);
            Ok(classify_violations(termination, violations))
        }

        fn terminate_root(
            &self,
            root: &RootCgroup,
            group: Option<RootGroup<'_>>,
        ) -> Result<(), ResourceError> {
            self.terminate_root_with(root, group.map(|root| root.pid), |path, _| {
                cleanup_cgroup(path, group)
            })
        }

        fn close(&self) -> Result<(), ResourceError> {
            self.close_with(|path, _| cleanup_cgroup(path, None))
        }
    }

    impl Drop for LinuxRunCgroup {
        fn drop(&mut self) {
            let _ = self.close();
        }
    }

    #[derive(Debug)]
    struct AttachedRoot {
        pid: i32,
        descriptor: Option<OwnedFd>,
    }

    #[derive(Clone, Copy)]
    struct RootGroup<'a> {
        pid: i32,
        descriptor: &'a OwnedFd,
        authority: &'a GroupSignalAuthority,
    }

    #[derive(Debug)]
    pub(crate) struct LinuxSupervisor {
        run: Arc<LinuxRunCgroup>,
        root: Arc<RootCgroup>,
        signal: Arc<RootSignal>,
        attached: Option<AttachedRoot>,
        terminated: bool,
    }

    impl LinuxSupervisor {
        pub(crate) fn attach(&mut self, child: &Child) -> Result<(), ResourceError> {
            self.attached = Some(self.run.attach_root(&self.root, &self.signal, child)?);
            Ok(())
        }

        pub(crate) fn classify(
            &mut self,
            termination: ProcessTermination,
        ) -> Result<ProcessTermination, ResourceError> {
            self.run
                .classify_root(&self.root, &self.signal, termination)
        }

        pub(crate) fn terminate(
            &mut self,
            authority: &GroupSignalAuthority,
        ) -> Result<(), ResourceError> {
            if self.terminated {
                return Ok(());
            }
            let group = self
                .attached
                .as_ref()
                .filter(|_| !matches!(authority, GroupSignalAuthority::None))
                .and_then(|root| {
                    Some(RootGroup {
                        pid: root.pid,
                        descriptor: root.descriptor.as_ref()?,
                        authority,
                    })
                });
            self.run.terminate_root(&self.root, group)?;
            self.attached = None;
            self.terminated = true;
            Ok(())
        }

        pub(crate) fn tree_cleanup_completed(&self) -> bool {
            self.terminated
        }
    }

    impl Drop for LinuxSupervisor {
        fn drop(&mut self) {
            let _ = self.run.terminate_root(&self.root, None);
        }
    }

    pub(super) fn run_launcher<I, T>(args: I) -> Option<i32>
    where
        I: IntoIterator<Item = T>,
        T: Into<OsString>,
    {
        let mut args = args.into_iter().map(Into::into);
        let _program = args.next()?;
        if args.next().as_deref() != Some(OsStr::new(INTERNAL_LAUNCHER_ARG)) {
            return None;
        }
        let Some(target) = args.next() else {
            eprintln!("internal cgroup launcher is missing its target");
            return Some(126);
        };
        // SAFETY: these calls affect only this pre-runtime launcher process.
        if unsafe { libc::setpgid(0, 0) } != 0 {
            eprintln!(
                "internal cgroup launcher setpgid failed: {}",
                io::Error::last_os_error()
            );
            return Some(126);
        }
        // SAFETY: SIGSTOP is raised in the launcher before any target code executes.
        if unsafe { libc::raise(libc::SIGSTOP) } != 0 {
            eprintln!(
                "internal cgroup launcher stop failed: {}",
                io::Error::last_os_error()
            );
            return Some(126);
        }
        let error = std::process::Command::new(target).args(args).exec();
        eprintln!("internal cgroup launcher exec failed: {error}");
        Some(126)
    }

    fn current_unified_path(cgroup: &[u8]) -> Result<PathBuf, ResourceError> {
        let line = cgroup
            .split(|byte| *byte == b'\n')
            .find(|line| line.starts_with(b"0::"))
            .ok_or_else(|| {
                ResourceError::InvalidCgroupData("no unified entry in /proc/self/cgroup".into())
            })?;
        path_from_bytes(line[3..].to_vec())
    }

    fn resolve_run_parent(
        mountinfo: &[u8],
        current: &Path,
        configured: Option<&Path>,
    ) -> Result<PathBuf, ResourceError> {
        let configured = configured
            .map(|path| {
                if !path.is_absolute() {
                    return Err(ResourceError::InvalidCgroupData(
                        "HOIMIN_CGROUP_ROOT must be an absolute filesystem path".into(),
                    ));
                }
                fs::canonicalize(path)
                    .map_err(|error| ResourceError::io("canonicalize HOIMIN_CGROUP_ROOT", error))
            })
            .transpose()?;
        let mounts = find_unified_mounts(mountinfo)?;
        let mut failures = Vec::new();
        for mount in mounts {
            let candidate = (|| {
                let resolved = resolve_unified_cgroup(&mount, current)?;
                let mountpoint = fs::canonicalize(&mount.mountpoint)
                    .map_err(|error| ResourceError::io("canonicalize cgroup2 mount", error))?;
                let member = fs::canonicalize(resolved)
                    .map_err(|error| ResourceError::io("canonicalize current cgroup", error))?;
                if !member.starts_with(&mountpoint) {
                    return Err(ResourceError::InvalidCgroupData(
                        "current cgroup escapes the cgroup2 mount".into(),
                    ));
                }
                verify_cgroup2_filesystem(&member)?;
                verify_member(&member, std::process::id())?;
                let parent = select_cgroup_parent(&mountpoint, &member, configured.as_deref())?;
                verify_cgroup2_filesystem(parent)?;
                mount.require_subtree_events()?;
                Ok(parent.to_owned())
            })();
            match candidate {
                Ok(parent) => return Ok(parent),
                Err(error) => failures.push(error.to_string()),
            }
        }
        Err(ResourceError::InvalidCgroupData(if failures.is_empty() {
            "no cgroup2 mount in /proc/self/mountinfo".into()
        } else {
            format!(
                "no cgroup2 mount matched this process membership: {}",
                failures.join("; ")
            )
        }))
    }

    fn verify_cgroup2_filesystem(path: &Path) -> Result<(), ResourceError> {
        let path = std::ffi::CString::new(path.as_os_str().as_bytes()).map_err(|_| {
            ResourceError::InvalidCgroupData("cgroup path contains a NUL byte".into())
        })?;
        // SAFETY: path is a live NUL-terminated pathname and stats points to writable storage.
        let mut stats: libc::statfs = unsafe { std::mem::zeroed() };
        // SAFETY: arguments satisfy statfs(2)'s pointer requirements.
        if unsafe { libc::statfs(path.as_ptr(), std::ptr::addr_of_mut!(stats)) } != 0 {
            return Err(ResourceError::io(
                "verify cgroup2 filesystem",
                io::Error::last_os_error(),
            ));
        }
        if stats.f_type != CGROUP2_SUPER_MAGIC {
            return Err(ResourceError::InvalidCgroupData(
                "resolved membership path is not on cgroup2fs".into(),
            ));
        }
        Ok(())
    }

    fn verify_member(path: &Path, pid: u32) -> Result<(), ResourceError> {
        let read_error = |error| ResourceError::io("read cgroup membership", error);
        let procs = fs::File::open(path.join("cgroup.procs")).map_err(read_error)?;
        if membership::contains(procs, pid, read_error, || Ok(()))
            .map_err(CgroupPopulationError::into_resource_error)?
        {
            Ok(())
        } else {
            Err(ResourceError::InvalidCgroupData(format!(
                "pid {pid} is not a direct member of {}",
                path.display()
            )))
        }
    }

    fn enable_required_controllers(
        parent: &Path,
        diagnostics: &mut Vec<String>,
    ) -> Result<(), ResourceError> {
        let control_path = parent.join("cgroup.subtree_control");
        enable_required_controllers_with(
            || fs::read(parent.join("cgroup.controllers")),
            || fs::read(&control_path),
            |command| fs::write(&control_path, command.as_bytes()),
            diagnostics,
        )
    }

    fn create_unique_child(parent: &Path, prefix: &str) -> Result<PathBuf, ResourceError> {
        for _ in 0..8 {
            let path = parent.join(format!(
                "{prefix}-{}-{}",
                std::process::id(),
                Uuid::new_v4()
            ));
            match fs::create_dir(&path) {
                Ok(()) => return Ok(path),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(ResourceError::io("create delegated cgroup", error)),
            }
        }
        Err(ResourceError::InvalidCgroupData(
            "could not allocate a unique delegated cgroup".into(),
        ))
    }

    fn write_exact_limit(path: &Path, value: &[u8]) -> Result<(), ResourceError> {
        fs::write(path, value)
            .map_err(|error| ResourceError::io("write cgroup hard limit", error))?;
        let actual =
            fs::read(path).map_err(|error| ResourceError::io("verify cgroup hard limit", error))?;
        if actual.trim_ascii() != value {
            return Err(ResourceError::InvalidCgroupData(format!(
                "cgroup limit readback mismatch for {}: requested {}, read {}",
                path.display(),
                String::from_utf8_lossy(value),
                String::from_utf8_lossy(actual.trim_ascii())
            )));
        }
        Ok(())
    }

    fn system_page_size() -> Result<u64, ResourceError> {
        // SAFETY: `_SC_PAGESIZE` is a side-effect-free process configuration query.
        let page_size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        u64::try_from(page_size).map_err(|_| {
            ResourceError::InvalidCgroupData(format!(
                "system page size query returned invalid value {page_size}"
            ))
        })
    }

    fn system_memory_limit(requested: u64) -> Result<(u64, u64), ResourceError> {
        let page_size = system_page_size()?;
        if page_size == 0 {
            return Err(ResourceError::InvalidCgroupData(
                "system page size must be positive".into(),
            ));
        }
        let long_max = u64::try_from(libc::c_long::MAX)
            .expect("Linux signed long maximum is positive and fits u64");
        let page_counter_max_pages = if cfg!(target_pointer_width = "32") {
            long_max
        } else {
            long_max / page_size
        };
        let effective = normalized_memory_limit(requested, page_size, page_counter_max_pages)?;
        Ok((effective, page_size))
    }

    fn write_memory_limit(
        path: &Path,
        requested: u64,
        diagnostics: &mut Vec<String>,
    ) -> Result<(), ResourceError> {
        let (effective, page_size) = system_memory_limit(requested)?;
        let value = effective.to_string();
        write_exact_limit(path, value.as_bytes())?;
        if effective != requested {
            diagnostics.push(format!(
                "cgroup memory.max normalized down from {requested} to {effective} bytes for {page_size}-byte pages"
            ));
        }
        Ok(())
    }

    fn verify_migration(run_path: &Path, launcher: &OsStr) -> Result<(), ResourceError> {
        let probe_path = create_unique_child(run_path, "probe")?;
        let child = match std::process::Command::new(launcher)
            .arg(INTERNAL_LAUNCHER_ARG)
            .arg(launcher)
            .arg("--help")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(error) => {
                let _ = remove_cgroup_dir(&probe_path);
                return Err(ResourceError::io(
                    "spawn stopped cgroup migration probe",
                    error,
                ));
            }
        };
        let mut guard = MigrationProbeGuard {
            child: Some(MigrationProbeChild {
                process: child,
                descriptor: None,
            }),
            probe_path,
            run_path: run_path.to_path_buf(),
            finished: false,
        };
        let child = guard
            .child
            .as_mut()
            .expect("migration probe child is owned until cleanup");
        let operation = (|| {
            let pid = child.process.id();
            let pid_i32 = i32::try_from(pid).map_err(|_| {
                ResourceError::InvalidCgroupData("migration probe pid overflow".into())
            })?;
            child.descriptor = pin_launcher_descriptor(pid_i32)?;
            wait_for_launcher_stop(pid_i32, child.descriptor.as_ref())?;
            require_stopped_launcher(pid_i32, child.descriptor.as_ref())?;
            probe_migrated_cgroup_with(
                || {
                    fs::write(guard.probe_path.join("cgroup.procs"), pid.to_string()).map_err(
                        |error| ResourceError::io("migrate stopped cgroup probe", error),
                    )?;
                    verify_member(&guard.probe_path, pid)
                },
                || kill_cgroup_subtree(&guard.probe_path),
                child.descriptor.as_ref(),
                send_sigkill,
            )
        })();
        guard.finish(operation)
    }

    struct MigrationProbeGuard {
        child: Option<MigrationProbeChild>,
        probe_path: PathBuf,
        run_path: PathBuf,
        finished: bool,
    }

    impl MigrationProbeGuard {
        fn finish(mut self, operation: Result<(), ResourceError>) -> Result<(), ResourceError> {
            let cleanup = settle_probe_cleanup(
                std::slice::from_ref(&self.probe_path),
                &mut self.child,
                |path| cleanup_cgroup(path, None),
            );
            let Err(cleanup) = cleanup else {
                self.finished = true;
                return operation;
            };
            let probe_path = self.probe_path.display();
            let reason = match &operation {
                Ok(()) => format!("cgroup migration probe cleanup for {probe_path} is pending"),
                Err(error) => format!(
                    "cgroup migration probe cleanup for {probe_path} is pending after probe failure ({error})"
                ),
            };
            let cleanup = match operation {
                Ok(()) => cleanup,
                Err(operation) => ResourceError::CgroupOperationAndCleanup {
                    operation: Box::new(operation),
                    cleanup: Box::new(cleanup),
                },
            };
            let pending = PendingCgroupCleanup::new(
                vec![self.probe_path.clone(), self.run_path.clone()],
                reason.clone(),
                self.child.take(),
            );
            self.finished = true;
            Err(ResourceError::CgroupCleanupPending {
                reason,
                cleanup: Box::new(cleanup),
                pending,
            })
        }
    }

    impl Drop for MigrationProbeGuard {
        fn drop(&mut self) {
            if self.finished {
                return;
            }
            let _ = settle_probe_cleanup(
                std::slice::from_ref(&self.probe_path),
                &mut self.child,
                |path| cleanup_cgroup(path, None),
            );
            let _ = cleanup_cgroup(&self.run_path, None);
        }
    }

    fn settle_probe_cleanup(
        paths: &[PathBuf],
        child: &mut Option<MigrationProbeChild>,
        mut cleanup_path: impl FnMut(&Path) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        for path in paths {
            let _ = cleanup_path(path);
        }
        let mut failure = child.as_mut().and_then(|probe| probe.terminate().err());
        if failure.is_none() {
            *child = None;
        }
        // A probe can keep its cgroup populated until the child has settled.
        for path in paths {
            if let Err(error) = cleanup_path(path) {
                failure.get_or_insert(error);
            }
        }
        failure.map_or(Ok(()), Err)
    }

    #[derive(Debug)]
    struct MigrationProbeChild {
        process: std::process::Child,
        descriptor: Option<OwnedFd>,
    }

    impl MigrationProbeChild {
        fn terminate(&mut self) -> Result<(), ResourceError> {
            if probe_exit_observed(self.process.try_wait())
                .map_err(|error| ResourceError::io("poll cgroup migration probe", error))?
            {
                return Ok(());
            }
            let signal = self
                .descriptor
                .as_ref()
                .map_or_else(|| self.process.kill(), send_sigkill);
            migration_probe_reap_result(
                signal,
                bounded_reap(&mut self.process, self.descriptor.as_ref()),
            )
        }
    }

    fn bounded_reap(
        child: &mut std::process::Child,
        descriptor: Option<&OwnedFd>,
    ) -> io::Result<()> {
        let deadline = Instant::now() + CONTROL_WAIT;
        bounded_probe_reap_with(
            || probe_exit_observed(child.try_wait()),
            descriptor
                .map(|descriptor| move |remaining| wait_for_probe_exit(descriptor, remaining)),
            || deadline.saturating_duration_since(Instant::now()),
            std::thread::sleep,
        )
    }

    fn wait_for_probe_exit(descriptor: &OwnedFd, remaining: Duration) -> io::Result<bool> {
        use std::os::fd::AsRawFd;

        let mut query = libc::pollfd {
            fd: descriptor.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let timeout = libc::timespec {
            tv_sec: libc::time_t::try_from(remaining.as_secs()).expect("probe wait fits time_t"),
            tv_nsec: u128::from(remaining.subsec_nanos())
                .try_into()
                .expect("subsecond nanoseconds fit timespec"),
        };
        // SAFETY: query and timeout are valid for one descriptor, which stays open.
        let ready = unsafe { libc::ppoll(&raw mut query, 1, &raw const timeout, std::ptr::null()) };
        match ready {
            0 => Ok(false),
            ready if ready < 0 => Err(io::Error::last_os_error()),
            _ if query.revents & (libc::POLLIN | libc::POLLHUP) != 0 => Ok(true),
            _ => Err(io::Error::other(
                "unexpected migration probe descriptor event",
            )),
        }
    }

    fn pin_stopped_launcher(pid: i32) -> Result<Option<OwnedFd>, ResourceError> {
        let descriptor = pin_launcher_descriptor(pid)?;
        wait_for_launcher_stop(pid, descriptor.as_ref())?;
        Ok(descriptor)
    }

    fn pin_launcher_descriptor(pid: i32) -> Result<Option<OwnedFd>, ResourceError> {
        match open_pidfd(pid) {
            Err(error) if error.raw_os_error() == Some(libc::ESRCH) => {
                Err(ResourceError::io("pin cgroup launcher", error))
            }
            result => Ok(result.ok()),
        }
    }

    fn wait_for_launcher_stop(pid: i32, descriptor: Option<&OwnedFd>) -> Result<(), ResourceError> {
        check_stopped_launcher(pid, descriptor, LauncherStopCheck::Wait)
    }

    fn require_stopped_launcher(
        pid: i32,
        descriptor: Option<&OwnedFd>,
    ) -> Result<(), ResourceError> {
        check_stopped_launcher(pid, descriptor, LauncherStopCheck::Recheck)
    }

    fn check_stopped_launcher(
        pid: i32,
        descriptor: Option<&OwnedFd>,
        mode: LauncherStopCheck,
    ) -> Result<(), ResourceError> {
        let deadline = Instant::now() + CONTROL_WAIT;
        check_launcher_stop_with(
            mode,
            || launcher_stopped(pid, descriptor),
            || {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if !remaining.is_zero() {
                    std::thread::sleep(remaining.min(Duration::from_millis(5)));
                }
                Instant::now() < deadline
            },
        )
    }

    fn launcher_stopped(pid: i32, descriptor: Option<&OwnedFd>) -> Result<bool, ResourceError> {
        use std::os::fd::AsRawFd;

        observe_launcher_with_pidfd(
            descriptor,
            |handle| {
                let id = libc::id_t::try_from(handle.as_raw_fd()).map_err(|_| {
                    ResourceError::InvalidCgroupData("invalid cgroup launcher pidfd".into())
                })?;
                wait_launcher_observation(libc::P_PIDFD, id)
            },
            check_launcher_descriptor,
            || {
                let id = libc::id_t::try_from(pid).map_err(|_| {
                    ResourceError::InvalidCgroupData("invalid cgroup launcher pid".into())
                })?;
                wait_launcher_observation(libc::P_PID, id)
            },
        )
    }

    fn wait_launcher_observation(
        kind: libc::idtype_t,
        id: libc::id_t,
    ) -> Result<bool, ResourceError> {
        let mut info = std::mem::MaybeUninit::<libc::siginfo_t>::zeroed();
        // SAFETY: the ID identifies the child by number or by a retained pidfd, and
        // info is writable. WNOWAIT leaves the child status for the owner.
        let result = unsafe {
            libc::waitid(
                kind,
                id,
                info.as_mut_ptr(),
                libc::WSTOPPED | libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            )
        };
        if result < 0 {
            return Err(ResourceError::io(
                "wait for stopped cgroup launcher",
                io::Error::last_os_error(),
            ));
        }
        // SAFETY: the siginfo is initialized after successful waitid.
        let info = unsafe { info.assume_init() };
        // SAFETY: waitid supplies the SIGCHLD payload or leaves the zeroed sentinel.
        let observed_pid = unsafe { info.si_pid() };
        if observed_pid != 0 {
            // SAFETY: a nonzero child PID identifies the waitid SIGCHLD payload.
            let status = unsafe { info.si_status() };
            if info.si_code != libc::CLD_STOPPED || status != libc::SIGSTOP {
                return Err(ResourceError::InvalidCgroupData(
                    "cgroup launcher did not stop before target execution".into(),
                ));
            }
        }
        Ok(observed_pid != 0)
    }

    fn check_launcher_descriptor(descriptor: &OwnedFd) -> Result<(), ResourceError> {
        use std::os::fd::AsRawFd;

        let mut query = libc::pollfd {
            fd: descriptor.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: query is writable, the descriptor stays open, and timeout zero polls once.
        match unsafe { libc::poll(&raw mut query, 1, 0) } {
            0 => Ok(()),
            ready if ready > 0 => Err(ResourceError::InvalidCgroupData(
                "cgroup launcher exited while stopped".into(),
            )),
            _ => Err(ResourceError::io(
                "poll cgroup launcher",
                io::Error::last_os_error(),
            )),
        }
    }

    fn resume_stopped_launcher(
        pid: i32,
        descriptor: Option<&OwnedFd>,
    ) -> Result<(), ResourceError> {
        resume_launcher_with(
            pid,
            descriptor,
            |descriptor| send_pidfd_signal(descriptor, libc::SIGCONT, 0),
            |pid| require_stopped_launcher(pid, None),
            |pid| {
                // SAFETY: the numeric fallback just checked that this child is stopped.
                if unsafe { libc::kill(pid, libc::SIGCONT) } == 0 {
                    Ok(())
                } else {
                    Err(io::Error::last_os_error())
                }
            },
        )
    }

    fn cleanup_cgroup(path: &Path, group: Option<RootGroup<'_>>) -> Result<(), ResourceError> {
        match path.try_exists() {
            Ok(false) => return Ok(()),
            Ok(true) => {}
            Err(error) => return Err(cleanup_error(path, error)),
        }
        let deadline = Instant::now() + CONTROL_WAIT;
        settle_cgroup_population(
            path,
            group,
            || deadline.saturating_duration_since(Instant::now()),
            std::thread::sleep,
        )?;
        remove_empty_cgroup_subtree_with(path, remove_cgroup_dir)
    }

    fn remove_empty_cgroup_subtree_with(
        root: &Path,
        mut remove: impl FnMut(&Path) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        struct ActiveDirectory {
            path: PathBuf,
            other_pending: usize,
            blocked: bool,
        }

        let mut pending = vec![root.to_owned()];
        let mut ancestors: Vec<ActiveDirectory> = Vec::new();
        let mut first_error = None;
        while let Some(path) = pending.pop() {
            let other_pending = pending.len();
            let scan = visit_cgroup_children(root, &path, &|_| Ok(()), |child| {
                pending.push(child);
                Ok(())
            });
            let blocked = scan.is_err();
            if let Err(error) = scan {
                first_error.get_or_insert(error);
            }
            ancestors.push(ActiveDirectory {
                path,
                other_pending,
                blocked,
            });
            pending[other_pending..].reverse();

            // A frame is ready when its children have left the pending stack.
            while let Some(directory) = ancestors.last()
                && directory.other_pending == pending.len()
            {
                let directory = ancestors.pop().expect("finished directory frame");
                let mut blocked = directory.blocked;
                if !blocked && let Err(error) = remove(&directory.path) {
                    first_error.get_or_insert(error);
                    blocked = true;
                }
                if blocked && let Some(parent) = ancestors.last_mut() {
                    parent.blocked = true;
                }
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    fn kill_cgroup_subtree(path: &Path) -> io::Result<()> {
        fs::write(path.join("cgroup.kill"), b"1")
    }

    fn settle_cgroup_population(
        path: &Path,
        group: Option<RootGroup<'_>>,
        remaining: impl Fn() -> Duration,
        mut pause: impl FnMut(Duration),
    ) -> Result<(), ResourceError> {
        let time_left = |candidate: &Path| {
            let left = remaining();
            if left.is_zero() {
                return Err(cleanup_error(
                    candidate,
                    io::Error::new(
                        io::ErrorKind::TimedOut,
                        "cgroup population cleanup timed out",
                    ),
                ));
            }
            Ok(left)
        };
        let check_budget = |candidate: &Path| time_left(candidate).map(|_| ());
        let scan = || {
            confirm_cgroup_member_sweep(
                kill_all_listed_pids_with(path, open_pidfd, send_sigkill, &check_budget),
                || {
                    if remaining().is_zero() {
                        Ok(None)
                    } else {
                        cgroup_tree_empty(path, &check_budget).map(Some)
                    }
                },
            )
        };

        let started = begin_cgroup_member_cleanup(
            group.map(|root| root.pid),
            || {
                control_file::attempt_kernel_kill(
                    || check_budget(path),
                    || {
                        fs::File::options()
                            .write(true)
                            .open(path.join("cgroup.kill"))
                    },
                )
            },
            |_| {
                group.map_or(Ok(()), |root| {
                    kill_verified_live_group(path, root, &check_budget)
                })
            },
            scan,
        )?;
        finish_cgroup_member_cleanup(
            started,
            scan,
            || cgroup_tree_empty(path, &check_budget),
            || {
                pause(time_left(path)?.min(Duration::from_millis(10)));
                Ok(())
            },
        )
    }

    fn kill_all_listed_pids_with<Handle, OpenPidfd, SendSignal>(
        path: &Path,
        mut open_pidfd: OpenPidfd,
        mut send_signal: SendSignal,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError>
    where
        OpenPidfd: FnMut(i32) -> io::Result<Handle>,
        SendSignal: FnMut(&Handle) -> io::Result<()>,
    {
        scan_cgroup_members(
            |visit| visit_cgroup_tree(path, check_budget, visit),
            check_budget,
            |cgroup| read_cleanup_members(path, cgroup, check_budget),
            |cgroup, pid| {
                signal_verified_member(
                    cgroup,
                    pid,
                    &mut open_pidfd,
                    |path, pid| cgroup_contains_pid(path, pid, check_budget),
                    &mut send_signal,
                    check_budget,
                )
            },
        )
    }

    fn read_cleanup_members(
        root: &Path,
        path: &Path,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<Vec<u32>, CgroupPopulationError> {
        match read_cgroup_members(path, check_budget) {
            Err(CgroupPopulationError::Operation(error))
                if path != root
                    && matches!(
                        &error,
                        ResourceError::CgroupCleanup { source, .. }
                            if source.raw_os_error() == Some(libc::EOPNOTSUPP)
                    ) =>
            {
                // The threaded domain already accounts for these processes.
                if read_cgroup_file(path, "cgroup.type", check_budget)?
                    .as_deref()
                    .is_none_or(|kind| kind.trim_ascii() == b"threaded")
                {
                    Ok(Vec::new())
                } else {
                    Err(error.into())
                }
            }
            result => result,
        }
    }

    fn read_cgroup_members(
        path: &Path,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<Vec<u32>, CgroupPopulationError> {
        read_admitted_cgroup_file(path, "cgroup.procs", check_budget, |file| {
            let mut members = Vec::new();
            membership::scan(
                file,
                |error| cleanup_error(path, error),
                || check_budget(path),
                |pid| members.push(pid),
            )?;
            Ok(members)
        })
        .map(Option::unwrap_or_default)
    }

    fn cgroup_contains_pid(
        path: &Path,
        pid: u32,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<bool, CgroupPopulationError> {
        read_admitted_cgroup_file(path, "cgroup.procs", check_budget, |file| {
            membership::contains(
                file,
                pid,
                |error| cleanup_error(path, error),
                || check_budget(path),
            )
        })
        .map(Option::unwrap_or_default)
    }

    fn read_admitted_cgroup_file<T>(
        path: &Path,
        name: &str,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
        read: impl FnOnce(fs::File) -> Result<T, CgroupPopulationError>,
    ) -> Result<Option<T>, CgroupPopulationError> {
        let result = fs::File::open(path.join(name))
            .map_err(|error| cleanup_error(path, error).into())
            .and_then(read);
        control_file::finish_optional_read(
            result,
            || check_budget(path),
            || {
                path.try_exists()
                    .map_err(|error| cleanup_error(path, error))
            },
        )
    }

    fn read_cgroup_file(
        path: &Path,
        name: &str,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<Option<Vec<u8>>, CgroupPopulationError> {
        check_budget(path).map_err(CgroupPopulationError::Deadline)?;
        read_admitted_cgroup_file(path, name, check_budget, |file| {
            control_file::read_to_end(
                file,
                |error| cleanup_error(path, error),
                || check_budget(path),
            )
        })
    }

    fn open_pidfd(pid: i32) -> io::Result<OwnedFd> {
        use std::os::fd::FromRawFd;

        // SAFETY: pidfd_open receives a valid scalar PID and zero flags.
        let result = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0_u32) };
        if result < 0 {
            return Err(io::Error::last_os_error());
        }
        let descriptor = i32::try_from(result).expect("Linux file descriptors fit c_int");
        // SAFETY: pidfd_open returned a new owned descriptor with close-on-exec set.
        Ok(unsafe { std::os::fd::OwnedFd::from_raw_fd(descriptor) })
    }

    fn send_sigkill(pidfd: &OwnedFd) -> io::Result<()> {
        send_pidfd_sigkill(pidfd, 0)
    }

    fn send_pidfd_sigkill(pidfd: &OwnedFd, flags: u32) -> io::Result<()> {
        send_pidfd_signal(pidfd, libc::SIGKILL, flags)
    }

    fn send_pidfd_signal(pidfd: &OwnedFd, signal: i32, flags: u32) -> io::Result<()> {
        use std::os::fd::AsRawFd;

        // SAFETY: the descriptor remains live, the signal is valid, and null info asks
        // the kernel to supply signal metadata for the selected scope.
        let result = unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                pidfd.as_raw_fd(),
                signal,
                std::ptr::null::<libc::siginfo_t>(),
                flags,
            )
        };
        if result < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(())
        }
    }

    fn kill_verified_live_group(
        path: &Path,
        root: RootGroup<'_>,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<(), CgroupPopulationError> {
        signal_cgroup_group(
            path,
            root.pid,
            root.descriptor,
            |path, pid| cgroup_contains_pid(path, pid, check_budget),
            check_budget,
            |descriptor| {
                let group_result = root.authority.with_group_admitted(
                    Some(root.pid),
                    || check_budget(path),
                    || {
                        check_budget(path).map_err(CgroupPopulationError::Deadline)?;
                        cgroup_group_signal_result(
                            path,
                            send_pidfd_sigkill(descriptor, libc::PIDFD_SIGNAL_PROCESS_GROUP),
                        )?;
                        Ok(())
                    },
                );
                match group_result {
                    // A failed ownership probe leaves verified pidfd member cleanup available.
                    Ok(None) | Err(GroupProbeError::Ownership(_)) => Ok(()),
                    Ok(Some(signal)) => signal,
                    Err(GroupProbeError::Admission(error)) => {
                        Err(CgroupPopulationError::Deadline(error))
                    }
                }
            },
        )
    }

    fn cgroup_tree_empty(
        path: &Path,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    ) -> Result<bool, ResourceError> {
        let Some(events) = read_cgroup_file(path, "cgroup.events", check_budget)
            .map_err(CgroupPopulationError::into_resource_error)?
        else {
            return Ok(true);
        };
        let mut population = parse_named_counters(&events)?
            .into_iter()
            .filter_map(|(name, value)| (name == b"populated").then_some(value));
        match (population.next(), population.next()) {
            (Some(0), None) => Ok(true),
            (Some(1), None) => Ok(false),
            _ => Err(ResourceError::InvalidCgroupData(format!(
                "expected one populated flag (0 or 1) in {}",
                path.join("cgroup.events").display(),
            ))),
        }
    }

    fn visit_cgroup_tree(
        root: &Path,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
        visit: &mut CgroupVisitor<'_>,
    ) -> Result<(), ResourceError> {
        check_budget(root)?;
        if !root
            .try_exists()
            .map_err(|error| cleanup_error(root, error))?
        {
            return Ok(());
        }
        visit(root)?;
        let mut pending = VecDeque::from([root.to_owned()]);
        while let Some(parent) = pending.pop_front() {
            visit_cgroup_children(root, &parent, check_budget, |child| {
                visit(&child)?;
                pending.push_back(child);
                Ok(())
            })?;
        }
        Ok(())
    }

    fn visit_cgroup_children(
        root: &Path,
        parent: &Path,
        check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
        mut visit: impl FnMut(PathBuf) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        check_budget(parent)?;
        let mut entries = match fs::read_dir(parent) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(cleanup_error(parent, error)),
        };
        loop {
            check_budget(parent)?;
            let Some(entry) = entries.next() else {
                return Ok(());
            };
            let entry = entry.map_err(|error| cleanup_error(parent, error))?;
            let child = entry.path();
            if is_owned_directory(root, &child, check_budget, || entry.file_type())? {
                visit(child)?;
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use std::cell::{Cell, RefCell};
        use std::io;
        use std::os::unix::process::CommandExt;
        use std::os::unix::process::ExitStatusExt;
        use std::path::Path;
        use std::process::{Child, Command};
        use std::sync::{Arc, Mutex, mpsc};
        use std::time::Duration;

        use super::{
            CgroupEventCounters, LinuxRunCgroup, ResourceError, RootCgroup, RootEntry, RootSignal,
            RunState, kill_all_listed_pids_with, open_pidfd, send_pidfd_sigkill, send_sigkill,
            signal_verified_member, system_page_size, wait_for_launcher_stop, write_memory_limit,
        };

        fn fake_run(path: &Path) -> Arc<LinuxRunCgroup> {
            std::fs::create_dir(path).unwrap();
            Arc::new(LinuxRunCgroup {
                path: path.to_owned(),
                diagnostics: Vec::new(),
                state: Mutex::new(RunState::default()),
                close_gate: Mutex::new(()),
            })
        }

        fn fake_root(run: &LinuxRunCgroup) -> Arc<RootCgroup> {
            let id = uuid::Uuid::new_v4();
            let path = run.path.join(id.to_string());
            std::fs::create_dir(&path).unwrap();
            std::fs::write(path.join("memory.events"), b"oom_kill 0\n").unwrap();
            std::fs::write(path.join("pids.events"), b"max 0\n").unwrap();
            let root = Arc::new(RootCgroup {
                id,
                path,
                cleanup_gate: Mutex::new(()),
            });
            run.state.lock().unwrap().roots.insert(
                id,
                RootEntry {
                    root: Arc::clone(&root),
                    signal: Arc::new(RootSignal::default()),
                    active: true,
                    counters: CgroupEventCounters::default(),
                },
            );
            root
        }

        fn remove_fake_cgroup(path: &Path, _pid: Option<i32>) -> Result<(), super::ResourceError> {
            match std::fs::remove_dir_all(path) {
                Ok(()) => Ok(()),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
                Err(error) => Err(super::cleanup_error(path, error)),
            }
        }

        #[test]
        fn root_cleanup_releases_state_and_allows_sibling_termination() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let sibling = fake_root(&run);
            let (paused_tx, paused_rx) = mpsc::channel();
            let (release_tx, release_rx) = mpsc::channel();
            std::thread::scope(|scope| {
                let run = &run;
                let root = &root;
                let sibling = &sibling;
                let terminating = scope.spawn(move || {
                    run.terminate_root_with(root, Some(41), |path, pid| {
                        assert_eq!(pid, Some(41));
                        remove_fake_cgroup(path, pid)?;
                        paused_tx.send(()).unwrap();
                        release_rx.recv().unwrap();
                        Ok(())
                    })
                });
                paused_rx.recv_timeout(Duration::from_secs(5)).unwrap();
                let state_available = run.state.try_lock().is_ok();
                let (sibling_tx, sibling_rx) = mpsc::channel();
                let sibling_termination = scope.spawn(move || {
                    sibling_tx
                        .send(run.terminate_root_with(sibling, None, remove_fake_cgroup))
                        .unwrap();
                });
                let sibling_result = sibling_rx.recv_timeout(Duration::from_secs(2));
                release_tx.send(()).unwrap();
                terminating.join().unwrap().unwrap();
                sibling_termination.join().unwrap();
                assert!(
                    state_available,
                    "cleanup must release the shared state mutex"
                );
                sibling_result
                    .expect("sibling cleanup must progress while the first cleanup is paused")
                    .expect("refresh must skip the root whose counters have been removed");
            });
            assert!(run.state.lock().unwrap().roots.is_empty());
        }

        fn wait_for_published_close(run: &LinuxRunCgroup, deadline: std::time::Instant) -> bool {
            while !run.state.try_lock().is_ok_and(|state| state.closed) {
                if std::time::Instant::now() >= deadline {
                    return false;
                }
                std::thread::yield_now();
            }
            true
        }

        fn remove_fake_cgroup_with_fault(
            path: &Path,
            pid: Option<i32>,
            fail: bool,
            message: &'static str,
        ) -> Result<(), super::ResourceError> {
            if fail {
                Err(super::cleanup_error(path, io::Error::other(message)))
            } else {
                remove_fake_cgroup(path, pid)
            }
        }

        #[test]
        fn close_cleanup_releases_state_and_publishes_closed_before_waiting() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let mut observations = Vec::new();
            run.close_with(|path, pid| {
                observations.push((
                    path.to_owned(),
                    run.state.try_lock().ok().map(|state| {
                        (
                            state.closed,
                            state.roots.get(&root.id).is_some_and(|entry| !entry.active),
                        )
                    }),
                ));
                remove_fake_cgroup(path, pid)
            })
            .unwrap();

            assert_eq!(
                observations
                    .iter()
                    .find(|(path, _)| path == &root.path)
                    .unwrap()
                    .1,
                Some((true, true)),
                "close cleanup must release state and publish closed before waiting"
            );
            assert!(run.state.lock().unwrap().cleaned);
        }

        #[test]
        fn close_waits_for_inflight_root_cleanup_without_holding_state() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let (paused_tx, paused_rx) = mpsc::channel();
            let (release_tx, release_rx) = mpsc::channel();
            std::thread::scope(|scope| {
                let run = &run;
                let root = &root;
                let terminating = scope.spawn(move || {
                    run.terminate_root_with(root, None, |path, pid| {
                        remove_fake_cgroup(path, pid)?;
                        paused_tx.send(()).unwrap();
                        release_rx.recv().unwrap();
                        Ok(())
                    })
                });
                paused_rx.recv_timeout(Duration::from_secs(5)).unwrap();
                let closing = scope.spawn(|| run.close_with(remove_fake_cgroup));
                let deadline = std::time::Instant::now() + Duration::from_secs(5);
                let closed = wait_for_published_close(run, deadline);
                let blocked_on_root = root.cleanup_gate.try_lock().is_err();
                release_tx.send(()).unwrap();
                terminating.join().unwrap().unwrap();
                closing.join().unwrap().unwrap();

                assert!(
                    closed,
                    "close must publish closed and release state before waiting"
                );
                assert!(blocked_on_root);
            });
            assert!(run.state.lock().unwrap().cleaned);
        }

        #[test]
        fn close_keeps_all_root_gates_through_recursive_run_cleanup() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let first = fake_root(&run);
            let second = fake_root(&run);
            let mut calls = Vec::new();

            let error = run
                .close_with(|path, pid| {
                    calls.push(path.to_owned());

                    assert!(run.close_gate.try_lock().is_err());
                    assert!(first.cleanup_gate.try_lock().is_err());
                    assert!(second.cleanup_gate.try_lock().is_err());
                    assert!(run.state.try_lock().is_ok());
                    remove_fake_cgroup_with_fault(path, pid, path == first.path, "root retry")
                })
                .unwrap_err();
            assert!(matches!(error, super::ResourceError::CgroupCleanup { .. }));
            let mut expected_roots = [first.as_ref(), second.as_ref()];
            expected_roots.sort_by_key(|root| root.id);
            assert_eq!(
                calls,
                [
                    expected_roots[0].path.clone(),
                    expected_roots[1].path.clone(),
                    run.path.clone()
                ]
            );
            assert!(run.state.lock().unwrap().cleaned);
            run.close_with(|_, _| panic!("successful recursive cleanup must not repeat"))
                .unwrap();
        }

        #[test]
        fn failed_root_cleanup_restores_accounting_and_remains_retryable() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let signal = Arc::clone(&run.state.lock().unwrap().roots[&root.id].signal);
            run.terminate_root_with(&root, None, |path, _| {
                assert!(!run.state.lock().unwrap().roots[&root.id].active);
                Err(super::cleanup_error(path, io::Error::other("retry")))
            })
            .unwrap_err();
            assert!(run.state.lock().unwrap().roots[&root.id].active);
            std::fs::write(root.path.join("memory.events"), b"oom_kill 1\n").unwrap();
            assert_eq!(
                run.classify_root(&root, &signal, hoimin_core::ProcessTermination::Exit(0))
                    .unwrap(),
                hoimin_core::ProcessTermination::OutOfMemory,
            );
            run.terminate_root_with(&root, None, remove_fake_cgroup)
                .unwrap();
            assert!(run.state.lock().unwrap().roots.is_empty());
        }

        #[test]
        fn failed_close_restores_only_failed_roots_and_retries_run_removal() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let sibling = fake_root(&run);
            run.close_with(|path, pid| {
                remove_fake_cgroup_with_fault(path, pid, path != sibling.path, "retry")
            })
            .unwrap_err();
            {
                let state = run.state.lock().unwrap();

                assert!(state.closed);
                assert!(!state.cleaned);
                assert_eq!(state.roots.len(), 1);
                assert!(state.roots[&root.id].active);
            }
            let limits = hoimin_core::ProcessLimits {
                timeout: Duration::from_secs(1),
                max_output_bytes: 1024,
                max_memory_bytes: 4096,
                max_processes: 1,
            };
            assert!(matches!(
                run.prepare_root(limits),
                Err(super::ResourceError::RunClosed)
            ));
            run.close_with(remove_fake_cgroup).unwrap();
            assert!(run.state.lock().unwrap().cleaned);
            assert!(!run.path.exists());
        }

        #[test]
        fn accounting_error_still_commits_successful_root_cleanup() {
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            std::fs::write(root.path.join("memory.events"), b"oom_kill invalid\n").unwrap();

            let error = run
                .terminate_root_with(&root, None, remove_fake_cgroup)
                .unwrap_err();

            assert!(matches!(error, super::ResourceError::InvalidCgroupData(_)));
            assert!(run.state.lock().unwrap().roots.is_empty());
            run.terminate_root_with(&root, None, |_, _| {
                panic!("removed root must not be cleaned twice")
            })
            .unwrap();
        }

        #[rstest::rstest]
        #[case::sibling_memory(include_str!("../../../../formal/quint/traces/cgroup_root_accounting_siblingMemoryStep_0.itf.json"))]
        #[case::sibling_processes(include_str!("../../../../formal/quint/traces/cgroup_root_accounting_siblingProcessesStep_0.itf.json"))]
        #[case::own_fault(include_str!("../../../../formal/quint/traces/cgroup_root_accounting_ownFaultStep_0.itf.json"))]
        #[case::inactive_cached(include_str!("../../../../formal/quint/traces/cgroup_root_accounting_inactiveCachedStep_0.itf.json"))]
        #[case::both(include_str!("../../../../formal/quint/traces/cgroup_root_accounting_bothStep_0.itf.json"))]
        fn completing_a_cgroup_root_reads_only_its_accounting(#[case] trace: &str) {
            use std::sync::atomic::Ordering;

            use hoimin_core::ProcessTermination;

            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let input = &expected["input"];
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            let root = fake_root(&run);
            let sibling = fake_root(&run);
            let signal = {
                let mut state = run.state.lock().unwrap();
                let entry = state.roots.get_mut(&root.id).unwrap();
                entry.active = input["active"] == true;
                Arc::clone(&entry.signal)
            };
            if input["cachedProcesses"] == true {
                signal
                    .violations
                    .store(super::super::PROCESS_VIOLATION, Ordering::Release);
            }
            let sample = input["sample"]["tag"].as_str().unwrap();
            if matches!(sample, "Memory" | "Both") {
                std::fs::write(root.path.join("memory.events"), b"oom_kill 1\n").unwrap();
            }
            if matches!(sample, "Processes" | "Both") {
                std::fs::write(root.path.join("pids.events"), b"max 1\n").unwrap();
            }
            if sample == "Unreadable" {
                std::fs::write(root.path.join("memory.events"), b"oom_kill invalid\n").unwrap();
            }
            if input["siblingFault"] == true {
                std::fs::write(sibling.path.join("memory.events"), b"oom_kill invalid\n").unwrap();
            }

            let verdict = run.classify_root(&root, &signal, ProcessTermination::Exit(7));
            let cleanup = run.terminate_root_with(&root, None, remove_fake_cgroup);
            let verdict = match verdict {
                Ok(ProcessTermination::Exit(7)) => "Exit",
                Ok(ProcessTermination::OutOfMemory) => "OutOfMemory",
                Ok(ProcessTermination::ProcessLimit) => "ProcessLimit",
                Err(ResourceError::InvalidCgroupData(_)) => "AccountingError",
                other => panic!("unexpected classification: {other:?}"),
            };
            assert_eq!(verdict, expected["verdict"]["tag"].as_str().unwrap());
            assert_eq!(cleanup.is_err(), expected["terminationError"] == true);
            assert!(!root.path.exists());
            assert!(sibling.path.exists());
        }

        #[rstest::rstest]
        #[case::fault_before_memory(include_str!("../../../../formal/quint/traces/cgroup_close_accounting_faultBeforeMemoryStep_0.itf.json"))]
        #[case::processes_before_fault(include_str!("../../../../formal/quint/traces/cgroup_close_accounting_processesBeforeFaultStep_0.itf.json"))]
        #[case::inactive_fault(include_str!("../../../../formal/quint/traces/cgroup_close_accounting_inactiveFaultStep_0.itf.json"))]
        fn close_preserves_readable_root_accounting(#[case] trace: &str) {
            use hoimin_core::ProcessTermination;

            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let directory = tempfile::tempdir().unwrap();
            let run = fake_run(&directory.path().join("run"));
            fake_root(&run);
            fake_root(&run);
            let roots: [_; 2] = {
                let state = run.state.lock().unwrap();
                // Match the sweep's order without depending on the HashMap's seed.
                let mut entries = state.roots.values();
                std::array::from_fn(|_| {
                    let entry = entries.next().unwrap();
                    (Arc::clone(&entry.root), Arc::clone(&entry.signal))
                })
            };
            for ((root, _), key) in roots.iter().zip(["first", "later"]) {
                let input = &expected["evidence"][key];
                run.state
                    .lock()
                    .unwrap()
                    .roots
                    .get_mut(&root.id)
                    .unwrap()
                    .active = input["active"] == true;
                match input["sample"]["tag"].as_str().unwrap() {
                    "Memory" => {
                        std::fs::write(root.path.join("memory.events"), b"oom_kill 1\n").unwrap();
                    }
                    "Processes" => {
                        std::fs::write(root.path.join("pids.events"), b"max 1\n").unwrap();
                    }
                    "Unreadable" => {
                        std::fs::write(root.path.join("memory.events"), b"oom_kill invalid\n")
                            .unwrap();
                    }
                    tag => panic!("unexpected test sample {tag}"),
                }
            }

            let result = run.close_with(remove_fake_cgroup);
            assert_eq!(result.is_err(), expected["failed"] == true, "{result:?}");
            if let Err(error) = result {
                assert!(
                    matches!(error, ResourceError::InvalidCgroupData(_)),
                    "{error:?}"
                );
            }
            assert!(!run.path.exists());
            for ((root, signal), key) in roots.iter().zip(["firstRecorded", "laterRecorded"]) {
                let verdict = run
                    .classify_root(root, signal, ProcessTermination::Exit(7))
                    .unwrap();
                let observed = match verdict {
                    ProcessTermination::Exit(7) => "Unchanged",
                    ProcessTermination::OutOfMemory => "Memory",
                    ProcessTermination::ProcessLimit => "Processes",
                    other => panic!("unexpected cached classification {other:?}"),
                };
                assert_eq!(observed, expected[key]["tag"].as_str().unwrap());
            }
        }

        #[rstest::rstest]
        #[case::after_open(include_str!("../../../../formal/quint/traces/cgroup_member_deadline_afterOpenStep_0.itf.json"), false)]
        #[case::after_read(include_str!("../../../../formal/quint/traces/cgroup_member_deadline_afterReadStep_0.itf.json"), false)]
        #[case::complete(include_str!("../../../../formal/quint/traces/cgroup_member_deadline_completeStep_0.itf.json"), false)]
        #[case::absent(include_str!("../../../../formal/quint/traces/cgroup_member_deadline_absentStep_0.itf.json"), false)]
        #[case::earlier_fault(include_str!("../../../../formal/quint/traces/cgroup_member_deadline_afterReadStep_0.itf.json"), true)]
        fn cgroup_member_substeps_follow_deadline(
            #[case] trace: &str,
            #[case] earlier_fault: bool,
        ) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let budget = crate::quint_itf::number(&expected["budget"]);
            // The modeled membership operation opens the file, reads its data, and reads EOF.
            let admitted = budget + if budget == 0 { 0 } else { 2 };
            let calls = expected["calls"].as_array().unwrap();
            let called = |name: &str| calls.iter().any(|call| call["tag"] == name);
            let fixture = tempfile::tempdir().unwrap();
            let membership = fixture.path().join("cgroup.procs");
            let listed: &[u8] = if earlier_fault {
                b"40\n41\n42\n"
            } else if expected["outcome"]["tag"] == "TimedOut" {
                b"41\n42\n"
            } else {
                b"41\n"
            };
            std::fs::write(&membership, listed).unwrap();
            let opened = Cell::new(false);
            let drops = Cell::new(0);
            let checks = Cell::new(0);
            let signaled = Cell::new(false);

            let result = kill_all_listed_pids_with(
                fixture.path(),
                |pid| {
                    if pid == 40 {
                        assert!(earlier_fault);
                        return Err(io::Error::from_raw_os_error(libc::EPERM));
                    }
                    assert_eq!(pid, 41);
                    assert!(!opened.replace(true));
                    if !called("Read") {
                        // Any membership read after this expired open would fail.
                        std::fs::write(&membership, b"malformed\n").unwrap();
                    } else if expected["present"] == false {
                        std::fs::write(&membership, b"").unwrap();
                    }
                    Ok(DropRecorder(&drops))
                },
                |_| {
                    assert!(!signaled.replace(true));
                    Ok(())
                },
                &|path| {
                    if opened.get() && drops.get() == 0 {
                        let used = checks.get();
                        checks.set(used + 1);
                        if used >= admitted {
                            return Err(super::cleanup_error(
                                path,
                                io::Error::from(io::ErrorKind::TimedOut),
                            ));
                        }
                    }
                    Ok(())
                },
            );
            let result = if earlier_fault {
                let Err(ResourceError::CgroupOperationAndCleanup { operation, cleanup }) = result
                else {
                    panic!("expected first member error and deadline, got {result:?}");
                };
                assert!(
                    matches!(*operation, ResourceError::CgroupCleanup { source, .. }
                    if source.raw_os_error() == Some(libc::EPERM))
                );
                Err(*cleanup)
            } else {
                result
            };
            let outcome = if result.is_ok() {
                "Settled"
            } else {
                population_result(result)
            };
            assert_eq!(outcome, expected["outcome"]["tag"]);
            assert_eq!(opened.get(), called("Open"));
            assert_eq!(signaled.get(), called("Signal"));
            assert_eq!(drops.get(), usize::from(called("Release")));
        }

        struct DropRecorder<'a>(&'a Cell<usize>);

        impl Drop for DropRecorder<'_> {
            fn drop(&mut self) {
                self.0.set(self.0.get() + 1);
            }
        }

        #[rstest::rstest]
        #[case::vanished(include_str!("../../../../formal/quint/traces/cgroup_directory_removal_vanishedStep_0.itf.json"))]
        #[case::missing_file(include_str!("../../../../formal/quint/traces/cgroup_directory_removal_missingFileStep_0.itf.json"))]
        #[case::members(include_str!("../../../../formal/quint/traces/cgroup_directory_removal_membersStep_0.itf.json"))]
        fn cgroup_membership_read_distinguishes_removal_from_a_missing_file(#[case] trace: &str) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let temporary = tempfile::tempdir().unwrap();
            let group = temporary.path().join("listed");
            std::fs::create_dir(&group).unwrap();
            if expected["directory"]["tag"] == "Removed" {
                std::fs::remove_dir(&group).unwrap();
            } else if expected["membership"]["tag"] == "LiveMembers" {
                std::fs::write(group.join("cgroup.procs"), b"42\n").unwrap();
            }

            let outcome = match super::read_cgroup_members(&group, &|_| Ok(()))
                .map_err(super::CgroupPopulationError::into_resource_error)
            {
                Ok(members) if members.is_empty() => "Empty",
                Ok(members) => {
                    assert_eq!(members, [42]);
                    "Populated"
                }
                Err(ResourceError::CgroupCleanup { source, .. })
                    if source.kind() == io::ErrorKind::NotFound =>
                {
                    "ReadError"
                }
                other => panic!("unexpected membership read: {other:?}"),
            };
            assert_eq!(outcome, expected["outcome"]["tag"].as_str().unwrap());
        }

        #[rstest::rstest]
        #[case::empty(include_str!("../../../../formal/quint/traces/cgroup_threaded_cleanup_kernelStep_0.itf.json"), b"populated 0\nfrozen 0\n")]
        #[case::populated(include_str!("../../../../formal/quint/traces/cgroup_threaded_cleanup_populatedStep_0.itf.json"), b"frozen 0\npopulated 1\n")]
        #[case::missing_status(include_str!("../../../../formal/quint/traces/cgroup_threaded_cleanup_unreadableStep_0.itf.json"), b"frozen 0\n")]
        #[case::invalid_status(include_str!("../../../../formal/quint/traces/cgroup_threaded_cleanup_unreadableStep_0.itf.json"), b"populated 2\n")]
        #[case::duplicate_status(include_str!("../../../../formal/quint/traces/cgroup_threaded_cleanup_unreadableStep_0.itf.json"), b"populated 0\npopulated 1\n")]
        fn cgroup_cleanup_observes_hierarchical_population(
            #[case] trace: &str,
            #[case] events: &[u8],
        ) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let temporary = tempfile::tempdir().unwrap();
            std::fs::create_dir(temporary.path().join("threads")).unwrap();
            std::fs::write(temporary.path().join("cgroup.events"), events).unwrap();

            let outcome = match super::cgroup_tree_empty(temporary.path(), &|_| Ok(())) {
                Ok(true) => "Complete",
                Ok(false) => "Retry",
                Err(ResourceError::InvalidCgroupData(_)) => "PopulationError",
                other => panic!("unexpected population read: {other:?}"),
            };
            assert_eq!(outcome, expected["outcome"]["tag"].as_str().unwrap());
        }

        #[test]
        fn cleanup_rechecks_fake_cgroup_membership_after_opening_pidfd() {
            let cgroup = tempfile::tempdir().unwrap();
            let membership = cgroup.path().join("cgroup.procs");
            std::fs::write(&membership, b"41\n").unwrap();
            let opened = Cell::new(0);

            kill_all_listed_pids_with(
                cgroup.path(),
                |pid| {
                    assert_eq!(pid, 41);
                    opened.set(opened.get() + 1);
                    std::fs::write(&membership, b"").unwrap();
                    Ok("original process")
                },
                |_| panic!("a process that migrated away must not be signaled"),
                &|_| Ok(()),
            )
            .unwrap();

            assert_eq!(opened.get(), 1);
        }

        #[test]
        fn cgroup_member_sweep_keeps_independent_linux_targets() {
            let directory = tempfile::tempdir().unwrap();
            let child = directory.path().join("child");
            std::fs::create_dir(&child).unwrap();
            std::fs::write(directory.path().join("cgroup.procs"), b"malformed\n").unwrap();
            std::fs::write(child.join("cgroup.procs"), b"41\n42\n").unwrap();
            let mut opened = Vec::new();
            let mut signaled = Vec::new();

            let result = kill_all_listed_pids_with(
                directory.path(),
                |pid| {
                    opened.push(pid);
                    if pid == 41 {
                        return Err(io::Error::from_raw_os_error(libc::EPERM));
                    }
                    Ok(pid)
                },
                |pid| {
                    signaled.push(*pid);
                    Ok(())
                },
                &|_| Ok(()),
            );

            assert_eq!(opened, [41, 42]);
            assert_eq!(signaled, [42]);
            assert!(
                matches!(result, Err(ResourceError::InvalidCgroupData(message))
                if message == "invalid cgroup.procs pid")
            );
        }

        #[rstest::rstest]
        #[case::complete(include_str!("../../../../formal/quint/traces/cgroup_member_traversal_completeStep_0.itf.json"))]
        #[case::before_root(include_str!("../../../../formal/quint/traces/cgroup_member_traversal_beforeRootStep_0.itf.json"))]
        #[case::after_root(include_str!("../../../../formal/quint/traces/cgroup_member_traversal_afterRootStep_0.itf.json"))]
        #[case::invalid(include_str!("../../../../formal/quint/traces/cgroup_member_traversal_invalidEntryStep_0.itf.json"))]
        fn cgroup_member_traversal_matches_quint(#[case] trace: &str) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let limit = crate::quint_itf::number(&expected["limit"]);
            let fixture = tempfile::tempdir().unwrap();
            let root = fixture.path().join("root");
            let child = root.join("child");
            std::fs::create_dir_all(&child).unwrap();
            std::fs::write(root.join("cgroup.procs"), b"41\n").unwrap();
            std::fs::write(child.join("cgroup.procs"), b"42\n").unwrap();
            if expected["outcome"]["tag"] == "InvalidEntry" {
                let outside = fixture.path().join("outside");
                std::fs::create_dir(&outside).unwrap();
                std::fs::write(outside.join("cgroup.procs"), b"99\n").unwrap();
                std::os::unix::fs::symlink(outside, child.join("invalid")).unwrap();
            } else if expected["outcome"]["tag"] == "Complete" {
                let nested = child.join("nested");
                std::fs::create_dir(&nested).unwrap();
                std::fs::write(nested.join("cgroup.procs"), b"43\n").unwrap();
            }
            let mut signaled = Vec::new();
            let result = kill_all_listed_pids_with(
                &root,
                Ok,
                |pid| {
                    signaled.push(*pid);
                    Ok(())
                },
                &|path| {
                    if limit == 0 || (limit == 1 && path == child) {
                        return Err(super::cleanup_error(
                            path,
                            io::Error::from(io::ErrorKind::TimedOut),
                        ));
                    }
                    Ok(())
                },
            );
            let outcome = match result {
                Ok(()) => "Complete",
                Err(ResourceError::CgroupCleanup { source, .. })
                    if source.kind() == io::ErrorKind::TimedOut =>
                {
                    "TimedOut"
                }
                Err(ResourceError::CgroupCleanup { path, source })
                    if path == child.join("invalid") && source.to_string().contains("symlink") =>
                {
                    "InvalidEntry"
                }
                other => panic!("unexpected member traversal outcome: {other:?}"),
            };
            let visits = expected["visited"].as_array().unwrap().len();
            assert_eq!(outcome, expected["outcome"]["tag"]);
            assert_eq!(signaled.as_slice(), &[41, 42, 43][..visits]);
        }

        #[test]
        fn directory_entry_after_expiry_does_not_visit_child() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_directory_entry_beforeTypeStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let budget = crate::quint_itf::number(&expected["budget"]);
            let fixture = tempfile::tempdir().unwrap();
            let root = fixture.path();
            let child = root.join("child");
            std::fs::create_dir(&child).unwrap();
            let checks = Cell::new(0);
            let mut visited = Vec::new();
            let result = super::visit_cgroup_children(
                root,
                root,
                &|path| {
                    let used = checks.replace(checks.get() + 1);
                    // Opening the directory and obtaining the entry have their own checks.
                    if used >= budget + 2 {
                        return Err(super::cleanup_error(
                            path,
                            io::Error::from(io::ErrorKind::TimedOut),
                        ));
                    }
                    Ok(())
                },
                |path| {
                    visited.push(path);
                    Ok(())
                },
            );
            assert_eq!(population_result(result), expected["outcome"]["tag"]);
            assert_eq!(visited.is_empty(), expected["outcome"]["tag"] != "Visit");
        }

        #[rstest::rstest]
        #[case::complete("complete", include_str!("../../../../formal/quint/traces/cgroup_subtree_removal_completeStep_0.itf.json"))]
        #[case::child_failure("childFailure", include_str!("../../../../formal/quint/traces/cgroup_subtree_removal_childFailureStep_0.itf.json"))]
        #[case::two_failures("twoFailures", include_str!("../../../../formal/quint/traces/cgroup_subtree_removal_twoFailuresStep_0.itf.json"))]
        #[case::retry("retry", include_str!("../../../../formal/quint/traces/cgroup_subtree_removal_retryStep_0.itf.json"))]
        fn cgroup_subtree_removal_matches_oracles(#[case] name: &str, #[case] trace: &str) {
            use crate::quint_itf::{number, states};

            #[derive(serde::Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Case {
                name: String,
                faults: Vec<usize>,
                absent: Vec<usize>,
                remaining: Vec<usize>,
                attempted: Vec<usize>,
                first_error: Option<usize>,
            }

            let expected =
                include_str!("../../../../formal/HoiminOracle/corpus/cgroup-subtree-removal.jsonl")
                    .lines()
                    .map(|line| serde_json::from_str::<Case>(line).unwrap())
                    .find(|case| case.name == name)
                    .unwrap();
            let history = states(trace);
            let model = &history.last().unwrap()["s"];
            let ids = |values: &serde_json::Value| {
                values
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|id| usize::try_from(number(id)).unwrap())
                    .collect::<Vec<_>>()
            };
            let mut remaining = ids(&model["remaining"]["#set"]);
            remaining.sort_unstable();
            assert_eq!(remaining, expected.remaining);
            assert_eq!(ids(&model["attempted"]), expected.attempted);
            let first_error = &model["firstError"];
            if let Some(expected_error) = expected.first_error {
                assert_eq!(number(first_error), u64::try_from(expected_error).unwrap());
            } else {
                assert_eq!(first_error["#bigint"], "-1");
            }

            let fixture = tempfile::tempdir().unwrap();
            let root = fixture.path().join("root");
            std::fs::create_dir_all(root.join("a")).unwrap();
            std::fs::create_dir(root.join("b")).unwrap();
            let mut children = std::fs::read_dir(&root).unwrap();
            let branch = children.next().unwrap().unwrap().path();
            let sibling = children.next().unwrap().unwrap().path();
            drop(children);
            let leaf = branch.join("leaf");
            std::fs::create_dir(&leaf).unwrap();
            let paths = [root, branch, leaf, sibling];
            let root = &paths[0];

            if !expected.absent.is_empty() {
                let obstruction = paths[2].join("busy");
                std::fs::write(&obstruction, b"active").unwrap();
                super::remove_empty_cgroup_subtree_with(root, super::remove_cgroup_dir)
                    .unwrap_err();
                for id in expected.absent {
                    assert!(
                        !paths[id].exists(),
                        "retry starts after independent cleanup of {id}"
                    );
                }
                std::fs::remove_file(obstruction).unwrap();
            }
            for id in expected.faults {
                std::fs::write(paths[id].join("busy"), b"active").unwrap();
            }
            let mut attempted = Vec::new();
            let result = super::remove_empty_cgroup_subtree_with(root, |path| {
                attempted.push(
                    paths
                        .iter()
                        .position(|candidate| candidate == path)
                        .unwrap(),
                );
                super::remove_cgroup_dir(path)
            });
            let error = match result {
                Ok(()) => None,
                Err(ResourceError::CgroupCleanup { path, source })
                    if source.raw_os_error() == Some(libc::ENOTEMPTY) =>
                {
                    Some(
                        paths
                            .iter()
                            .position(|candidate| candidate == &path)
                            .unwrap(),
                    )
                }
                other => panic!("unexpected subtree removal outcome: {other:?}"),
            };
            let remaining: Vec<_> = paths
                .iter()
                .enumerate()
                .filter_map(|(id, path)| path.exists().then_some(id))
                .collect();
            assert_eq!(remaining, expected.remaining);
            assert_eq!(attempted, expected.attempted);
            assert_eq!(error, expected.first_error);
        }

        #[rstest::rstest]
        #[case::before_membership(include_str!("../../../../formal/quint/traces/cgroup_group_deadline_beforeMembershipStep_0.itf.json"), false)]
        #[case::after_membership(include_str!("../../../../formal/quint/traces/cgroup_group_deadline_afterMembershipStep_0.itf.json"), false)]
        #[case::before_probe(include_str!("../../../../formal/quint/traces/cgroup_group_deadline_afterAuthorityStep_0.itf.json"), true)]
        #[case::after_authority(include_str!("../../../../formal/quint/traces/cgroup_group_deadline_afterAuthorityStep_0.itf.json"), false)]
        #[case::revoked(include_str!("../../../../formal/quint/traces/cgroup_group_deadline_revokedStep_0.itf.json"), false)]
        fn cgroup_group_substeps_follow_deadline(
            #[case] trace: &str,
            #[case] expire_before_probe: bool,
        ) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let budget = crate::quint_itf::number(&expected["budget"]);
            // The modeled membership operation opens the file, reads its data, and reads EOF.
            // Ownership admission can expire inside the guard or after the probe.
            let admitted = budget
                + if budget == 0 { 0 } else { 2 }
                + u64::from(budget >= 2 && !expire_before_probe);
            let fixture = tempfile::tempdir().unwrap();
            let path = fixture.path();
            std::fs::create_dir(path.join("cgroup.kill")).unwrap();
            let membership = path.join("cgroup.procs");
            std::fs::write(&membership, format!("{}\n", i32::MAX)).unwrap();
            std::fs::write(path.join("cgroup.events"), b"populated 0\n").unwrap();
            // A regular file cannot deliver a pidfd signal.
            let descriptor = std::fs::File::open(&membership).unwrap().into();
            let authority = if expected["authorized"] == true {
                crate::resource::GroupSignalAuthority::for_tests()
            } else {
                crate::resource::GroupSignalAuthority::None
            };
            let group = super::RootGroup {
                pid: i32::MAX,
                descriptor: &descriptor,
                authority: &authority,
            };
            let checks = Cell::new(0);
            let result = super::settle_cgroup_population(
                path,
                Some(group),
                || {
                    let checked = checks.get();
                    checks.set(checked + 1);
                    // Kernel kill has its own admission before the modeled steps.
                    if expected["outcome"]["tag"] == "TimedOut" && checked > admitted {
                        Duration::ZERO
                    } else {
                        Duration::from_secs(1)
                    }
                },
                |_| panic!("no pause is needed"),
            );
            let outcome = if result.is_ok() {
                "Settled"
            } else {
                population_result(result)
            };
            assert_eq!(outcome, expected["outcome"]["tag"]);
            if outcome == "TimedOut" {
                assert_eq!(
                    checks.get(),
                    admitted + 2,
                    "timeout must stop the cleanup immediately"
                );
            }
        }

        #[test]
        fn partial_cgroup_listing_at_deadline_opens_no_pidfds() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_membership_read_deadline_afterChunkStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let read_limit = crate::quint_itf::number(&expected["limit"]);
            let fixture = tempfile::tempdir().unwrap();
            // The first buffer contains a candidate, while the file still needs a second read.
            let mut procs = vec![b' '; 4097];
            procs[..3].copy_from_slice(b"41\n");
            std::fs::write(fixture.path().join("cgroup.procs"), procs).unwrap();
            let checks = Cell::new(0);
            let opened = Cell::new(0);
            let result = kill_all_listed_pids_with(
                fixture.path(),
                |_| {
                    opened.set(opened.get() + 1);
                    Ok(())
                },
                |()| panic!("partial listing must not authorize a signal"),
                &|path| {
                    let checked = checks.get();
                    checks.set(checked + 1);
                    if checked >= 2 + read_limit {
                        return Err(super::cleanup_error(
                            path,
                            io::Error::from(io::ErrorKind::TimedOut),
                        ));
                    }
                    Ok(())
                },
            );
            assert_eq!(population_result(result), expected["decision"]["tag"]);
            assert_eq!(opened.get(), 0);
        }

        #[rstest::rstest]
        #[case::after_open(include_str!("../../../../formal/quint/traces/cgroup_control_file_deadline_afterOpenStep_0.itf.json"))]
        #[case::before_eof(include_str!("../../../../formal/quint/traces/cgroup_control_file_deadline_beforeEofStep_0.itf.json"))]
        #[case::after_missing(include_str!("../../../../formal/quint/traces/cgroup_control_file_deadline_afterMissingStep_0.itf.json"))]
        fn cgroup_events_honors_deadline_during_inspection(#[case] trace: &str) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let limit = crate::quint_itf::number(&expected["limit"]);
            let fixture = tempfile::tempdir().unwrap();
            let path = fixture.path();
            std::fs::write(path.join("cgroup.kill"), b"0").unwrap();
            if expected["script"][0]["tag"] == "Opened" {
                std::fs::write(path.join("cgroup.events"), b"populated 0\n").unwrap();
            }
            let checks = Cell::new(0);
            let result = super::settle_cgroup_population(
                path,
                None,
                || {
                    let checked = checks.replace(checks.get() + 1);
                    // Opening and writing cgroup.kill precede the modeled open.
                    if checked < limit + 2 {
                        Duration::from_secs(1)
                    } else {
                        Duration::ZERO
                    }
                },
                |_| panic!("an expired observation must not pause"),
            );

            assert_eq!(population_result(result), expected["outcome"]["tag"]);
            assert_eq!(checks.get(), limit + 3);
        }

        #[test]
        fn cgroup_confirmation_uses_population_after_a_failed_scan() {
            let fixture = tempfile::tempdir().unwrap();
            let path = fixture.path();
            std::fs::write(path.join("cgroup.procs"), b"malformed\n").unwrap();
            std::fs::write(path.join("cgroup.events"), b"populated 0\n").unwrap();

            super::settle_cgroup_population(
                path,
                None,
                || Duration::from_secs(1),
                |_| panic!("confirmed emptiness must not need a wait"),
            )
            .unwrap();
            assert!(!path.join("cgroup.kill").exists());
        }

        #[test]
        fn cgroup_kill_does_not_write_after_deadline_expires_during_open() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_kernel_kill_deadline_afterOpenStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let fixture = tempfile::tempdir().unwrap();
            let path = fixture.path();
            let command = path.join("cgroup.kill");
            std::fs::write(&command, b"0").unwrap();
            let remaining_checks = Cell::new(crate::quint_itf::number(&expected["budget"]));

            let result = super::settle_cgroup_population(
                path,
                None,
                || {
                    let checks = remaining_checks.get();
                    remaining_checks.set(checks.saturating_sub(1));
                    Duration::from_secs(checks)
                },
                |_| panic!("an expired kernel kill must not pause"),
            );

            assert_eq!(population_result(result), expected["outcome"]["tag"]);
            assert_eq!(std::fs::read(command).unwrap(), b"0");
        }

        #[test]
        fn expired_cgroup_population_attempt_leaves_cleanup_retryable() {
            let timeout_history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_population_deadline_expiredKernelStep_0.itf.json"
            ));
            let retry_history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_population_deadline_retryStep_0.itf.json"
            ));
            let fixture = tempfile::tempdir().unwrap();
            let cgroup = fixture.path();
            std::fs::write(cgroup.join("cgroup.kill"), b"0").unwrap();
            std::fs::write(cgroup.join("cgroup.events"), b"populated 0\n").unwrap();

            let first = super::settle_cgroup_population(
                cgroup,
                None,
                || Duration::ZERO,
                |_| panic!("expired cleanup must not sleep"),
            );
            assert_eq!(
                population_result(first),
                timeout_history.last().unwrap()["s"]["outcome"]["tag"]
            );
            assert_eq!(std::fs::read(cgroup.join("cgroup.kill")).unwrap(), b"0");

            let later = &retry_history.last().unwrap()["s"];
            let remaining = Duration::from_millis(crate::quint_itf::number(&later["remaining"]));
            let retry = super::settle_cgroup_population(
                cgroup,
                None,
                || remaining,
                |_| panic!("an empty cgroup must not sleep"),
            );
            assert_eq!(population_result(retry), later["outcome"]["tag"]);
            assert_eq!(std::fs::read(cgroup.join("cgroup.kill")).unwrap(), b"1");
        }

        #[rstest::rstest]
        #[case::short(include_str!("../../../../formal/quint/traces/cgroup_population_deadline_shortPauseStep_0.itf.json"))]
        #[case::full(include_str!("../../../../formal/quint/traces/cgroup_population_deadline_fullPauseStep_0.itf.json"))]
        fn cgroup_population_pause_follows_remaining_budget(#[case] trace: &str) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            let fixture = tempfile::tempdir().unwrap();
            let cgroup = fixture.path();
            let events = cgroup.join("cgroup.events");
            std::fs::write(cgroup.join("cgroup.kill"), b"0").unwrap();
            std::fs::write(&events, b"populated 1\n").unwrap();
            let initial = Duration::from_millis(crate::quint_itf::number(&expected["remaining"]));
            let remaining = Cell::new(initial);
            let slept = Cell::new(None);

            let result = super::settle_cgroup_population(
                cgroup,
                None,
                || remaining.get(),
                |delay| {
                    assert!(slept.replace(Some(delay)).is_none());
                    remaining.set(Duration::ZERO);
                    // An inspection started after expiry would read this invalid data.
                    std::fs::write(&events, b"populated 2\n").unwrap();
                },
            );

            let delay = Duration::from_millis(crate::quint_itf::number(&expected["delay"]));
            assert_eq!(slept.get(), Some(delay));
            assert_eq!(population_result(result), "TimedOut");
        }

        #[rstest::rstest]
        #[case::directory(include_str!("../../../../formal/quint/traces/cgroup_population_deadline_expiredEnumerateStep_0.itf.json"), "Enumerate", &[41, 42])]
        #[case::member(include_str!("../../../../formal/quint/traces/cgroup_population_deadline_expiredMemberStep_0.itf.json"), "Members", &[41])]
        fn cgroup_population_scan_stops_when_budget_expires(
            #[case] trace: &str,
            #[case] stopped_work: &str,
            #[case] expected_signals: &[i32],
        ) {
            let history = crate::quint_itf::states(trace);
            let expected = &history.last().unwrap()["s"];
            assert_eq!(expected["work"]["tag"], stopped_work);
            let fixture = tempfile::tempdir().unwrap();
            let directory = fixture.path().join("descendant");
            std::fs::create_dir(&directory).unwrap();
            std::fs::write(directory.join("cgroup.procs"), b"").unwrap();
            std::fs::write(fixture.path().join("cgroup.procs"), b"41\n42\n").unwrap();
            let directory_checks = Cell::new(0);
            let signals = RefCell::new(Vec::new());
            let opened = RefCell::new(Vec::new());

            let result = kill_all_listed_pids_with(
                fixture.path(),
                |pid| {
                    opened.borrow_mut().push(pid);
                    Ok(pid)
                },
                |pid| {
                    signals.borrow_mut().push(*pid);
                    Ok(())
                },
                &|path| {
                    let expired = if stopped_work == "Enumerate" {
                        // Admit classification, opening the empty list, and reading EOF.
                        path == directory
                            && directory_checks.replace(directory_checks.get() + 1) >= 3
                    } else {
                        !signals.borrow().is_empty()
                    };
                    if expired {
                        return Err(super::cleanup_error(
                            path,
                            io::Error::from(io::ErrorKind::TimedOut),
                        ));
                    }
                    Ok(())
                },
            );

            assert_eq!(population_result(result), expected["outcome"]["tag"]);
            assert_eq!(signals.into_inner().as_slice(), expected_signals);
            assert_eq!(opened.into_inner().as_slice(), expected_signals);
        }

        fn population_result(result: Result<(), ResourceError>) -> &'static str {
            match result {
                Ok(()) => "Started",
                Err(ResourceError::CgroupCleanup { source, .. })
                    if source.kind() == io::ErrorKind::TimedOut =>
                {
                    "TimedOut"
                }
                other => panic!("unexpected cgroup population result: {other:?}"),
            }
        }

        #[test]
        fn pidfd_signal_targets_the_acquired_process() {
            let mut child = ReapingChild(
                Command::new("sleep")
                    .arg("60")
                    .spawn()
                    .expect("spawn pidfd target"),
            );
            let pid = i32::try_from(child.0.id()).expect("fixture pid fits i32");

            let pidfd = open_pidfd(pid).expect("acquire child pidfd");
            send_sigkill(&pidfd).expect("signal child through pidfd");
            let status = child.0.wait().expect("reap pidfd target");

            assert_eq!(status.signal(), Some(libc::SIGKILL));
        }

        #[test]
        fn pidfd_group_flag_targets_an_owned_linux_group() {
            let mut child = ReapingChild(
                Command::new("sleep")
                    .arg("60")
                    .process_group(0)
                    .spawn()
                    .expect("spawn pidfd group target"),
            );
            let pid = i32::try_from(child.0.id()).unwrap();
            let descriptor = open_pidfd(pid).unwrap();

            let result = send_pidfd_sigkill(&descriptor, libc::PIDFD_SIGNAL_PROCESS_GROUP);
            if result.as_ref().is_err_and(|error| {
                matches!(error.raw_os_error(), Some(libc::EINVAL | libc::ENOSYS))
            }) {
                send_sigkill(&descriptor).unwrap();
            } else {
                result.unwrap();
            }

            assert_eq!(child.0.wait().unwrap().signal(), Some(libc::SIGKILL));
        }

        #[test]
        fn member_is_revalidated_after_pidfd_acquisition() {
            let events = RefCell::new(Vec::new());
            let signaled = Cell::new(false);

            signal_verified_member(
                Path::new("/owned"),
                41,
                |pid| {
                    events.borrow_mut().push("open");

                    assert_eq!(pid, 41);
                    Ok("original process")
                },
                |_, pid| {
                    events.borrow_mut().push("membership");
                    assert_eq!(pid, 41);
                    Ok(false)
                },
                |_| {
                    events.borrow_mut().push("signal");
                    signaled.set(true);
                    Ok(())
                },
                |_| Ok(()),
            )
            .unwrap();

            assert_eq!(*events.borrow(), ["open", "membership"]);
            assert!(!signaled.get());
        }

        #[test]
        fn signal_uses_the_handle_acquired_before_membership_validation() {
            signal_verified_member(
                Path::new("/owned"),
                41,
                |_| Ok("original process"),
                |_, pid| Ok(pid == 41),
                |handle| {
                    assert_eq!(*handle, "original process");
                    Ok(())
                },
                |_| Ok(()),
            )
            .unwrap();
        }

        #[test]
        fn process_exit_before_pidfd_acquisition_is_not_a_cleanup_error() {
            let membership_read = Cell::new(false);
            let signaled = Cell::new(false);

            signal_verified_member(
                Path::new("/owned"),
                41,
                |_| Err::<(), _>(std::io::Error::from_raw_os_error(libc::ESRCH)),
                |_, pid| {
                    membership_read.set(true);
                    Ok(pid == 41)
                },
                |()| {
                    signaled.set(true);
                    Ok(())
                },
                |_| Ok(()),
            )
            .unwrap();

            assert!(!membership_read.get());
            assert!(!signaled.get());
        }

        #[test]
        fn process_exit_after_pidfd_acquisition_is_not_a_cleanup_error() {
            signal_verified_member(
                Path::new("/owned"),
                41,
                |_| Ok("original process"),
                |_, pid| Ok(pid == 41),
                |_| Err(std::io::Error::from_raw_os_error(libc::ESRCH)),
                |_| Ok(()),
            )
            .unwrap();
        }

        #[rstest::rstest]
        #[case::libc_enosys_1(0)]
        #[case::libc_eperm_2(1)]
        #[case::libc_emfile_3(2)]
        #[case::libc_einval_4(3)]
        fn pidfd_open_failures_are_fail_closed(#[case] scenario_index: usize) {
            let error_code = [libc::ENOSYS, libc::EPERM, libc::EMFILE, libc::EINVAL]
                .into_iter()
                .nth(scenario_index)
                .unwrap();

            let membership_read = Cell::new(false);
            let signaled = Cell::new(false);

            let error = signal_verified_member(
                Path::new("/owned"),
                41,
                |_| Err::<(), _>(io::Error::from_raw_os_error(error_code)),
                |_, pid| {
                    membership_read.set(true);
                    Ok(pid == 41)
                },
                |()| {
                    signaled.set(true);
                    Ok(())
                },
                |_| Ok(()),
            )
            .unwrap_err()
            .into_resource_error();

            let super::ResourceError::CgroupCleanup { source, .. } = error else {
                panic!("unexpected error: {error}");
            };

            assert_eq!(source.raw_os_error(), Some(error_code));
            assert!(!membership_read.get());
            assert!(!signaled.get());
        }

        #[rstest::rstest]
        #[case::libc_enosys_1(0)]
        #[case::libc_eperm_2(1)]
        #[case::libc_einval_3(2)]
        fn pidfd_signal_failures_are_fail_closed_and_release_the_handle(
            #[case] scenario_index: usize,
        ) {
            let error_code = [libc::ENOSYS, libc::EPERM, libc::EINVAL]
                .into_iter()
                .nth(scenario_index)
                .unwrap();

            let drops = Cell::new(0);

            let error = signal_verified_member(
                Path::new("/owned"),
                41,
                |_| Ok(DropRecorder(&drops)),
                |_, pid| Ok(pid == 41),
                |_| Err(io::Error::from_raw_os_error(error_code)),
                |_| Ok(()),
            )
            .unwrap_err()
            .into_resource_error();

            let super::ResourceError::CgroupCleanup { source, .. } = error else {
                panic!("unexpected error: {error}");
            };

            assert_eq!(source.raw_os_error(), Some(error_code));
            assert_eq!(drops.get(), 1);
        }

        #[rstest::rstest]
        #[case::page_size_1(0)]
        #[case::page_size_1_2(1)]
        fn page_sized_memory_limits_are_written_and_verified(#[case] scenario_index: usize) {
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("memory.max");
            let page_size = system_page_size().unwrap();

            let requested = [page_size, page_size + 1]
                .into_iter()
                .nth(scenario_index)
                .unwrap();

            let mut diagnostics = Vec::new();
            write_memory_limit(&path, requested, &mut diagnostics).unwrap();

            assert_eq!(
                std::fs::read_to_string(&path).unwrap(),
                page_size.to_string()
            );
            assert_eq!(diagnostics.is_empty(), requested == page_size);
        }

        #[test]
        fn subpage_memory_rejection_does_not_write_the_limit_file() {
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("memory.max");
            std::fs::write(&path, b"unchanged").unwrap();
            let mut diagnostics = Vec::new();

            let error =
                write_memory_limit(&path, system_page_size().unwrap() - 1, &mut diagnostics)
                    .unwrap_err();

            assert!(error.to_string().contains("--max-memory"));
            assert_eq!(std::fs::read(&path).unwrap(), b"unchanged");
            assert_eq!(diagnostics, Vec::<String>::new());
        }

        #[test]
        fn subpage_memory_rejection_precedes_root_cgroup_creation() {
            let directory = tempfile::tempdir().unwrap();
            let run = std::sync::Arc::new(LinuxRunCgroup {
                path: directory.path().to_owned(),
                diagnostics: Vec::new(),
                state: std::sync::Mutex::new(RunState::default()),
                close_gate: Mutex::new(()),
            });

            let error = run
                .prepare_root(hoimin_core::ProcessLimits {
                    timeout: std::time::Duration::from_secs(1),
                    max_output_bytes: 1024,
                    max_memory_bytes: 100,
                    max_processes: 1,
                })
                .unwrap_err();

            assert!(error.to_string().contains("--max-memory"), "{error}");
            assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 0);
            assert!(run.state.lock().unwrap().roots.is_empty());
        }

        struct ReapingChild(Child);

        impl Drop for ReapingChild {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }

        #[test]
        fn premature_launcher_exit_remains_reapable_by_its_child_owner() {
            let mut child = ReapingChild(
                Command::new("sh")
                    .args(["-c", "exit 23"])
                    .spawn()
                    .expect("spawn premature launcher exit fixture"),
            );
            let pid = i32::try_from(child.0.id()).expect("fixture pid fits i32");

            let error = wait_for_launcher_stop(pid, None).unwrap_err();
            let status = child
                .0
                .wait()
                .expect("launcher status remains owned by Child");

            assert_eq!(status.code(), Some(23));
            assert!(
                error
                    .to_string()
                    .contains("cgroup launcher did not stop before target execution")
            );
        }

        #[test]
        fn stopped_launcher_is_observed_and_reaped_only_by_its_child_owner() {
            let mut child = ReapingChild(
                Command::new("sh")
                    .args(["-c", "kill -STOP $$; exit 0"])
                    .spawn()
                    .expect("spawn stopped launcher fixture"),
            );
            let pid = i32::try_from(child.0.id()).expect("fixture pid fits i32");

            let descriptor = super::pin_stopped_launcher(pid).expect("observe SIGSTOP");
            super::resume_stopped_launcher(pid, descriptor.as_ref()).expect("resume launcher");
            let status = child.0.wait().expect("reap continued launcher");

            assert_eq!(status.code(), Some(0));
        }

        #[test]
        fn supported_pidfd_wait_observes_the_descriptor_instead_of_the_number() {
            use std::os::fd::AsRawFd;

            let child = ReapingChild(
                Command::new("sh")
                    .args(["-c", "kill -STOP $$"])
                    .spawn()
                    .unwrap(),
            );
            let pid = i32::try_from(child.0.id()).unwrap();
            let descriptor = super::pin_stopped_launcher(pid)
                .unwrap()
                .expect("pidfd support");
            let id = libc::id_t::try_from(descriptor.as_raw_fd()).unwrap();
            match super::wait_launcher_observation(libc::P_PIDFD, id) {
                Err(ResourceError::Io { source, .. })
                    if matches!(source.raw_os_error(), Some(libc::EINVAL | libc::ENOSYS)) =>
                {
                    return;
                }
                result => assert!(result.unwrap()),
            }
            assert!(super::launcher_stopped(i32::MAX, Some(&descriptor)).unwrap());
        }

        #[test]
        fn reaped_launcher_cannot_be_assigned_or_resumed_from_its_old_descriptor() {
            let mut child = ReapingChild(
                Command::new("sh")
                    .args(["-c", "kill -STOP $$"])
                    .spawn()
                    .unwrap(),
            );
            let pid = i32::try_from(child.0.id()).unwrap();
            let descriptor = super::pin_stopped_launcher(pid)
                .unwrap()
                .expect("pidfd support");
            child.0.kill().unwrap();
            child.0.wait().unwrap();

            assert!(super::require_stopped_launcher(pid, Some(&descriptor)).is_err());
            let error = super::resume_stopped_launcher(pid, Some(&descriptor)).unwrap_err();
            assert!(
                matches!(error, ResourceError::Io { source, .. } if source.raw_os_error() == Some(libc::ESRCH))
            );
        }

        fn externally_reaped_probe() -> super::MigrationProbeChild {
            let mut child = Command::new("sh").args(["-c", "exit 0"]).spawn().unwrap();
            let pid = i32::try_from(child.id()).unwrap();
            let descriptor = open_pidfd(pid).ok();
            // SAFETY: pid is the fixture's own child and the status is deliberately discarded.
            assert_eq!(unsafe { libc::waitpid(pid, std::ptr::null_mut(), 0) }, pid);
            assert_eq!(
                child.try_wait().unwrap_err().raw_os_error(),
                Some(libc::ECHILD)
            );
            super::MigrationProbeChild {
                process: child,
                descriptor,
            }
        }

        #[rstest::rstest]
        #[case::settled(false)]
        #[case::pending(true)]
        fn migration_probe_cleanup_preserves_unverified_route_failure(#[case] blocked: bool) {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_termination_admission_missingStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("probe");
            if blocked {
                std::fs::create_dir(&path).unwrap();
            }
            let guard = super::MigrationProbeGuard {
                child: Some(externally_reaped_probe()),
                probe_path: path.clone(),
                run_path: path,
                finished: false,
            };
            let operation = super::probe_migrated_cgroup_with(
                || Ok(()),
                || Err(io::Error::from_raw_os_error(libc::EOPNOTSUPP)),
                None::<&()>,
                |()| panic!("no pidfd was captured"),
            );

            let result = guard.finish(operation);

            assert_eq!(result.is_ok(), expected["outcome"]["tag"] == "Available");
            let reason = match result.unwrap_err() {
                ResourceError::InvalidCgroupData(message) if !blocked => message,
                ResourceError::CgroupCleanupPending { pending, .. } if blocked => {
                    assert!(pending.inner.state.lock().unwrap().child.is_none());
                    pending.reason().to_owned()
                }
                other => panic!("unexpected probe cleanup result: {other:?}"),
            };
            assert!(reason.contains("cgroup.kill") && reason.contains("no probe pidfd"));
        }

        #[test]
        fn migration_probe_cleanup_releases_an_externally_reaped_child() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_probe_cleanup_unwaitableStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("absent");
            let pending = super::PendingCgroupCleanup::new(
                vec![path.clone()],
                "fixture".into(),
                Some(externally_reaped_probe()),
            );
            let result = pending.retry_cleanup();
            {
                let state = pending.inner.state.lock().unwrap();
                assert_eq!(result.is_ok(), expected["complete"] == true, "{result:?}");
                assert_eq!(state.child.is_some(), expected["childRetained"] == true);
            }
            pending.retry_cleanup().unwrap();

            let guard = super::MigrationProbeGuard {
                child: Some(externally_reaped_probe()),
                probe_path: path.clone(),
                run_path: path,
                finished: false,
            };
            let operation = ResourceError::InvalidCgroupData("probe operation failed".into());
            let result = guard.finish(Err(operation));
            assert!(matches!(result, Err(ResourceError::InvalidCgroupData(_))));
        }

        #[test]
        fn migration_probe_cleanup_retries_paths_after_releasing_the_child() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_probe_cleanup_recoverPathsStep_0.itf.json"
            ));
            let path = std::path::PathBuf::from("probe");
            let mut child = Some(externally_reaped_probe());
            for step in &history[1..] {
                let expected = &step["s"];
                let evidence = &expected["evidence"];
                let mut results = [
                    evidence["firstPathsClean"] == true,
                    evidence["finalPathsClean"] == true,
                ]
                .into_iter();
                let result = super::settle_probe_cleanup(
                    std::slice::from_ref(&path),
                    &mut child,
                    |candidate| {
                        assert_eq!(candidate, path);
                        results.next().unwrap().then_some(()).ok_or_else(|| {
                            ResourceError::InvalidCgroupData("probe path remained busy".into())
                        })
                    },
                );
                assert!(results.next().is_none());
                assert_eq!(result.is_ok(), expected["complete"] == true, "{result:?}");
                assert_eq!(child.is_some(), expected["childRetained"] == true);
            }
        }

        #[test]
        fn running_migration_probe_is_killed_and_reaped() {
            let history = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/cgroup_probe_cleanup_runningDescriptorStep_0.itf.json"
            ));
            let expected = &history.last().unwrap()["s"];
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("absent");
            let process = Command::new("sh")
                .args(["-c", "kill -STOP $$; exit 0"])
                .spawn()
                .unwrap();
            let pid = i32::try_from(process.id()).unwrap();
            let mut guard = super::MigrationProbeGuard {
                child: Some(super::MigrationProbeChild {
                    process,
                    descriptor: None,
                }),
                probe_path: path.clone(),
                run_path: path,
                finished: false,
            };
            guard.child.as_mut().unwrap().descriptor = Some(open_pidfd(pid).unwrap());
            wait_for_launcher_stop(pid, guard.child.as_ref().unwrap().descriptor.as_ref()).unwrap();

            let result = guard.finish(Ok(()));
            assert_eq!(result.is_ok(), expected["complete"] == true, "{result:?}");
            // SAFETY: pid was the probe child. A nonblocking check cannot wait on any other pid.
            assert_eq!(
                unsafe { libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG) },
                -1
            );
            assert_eq!(
                io::Error::last_os_error().raw_os_error(),
                Some(libc::ECHILD)
            );
        }

        #[test]
        fn migration_probe_pidfd_wakes_on_exit_and_leaves_status_for_the_child() {
            let mut process = ReapingChild(Command::new("sleep").arg("20").spawn().unwrap());
            let descriptor = open_pidfd(i32::try_from(process.0.id()).unwrap()).unwrap();
            assert!(!super::wait_for_probe_exit(&descriptor, Duration::ZERO).unwrap());

            process.0.kill().unwrap();

            assert!(super::wait_for_probe_exit(&descriptor, Duration::from_secs(1)).unwrap());
            assert_eq!(
                process.0.try_wait().unwrap().unwrap().signal(),
                Some(libc::SIGKILL)
            );
        }
    }
}

#[cfg(all(any(target_os = "linux", test), not(unix)))]
fn path_from_bytes(bytes: Vec<u8>) -> Result<PathBuf, ResourceError> {
    String::from_utf8(bytes)
        .map(PathBuf::from)
        .map_err(|_| ResourceError::InvalidCgroupData("non-UTF-8 cgroup mount path".into()))
}

#[cfg(test)]
mod cleanup_oracle_tests;

#[cfg(test)]
mod lifecycle_oracle_tests;

#[cfg(test)]
mod startup_oracle_tests;

#[cfg(all(test, unix))]
mod member_oracle_tests;

#[cfg(test)]
mod tests {
    #[rstest::rstest]
    #[case::empty(include_str!("../../../../formal/quint/traces/cgroup_scan_confirmation_emptyStep_0.itf.json"))]
    #[case::populated(include_str!("../../../../formal/quint/traces/cgroup_scan_confirmation_populatedStep_0.itf.json"))]
    #[case::unreadable(include_str!("../../../../formal/quint/traces/cgroup_scan_confirmation_unknownStep_0.itf.json"))]
    #[case::expired(include_str!("../../../../formal/quint/traces/cgroup_scan_confirmation_expiredStep_0.itf.json"))]
    #[case::normal(include_str!("../../../../formal/quint/traces/cgroup_scan_confirmation_cleanStep_0.itf.json"))]
    fn cgroup_scan_confirmation_matches_quint(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let failed = expected["scanFailed"] == true;
        let inspected = Cell::new(false);
        let result = super::confirm_cgroup_member_sweep(
            if failed {
                Err(ResourceError::InvalidCgroupData(
                    "member scan failed".into(),
                ))
            } else {
                Ok(())
            },
            || {
                let evidence = expected["evidence"]["tag"].as_str().unwrap();
                inspected.set(evidence != "Expired");
                match evidence {
                    "Expired" => Ok(None),
                    "Empty" => Ok(Some(true)),
                    "Populated" => Ok(Some(false)),
                    "Unreadable" => Err(ResourceError::InvalidCgroupData("read failed".into())),
                    tag => panic!("unexpected population observation: {tag}"),
                }
            },
        );
        let outcome = match result {
            Ok(MemberSweepOutcome::Scanned) => "Continue",
            Ok(MemberSweepOutcome::ConfirmedEmpty) => "Settled",
            Err(ResourceError::InvalidCgroupData(message)) if message == "member scan failed" => {
                "ScanFailed"
            }
            Err(ResourceError::CgroupOperationAndCleanup { operation, cleanup }) => {
                assert!(
                    matches!(*operation, ResourceError::InvalidCgroupData(message) if message == "member scan failed")
                );
                assert!(
                    matches!(*cleanup, ResourceError::InvalidCgroupData(message) if message == "read failed")
                );
                "BothFailed"
            }
            other => panic!("unexpected scan confirmation result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(inspected.get(), expected["inspected"] == true);
    }

    #[rstest::rstest]
    #[case::initial(false)]
    #[case::retry(true)]
    fn cgroup_scan_confirmation_stops_cleanup_without_another_read_or_wait(#[case] retry: bool) {
        let scans = Cell::new(0);
        let reads = Cell::new(0);
        let confirmations = Cell::new(0);
        let sweep = || {
            let index = scans.get();
            scans.set(index + 1);
            if retry && index == 0 {
                return Ok(MemberSweepOutcome::Scanned);
            }
            super::confirm_cgroup_member_sweep(
                Err(ResourceError::InvalidCgroupData(
                    "member scan failed".into(),
                )),
                || {
                    confirmations.set(confirmations.get() + 1);
                    Ok(Some(true))
                },
            )
        };
        let started = begin_cgroup_member_cleanup(
            Some(41),
            || Ok(false),
            |_| Err(ResourceError::InvalidCgroupData("group signal failed".into()).into()),
            sweep,
        )
        .unwrap();
        finish_cgroup_member_cleanup(
            started,
            sweep,
            || {
                reads.set(reads.get() + 1);
                Ok(false)
            },
            || panic!("confirmed emptiness must not need a wait"),
        )
        .unwrap();

        assert_eq!(scans.get(), 1 + usize::from(retry));
        assert_eq!(reads.get(), usize::from(retry));
        assert_eq!(confirmations.get(), 1);
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::denied(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_deniedStep_0.itf.json"))]
    #[case::unreadable(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_unreadableStep_0.itf.json"))]
    #[case::first_failure(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_firstFailureStep_0.itf.json"))]
    #[case::failed_then_elapsed(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_timeoutStep_0.itf.json"))]
    #[case::elapsed(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_timeoutAloneStep_0.itf.json"))]
    #[case::clean(include_str!("../../../../formal/quint/traces/cgroup_member_sweep_cleanStep_0.itf.json"))]
    fn cgroup_member_sweep_matches_quint(#[case] trace: &str) {
        use std::{io, path::PathBuf};

        use crate::quint_itf::{number, states};

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let groups = expected["groups"].as_array().unwrap();
        let limit = number(&expected["limit"]);
        let admitted = Cell::new(0);
        let mut reads = Vec::new();
        let mut attempted = Vec::new();
        let index = |path: &std::path::Path| path.to_str().unwrap().parse::<usize>().unwrap();

        let result = super::scan_cgroup_members(
            |visit| {
                for group in 0..groups.len() {
                    visit(&PathBuf::from(group.to_string()))?;
                }
                Ok(())
            },
            &|path| {
                if admitted.get() == limit {
                    Err(super::cleanup_error(
                        path,
                        io::Error::from(io::ErrorKind::TimedOut),
                    ))
                } else {
                    admitted.set(admitted.get() + 1);
                    Ok(())
                }
            },
            |path| {
                let group = index(path);
                reads.push(u64::try_from(group).unwrap());
                if groups[group]["readable"] == false {
                    return Err(super::cleanup_error(
                        path,
                        io::Error::from_raw_os_error(libc::EIO),
                    )
                    .into());
                }
                let members = groups[group]["members"].as_array().unwrap().len();
                Ok((1..=u32::try_from(members).unwrap()).collect())
            },
            |path, pid| {
                let group = index(path);
                let member = usize::try_from(pid - 1).unwrap();
                attempted.push((u64::try_from(group).unwrap(), u64::from(pid - 1)));
                if groups[group]["members"][member]["tag"] == "Denied" {
                    Err(
                        super::cleanup_error(path, io::Error::from_raw_os_error(libc::EPERM))
                            .into(),
                    )
                } else {
                    Ok(())
                }
            },
        );

        let (first_fault, timed_out) = observe_member_sweep(result);
        assert_eq!(first_fault, expected["firstFault"]["tag"]);
        assert_eq!(timed_out, expected["timedOut"] == true);
        let expected_reads: Vec<_> = expected["reads"]
            .as_array()
            .unwrap()
            .iter()
            .map(number)
            .collect();
        let expected_attempts: Vec<_> = expected["attempted"]
            .as_array()
            .unwrap()
            .iter()
            .map(|candidate| (number(&candidate["group"]), number(&candidate["member"])))
            .collect();
        assert_eq!(reads, expected_reads);
        assert_eq!(attempted, expected_attempts);
    }

    #[cfg(unix)]
    fn observe_member_sweep(result: Result<(), ResourceError>) -> (&'static str, bool) {
        use std::io;

        let classify = |error: &ResourceError| match error {
            ResourceError::CgroupCleanup { source, .. } => match source.raw_os_error() {
                Some(libc::EIO) => "ReadFault",
                Some(libc::EPERM) => "MemberFault",
                _ if source.kind() == io::ErrorKind::TimedOut => "TimedOut",
                _ => panic!("unexpected sweep error: {source}"),
            },
            other => panic!("unexpected sweep result: {other:?}"),
        };
        match result {
            Ok(()) => ("NoFault", false),
            Err(ResourceError::CgroupOperationAndCleanup { operation, cleanup }) => {
                assert_eq!(classify(&cleanup), "TimedOut");
                (classify(&operation), true)
            }
            Err(error) => match classify(&error) {
                "TimedOut" => ("NoFault", true),
                fault => (fault, false),
            },
        }
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::subtree(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_subtreeStep_0.itf.json"))]
    #[case::descriptor(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_descriptorStep_0.itf.json"))]
    #[case::no_descriptor(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_missingStep_0.itf.json"))]
    #[case::gone(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_goneStep_0.itf.json"))]
    #[case::denied(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_deniedStep_0.itf.json"))]
    #[case::migration_error(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_migrationFailureStep_0.itf.json"))]
    #[case::cleanup_pending(include_str!("../../../../formal/quint/traces/cgroup_termination_admission_cleanupPendingStep_0.itf.json"))]
    fn cgroup_termination_admission_matches_quint(#[case] trace: &str) {
        use std::{cell::RefCell, io};

        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let calls = RefCell::new(Vec::new());

        let result = super::probe_migrated_cgroup_with(
            || {
                calls.borrow_mut().push("migration");
                (input["migrated"] == true).then_some(()).ok_or_else(|| {
                    ResourceError::InvalidCgroupData("probe membership verification failed".into())
                })
            },
            || {
                calls.borrow_mut().push("subtree");
                (input["kernelOk"] == true)
                    .then_some(())
                    .ok_or_else(|| io::Error::from_raw_os_error(libc::EOPNOTSUPP))
            },
            (input["descriptor"] == true).then_some(&"captured pidfd"),
            |handle| {
                assert_eq!(*handle, "captured pidfd");
                calls.borrow_mut().push("descriptor");
                match input["member"]["tag"].as_str().unwrap() {
                    "Delivered" => Ok(()),
                    "Gone" => Err(io::Error::from_raw_os_error(libc::ESRCH)),
                    "Denied" => Err(io::Error::from_raw_os_error(libc::EPERM)),
                    tag => panic!("unexpected descriptor signal result: {tag}"),
                }
            },
        );

        assert_eq!(
            result.is_ok(),
            expected["route"]["tag"] != "Unverified",
            "{result:?}"
        );
        let mut expected_calls = vec!["migration"];
        if expected["triedKernel"] == true {
            expected_calls.push("subtree");
        }
        if expected["triedDescriptor"] == true {
            expected_calls.push("descriptor");
        }
        assert_eq!(calls.into_inner(), expected_calls);
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::already_enabled(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_alreadyEnabledStep_0.itf.json"))]
    #[case::lost_before_readback(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_lostBeforeVerifyStep_0.itf.json"))]
    #[case::repaired(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_repairStep_0.itf.json"))]
    #[case::persistent(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_persistentStep_0.itf.json"))]
    #[case::unavailable(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_unavailableStep_0.itf.json"))]
    #[case::write_failed(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_writeFailedStep_0.itf.json"))]
    #[case::verify_failed(include_str!("../../../../formal/quint/traces/cgroup_controller_setup_verifyFailedStep_0.itf.json"))]
    fn cgroup_controller_setup_matches_quint(#[case] trace: &str) {
        use std::io;

        use crate::quint_itf::{number, states};

        fn snapshot(controllers: &serde_json::Value) -> Vec<u8> {
            let memory = if controllers["memory"] == true {
                "memory"
            } else {
                ""
            };
            let pids = if controllers["pids"] == true {
                "pids"
            } else {
                ""
            };
            format!("cpu memory_extra pids_extra {memory}\t{pids}\n").into_bytes()
        }

        let history = states(trace);
        let input = &history[1]["s"];
        let expected = &history.last().unwrap()["s"];
        let mut initial = Some(snapshot(&input["initial"]));
        let mut readbacks = expected["reads"].as_array().unwrap().iter();
        let mut writes = Vec::new();
        let mut diagnostics = Vec::new();
        let accepted = usize::try_from(number(&expected["accepted"])).unwrap();
        let result = super::enable_required_controllers_with(
            || Ok(snapshot(&input["available"])),
            || {
                initial
                    .take()
                    .or_else(|| readbacks.next().map(snapshot))
                    .ok_or_else(|| io::Error::from_raw_os_error(libc::EIO))
            },
            |command| {
                writes.push(command.to_owned());
                if writes.len() <= accepted {
                    Ok(())
                } else {
                    Err(io::Error::from_raw_os_error(libc::EPERM))
                }
            },
            &mut diagnostics,
        );
        let outcome = match result {
            Ok(()) => "Enabled",
            Err(ResourceError::InvalidCgroupData(error))
                if error.starts_with("delegated cgroup lacks") =>
            {
                "Unavailable"
            }
            Err(ResourceError::InvalidCgroupData(error))
                if error.starts_with("delegated subtree did not enable") =>
            {
                "Missing"
            }
            Err(ResourceError::Io {
                operation: "enable delegated cgroup controllers",
                source,
            }) if source.raw_os_error() == Some(libc::EPERM) => "WriteFailed",
            Err(ResourceError::Io {
                operation: "verify delegated subtree controllers",
                source,
            }) if source.raw_os_error() == Some(libc::EIO) => "VerifyFailed",
            other => panic!("unexpected controller setup result: {other:?}"),
        };
        let expected_writes: Vec<_> = expected["writes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|controllers| {
                [("memory", "+memory"), ("pids", "+pids")]
                    .into_iter()
                    .filter_map(|(name, command)| (controllers[name] == true).then_some(command))
                    .collect::<Vec<_>>()
                    .join(" ")
            })
            .collect();
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(writes, expected_writes);
        assert_eq!(initial.is_some(), outcome == "Unavailable");
        assert!(readbacks.next().is_none());
        let reported = diagnostics
            .iter()
            .filter(|line| line.starts_with("enabled delegated"))
            .count();
        assert_eq!(
            reported,
            usize::try_from(number(&expected["reported"])).unwrap()
        );
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::ready(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_readyStep_0.itf.json"))]
    #[case::timed_out(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_descriptorTimeoutStep_0.itf.json"))]
    #[case::fallback(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_fallbackStep_0.itf.json"))]
    #[case::short_pause(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_shortPauseStep_0.itf.json"))]
    #[case::signal_failure(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_signalFailureStep_0.itf.json"))]
    #[case::wait_failure(include_str!("../../../../formal/quint/traces/cgroup_probe_reap_wait_waitFailureStep_0.itf.json"))]
    fn cgroup_probe_reap_wait_matches_quint(#[case] trace: &str) {
        use std::{cell::Cell, io, time::Duration};

        use crate::quint_itf::{number, states};

        let history = states(trace);
        let input = &history[1]["s"];
        let expected = &history.last().unwrap()["s"];
        let left = Cell::new(Duration::from_millis(number(&input["remaining"])));
        let mut polls = expected["polls"].as_array().unwrap().iter();
        let mut wakes = expected["wakes"].as_array().unwrap().iter();
        let mut pauses = Vec::new();
        let descriptor_wait = (input["descriptor"] == true).then_some(|limit: Duration| {
            assert_eq!(limit, left.get());
            let wake = wakes.next().expect("unexpected descriptor wait");
            if wake["tag"] == "NoEvent" {
                left.set(Duration::ZERO);
                return Ok(false);
            }
            left.set(left.get().saturating_sub(Duration::from_millis(1)));
            match wake["tag"].as_str().unwrap() {
                "Readable" => Ok(true),
                "Interrupted" => Err(io::Error::from(io::ErrorKind::Interrupted)),
                "Unavailable" => Err(io::Error::from_raw_os_error(libc::ENOSYS)),
                other => panic!("unexpected descriptor reply: {other}"),
            }
        });
        let reap = super::bounded_probe_reap_with(
            || {
                let poll = polls.next().expect("unexpected child observation");
                super::probe_exit_observed(match poll["tag"].as_str().unwrap() {
                    "Running" => Ok(None),
                    "Reaped" => Ok(Some(())),
                    "Unwaitable" => Err(io::Error::from_raw_os_error(libc::ECHILD)),
                    "PollError" => Err(io::Error::from_raw_os_error(libc::EIO)),
                    other => panic!("unexpected child observation: {other}"),
                })
            },
            descriptor_wait,
            || left.get(),
            |delay| {
                pauses.push(u64::try_from(delay.as_millis()).unwrap());
                left.set(left.get().saturating_sub(delay));
            },
        );
        let signal = match input["signal"]["tag"].as_str().unwrap() {
            "Sent" => Ok(()),
            "Gone" => Err(io::Error::from_raw_os_error(libc::ESRCH)),
            "Denied" => Err(io::Error::from_raw_os_error(libc::EPERM)),
            other => panic!("unexpected signal outcome: {other}"),
        };
        let outcome = match super::migration_probe_reap_result(signal, reap) {
            Ok(()) => "Settled",
            Err(ResourceError::Io {
                operation: "kill cgroup migration probe",
                source,
            }) if source.raw_os_error() == Some(libc::EPERM) => "SignalFailed",
            Err(ResourceError::Io {
                operation: "reap cgroup migration probe",
                source,
            }) if source.raw_os_error() == Some(libc::EIO) => "WaitFailed",
            Err(ResourceError::Io {
                operation: "reap cgroup migration probe",
                source,
            }) if source.kind() == io::ErrorKind::TimedOut => "TimedOut",
            other => panic!("unexpected probe reap result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert!(polls.next().is_none(), "child observation skipped");
        assert!(wakes.next().is_none(), "descriptor wait skipped");
        let expected_pauses: Vec<_> = expected["pauses"]
            .as_array()
            .unwrap()
            .iter()
            .map(number)
            .collect();
        assert_eq!(pauses, expected_pauses);
    }

    use std::cell::Cell;
    use std::ffi::OsString;
    use std::path::PathBuf;

    use hoimin_core::ProcessTermination;

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::pinned(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_pinnedStep_0.itf.json"))]
    #[case::lost(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_lostStep_0.itf.json"))]
    #[case::interrupted(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_interruptedStep_0.itf.json"))]
    #[case::legacy(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_legacyStep_0.itf.json"))]
    #[case::lost_before_legacy(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_lostBeforeLegacyStep_0.itf.json"))]
    #[case::lost_after_legacy(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_lostAfterLegacyStep_0.itf.json"))]
    #[case::without_descriptor(include_str!("../../../../formal/quint/traces/cgroup_launcher_pidfd_wait_noDescriptorStep_0.itf.json"))]
    fn launcher_pidfd_wait_matches_quint(#[case] trace: &str) {
        use std::cell::RefCell;
        use std::io;

        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let reply = input["reply"]["tag"].as_str().unwrap();
        let calls = RefCell::new(Vec::new());
        let observed = super::observe_launcher_with_pidfd(
            (input["captured"] == true).then_some(&()),
            |()| {
                calls.borrow_mut().push("WaitDescriptor");
                let errno = match reply {
                    "Observed" => return Ok(input["stopped"] == true),
                    "Unsupported" => libc::EINVAL,
                    "Gone" => libc::ECHILD,
                    "Interrupted" => libc::EINTR,
                    tag => panic!("unexpected descriptor result {tag}"),
                };
                Err(ResourceError::io(
                    "wait fixture",
                    io::Error::from_raw_os_error(errno),
                ))
            },
            |()| {
                let before_numeric =
                    reply == "Unsupported" && calls.borrow().last() == Some(&"WaitDescriptor");
                calls.borrow_mut().push("CheckDescriptor");
                let field = if before_numeric {
                    "liveBefore"
                } else {
                    "liveAfter"
                };
                if input[field] == true {
                    Ok(())
                } else {
                    Err(ResourceError::InvalidCgroupData("launcher exited".into()))
                }
            },
            || {
                calls.borrow_mut().push("WaitNumber");
                Ok(input["stopped"] == true)
            },
        );
        let outcome = match observed {
            Ok(true) => "Confirmed",
            Ok(false) => "Unstopped",
            Err(ResourceError::InvalidCgroupData(_)) => "MissingChild",
            Err(ResourceError::Io { source, .. })
                if source.raw_os_error() == Some(libc::ECHILD) =>
            {
                "MissingChild"
            }
            Err(ResourceError::Io { source, .. })
                if source.kind() == io::ErrorKind::Interrupted =>
            {
                "ReadInterrupted"
            }
            other => panic!("unexpected wait result: {other:?}"),
        };
        let expected_calls: Vec<_> = expected["calls"]
            .as_array()
            .unwrap()
            .iter()
            .map(|call| call["tag"].as_str().unwrap())
            .collect();
        assert_eq!(calls.into_inner(), expected_calls);
        assert_eq!(outcome, expected["outcome"]["tag"].as_str().unwrap());
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::wait_interrupted(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_interruptedWaitStep_0.itf.json"))]
    #[case::recheck_interrupted(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_interruptedRecheckStep_0.itf.json"))]
    #[case::still_running(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_recheckRunningStep_0.itf.json"))]
    #[case::lost_child(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_lostAfterInterruptStep_0.itf.json"))]
    #[case::deadline(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_repeatedInterruptStep_0.itf.json"))]
    #[case::running_then_stopped(include_str!("../../../../formal/quint/traces/cgroup_launcher_stop_check_runningBeforeStoppedStep_0.itf.json"))]
    fn launcher_stop_check_matches_quint(#[case] trace: &str) {
        use std::io;

        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let mode = if expected["mode"]["tag"] == "Wait" {
            super::LauncherStopCheck::Wait
        } else {
            super::LauncherStopCheck::Recheck
        };
        let mut retries = crate::quint_itf::number(&expected["initialRetries"]);
        let mut events = expected["observations"].as_array().unwrap().iter();
        let result = super::check_launcher_stop_with(
            mode,
            || match events.next().unwrap()["tag"].as_str().unwrap() {
                "Stopped" => Ok(true),
                "Running" => Ok(false),
                "Interrupted" => Err(ResourceError::io(
                    "observe fixture",
                    io::ErrorKind::Interrupted.into(),
                )),
                "Lost" => Err(ResourceError::io(
                    "observe fixture",
                    io::Error::from_raw_os_error(libc::ECHILD),
                )),
                tag => panic!("unexpected observation {tag}"),
            },
            || match retries.checked_sub(1) {
                Some(remaining) => {
                    retries = remaining;
                    true
                }
                None => false,
            },
        );
        let outcome = match result {
            Ok(()) => "Confirmed",
            Err(ResourceError::InvalidCgroupData(_)) => "StillRunning",
            Err(ResourceError::Io { source, .. }) if source.kind() == io::ErrorKind::TimedOut => {
                "TimedOut"
            }
            Err(ResourceError::Io { source, .. })
                if source.kind() == io::ErrorKind::Interrupted =>
            {
                "UnexpectedInterrupt"
            }
            Err(ResourceError::Io { source, .. })
                if source.raw_os_error() == Some(libc::ECHILD) =>
            {
                "MissingChild"
            }
            other => panic!("unexpected stop check result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"].as_str().unwrap());
        assert!(events.next().is_none());
        assert_eq!(retries, crate::quint_itf::number(&expected["remaining"]));
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::default(include_str!("../../../../formal/quint/traces/cgroup_delegated_parent_defaultStep_0.itf.json"))]
    #[case::direct(include_str!("../../../../formal/quint/traces/cgroup_delegated_parent_directStep_0.itf.json"))]
    #[case::distant(include_str!("../../../../formal/quint/traces/cgroup_delegated_parent_distantStep_0.itf.json"))]
    #[case::outside_mount(include_str!("../../../../formal/quint/traces/cgroup_delegated_parent_outsideMountStep_0.itf.json"))]
    fn cgroup_delegated_parent_selection_matches_quint(#[case] trace: &str) {
        use std::path::Path;

        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let evidence = &expected["evidence"];
        let member = Path::new("/cgroup/delegated/parent/owner");
        let mountpoint = if evidence["inMount"] == true {
            Path::new("/cgroup/delegated")
        } else {
            member
        };
        let configured = (evidence["explicit"] == true).then(|| match evidence["relation"]["tag"]
            .as_str()
            .unwrap()
        {
            "DirectParent" => member.parent().unwrap(),
            "DistantAncestor" => Path::new("/cgroup/delegated"),
            tag => panic!("unexpected parent relation {tag}"),
        });
        let result = super::select_cgroup_parent(mountpoint, member, configured);
        let choice = match result {
            Ok(path) if path == member => "Current",
            Ok(path) => {
                assert_eq!(Some(path), configured);
                "Delegated"
            }
            Err(_) => "Rejected",
        };
        assert_eq!(choice, expected["choice"]["tag"].as_str().unwrap());
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::pinned(include_str!("../../../../formal/quint/traces/cgroup_launcher_resume_pinnedStep_0.itf.json"))]
    #[case::pinned_failure(include_str!("../../../../formal/quint/traces/cgroup_launcher_resume_pinnedFailureStep_0.itf.json"))]
    #[case::unavailable_and_lost(include_str!("../../../../formal/quint/traces/cgroup_launcher_resume_noDescriptorLostStep_0.itf.json"))]
    #[case::unavailable_but_stopped(include_str!("../../../../formal/quint/traces/cgroup_launcher_resume_noDescriptorStoppedStep_0.itf.json"))]
    fn resume_launcher_uses_a_pinned_child_or_checks_its_number_again(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let current = expected["current"]["tag"].as_str().unwrap();
        let checked = Cell::new(false);
        let sent = Cell::new("Nobody");

        let result = super::resume_launcher_with(
            41,
            (input["captured"] == true).then_some(&"Launcher"),
            |descriptor| {
                if input["descriptorWorks"] == true {
                    sent.set(*descriptor);
                    Ok(())
                } else {
                    Err(std::io::Error::from_raw_os_error(libc::ESRCH))
                }
            },
            |_| {
                checked.set(true);
                if input["stoppedAtResume"] == true && current == "Launcher" {
                    Ok(())
                } else {
                    Err(ResourceError::MissingProcessId)
                }
            },
            |_| {
                sent.set(current);
                Ok(())
            },
        );

        assert_eq!(result.is_err(), expected["failed"] == true);
        assert_eq!(checked.get(), expected["rechecked"] == true);
        assert_eq!(sent.get(), expected["resumed"]["tag"].as_str().unwrap());
    }

    use super::{
        BOTH_VIOLATIONS, CgroupEventCounters, CleanupStrategy, MEMORY_VIOLATION,
        MemberSweepOutcome, PROCESS_VIOLATION, ResourceError, StartedCgroupCleanup,
        begin_cgroup_member_cleanup, classify_violations, cleanup_strategy, find_unified_mount,
        find_unified_mounts, finish_cgroup_member_cleanup, normalized_memory_limit,
        remove_cgroup_dir, resolve_unified_cgroup, run_cleanup_after_accounting, violations_since,
        wrap_launcher_argv,
    };

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::unsupported_flag(libc::EINVAL, true)]
    #[case::unavailable_syscall(libc::ENOSYS, true)]
    #[case::reaped_group(libc::ESRCH, true)]
    #[case::permission_denied(libc::EPERM, false)]
    fn optional_pidfd_group_signal_respects_the_kernel_result(
        #[case] errno: i32,
        #[case] group_result_ok: bool,
    ) {
        let result = super::cgroup_group_signal_result(
            std::path::Path::new("fixture-cgroup"),
            Err(std::io::Error::from_raw_os_error(errno)),
        );
        assert_eq!(result.is_ok(), group_result_ok);
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case::reused(include_str!("../../../../formal/quint/traces/cgroup_group_handle_stableHandleStep_0.itf.json"))]
    #[case::missing(include_str!("../../../../formal/quint/traces/cgroup_group_handle_missingHandleStep_0.itf.json"))]
    #[case::migrated(include_str!("../../../../formal/quint/traces/cgroup_group_handle_migratedStep_0.itf.json"))]
    #[case::revoked(include_str!("../../../../formal/quint/traces/cgroup_group_handle_revokedStep_0.itf.json"))]
    #[case::unsupported(include_str!("../../../../formal/quint/traces/cgroup_group_handle_unsupportedStep_0.itf.json"))]
    #[case::denied(include_str!("../../../../formal/quint/traces/cgroup_group_handle_deniedStep_0.itf.json"))]
    fn cgroup_group_fallback_uses_only_the_captured_descriptor(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let sent_to = Cell::new("NoTarget");
        let scanned = Cell::new(false);
        let cgroup = std::path::Path::new("fixture-cgroup");

        let cleanup = begin_cgroup_member_cleanup(
            (input["captured"] == true).then_some(41),
            || Ok(false),
            |pid| {
                super::signal_cgroup_group(
                    cgroup,
                    pid,
                    &"Original",
                    |_, candidate| Ok(input["member"] == true && candidate == 41),
                    &|_| Ok(()),
                    |descriptor| {
                        if input["authorized"] != true {
                            return Ok(());
                        }
                        sent_to.set(*descriptor);
                        let errno = match input["reply"]["tag"].as_str().unwrap() {
                            "Delivered" => return Ok(()),
                            "Gone" => libc::ESRCH,
                            "Unsupported" => libc::EINVAL,
                            "Denied" => libc::EPERM,
                            tag => panic!("unexpected group reply: {tag}"),
                        };
                        super::cgroup_group_signal_result(
                            cgroup,
                            Err(std::io::Error::from_raw_os_error(errno)),
                        )?;
                        Ok(())
                    },
                )
            },
            || {
                scanned.set(true);
                Ok(MemberSweepOutcome::Scanned)
            },
        );

        assert_eq!(
            sent_to.get(),
            expected["groupTarget"]["tag"].as_str().unwrap()
        );
        assert_eq!(scanned.get(), expected["scanned"] == true);
        assert_eq!(
            cleanup.unwrap().group_error.is_some(),
            expected["groupFailure"] == true
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn cgroup_probe_reports_that_hard_limits_require_linux() {
        let limits =
            hoimin_core::RunLimits::try_from(&hoimin_core::RawRunLimits::default()).unwrap();

        let capabilities = super::probe_linux_cgroup(&limits);

        assert!(
            matches!(capabilities, super::CgroupCapabilities::Unavailable(reason) if reason == "cgroup v2 hard limits require Linux")
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn linux_launcher_leaves_arguments_unhandled_on_other_platforms() {
        let actual_0 = super::run_linux_launcher_from(["hoimin", "--help"]);

        assert_eq!(actual_0, None);
    }

    #[rstest::rstest]
    #[case::missing_value(b"max")]
    #[case::empty_name(b" 1")]
    #[case::extra_field(b"max 1 extra")]
    #[case::invalid_utf8(b"max \xff")]
    #[case::invalid_number(b"max nope")]
    #[case::overflow(b"max 18446744073709551616")]
    fn cgroup_counter_parser_rejects_a_malformed_memory_event(#[case] input: &[u8]) {
        let error = super::parse_cgroup_event_counters(input, b"max 0").unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == String::from_utf8_lossy(input))
        );
    }

    #[test]
    fn cgroup_counter_parser_rejects_a_malformed_process_event() {
        let error = super::parse_cgroup_event_counters(b"max 0", b"max nope").unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "max nope")
        );
    }

    #[test]
    fn unavailable_cgroups_require_explicit_best_effort_permission() {
        let error = super::select_linux_backend(
            super::CgroupCapabilities::Unavailable("test diagnostic".into()),
            false,
        )
        .unwrap_err();

        assert!(
            matches!(error, ResourceError::BestEffortNotAllowed(message) if message == "test diagnostic")
        );
    }

    #[test]
    fn unavailable_cgroups_preserve_the_diagnostic_in_the_permitted_fallback() {
        let backend = super::select_linux_backend(
            super::CgroupCapabilities::Unavailable("test diagnostic".into()),
            true,
        )
        .unwrap();

        assert!(
            matches!(backend, super::ResourceBackend::Portable(backend) if backend.diagnostic() == Some("test diagnostic"))
        );
    }

    #[rstest::rstest]
    #[case::all_counters(
        b"max 1\noom 2\noom_kill 3\noom_group_kill 4\n",
        b"max 5\n",
        CgroupEventCounters { memory_max: 1, oom: 2, oom_kill: 3, oom_group_kill: 4, pids_max: 5 }
    )]
    #[case::missing_counters(b"", b"", CgroupEventCounters::default())]
    #[case::unknown_counters(
        b"future_memory_counter 11\n",
        b"future_process_counter 12\n",
        CgroupEventCounters::default()
    )]
    fn cgroup_counter_parser_extracts_known_values_and_defaults_missing_values(
        #[case] memory: &[u8],
        #[case] processes: &[u8],
        #[case] expected: CgroupEventCounters,
    ) {
        assert_eq!(
            super::parse_cgroup_event_counters(memory, processes).unwrap(),
            expected
        );
    }

    #[test]
    fn memory_limit_normalization_rejects_a_finite_byte_limit_overflow() {
        let error = normalized_memory_limit(u64::MAX, u64::MAX, 3).unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "finite cgroup memory limit overflowed u64")
        );
    }

    #[rstest::rstest]
    #[case::truncated(br"\04")]
    #[case::non_octal(br"\08x")]
    #[case::overflow_first_byte(br"\400")]
    #[case::overflow_last_byte(br"\777")]
    fn mount_field_parser_rejects_an_invalid_escape(#[case] input: &[u8]) {
        let error = super::unescape_mount_field(input).unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "invalid mountinfo escape")
        );
    }

    #[rstest::rstest]
    #[case::lowest(br"\000", 0)]
    #[case::highest(br"\377", 255)]
    fn mount_field_parser_accepts_the_byte_boundaries(#[case] input: &[u8], #[case] byte: u8) {
        let actual_0 = super::unescape_mount_field(input);

        assert_eq!(actual_0.unwrap(), [byte]);
    }

    #[rstest::rstest]
    #[case::root(b"1 2 3 - cgroup2 cgroup rw", "mountinfo root")]
    #[case::mountpoint(b"1 2 3 / - cgroup2 cgroup rw", "mountinfo mount point")]
    #[case::super_options(
        b"1 2 3 / /sys/fs/cgroup rw - cgroup2 cgroup",
        "mountinfo superblock options"
    )]
    fn cgroup_mount_parser_rejects_a_missing_field(#[case] input: &[u8], #[case] message: &str) {
        let error = find_unified_mounts(input).unwrap_err();

        assert!(matches!(error, ResourceError::InvalidCgroupData(actual) if actual == message));
    }

    #[rstest::rstest]
    #[case::root(br"1 2 3 /bad\04 /sys/fs/cgroup - cgroup2 cgroup rw")]
    #[case::mountpoint(br"1 2 3 / /bad\04 - cgroup2 cgroup rw")]
    fn cgroup_mount_parser_preserves_an_invalid_path_escape(#[case] input: &[u8]) {
        let error = find_unified_mounts(input).unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "invalid mountinfo escape")
        );
    }

    #[test]
    fn cgroup_mount_parser_reports_the_absence_of_a_unified_mount() {
        let error = find_unified_mount(b"1 2 3 / /tmp rw - tmpfs tmpfs rw").unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "no cgroup2 mount in /proc/self/mountinfo")
        );
    }

    #[test]
    fn first_cgroup_mount_lookup_preserves_a_malformed_mount_error() {
        let error = find_unified_mount(b"1 2 3 - cgroup2 cgroup rw").unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "mountinfo root")
        );
    }

    #[rstest::rstest]
    #[case::root("/unsafe/../root", "/", "/")]
    #[case::mountpoint("/", "/unsafe/../root", "/")]
    #[case::membership("/", "/", "/unsafe/../root")]
    fn cgroup_resolution_rejects_parent_navigation(
        #[case] root: &str,
        #[case] mountpoint: &str,
        #[case] current: &str,
    ) {
        let mount = super::UnifiedMount {
            root: PathBuf::from(root),
            mountpoint: PathBuf::from(mountpoint),
            memory_local_events: false,
            pids_local_events: false,
        };

        let error = resolve_unified_cgroup(&mount, std::path::Path::new(current)).unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "unsafe cgroup path /unsafe/../root")
        );
    }

    #[test]
    fn cgroup_resolution_rejects_membership_outside_the_mounted_root() {
        let mount = super::UnifiedMount {
            root: PathBuf::from("/delegated"),
            mountpoint: PathBuf::from("/sys/fs/cgroup"),
            memory_local_events: false,
            pids_local_events: false,
        };

        let error = resolve_unified_cgroup(&mount, std::path::Path::new("/other")).unwrap_err();

        assert!(
            matches!(error, ResourceError::InvalidCgroupData(message) if message == "current cgroup /other is outside mounted root /delegated")
        );
    }

    #[derive(Default)]
    struct CleanupSignalRecorder {
        numeric_pid_calls: Cell<usize>,
        process_group_calls: Cell<usize>,
    }

    impl CleanupSignalRecorder {
        fn signal_numeric_pids(&self) {
            self.numeric_pid_calls.set(self.numeric_pid_calls.get() + 1);
        }

        fn signal_process_group(&self, _pid: i32) {
            self.process_group_calls
                .set(self.process_group_calls.get() + 1);
        }

        fn numeric_pid_calls(&self) -> usize {
            self.numeric_pid_calls.get()
        }

        fn process_group_calls(&self) -> usize {
            self.process_group_calls.get()
        }
    }

    #[derive(Default)]
    struct KernelGroupKillRecorder {
        kill_calls: Cell<usize>,
    }

    impl KernelGroupKillRecorder {
        fn kill(&self, succeeds: bool) -> bool {
            self.kill_calls.set(self.kill_calls.get() + 1);
            succeeds
        }

        fn kill_calls(&self) -> usize {
            self.kill_calls.get()
        }
    }

    #[rstest::rstest]
    #[case::input_4_096_1(4_096)]
    #[case::input_16_384_2(16_384)]
    #[case::input_65_536_3(65_536)]
    fn memory_limit_normalization_rejects_subpage_values(
        #[case] page_size: u64,
        #[values(0, 1, 2, 3)] scenario_index: usize,
    ) {
        let requested = [0, 1, 100, page_size - 1]
            .into_iter()
            .nth(scenario_index)
            .unwrap();

        let error = normalized_memory_limit(requested, page_size, 1_000_000)
            .expect_err("subpage memory must not normalize to zero");

        let message = error.to_string();

        assert!(message.contains("--max-memory"), "{message}");
        assert!(message.contains(&requested.to_string()), "{message}");
        assert!(message.contains(&page_size.to_string()), "{message}");
    }

    #[rstest::rstest]
    #[case::input_4_096_1(4_096)]
    #[case::input_16_384_2(16_384)]
    #[case::input_65_536_3(65_536)]
    fn memory_limit_normalization_accepts_one_page_boundary(
        #[case] page_size: u64,
        #[values(0, 1, 2)] scenario_index: usize,
    ) {
        let requested = [page_size, page_size + 1, 2 * page_size - 1]
            .into_iter()
            .nth(scenario_index)
            .unwrap();

        assert_eq!(
            normalized_memory_limit(requested, page_size, 2).unwrap(),
            page_size
        );
    }

    #[rstest::rstest]
    #[case::input_1_000_000_000_4_096_999_997_440_1(1_000_000_000, 4_096, 999_997_440)]
    #[case::input_1024_1024_1024_4_096_1024_1024_1024_2(1024 * 1024 * 1024, 4_096, 1024 * 1024 * 1024)]
    #[case::input_1_000_000_000_65_536_999_948_288_3(1_000_000_000, 65_536, 999_948_288)]
    fn memory_limit_normalization_rounds_down_to_the_host_page_size(
        #[case] requested: u64,
        #[case] page_size: u64,
        #[case] expected: u64,
    ) {
        let page_counter_max_pages = 1_000_000_000;

        assert_eq!(
            normalized_memory_limit(requested, page_size, page_counter_max_pages).unwrap(),
            expected
        );
    }

    #[test]
    fn memory_limit_normalization_stays_below_the_kernel_max_sentinel() {
        assert_eq!(normalized_memory_limit(u64::MAX, 4_096, 4).unwrap(), 12_288);
    }

    #[test]
    fn memory_limit_normalization_rejects_invalid_kernel_boundaries() {
        let zero_page = normalized_memory_limit(1_000_000_000, 0, 4).unwrap_err();
        let no_finite_range = normalized_memory_limit(1_000_000_000, 4_096, 0).unwrap_err();
        let only_zero = normalized_memory_limit(1_000_000_000, 4_096, 1).unwrap_err();

        assert!(matches!(zero_page, ResourceError::InvalidCgroupData(_)));
        assert!(matches!(only_zero, ResourceError::InvalidCgroupData(_)));
        assert!(matches!(
            no_finite_range,
            ResourceError::InvalidCgroupData(_)
        ));
    }

    #[test]
    fn launcher_wrapper_preserves_native_target_arguments() {
        let original = vec![
            OsString::from("target"),
            OsString::from("space & | $() ; literal"),
        ];

        let wrapped = wrap_launcher_argv(OsString::from("hoimin"), original.clone());

        assert_eq!(wrapped[0], OsString::from("hoimin"));
        assert_eq!(
            wrapped[1],
            OsString::from("--hoimin-internal-cgroup-launch")
        );
        assert_eq!(&wrapped[2..], original);
    }

    #[test]
    fn finds_and_unescapes_the_unified_cgroup_mount() {
        let mountinfo = b"31 23 0:27 /delegated /sys/fs/cgroup\\040delegated rw,nosuid,nodev,noexec,relatime - cgroup2 cgroup rw\n";
        let mount = find_unified_mount(mountinfo).unwrap();

        assert_eq!(mount.root, std::path::PathBuf::from("/delegated"));
        assert_eq!(
            mount.mountpoint,
            std::path::PathBuf::from("/sys/fs/cgroup delegated")
        );
        assert_eq!(
            resolve_unified_cgroup(&mount, std::path::Path::new("/delegated/worker")).unwrap(),
            std::path::PathBuf::from("/sys/fs/cgroup delegated/worker")
        );
    }

    #[test]
    fn retains_all_cgroup2_mount_candidates() {
        let mountinfo = b"31 23 0:27 /other /sys/fs/other rw - cgroup2 cgroup rw\n32 23 0:28 /delegated /sys/fs/cgroup rw - cgroup2 cgroup rw\n";

        let mounts = find_unified_mounts(mountinfo).unwrap();

        assert_eq!(mounts.len(), 2);
        assert_eq!(mounts[0].root, std::path::PathBuf::from("/other"));
        assert_eq!(mounts[1].root, std::path::PathBuf::from("/delegated"));
    }

    #[rstest::rstest]
    #[case::hierarchical(include_str!("../../../../formal/quint/traces/cgroup_event_mount_hierarchicalStep_0.itf.json"))]
    #[case::memory(include_str!("../../../../formal/quint/traces/cgroup_event_mount_localMemoryStep_0.itf.json"))]
    #[case::pids(include_str!("../../../../formal/quint/traces/cgroup_event_mount_localPidsStep_0.itf.json"))]
    #[case::both(include_str!("../../../../formal/quint/traces/cgroup_event_mount_bothLocalStep_0.itf.json"))]
    fn cgroup_event_mount_admission_matches_quint(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let flags = &expected["flags"];
        let memory = flags["memoryLocal"] == true;
        let pids = flags["pidsLocal"] == true;
        let memory_option = if memory { ",memory_localevents" } else { "" };
        let pids_option = if pids { ",pids_localevents" } else { "" };
        // The mount source, VFS options, and similarly named keys are not superblock options.
        let mountinfo = format!(
            "31 23 0:27 / /sys/fs/cgroup rw,memory_localevents - \
             cgroup2 pids_localevents rw,nsdelegate,pids_localevents_suffix{memory_option}{pids_option}\n"
        );

        let mount = find_unified_mount(mountinfo.as_bytes()).unwrap();
        let result = mount.require_subtree_events();
        assert_eq!(result.is_ok(), expected["stage"]["tag"] == "Started");
        if let Err(ResourceError::InvalidCgroupData(message)) = result {
            assert_eq!(message.contains("memory_localevents"), memory);
            assert_eq!(message.contains("pids_localevents"), pids);
        }
    }

    #[rstest::rstest]
    #[case::cgroupeventcounters_memory_max_6_before_1(0)]
    #[case::cgroupeventcounters_oom_8_before_2(1)]
    #[case::cgroupeventcounters_oom_group_kill_14_before_3(2)]
    #[case::cgroupeventcounters_memory_max_6_oom_8_oom_group_kill_14_before_4(3)]
    fn pressure_counters_do_not_create_terminal_memory_evidence(#[case] scenario_index: usize) {
        let before = CgroupEventCounters {
            memory_max: 5,
            oom: 7,
            oom_kill: 11,
            oom_group_kill: 13,
            pids_max: 17,
        };
        let observations = [
            CgroupEventCounters {
                memory_max: 6,
                ..before
            },
            CgroupEventCounters { oom: 8, ..before },
            CgroupEventCounters {
                oom_group_kill: 14,
                ..before
            },
            CgroupEventCounters {
                memory_max: 6,
                oom: 8,
                oom_group_kill: 14,
                ..before
            },
        ];

        let after = observations.into_iter().nth(scenario_index).unwrap();

        assert_eq!(violations_since(before, after), 0);
    }

    #[test]
    fn terminal_event_deltas_use_strict_monotonic_increases() {
        let before = CgroupEventCounters {
            memory_max: 5,
            oom: 7,
            oom_kill: 11,
            oom_group_kill: 13,
            pids_max: 17,
        };

        assert_eq!(violations_since(before, before), 0);
        assert_eq!(
            violations_since(
                before,
                CgroupEventCounters {
                    oom_kill: 12,
                    ..before
                }
            ),
            MEMORY_VIOLATION,
        );
        assert_eq!(
            violations_since(
                before,
                CgroupEventCounters {
                    pids_max: 18,
                    ..before
                }
            ),
            PROCESS_VIOLATION,
        );
        assert_eq!(
            violations_since(
                before,
                CgroupEventCounters {
                    oom_kill: 12,
                    pids_max: 18,
                    ..before
                }
            ),
            BOTH_VIOLATIONS,
        );
        assert_eq!(
            violations_since(
                before,
                CgroupEventCounters {
                    oom_kill: 10,
                    pids_max: 18,
                    ..before
                }
            ),
            PROCESS_VIOLATION,
        );
        assert_eq!(
            violations_since(
                before,
                CgroupEventCounters {
                    oom_kill: 12,
                    pids_max: 16,
                    ..before
                }
            ),
            MEMORY_VIOLATION,
        );
    }

    #[rstest::rstest]
    #[case::value_0_1(0)]
    #[case::memory_violation_2(1)]
    #[case::process_violation_3(2)]
    #[case::both_violations_4(3)]
    #[case::value_4_5(4)]
    #[case::value_4_memory_violation_6(5)]
    #[case::value_4_process_violation_7(6)]
    #[case::value_4_both_violations_8(7)]
    fn known_violation_bits_map_with_memory_precedence(#[case] scenario_index: usize) {
        let incoming = ProcessTermination::Exit(7);

        let (bits, expected) = [
            (0, incoming),
            (MEMORY_VIOLATION, ProcessTermination::OutOfMemory),
            (PROCESS_VIOLATION, ProcessTermination::ProcessLimit),
            (BOTH_VIOLATIONS, ProcessTermination::OutOfMemory),
            (4, incoming),
            (4 | MEMORY_VIOLATION, ProcessTermination::OutOfMemory),
            (4 | PROCESS_VIOLATION, ProcessTermination::ProcessLimit),
            (4 | BOTH_VIOLATIONS, ProcessTermination::OutOfMemory),
        ]
        .into_iter()
        .nth(scenario_index)
        .unwrap();

        assert_eq!(classify_violations(incoming, bits), expected);
    }

    #[test]
    fn cgroup_removal_failure_is_typed_and_retryable() {
        let parent = tempfile::tempdir().unwrap();
        let cgroup = parent.path().join("run-cgroup");
        std::fs::create_dir(&cgroup).unwrap();
        let obstruction = cgroup.join("still-populated");
        std::fs::write(&obstruction, b"pid").unwrap();

        let error = remove_cgroup_dir(&cgroup).unwrap_err();

        assert!(matches!(error, ResourceError::CgroupCleanup { .. }));
        assert!(cgroup.exists());

        std::fs::remove_file(obstruction).unwrap();
        remove_cgroup_dir(&cgroup).unwrap();
        assert!(!cgroup.exists());
    }

    #[rstest::rstest]
    #[case::kernel_without_root(true, None, 0, 0, CleanupStrategy::KernelRecursiveKill)]
    #[case::kernel_with_root(true, Some(41), 0, 0, CleanupStrategy::KernelRecursiveKill)]
    #[case::membership_fallback(false, None, 2, 0, CleanupStrategy::VerifiedMembershipPidLoop)]
    #[case::live_group_fallback(
        false,
        Some(41),
        2,
        1,
        CleanupStrategy::VerifiedLiveGroupThenMembershipPidLoop
    )]
    fn cgroup_member_cleanup_uses_only_the_selected_signaling_strategy(
        #[case] kernel_succeeds: bool,
        #[case] live_root: Option<i32>,
        #[case] numeric_calls: usize,
        #[case] group_calls: usize,
        #[case] expected_strategy: CleanupStrategy,
    ) {
        let signals = CleanupSignalRecorder::default();
        let kernel_group = KernelGroupKillRecorder::default();
        let emptiness_checks = Cell::new(0);
        let signaled_group = Cell::new(None);

        let started = begin_cgroup_member_cleanup(
            live_root,
            || Ok(kernel_group.kill(kernel_succeeds)),
            |pid| {
                signaled_group.set(Some(pid));
                signals.signal_process_group(pid);
                Ok(())
            },
            || {
                signals.signal_numeric_pids();
                Ok(MemberSweepOutcome::Scanned)
            },
        )
        .unwrap();
        assert_eq!(started.strategy, expected_strategy);
        finish_cgroup_member_cleanup(
            started,
            || {
                signals.signal_numeric_pids();
                Ok(MemberSweepOutcome::Scanned)
            },
            || {
                let check = emptiness_checks.get();
                emptiness_checks.set(check + 1);
                Ok(check > 0)
            },
            || Ok(()),
        )
        .unwrap();

        assert_eq!(signaled_group.get(), live_root.filter(|_| group_calls > 0));
        assert_eq!(signals.numeric_pid_calls(), numeric_calls);
        assert_eq!(signals.process_group_calls(), group_calls);
        assert_eq!(kernel_group.kill_calls(), 1);
        assert_eq!(emptiness_checks.get(), 2);
    }

    #[rstest::rstest]
    #[case::without_live_root(false, CleanupStrategy::VerifiedMembershipPidLoop)]
    #[case::with_live_root(true, CleanupStrategy::VerifiedLiveGroupThenMembershipPidLoop)]
    fn failed_kernel_kill_uses_only_verified_fallbacks(
        #[case] has_live_root: bool,
        #[case] expected: CleanupStrategy,
    ) {
        let actual_0 = cleanup_strategy(false, has_live_root);

        assert_eq!(actual_0, expected);
    }

    #[rstest::rstest]
    #[case::group_failure(Err("group"), Ok(()), Ok(()), 1)]
    #[case::membership_failure(Ok(()), Err("membership"), Err("invalid cgroup event data: membership"), 1)]
    #[case::both_fail(
        Err("group"),
        Err("membership"),
        Err(
            "cgroup operation failed: invalid cgroup event data: group; cleanup also failed: invalid cgroup event data: membership"
        ),
        1
    )]
    #[case::success(Ok(()), Ok(()), Ok(()), 1)]
    fn cgroup_member_cleanup_preserves_both_signal_errors(
        #[case] group_result: Result<(), &str>,
        #[case] numeric_result: Result<(), &str>,
        #[case] expected: Result<(), &str>,
        #[case] numeric_calls: usize,
    ) {
        let calls = Cell::new(0);

        let result = begin_cgroup_member_cleanup(
            Some(41),
            || Ok(false),
            |_| {
                group_result
                    .map_err(|message| ResourceError::InvalidCgroupData(message.into()).into())
            },
            || {
                calls.set(calls.get() + 1);
                numeric_result
                    .map(|()| MemberSweepOutcome::Scanned)
                    .map_err(|message| ResourceError::InvalidCgroupData(message.into()))
            },
        );
        let actual_1 = calls.get();

        assert_eq!(
            result.map(|_| ()).map_err(|error| error.to_string()),
            expected.map_err(str::to_owned)
        );
        assert_eq!(actual_1, numeric_calls);
    }

    #[test]
    fn expired_group_admission_does_not_enter_member_fallback() {
        let path = std::path::PathBuf::from("fixture-cgroup");
        let result = begin_cgroup_member_cleanup(
            Some(41),
            || Ok(false),
            |_| {
                Err(super::CgroupPopulationError::Deadline(
                    ResourceError::CgroupCleanup {
                        path: path.clone(),
                        source: std::io::ErrorKind::TimedOut.into(),
                    },
                ))
            },
            || panic!("an expired group phase must not enter the member fallback"),
        );
        assert!(
            matches!(result, Err(ResourceError::CgroupCleanup { path: timed_out, source })
            if timed_out == path && source.kind() == std::io::ErrorKind::TimedOut)
        );
    }

    #[rstest::rstest]
    #[case::tree_error(Err("tree"), Ok(()), Ok(()), Err("invalid cgroup event data: tree"), (1, 0, 0))]
    #[case::signal_error(Ok(()), Err("signal"), Ok(()), Err("invalid cgroup event data: signal"), (1, 1, 0))]
    #[case::wait_error(Ok(()), Ok(()), Err("wait"), Err("invalid cgroup event data: wait"), (1, 1, 1))]
    #[case::success(Ok(()), Ok(()), Ok(()), Ok(()), (2, 1, 1))]
    fn cgroup_cleanup_wait_preserves_the_first_failure(
        #[case] tree_result: Result<(), &str>,
        #[case] signal_result: Result<(), &str>,
        #[case] wait_result: Result<(), &str>,
        #[case] expected: Result<(), &str>,
        #[case] expected_calls: (usize, usize, usize),
    ) {
        let tree_calls = Cell::new(0);
        let signal_calls = Cell::new(0);
        let wait_calls = Cell::new(0);

        let result = finish_cgroup_member_cleanup(
            StartedCgroupCleanup {
                strategy: CleanupStrategy::VerifiedMembershipPidLoop,
                group_error: None,
                confirmed_empty: false,
            },
            || {
                signal_calls.set(signal_calls.get() + 1);
                signal_result
                    .map(|()| MemberSweepOutcome::Scanned)
                    .map_err(|message| ResourceError::InvalidCgroupData(message.into()))
            },
            || {
                tree_calls.set(tree_calls.get() + 1);
                tree_result
                    .map(|()| tree_calls.get() > 1)
                    .map_err(|message| ResourceError::InvalidCgroupData(message.into()))
            },
            || {
                wait_calls.set(wait_calls.get() + 1);
                wait_result.map_err(|message| ResourceError::InvalidCgroupData(message.into()))
            },
        );
        let actual_1 = (tree_calls.get(), signal_calls.get(), wait_calls.get());

        assert_eq!(
            result.map_err(|error| error.to_string()),
            expected.map_err(str::to_owned)
        );
        assert_eq!(actual_1, expected_calls);
    }

    #[test]
    fn accounting_failure_does_not_skip_cleanup() {
        let mut cleaned = false;
        let accounting = ResourceError::InvalidCgroupData("events unavailable".into());

        let error = run_cleanup_after_accounting(Some(accounting), || {
            cleaned = true;
            Ok(())
        })
        .unwrap_err();

        assert!(cleaned);
        assert!(matches!(error, ResourceError::InvalidCgroupData(_)));
    }

    #[rstest::rstest]
    #[case::success(Ok(()))]
    #[case::failure(Err("cleanup"))]
    fn cleanup_without_an_accounting_error_preserves_its_outcome(
        #[case] outcome: Result<(), &str>,
    ) {
        let called = Cell::new(false);

        let result = run_cleanup_after_accounting(None, || {
            called.set(true);
            outcome.map_err(|message| ResourceError::InvalidCgroupData(message.into()))
        });
        let actual_0 = called.get();

        assert!(actual_0);
        assert_eq!(
            result.map_err(|error| error.to_string()),
            outcome.map_err(|message| format!("invalid cgroup event data: {message}"))
        );
    }

    #[test]
    fn removing_an_absent_cgroup_is_idempotent() {
        let parent = tempfile::tempdir().unwrap();
        let cgroup = parent.path().join("absent");
        remove_cgroup_dir(&cgroup).unwrap();

        let actual_0 = std::fs::read_dir(parent.path());

        assert_eq!(actual_0.unwrap().count(), 0);
    }

    #[test]
    fn accounting_and_cleanup_failures_are_combined() {
        let accounting = ResourceError::InvalidCgroupData("events unavailable".into());
        let cleanup = ResourceError::CgroupCleanup {
            path: std::path::PathBuf::from("run"),
            source: std::io::Error::other("still populated"),
        };

        let error = run_cleanup_after_accounting(Some(accounting), || Err(cleanup)).unwrap_err();

        assert!(matches!(
            error,
            ResourceError::CgroupAccountingAndCleanup { .. }
        ));
    }
}
