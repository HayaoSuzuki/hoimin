use std::sync::Arc;

use hoimin_core::{ProcessLimits, ProcessTermination};
use proptest::prelude::*;
use tokio::process::Command;
use uuid::Uuid;
use windows_sys::Win32::System::IO::PostQueuedCompletionStatus;
use windows_sys::Win32::System::SystemServices::{
    JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS, JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT,
    JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO, JOB_OBJECT_MSG_EXIT_PROCESS,
    JOB_OBJECT_MSG_JOB_MEMORY_LIMIT, JOB_OBJECT_MSG_NEW_PROCESS,
};

use super::super::{OwnedHandle, WindowsSupervisor};
use super::{
    ActiveRoot, FixtureProcessHandle, RunState, WindowsBackend, record_notification,
    root_notification_consumed,
};
use crate::resource::windows_notifications::{DrainStop, MAX_NOTIFICATION_READS};
use crate::resource::{ProcessSupervisor, ResourceError};

fn root(id: u128, pid: u32) -> ActiveRoot {
    ActiveRoot::new(Uuid::from_u128(id), pid, None)
}

#[rstest::rstest]
#[case::job_object_msg_exit_process_1(0)]
#[case::job_object_msg_abnormal_exit_process_2(1)]
fn exit_notification_completes_only_its_root(#[case] scenario_index: usize) {
    let message = [
        JOB_OBJECT_MSG_EXIT_PROCESS,
        JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS,
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    let mut state = RunState {
        active: vec![root(1, 101), root(2, 102)],
        ..RunState::default()
    };

    record_notification(&mut state, message, 101, false);

    assert!(root_notification_consumed(&state, Uuid::from_u128(1)));
    assert!(!root_notification_consumed(&state, Uuid::from_u128(2)));
    assert_eq!(
        state.active.iter().map(|root| root.id).collect::<Vec<_>>(),
        vec![Uuid::from_u128(2)]
    );
}

#[rstest::rstest]
#[case::active_root(false, &[Uuid::from_u128(1)], false)]
#[case::empty_job(true, &[], true)]
fn active_process_zero_requires_empty_job_before_completing_roots(
    #[case] job_is_empty: bool,
    #[case] expected_active: &[Uuid],
    #[case] expected_complete: bool,
) {
    let mut state = RunState {
        active: vec![root(1, 101)],
        ..RunState::default()
    };

    record_notification(
        &mut state,
        JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO,
        0,
        job_is_empty,
    );

    assert_eq!(
        state.active.iter().map(|root| root.id).collect::<Vec<_>>(),
        expected_active
    );
    assert_eq!(
        root_notification_consumed(&state, Uuid::from_u128(1)),
        expected_complete
    );
}

#[rstest::rstest]
#[case::job_object_msg_job_memory_limit_1(0)]
#[case::job_object_msg_active_process_limit_2(1)]
fn run_wide_limit_notifications_preserve_root_registry(#[case] scenario_index: usize) {
    let message = [
        JOB_OBJECT_MSG_JOB_MEMORY_LIMIT,
        JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT,
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    let mut state = RunState {
        active: vec![root(1, 101), root(2, 102)],
        ..RunState::default()
    };

    record_notification(&mut state, message, 101, false);

    assert_eq!(
        state
            .active
            .iter()
            .map(|root| (root.id, root.pid))
            .collect::<Vec<_>>(),
        vec![(Uuid::from_u128(1), 101), (Uuid::from_u128(2), 102)]
    );
    assert!(!root_notification_consumed(&state, Uuid::from_u128(1)));
    assert!(!root_notification_consumed(&state, Uuid::from_u128(2)));
    assert!(root_notification_consumed(&state, Uuid::from_u128(3)));
}

#[rstest::rstest]
#[case::vec_1(0)]
#[case::vec_2(1)]
#[case::vec_job_object_msg_active_process_limit_3(2)]
#[case::vec_job_object_msg_job_memory_limit_4(3)]
#[case::vec_job_object_msg_active_process_limit_job_object_msg_job_memory_5(4)]
#[case::vec_job_object_msg_job_memory_limit_job_object_msg_active_process_6(5)]
fn nested_limit_notifications_choose_memory_before_process_limit(#[case] scenario_index: usize) {
    let (messages, input, expected) = [
        (
            vec![],
            ProcessTermination::Exit(7),
            ProcessTermination::Exit(7),
        ),
        (
            vec![],
            ProcessTermination::Timeout,
            ProcessTermination::Timeout,
        ),
        (
            vec![JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT],
            ProcessTermination::Exit(7),
            ProcessTermination::ProcessLimit,
        ),
        (
            vec![JOB_OBJECT_MSG_JOB_MEMORY_LIMIT],
            ProcessTermination::Exit(7),
            ProcessTermination::OutOfMemory,
        ),
        (
            vec![
                JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT,
                JOB_OBJECT_MSG_JOB_MEMORY_LIMIT,
            ],
            ProcessTermination::Exit(7),
            ProcessTermination::OutOfMemory,
        ),
        (
            vec![
                JOB_OBJECT_MSG_JOB_MEMORY_LIMIT,
                JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT,
            ],
            ProcessTermination::Exit(7),
            ProcessTermination::OutOfMemory,
        ),
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    let supervisor = notification_supervisor();
    for message in messages {
        post_notice(&supervisor.completion_port, message, 0);
    }

    let actual = supervisor.classify_root_notification(input).unwrap();

    assert_eq!(actual, expected);
}

#[cfg(target_pointer_width = "64")]
#[test]
fn malformed_nested_notification_is_a_classification_error() {
    let supervisor = notification_supervisor();
    let port = &supervisor.completion_port;
    post_notice(port, JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT, 0);
    let invalid_pid = usize::try_from(u64::from(u32::MAX) + 1).unwrap();
    post_notice(port, JOB_OBJECT_MSG_JOB_MEMORY_LIMIT, invalid_pid);

    assert!(matches!(
        supervisor.classify_root_notification(ProcessTermination::Exit(7)),
        Err(ResourceError::InvalidLimit(
            "Job Object notification process id"
        ))
    ));
}

#[test]
fn busy_root_port_returns_error_without_consuming_later_notices() {
    let supervisor = notification_supervisor();
    let port = &supervisor.completion_port;
    for _ in 0..MAX_NOTIFICATION_READS {
        post_notice(port, JOB_OBJECT_MSG_NEW_PROCESS, 0);
    }
    post_notice(port, JOB_OBJECT_MSG_JOB_MEMORY_LIMIT, 0);

    assert!(matches!(
        supervisor.classify_root_notification(ProcessTermination::Exit(7)),
        Err(ResourceError::Io { source, .. }) if source.kind() == std::io::ErrorKind::TimedOut
    ));
    assert_eq!(
        supervisor
            .classify_root_notification(ProcessTermination::Exit(7))
            .unwrap(),
        ProcessTermination::OutOfMemory
    );
}

#[test]
fn busy_registry_port_preserves_exit_for_the_next_batch() {
    let backend = WindowsBackend::new().unwrap();
    let port = &backend.inner.completion_port;
    let mut child = std::process::Command::new("cmd.exe")
        .args(["/D", "/C", "exit 0"])
        .spawn()
        .unwrap();
    let pid = child.id();
    let process = Arc::new(FixtureProcessHandle::open(pid).0);
    child.wait().unwrap();
    for _ in 0..MAX_NOTIFICATION_READS {
        post_notice(port, JOB_OBJECT_MSG_NEW_PROCESS, 0);
    }
    post_notice(
        port,
        JOB_OBJECT_MSG_EXIT_PROCESS,
        usize::try_from(pid).unwrap(),
    );
    let mut state = RunState {
        active: vec![ActiveRoot::new(Uuid::from_u128(1), pid, Some(process))],
        ..RunState::default()
    };
    let root_id = state.active[0].id;

    assert!(matches!(
        backend.inner.drain_pending(&mut state).unwrap(),
        DrainStop::Limit
    ));
    assert!(!root_notification_consumed(&state, root_id));
    assert!(matches!(
        backend.inner.drain_pending(&mut state).unwrap(),
        DrainStop::Empty
    ));
    assert!(root_notification_consumed(&state, root_id));
}

#[test]
fn busy_registry_port_defers_preparation_until_a_later_attempt() {
    let backend = WindowsBackend::new().unwrap();
    let mut command = Command::new("cmd.exe");
    for _ in 0..MAX_NOTIFICATION_READS {
        post_notice(
            &backend.inner.completion_port,
            JOB_OBJECT_MSG_NEW_PROCESS,
            0,
        );
    }

    assert!(matches!(
        backend.prepare(&mut command, notification_limits()),
        Err(ResourceError::Io { source, .. }) if source.kind() == std::io::ErrorKind::TimedOut
    ));
    assert!(backend.prepare(&mut command, notification_limits()).is_ok());
}

fn notification_limits() -> ProcessLimits {
    ProcessLimits {
        timeout: std::time::Duration::from_secs(1),
        max_memory_bytes: 256 * 1024 * 1024,
        max_processes: 8,
        max_output_bytes: 64,
    }
}

fn notification_supervisor() -> WindowsSupervisor {
    let backend = WindowsBackend::new().unwrap();
    let mut command = Command::new("cmd.exe");
    let ProcessSupervisor::Windows(supervisor) = backend
        .prepare(&mut command, notification_limits())
        .unwrap()
    else {
        panic!("Windows supervisor required");
    };
    supervisor
}

fn post_notice(port: &OwnedHandle, message: u32, pid: usize) {
    // SAFETY: the port is live. The queue treats the PID as an opaque value.
    let posted = unsafe {
        PostQueuedCompletionStatus(port.raw(), message, 0, std::ptr::without_provenance(pid))
    };
    assert_ne!(posted, 0);
}

proptest! {
    #[test]
    fn delayed_exit_sequences_preserve_pid_generation_order(
        messages in prop::collection::vec(prop::sample::select(vec![
            JOB_OBJECT_MSG_EXIT_PROCESS,
            JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS,
            JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO,
            JOB_OBJECT_MSG_JOB_MEMORY_LIMIT,
            JOB_OBJECT_MSG_ACTIVE_PROCESS_LIMIT,
        ]), 0..32),
    ) {
        let mut state = RunState {
            active: vec![root(1, 101), root(2, 101), root(3, 102)],
            ..RunState::default()
        };
        let exit_count = messages.iter().filter(|&&message|
            message == JOB_OBJECT_MSG_EXIT_PROCESS || message == JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS
        ).count();
        let expected_active = [Uuid::from_u128(1), Uuid::from_u128(2), Uuid::from_u128(3)]
            .into_iter().skip(exit_count.min(2)).collect::<Vec<_>>();
        let expected_complete = [exit_count >= 1, exit_count >= 2, false];

        for message in messages {
            record_notification(&mut state, message, 101, false);
        }

        prop_assert_eq!(state.active.iter().map(|root| root.id).collect::<Vec<_>>(), expected_active);
        for (id, expected) in [1, 2, 3].into_iter().zip(expected_complete) {
            prop_assert_eq!(root_notification_consumed(&state, Uuid::from_u128(id)), expected);
        }
    }
}
