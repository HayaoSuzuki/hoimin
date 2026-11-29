use hoimin_core::ProcessTermination;

use super::ResourceError;

pub(super) enum JobNotice {
    MemoryLimit,
    ProcessLimit,
    Other,
}

pub(super) fn classify(
    original: ProcessTermination,
    mut next_notice: impl FnMut() -> Result<Option<JobNotice>, ResourceError>,
) -> Result<ProcessTermination, ResourceError> {
    let mut memory_limit = false;
    let mut process_limit = false;
    while let Some(notice) = next_notice()? {
        match notice {
            JobNotice::MemoryLimit => memory_limit = true,
            JobNotice::ProcessLimit => process_limit = true,
            JobNotice::Other => (),
        }
    }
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
    use std::io;

    use hoimin_core::ProcessTermination;

    use crate::quint_itf::states;

    use super::{JobNotice, ResourceError, classify};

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
        let result = classify(original, || {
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
}
