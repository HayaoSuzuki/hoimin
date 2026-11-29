use std::io;

use hoimin_core::ProcessTermination;

use super::ResourceError;

pub(super) const MAX_NOTIFICATION_READS: usize = 4096;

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

impl RootExitObservation {
    pub(super) fn retain_handle<Handle>(
        self,
        retain: impl FnOnce() -> Option<Handle>,
    ) -> Result<Option<Handle>, ResourceError> {
        if self.recorded {
            return Ok(None);
        }
        self.drain?;
        retain().map(Some).ok_or_else(|| {
            ResourceError::io(
                "retain root process exit handle",
                io::Error::other("registered root has no process exit handle"),
            )
        })
    }
}

pub(super) fn wait_for_root_exit<Handle>(
    start: impl FnOnce() -> Result<Option<Handle>, ResourceError>,
    wait: impl FnOnce(&Handle) -> Result<bool, ResourceError>,
    observe_again: impl FnOnce() -> RootExitObservation,
) -> Result<(), ResourceError> {
    let Some(handle) = start()? else {
        return Ok(());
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
        DrainStop, JobNotice, MAX_NOTIFICATION_READS, ResourceError, RootExitObservation, classify,
        drain, wait_for_root_exit,
    };

    #[rstest::rstest]
    #[case::known_exit(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_knownExitStep_0.itf.json"))]
    #[case::initial_error(include_str!("../../../../formal/quint/traces/windows_root_exit_barrier_initialErrorStep_0.itf.json"))]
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

        let result = wait_for_root_exit(
            || {
                observe("before", "fixture initial drain")
                    .retain_handle(|| (expected["haveHandle"] == true).then_some(()))
            },
            |&()| {
                waited = true;
                match expected["wait"]["tag"].as_str().unwrap() {
                    "Signaled" => Ok(true),
                    "NoSignal" => Ok(false),
                    "WaitError" => Err(ResourceError::io(
                        "fixture root wait",
                        io::Error::other("root wait failed"),
                    )),
                    tag => panic!("unexpected root wait result: {tag}"),
                }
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
