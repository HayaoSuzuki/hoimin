use std::io::{self, Read};

use super::{CgroupPopulationError, ResourceError};

const READ_BUFFER_SIZE: usize = 4096;

enum Token {
    Empty,
    Plus,
    Decimal(u32),
    Invalid,
}

impl Token {
    fn append_digit(prefix: u32, byte: u8) -> Self {
        if !byte.is_ascii_digit() {
            return Self::Invalid;
        }
        prefix
            .checked_mul(10)
            .and_then(|value| value.checked_add(u32::from(byte - b'0')))
            .map_or(Self::Invalid, Self::Decimal)
    }

    fn finish(self, visit: &mut impl FnMut(u32)) -> Self {
        match self {
            Self::Empty => Self::Empty,
            Self::Plus | Self::Invalid => Self::Invalid,
            Self::Decimal(pid) => {
                visit(pid);
                Self::Empty
            }
        }
    }

    fn feed(self, byte: u8, visit: &mut impl FnMut(u32)) -> Self {
        if byte.is_ascii_whitespace() {
            return self.finish(visit);
        }
        match self {
            Self::Empty if byte == b'+' => Self::Plus,
            Self::Empty | Self::Plus => Self::append_digit(0, byte),
            Self::Decimal(prefix) => Self::append_digit(prefix, byte),
            Self::Invalid => Self::Invalid,
        }
    }
}

pub(super) fn scan(
    mut input: impl Read,
    read_error: impl Fn(io::Error) -> ResourceError,
    mut check_budget: impl FnMut() -> Result<(), ResourceError>,
    mut visit: impl FnMut(u32),
) -> Result<(), CgroupPopulationError> {
    let mut token = Token::Empty;
    let mut buffer = [0; READ_BUFFER_SIZE];
    loop {
        check_budget().map_err(CgroupPopulationError::Deadline)?;
        let count = match input.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(read_error(error).into()),
        };
        // A later I/O failure takes precedence over any malformed token already read.
        if !matches!(token, Token::Invalid) {
            for &byte in &buffer[..count] {
                token = token.feed(byte, &mut visit);
                if matches!(token, Token::Invalid) {
                    break;
                }
            }
        }
    }
    if matches!(token.finish(&mut visit), Token::Invalid) {
        return Err(ResourceError::InvalidCgroupData("invalid cgroup.procs pid".into()).into());
    }
    Ok(())
}

pub(super) fn contains(
    input: impl Read,
    pid: u32,
    read_error: impl Fn(io::Error) -> ResourceError,
    check_budget: impl FnMut() -> Result<(), ResourceError>,
) -> Result<bool, CgroupPopulationError> {
    let mut found = false;
    scan(input, read_error, check_budget, |candidate| {
        found |= candidate == pid;
    })?;
    Ok(found)
}

#[cfg(test)]
mod tests {
    use std::io::{self, Read};
    use std::path::Path;

    use crate::quint_itf::{number, states};

    use super::{CgroupPopulationError, READ_BUFFER_SIZE, ResourceError, contains, scan};

