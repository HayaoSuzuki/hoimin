use std::io;

use hoimin_core::ProcessTermination;

use super::ResourceError;

pub(super) const MAX_NOTIFICATION_READS: usize = 4096;

#[derive(Debug, Default, Eq, PartialEq)]
pub(super) enum RunJobClose {
    #[default]
    Open,
    PendingTermination,
    TerminationRequested,
}

impl RunJobClose {
    pub(super) fn ensure_open(&self) -> Result<(), ResourceError> {
        match self {
            Self::Open => Ok(()),
            Self::PendingTermination | Self::TerminationRequested => Err(ResourceError::RunClosed),
        }
    }

    pub(super) fn request(
        &mut self,
        terminate: impl FnOnce() -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        if *self == Self::TerminationRequested {
            return Ok(());
        }
        *self = Self::PendingTermination;
        terminate()?;
        *self = Self::TerminationRequested;
        Ok(())
    }
}

#[derive(Debug, Default)]
pub(super) struct RootJobTermination {
    requested: bool,
}

impl RootJobTermination {
    pub(super) fn terminate(
        &mut self,
        request: impl FnOnce() -> Result<(), ResourceError>,
        active_process_count: impl FnOnce() -> Result<u32, ResourceError>,
    ) -> Result<bool, ResourceError> {
        if !self.requested {
            request()?;
            self.requested = true;
        }
        root_job_is_quiescent(active_process_count())
    }
}

pub(super) fn root_job_is_quiescent(
    active_process_count: Result<u32, ResourceError>,
) -> Result<bool, ResourceError> {
    active_process_count.map(|active| active == 0)
}

pub(super) fn decode_active_process_count(
    reply: io::Result<u32>,
    field_end: u32,
    buffer_size: u32,
    read_count: impl FnOnce() -> u32,
) -> Result<u32, ResourceError> {
    let operation = "query active Job Object process count";
    let written = reply.map_err(|error| ResourceError::io(operation, error))?;
    if !(field_end..=buffer_size).contains(&written) {
        return Err(ResourceError::io(
            operation,
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "job accounting returned {written} bytes, expected {field_end} to {buffer_size}"
                ),
            ),
        ));
    }
    Ok(read_count())
}

#[derive(Debug)]
pub(super) enum DrainStop {
    Empty,
    Limit,
}

impl DrainStop {
    pub(super) fn require_empty(self, operation: &'static str) -> Result<(), ResourceError> {
        match self {
            Self::Empty => Ok(()),
            Self::Limit => Err(ResourceError::io(
                operation,
                io::Error::new(
                    io::ErrorKind::TimedOut,
                    "notification read limit reached before the queue became empty",
                ),
            )),
        }
    }
}

pub(super) fn drain<Packet>(
    max_reads: usize,
    mut next: impl FnMut() -> Result<Option<Packet>, ResourceError>,
    mut handle: impl FnMut(Packet) -> Result<(), ResourceError>,
) -> Result<DrainStop, ResourceError> {
    for _ in 0..max_reads {
        let Some(packet) = next()? else {
            return Ok(DrainStop::Empty);
        };
        handle(packet)?;
    }
    Ok(DrainStop::Limit)
}

pub(super) struct RootExitObservation {
    pub(super) recorded: bool,
    pub(super) drain: Result<DrainStop, ResourceError>,
}

pub(super) enum RootExitStart<Handle> {
    Confirmed,
    Probe {
        handle: Handle,
        error: ResourceError,
    },
    Wait(Handle),
}

impl RootExitObservation {
    pub(super) fn prepare_wait<Handle>(
        self,
        retain: impl FnOnce() -> Option<Handle>,
    ) -> Result<RootExitStart<Handle>, ResourceError> {
        if self.recorded {
            return Ok(RootExitStart::Confirmed);
        }
        let handle = retain();
        match (self.drain, handle) {
            (Ok(_), Some(handle)) => Ok(RootExitStart::Wait(handle)),
            (Err(error), Some(handle)) => Ok(RootExitStart::Probe { handle, error }),
            (Err(error), None) => Err(error),
            (Ok(_), None) => Err(ResourceError::io(
                "retain root process exit handle",
                io::Error::other("registered root has no process exit handle"),
            )),
        }
    }
}

