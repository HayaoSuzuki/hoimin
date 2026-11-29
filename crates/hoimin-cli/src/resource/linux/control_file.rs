use std::io::{self, Read};

use super::{CgroupPopulationError, ResourceError};

pub(super) const READ_BUFFER_SIZE: usize = 4096;

pub(super) fn read_chunk(
    input: &mut impl Read,
    buffer: &mut [u8],
    read_error: &impl Fn(io::Error) -> ResourceError,
    check_budget: &mut impl FnMut() -> Result<(), ResourceError>,
) -> Result<usize, CgroupPopulationError> {
    loop {
        check_budget().map_err(CgroupPopulationError::Deadline)?;
        match input.read(buffer) {
            Ok(count) => return Ok(count),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => (),
            Err(error) => return Err(read_error(error).into()),
        }
    }
}

pub(super) fn read_to_end(
    mut input: impl Read,
    read_error: impl Fn(io::Error) -> ResourceError,
    mut check_budget: impl FnMut() -> Result<(), ResourceError>,
) -> Result<Vec<u8>, CgroupPopulationError> {
    let mut contents = Vec::new();
    let mut buffer = [0; READ_BUFFER_SIZE];
    loop {
        let count = read_chunk(&mut input, &mut buffer, &read_error, &mut check_budget)?;
        if count == 0 {
            return Ok(contents);
        }
        contents.extend_from_slice(&buffer[..count]);
    }
}

pub(super) fn finish_optional_read<T>(
    result: Result<T, CgroupPopulationError>,
    check_budget: impl FnOnce() -> Result<(), ResourceError>,
    probe_directory: impl FnOnce() -> Result<bool, ResourceError>,
) -> Result<Option<T>, CgroupPopulationError> {
    match result {
        Ok(contents) => Ok(Some(contents)),
        Err(CgroupPopulationError::Operation(error))
            if matches!(&error, ResourceError::CgroupCleanup { source, .. }
                if source.kind() == io::ErrorKind::NotFound) =>
        {
            check_budget().map_err(CgroupPopulationError::Deadline)?;
            if probe_directory()? {
                Err(error.into())
            } else {
                Ok(None)
            }
        }
        Err(error) => Err(error),
    }
}

#[cfg(test)]
mod tests {
    use std::io::{self, Read};
    use std::path::Path;

    use crate::quint_itf::{number, states};

    use super::{CgroupPopulationError, ResourceError, finish_optional_read, read_to_end};

    struct ScriptedReader<'a>(std::slice::Iter<'a, serde_json::Value>);

    impl Read for ScriptedReader<'_> {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            let reply = self.0.next().expect("no read after the expected reply");
            match reply["tag"].as_str().unwrap() {
                "Data" => (&b"populated 0\n"[..]).read(buffer),
                "Interrupted" => Err(io::ErrorKind::Interrupted.into()),
                "Eof" => Ok(0),
                tag => panic!("unexpected control-file read reply: {tag}"),
            }
        }
    }

    fn read_error(error: io::Error) -> ResourceError {
        super::super::cleanup_error(Path::new("owned-cgroup"), error)
    }

    fn outcome<T: std::fmt::Debug>(
        result: Result<Option<T>, CgroupPopulationError>,
    ) -> &'static str {
        match result {
            Ok(Some(_)) => "Contents",
            Ok(None) => "Absent",
            Err(CgroupPopulationError::Deadline(ResourceError::CgroupCleanup {
                source, ..
            })) if source.kind() == io::ErrorKind::TimedOut => "TimedOut",
            Err(CgroupPopulationError::Operation(ResourceError::CgroupCleanup {
                source, ..
            })) if source.kind() == io::ErrorKind::NotFound => "MissingFile",
            Err(CgroupPopulationError::Operation(ResourceError::CgroupCleanup {
                source, ..
            })) if source.raw_os_error() == Some(libc::EIO) => "Unreadable",
            other => panic!("unexpected control-file result: {other:?}"),
        }
    }

    #[rstest::rstest]
    #[case::after_open(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_afterOpenStep_0.itf.json"))]
    #[case::before_eof(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_beforeEofStep_0.itf.json"))]
    #[case::after_interrupt(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_afterInterruptStep_0.itf.json"))]
    #[case::complete(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_completeStep_0.itf.json"))]
    fn control_file_read_budget_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let script = expected["script"].as_array().unwrap();
        let limit = number(&expected["limit"]);
        assert_eq!(script[0]["tag"], "Opened");
        let mut reader = ScriptedReader(script[1..].iter());
        let mut admitted = 1;
        let result = read_to_end(&mut reader, read_error, || {
            if admitted == limit {
                return Err(read_error(io::ErrorKind::TimedOut.into()));
            }
            admitted += 1;
            Ok(())
        });
        if let Ok(bytes) = &result {
            assert_eq!(bytes, b"populated 0\n");
        }
        let attempts = u64::try_from(script.len() - reader.0.len()).unwrap();
        assert_eq!(attempts, number(&expected["attempts"]));
        assert_eq!(admitted, attempts);
        assert_eq!(outcome(result.map(Some)), expected["outcome"]["tag"]);
    }

    #[rstest::rstest]
    #[case::expired(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_afterMissingStep_0.itf.json"))]
    #[case::exists(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_existingStep_0.itf.json"))]
    #[case::removed(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_removedStep_0.itf.json"))]
    #[case::probe_failed(include_str!("../../../../../formal/quint/traces/cgroup_control_file_deadline_probeFailedStep_0.itf.json"))]
    fn optional_control_file_probe_budget_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let script = expected["script"].as_array().unwrap();
        let limit = number(&expected["limit"]);
        let attempts_before_probe = u64::try_from(script.len() - 1).unwrap();
        assert_eq!(script[script.len() - 2]["tag"], "Missing");
        let mut probed = false;
        let result = finish_optional_read::<()>(
            Err(read_error(io::ErrorKind::NotFound.into()).into()),
            || {
                if attempts_before_probe < limit {
                    Ok(())
                } else {
                    Err(read_error(io::ErrorKind::TimedOut.into()))
                }
            },
            || {
                probed = true;
                match script.last().unwrap()["tag"].as_str().unwrap() {
                    "Exists" => Ok(true),
                    "Gone" => Ok(false),
                    "Failed" => Err(read_error(io::Error::from_raw_os_error(libc::EIO))),
                    tag => panic!("unexpected directory probe reply: {tag}"),
                }
            },
        );
        assert_eq!(
            attempts_before_probe + u64::from(probed),
            number(&expected["attempts"])
        );
        assert_eq!(outcome(result), expected["outcome"]["tag"]);
    }
}