    struct ScriptedReader<'a> {
        script: std::slice::Iter<'a, serde_json::Value>,
        reached_eof: bool,
    }

    impl Read for ScriptedReader<'_> {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            let Some(event) = self.script.next() else {
                self.reached_eof = true;
                return Ok(0);
            };
            match event["tag"].as_str().unwrap() {
                "Chunk" => {
                    let chunk = event["value"].as_array().unwrap();
                    for (destination, byte) in buffer[..chunk.len()].iter_mut().zip(chunk) {
                        *destination = u8::try_from(number(byte)).unwrap();
                    }
                    Ok(chunk.len())
                }
                "MatchingPid" => (&b"41\n"[..]).read(buffer),
                "InvalidData" => (&b"invalid\n"[..]).read(buffer),
                "End" => {
                    self.reached_eof = true;
                    Ok(0)
                }
                "Interrupted" => Err(io::ErrorKind::Interrupted.into()),
                "Failure" => Err(io::Error::from_raw_os_error(libc::EIO)),
                other => panic!("unexpected read event: {other}"),
            }
        }
    }

    fn read_error(error: io::Error) -> ResourceError {
        super::super::cleanup_error(Path::new("owned-cgroup"), error)
    }

    fn outcome(result: Result<bool, CgroupPopulationError>) -> &'static str {
        match result {
            Ok(true) => "Present",
            Ok(false) => "Absent",
            Err(CgroupPopulationError::Operation(ResourceError::InvalidCgroupData(message)))
                if message == "invalid cgroup.procs pid" =>
            {
                "Malformed"
            }
            Err(CgroupPopulationError::Operation(ResourceError::CgroupCleanup {
                source, ..
            })) if source.raw_os_error() == Some(libc::EIO) => "Unreadable",
            Err(CgroupPopulationError::Deadline(ResourceError::CgroupCleanup {
                source, ..
            })) if source.kind() == io::ErrorKind::TimedOut => "TimedOut",
            other => panic!("unexpected membership result: {other:?}"),
        }
    }

    #[rstest::rstest]
    #[case::split(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_splitStep_0.itf.json"))]
    #[case::bad_suffix(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_badSuffixStep_0.itf.json"))]
    #[case::overflow(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_overflowStep_0.itf.json"))]
    #[case::read_failure(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_readFailureStep_0.itf.json"))]
    #[case::eof(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_eofStep_0.itf.json"))]
    #[case::absent(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_absentStep_0.itf.json"))]
    #[case::sign_only(include_str!("../../../../../formal/quint/traces/cgroup_membership_stream_signOnlyStep_0.itf.json"))]
    fn streaming_membership_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let mut reader = ScriptedReader {
            script: expected["script"].as_array().unwrap().iter(),
            reached_eof: false,
        };
        let outcome = outcome(contains(&mut reader, 41, read_error, || Ok(())));
        assert_eq!(outcome, expected["decision"]["tag"]);
        assert_eq!(reader.script.len(), 0);
        assert_eq!(reader.reached_eof, outcome != "Unreadable");
    }

    #[rstest::rstest]
    #[case::before_read(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_beforeReadStep_0.itf.json"))]
    #[case::after_chunk(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_afterChunkStep_0.itf.json"))]
    #[case::after_interrupt(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_afterInterruptStep_0.itf.json"))]
    #[case::before_eof(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_beforeEofStep_0.itf.json"))]
    #[case::complete(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_completeStep_0.itf.json"))]
    #[case::after_invalid(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_afterInvalidStep_0.itf.json"))]
    #[case::read_failure(include_str!("../../../../../formal/quint/traces/cgroup_membership_read_deadline_readFailureStep_0.itf.json"))]
    fn streaming_membership_read_budget_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let script = expected["script"].as_array().unwrap();
        let limit = number(&expected["limit"]);
        let mut reader = ScriptedReader {
            script: script.iter(),
            reached_eof: false,
        };
        let mut admitted = 0;
        let observed = contains(&mut reader, 41, read_error, || {
            if admitted == limit {
                return Err(read_error(io::ErrorKind::TimedOut.into()));
            }
            admitted += 1;
            Ok(())
        });
        let expected_attempts = number(&expected["attempts"]);
        let attempts = u64::try_from(script.len() - reader.script.len()).unwrap();
        assert_eq!(attempts, expected_attempts);
        assert_eq!(admitted, expected_attempts);
        assert_eq!(outcome(observed), expected["decision"]["tag"]);
    }

    #[test]
    fn membership_scan_retains_decimal_and_separator_semantics() {
        let cases: &[&[u8]] = &[
            b"",
            b" +00041\t0\x0c4294967295\r\n41",
            b"+",
            b"++1",
            b"-0",
            b"41\x0b42",
            b"41\0",
            b"41\xff",
            b"41 4294967296",
            b"+000004294967296",
            "41\u{a0}42".as_bytes(),
        ];
        for &input in cases {
            let expected = input
                .split(u8::is_ascii_whitespace)
                .filter(|token| !token.is_empty())
                .map(|token| std::str::from_utf8(token).ok()?.parse::<u32>().ok())
                .collect::<Option<Vec<_>>>();
            let mut observed = Vec::new();
            let status = scan(input, read_error, || Ok(()), |pid| observed.push(pid));
            assert_eq!(status.ok().map(|()| observed), expected, "{input:?}");
        }
    }

    #[test]
    fn streaming_membership_uses_fixed_read_buffer_for_long_tokens() {
        struct Bounded<R>(R);
        impl<R: Read> Read for Bounded<R> {
            fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
                assert!(buffer.len() <= READ_BUFFER_SIZE);
                self.0.read(buffer)
            }
        }

        let input = io::repeat(b'0').take(1_000_000).chain(&b"41"[..]);
        assert!(contains(Bounded(input), 41, read_error, || Ok(())).unwrap());
    }
}