pub(super) fn wait_for_root_exit<Handle>(
    start: impl FnOnce() -> Result<RootExitStart<Handle>, ResourceError>,
    probe: impl FnOnce(&Handle) -> Result<bool, ResourceError>,
    wait: impl FnOnce(&Handle) -> Result<bool, ResourceError>,
    observe_again: impl FnOnce() -> RootExitObservation,
) -> Result<(), ResourceError> {
    let handle = match start()? {
        RootExitStart::Confirmed => return Ok(()),
        RootExitStart::Probe { handle, error } => {
            // The run-wide port can fail independently of this root's process.
            return if matches!(probe(&handle), Ok(true)) {
                Ok(())
            } else {
                Err(error)
            };
        }
        RootExitStart::Wait(handle) => handle,
    };
    let waited = wait(&handle);
    let observation = observe_again();
    // Only the registry observer can release the registration, even if the handle is signaled.
    if observation.recorded || matches!(waited, Ok(true)) {
        return Ok(());
    }
    waited?;
    observation.drain?;
    Err(ResourceError::io(
        "wait for Job Object exit notification",
        io::Error::new(io::ErrorKind::TimedOut, "root exit notification timed out"),
    ))
}

pub(super) enum JobNotice {
    MemoryLimit,
    ProcessLimit,
    Other,
}

pub(super) fn classify(
    original: ProcessTermination,
    max_reads: usize,
    next_notice: impl FnMut() -> Result<Option<JobNotice>, ResourceError>,
) -> Result<ProcessTermination, ResourceError> {
    let mut memory_limit = false;
    let mut process_limit = false;
    drain(max_reads, next_notice, |notice| {
        match notice {
            JobNotice::MemoryLimit => memory_limit = true,
            JobNotice::ProcessLimit => process_limit = true,
            JobNotice::Other => (),
        }
        Ok(())
    })?
    .require_empty("classify Job Object notifications")?;
    Ok(if memory_limit {
        ProcessTermination::OutOfMemory
    } else if process_limit {
        ProcessTermination::ProcessLimit
    } else {
        original
    })
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::io;

    use hoimin_core::ProcessTermination;

    use crate::quint_itf::{number, states};

    use super::{
        DrainStop, JobNotice, MAX_NOTIFICATION_READS, ResourceError, RootExitObservation,
        RootJobTermination, RunJobClose, classify, decode_active_process_count, drain,
        root_job_is_quiescent, wait_for_root_exit,
    };

    #[rstest::rstest]
    #[case::fail_and_retry(include_str!("../../../../formal/quint/traces/windows_run_close_failAndRetryStep_0.itf.json"))]
    #[case::idempotent(include_str!("../../../../formal/quint/traces/windows_run_close_idempotentStep_0.itf.json"))]
    #[case::prepared_before_close(include_str!("../../../../formal/quint/traces/windows_run_close_preparedBeforeCloseStep_0.itf.json"))]
    #[case::repeated_failure(include_str!("../../../../formal/quint/traces/windows_run_close_repeatedFailureStep_0.itf.json"))]
    fn windows_run_close_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let commands = history.last().unwrap()["s"]["history"].as_array().unwrap();
        let mut close = RunJobClose::default();
        let mut prepared = false;
        let mut launches = 0;
        let mut requests = 0;
        for (command, state) in commands.iter().zip(&history[1..]) {
            let command = command["tag"].as_str().unwrap();
            let expected = &state["s"];
            let outcome = match command {
                "Prepare" | "Attach"
                    if matches!(close.ensure_open(), Err(ResourceError::RunClosed)) =>
                {
                    "Rejected"
                }
                "Prepare" => {
                    prepared = true;
                    "Prepared"
                }
                "Attach" if prepared => {
                    prepared = false;
                    launches += 1;
                    "Attached"
                }
                "Attach" => "NotPrepared",
                "FailClose" | "SucceedClose" => match close.request(|| {
                    requests += 1;
                    if command == "FailClose" {
                        Err(ResourceError::io(
                            "terminate run-wide process job",
                            io::Error::from_raw_os_error(5),
                        ))
                    } else {
                        Ok(())
                    }
                }) {
                    Ok(()) => "Requested",
                    Err(ResourceError::Io { operation, source }) => {
                        assert_eq!(operation, "terminate run-wide process job");
                        assert_eq!(source.raw_os_error(), Some(5));
                        "Failed"
                    }
                    other => panic!("unexpected close outcome: {other:?}"),
                },
                unknown => panic!("unknown run close command {unknown}"),
            };
            let phase = match close {
                RunJobClose::Open => "Open",
                RunJobClose::PendingTermination => "PendingTermination",
                RunJobClose::TerminationRequested => "TerminationRequested",
            };
            assert_eq!(phase, expected["phase"]["tag"]);
            assert_eq!(outcome, expected["last"]["tag"]);
            assert_eq!(prepared, expected["prepared"] == true);
            assert_eq!(launches, number(&expected["launches"]));
            assert_eq!(requests, number(&expected["requests"]));
        }
    }

    #[rstest::rstest]
    #[case::failed_request_retry(include_str!("../../../../formal/quint/traces/windows_root_job_termination_failedRequestRetryStep_0.itf.json"))]
    #[case::failed_query_retry(include_str!("../../../../formal/quint/traces/windows_root_job_termination_failedQueryRetryStep_0.itf.json"))]
    #[case::fresh_count(include_str!("../../../../formal/quint/traces/windows_root_job_termination_freshCountStep_0.itf.json"))]
    #[case::refresh(include_str!("../../../../formal/quint/traces/windows_root_job_termination_refreshStep_0.itf.json"))]
    #[case::seed_0(include_str!("../../../../formal/quint/traces/windows_root_job_termination_0.itf.json"))]
    #[case::seed_1(include_str!("../../../../formal/quint/traces/windows_root_job_termination_1.itf.json"))]
    #[case::seed_2(include_str!("../../../../formal/quint/traces/windows_root_job_termination_2.itf.json"))]
    #[case::seed_3(include_str!("../../../../formal/quint/traces/windows_root_job_termination_3.itf.json"))]
    fn windows_root_job_termination_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let final_state = &history.last().unwrap()["s"];
        let commands = final_state["history"].as_array().unwrap();
        let (expected_steps, stutter) = history[1..].split_at(commands.len());
        assert!(stutter.iter().all(|state| &state["s"] == final_state));
        let mut termination = RootJobTermination::default();
        let mut attempts = 0;
        let mut accepted = 0;
        let mut queries = 0;
        for (command, state) in commands.iter().zip(expected_steps) {
            let (request_accepted, reply) = match command["tag"].as_str().unwrap() {
                "Terminate" => (
                    Some(command["value"]["accepted"].as_bool().unwrap()),
                    &command["value"]["reply"],
                ),
                "Refresh" => (None, &command["value"]),
                unknown => panic!("unknown root job command {unknown}"),
            };
            let query_started = Cell::new(false);
            let mut read_count = || {
                query_started.set(true);
                queries += 1;
                match reply["tag"].as_str().unwrap() {
                    "Empty" => Ok(0),
                    "Live" => Ok(3),
                    "QueryFailed" => Err(ResourceError::io(
                        "query active Job Object process count",
                        io::Error::from_raw_os_error(6),
                    )),
                    unknown => panic!("unknown root job accounting reply {unknown}"),
                }
            };
            let result = if let Some(request_accepted) = request_accepted {
                termination.terminate(
                    || {
                        assert!(!query_started.get());
                        attempts += 1;
                        if request_accepted {
                            accepted += 1;
                            Ok(())
                        } else {
                            Err(ResourceError::io(
                                "terminate nested root process job",
                                io::Error::from_raw_os_error(5),
                            ))
                        }
                    },
                    read_count,
                )
            } else {
                root_job_is_quiescent(read_count())
            };
            let outcome = match result {
                Ok(true) => "Quiescent",
                Ok(false) => "StillLive",
                Err(ResourceError::Io { operation, source }) => match operation {
                    "terminate nested root process job" => {
                        assert_eq!(source.raw_os_error(), Some(5));
                        "RequestError"
                    }
                    "query active Job Object process count" => {
                        assert_eq!(source.raw_os_error(), Some(6));
                        "QueryError"
                    }
                    unknown => panic!("unexpected operation {unknown}"),
                },
                other => panic!("unexpected termination outcome: {other:?}"),
            };
            let expected = &state["s"];
            assert_eq!(outcome, expected["outcome"]["tag"]);
            assert_eq!(termination.requested, expected["requested"] == true);
            assert_eq!(attempts, number(&expected["attempts"]));
            assert_eq!(accepted, number(&expected["accepted"]));
            assert_eq!(queries, number(&expected["queries"]));
            assert_eq!(query_started.get(), expected["queried"] == true);
        }
    }

    #[rstest::rstest]
    #[case::registry_empty(include_str!("../../../../formal/quint/traces/windows_job_accounting_registryEmptyStep_0.itf.json"))]
    #[case::cleanup_empty(include_str!("../../../../formal/quint/traces/windows_job_accounting_cleanupEmptyStep_0.itf.json"))]
    #[case::live(include_str!("../../../../formal/quint/traces/windows_job_accounting_liveStep_0.itf.json"))]
    #[case::field_boundary(include_str!("../../../../formal/quint/traces/windows_job_accounting_boundaryStep_0.itf.json"))]
    #[case::short(include_str!("../../../../formal/quint/traces/windows_job_accounting_shortStep_0.itf.json"))]
    #[case::unwritten(include_str!("../../../../formal/quint/traces/windows_job_accounting_unwrittenStep_0.itf.json"))]
    #[case::excess(include_str!("../../../../formal/quint/traces/windows_job_accounting_excessStep_0.itf.json"))]
    #[case::failure(include_str!("../../../../formal/quint/traces/windows_job_accounting_failureStep_0.itf.json"))]
    fn job_accounting_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let observation = &expected["observation"];
        let reported_count = u32::try_from(number(&observation["active"])).unwrap();
        let reply = if observation["queryOk"] == true {
            Ok(u32::try_from(number(&observation["written"])).unwrap())
        } else {
            Err(io::Error::from_raw_os_error(5))
        };
        let mut count_read = false;
        let result = decode_active_process_count(reply, 44, 48, || {
            count_read = true;
            reported_count
        });
        let found_empty = matches!(result, Ok(0));
        let consumer = &observation["consumer"]["tag"];
        let outcome = match result {
            Ok(0) => "Empty",
            Ok(count) => {
                assert_eq!(count, reported_count);
                "Live"
            }
            Err(ResourceError::Io { operation, source }) => {
                assert_eq!(operation, "query active Job Object process count");
                if source.kind() == io::ErrorKind::InvalidData {
                    "InvalidLength"
                } else {
                    assert_eq!(source.raw_os_error(), Some(5));
                    "QueryFailed"
                }
            }
            other => panic!("unexpected Job Object accounting result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(count_read, expected["countRead"] == true);
        assert_eq!(
            found_empty && consumer == "RunRegistry",
            expected["releaseRoots"] == true
        );
        assert_eq!(
            found_empty && consumer == "RootCleanup",
            expected["quiescent"] == true
        );
    }

    #[rstest::rstest]
    #[case::known_exit(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_knownExitStep_0.itf.json"))]
    #[case::initial_error(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_initialErrorStep_0.itf.json"))]
    #[case::initial_error_signaled(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_initialErrorSignaledStep_0.itf.json"))]
    #[case::initial_error_probe_failed(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_initialErrorProbeFailedStep_0.itf.json"))]
    #[case::initial_error_missing_handle(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_initialErrorMissingHandleStep_0.itf.json"))]
    #[case::missing_handle(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_missingHandleStep_0.itf.json"))]
    #[case::failed_wait_exit(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_failedWaitExitStep_0.itf.json"))]
    #[case::both_errors(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_bothErrorsStep_0.itf.json"))]
    #[case::signaled(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_signaledStep_0.itf.json"))]
    #[case::exit_then_error(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_exitThenErrorStep_0.itf.json"))]
    #[case::final_error(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_finalErrorStep_0.itf.json"))]
    #[case::timeout(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_timeoutStep_0.itf.json"))]
    fn root_exit_barrier_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let retained = Cell::new(true);
        let mut probed = false;
        let mut waited = false;
        let mut rechecked = false;
        let observe = |stage: &str, operation: &'static str| {
            let event = expected[stage]["tag"].as_str().unwrap();
            let recorded = matches!(event, "ExitRecorded" | "ExitThenDrainFailed");
            if recorded {
                retained.set(false);
            }
            RootExitObservation {
                recorded,
                drain: if matches!(event, "DrainFailed" | "ExitThenDrainFailed") {
                    Err(ResourceError::io(
                        operation,
                        io::Error::other("drain failed"),
                    ))
                } else {
                    Ok(DrainStop::Empty)
                },
            }
        };
        let handle_reply = || match expected["wait"]["tag"].as_str().unwrap() {
            "Signaled" => Ok(true),
            "NoSignal" => Ok(false),
            "WaitError" => Err(ResourceError::io(
                "fixture root wait",
                io::Error::other("root wait failed"),
            )),
            tag => panic!("unexpected handle check result: {tag}"),
        };

        let result = wait_for_root_exit(
            || {
                observe("before", "fixture initial drain")
                    .prepare_wait(|| (expected["haveHandle"] == true).then_some(()))
            },
            |&()| {
                probed = true;
                handle_reply()
            },
            |&()| {
                waited = true;
                handle_reply()
            },
            || {
                rechecked = true;
                observe("after", "fixture final drain")
            },
        );
        let outcome = match result {
            Ok(()) => "Confirmed",
            Err(ResourceError::Io { operation, source }) => match operation {
                "fixture initial drain" => "BeforeDrainError",
                "retain root process exit handle" => "MissingHandle",
                "fixture root wait" => "WaitFailed",
                "fixture final drain" => "AfterDrainError",
                _ if source.kind() == io::ErrorKind::TimedOut => "TimedOut",
                _ => panic!("unexpected root barrier error: {operation}: {source}"),
            },
            other => panic!("unexpected root barrier result: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(probed, expected["probed"] == true);
        assert_eq!(waited, expected["waited"] == true);
        assert_eq!(rechecked, expected["rechecked"] == true);
        assert_eq!(retained.get(), expected["retained"] == true);
    }

    #[rstest::rstest]
    #[case::empty(include_str!("../../../../formal/quint/traces/windows_job_notifications_emptyStep_0.itf.json"))]
    #[case::process(include_str!("../../../../formal/quint/traces/windows_job_notifications_processStep_0.itf.json"))]
    #[case::memory(include_str!("../../../../formal/quint/traces/windows_job_notifications_memoryStep_0.itf.json"))]
    #[case::reordered(include_str!("../../../../formal/quint/traces/windows_job_notifications_reorderedStep_0.itf.json"))]
    #[case::error_first(include_str!("../../../../formal/quint/traces/windows_job_notifications_errorFirstStep_0.itf.json"))]
    #[case::error_after_process(include_str!("../../../../formal/quint/traces/windows_job_notifications_errorAfterProcessStep_0.itf.json"))]
    #[case::error_after_memory(include_str!("../../../../formal/quint/traces/windows_job_notifications_errorAfterMemoryStep_0.itf.json"))]
    fn job_notification_classification_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let mut packets = expected["packets"].as_array().unwrap().iter();
        let original = ProcessTermination::Exit(7);
        let result = classify(original, MAX_NOTIFICATION_READS, || {
            match packets.next().expect("read beyond the terminal result")["tag"]
                .as_str()
                .unwrap()
            {
                "MemoryNotice" => Ok(Some(JobNotice::MemoryLimit)),
                "ProcessNotice" => Ok(Some(JobNotice::ProcessLimit)),
                "OtherNotice" => Ok(Some(JobNotice::Other)),
                "QueueEmpty" => Ok(None),
                "ReadError" => Err(ResourceError::io(
                    "read Job Object notification",
                    io::Error::other("fixture notification read failure"),
                )),
                tag => panic!("unexpected Job Object packet: {tag}"),
            }
        });
        let outcome = match result {
            Ok(ProcessTermination::OutOfMemory) => "OutOfMemory",
            Ok(ProcessTermination::ProcessLimit) => "ProcessLimit",
            Ok(reason) if reason == original => "Original",
            Err(ResourceError::Io { operation, source }) => {
                assert_eq!(operation, "read Job Object notification");
                assert_eq!(source.to_string(), "fixture notification read failure");
                "ReadFailed"
            }
            other => panic!("unexpected Job Object classification: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert!(packets.next().is_none());
    }

    #[rstest::rstest]
    #[case::busy(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_busyRootStep_0.itf.json"))]
    #[case::zero_budget(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_zeroBudgetStep_0.itf.json"))]
    #[case::empty_at_limit(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_emptyAtLimitStep_0.itf.json"))]
    fn root_classification_follows_notification_budget(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let budget = usize::try_from(number(&expected["budget"])).unwrap();
        let script = expected["script"].as_array().unwrap();
        let mut reads = 0;
        let actual = classify(ProcessTermination::Exit(7), budget, || {
            let packet = &script[reads]["tag"];
            reads += 1;
            Ok(match packet.as_str().unwrap() {
                "LimitNotice" => Some(JobNotice::ProcessLimit),
                "OtherNotice" | "ExitNotice" => Some(JobNotice::Other),
                "QueueEmpty" => None,
                tag => panic!("unexpected Job Object packet: {tag}"),
            })
        });

        let outcome = match actual {
            Ok(ProcessTermination::ProcessLimit) => "Complete",
            Err(ResourceError::Io { source, .. }) if source.kind() == io::ErrorKind::TimedOut => {
                "TimedOut"
            }
            other => panic!("unexpected root classification: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(u64::try_from(reads).unwrap(), number(&expected["reads"]));
    }

    #[rstest::rstest]
    #[case::busy(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_busyRegistryStep_0.itf.json"))]
    #[case::busy_admission(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_busyAdmissionStep_0.itf.json"))]
    #[case::error_at_limit(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_errorAtLimitStep_0.itf.json"))]
    #[case::error_beyond_limit(include_str!("../../../../formal/quint/traces/windows_job_notification_drain_errorBeyondLimitStep_0.itf.json"))]
    fn registry_drain_follows_notification_budget(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let budget = usize::try_from(number(&expected["budget"])).unwrap();
        let script = expected["script"].as_array().unwrap();
        let mut reads = 0;
        let mut handled = Vec::new();
        let result = drain(
            budget,
            || {
                let packet = &script[reads]["tag"];
                reads += 1;
                match packet.as_str().unwrap() {
                    "QueueEmpty" => Ok(None),
                    "ReadError" => Err(ResourceError::io(
                        "read Job Object notification",
                        io::Error::other("fixture notification read failure"),
                    )),
                    _ => Ok(Some(packet)),
                }
            },
            |packet| {
                handled.push(packet);
                Ok(())
            },
        );
        let outcome = match (expected["scope"]["tag"].as_str(), result) {
            (Some("Admission"), Ok(stop)) => {
                let Err(ResourceError::Io { source, .. }) = stop.require_empty("fixture admission")
                else {
                    panic!("a registration cannot proceed with an unconfirmed queue");
                };
                assert_eq!(source.kind(), io::ErrorKind::TimedOut);
                "TimedOut"
            }
            (_, Ok(DrainStop::Empty)) => "Complete",
            (_, Ok(DrainStop::Limit)) => "Deferred",
            (_, Err(ResourceError::Io { source, .. })) => {
                assert_eq!(source.to_string(), "fixture notification read failure");
                "ReadFailed"
            }
            other => panic!("unexpected registry drain error: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(u64::try_from(reads).unwrap(), number(&expected["reads"]));
        let expected_packets: Vec<_> = expected["handled"]
            .as_array()
            .unwrap()
            .iter()
            .map(|packet| &packet["tag"])
            .collect();
        assert_eq!(handled, expected_packets);
    }
}
