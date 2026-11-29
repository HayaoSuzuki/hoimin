use std::io;

use super::ResourceError;

pub(super) fn attach<Child>(
    child: Child,
    assign_run: impl FnOnce(&Child) -> Result<(), ResourceError>,
    assign_nested: impl FnOnce(&Child) -> Result<(), ResourceError>,
    register: impl FnOnce(Child) -> Result<(), ResourceError>,
    resume: impl FnOnce() -> Result<(), ResourceError>,
) -> Result<(), ResourceError> {
    assign_run(&child)?;
    let nested = assign_nested(&child);
    // An assigned process must remain tracked even when nested assignment fails.
    let registered = register(child);
    nested?;
    registered?;
    resume()
}

pub(super) fn resume_result(
    previous_count: u32,
    last_error: impl FnOnce() -> io::Error,
) -> Result<(), ResourceError> {
    let error = match previous_count {
        1 => return Ok(()),
        u32::MAX => last_error(),
        0 => io::Error::other("primary thread was already runnable"),
        count => io::Error::other(format!(
            "primary thread remains suspended after one resume (previous suspend count {count})"
        )),
    };
    Err(ResourceError::io("resume suspended primary thread", error))
}

pub(super) fn resume_owned_thread<Handle>(
    expected_pid: u32,
    open: impl FnOnce() -> Result<Handle, ResourceError>,
    read_owner: impl FnOnce(&Handle) -> io::Result<u32>,
    resume: impl FnOnce(&Handle) -> Result<(), ResourceError>,
) -> Result<(), ResourceError> {
    let thread = open()?;
    let actual_pid = read_owner(&thread)
        .map_err(|error| ResourceError::io("verify suspended primary thread owner", error))?;
    if actual_pid != expected_pid {
        return Err(ResourceError::io(
            "verify suspended primary thread owner",
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("thread belongs to process {actual_pid}, expected {expected_pid}"),
            ),
        ));
    }
    resume(&thread)
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};
    use std::io;

    use crate::quint_itf::{number, states};

    use super::{ResourceError, attach, resume_owned_thread, resume_result};

    #[rstest::rstest]
    #[case::owned(include_str!("../../../../formal/quint/traces/windows_thread_owner_ownedStep_0.itf.json"))]
    #[case::foreign(include_str!("../../../../formal/quint/traces/windows_thread_owner_foreignStep_0.itf.json"))]
    #[case::owner_error(include_str!("../../../../formal/quint/traces/windows_thread_owner_ownerErrorStep_0.itf.json"))]
    #[case::open_error(include_str!("../../../../formal/quint/traces/windows_thread_owner_openErrorStep_0.itf.json"))]
    #[case::resume_error(include_str!("../../../../formal/quint/traces/windows_thread_owner_resumeErrorStep_0.itf.json"))]
    fn windows_thread_owner_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let mut opened = false;
        let mut checked = false;
        let mut resume_called = false;

        let outcome = resume_owned_thread(
            41,
            || {
                if input["opens"] == true {
                    opened = true;
                    Ok("opened thread")
                } else {
                    Err(ResourceError::io(
                        "open suspended primary thread",
                        io::Error::other("fixture open failure"),
                    ))
                }
            },
            |&handle| {
                assert_eq!(handle, "opened thread");
                checked = true;
                match input["owner"]["tag"].as_str().unwrap() {
                    "Owned" => Ok(41),
                    "OtherProcess" => Ok(42),
                    "Unreadable" => Err(io::Error::other("fixture owner failure")),
                    tag => panic!("unexpected thread owner observation: {tag}"),
                }
            },
            |&handle| {
                assert_eq!(handle, "opened thread");
                resume_called = true;
                let count = if input["resumeOk"] == true {
                    1
                } else {
                    u32::MAX
                };
                resume_result(count, || io::Error::other("fixture resume failure"))
            },
        );
        let outcome = match outcome {
            Ok(()) => "Resumed",
            Err(ResourceError::Io { operation, source }) => match operation {
                "open suspended primary thread" => {
                    assert_eq!(source.to_string(), "fixture open failure");
                    "OpenFailed"
                }
                "verify suspended primary thread owner"
                    if source.kind() == io::ErrorKind::InvalidData =>
                {
                    "ForeignThread"
                }
                "verify suspended primary thread owner" => {
                    assert_eq!(source.to_string(), "fixture owner failure");
                    "OwnerFailed"
                }
                "resume suspended primary thread" => {
                    assert_eq!(source.to_string(), "fixture resume failure");
                    "ResumeFailed"
                }
                _ => panic!("unexpected thread resume error: {operation}: {source}"),
            },
            other => panic!("unexpected thread resume outcome: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(opened, expected["opened"] == true);
        assert_eq!(checked, expected["checked"] == true);
        assert_eq!(resume_called, expected["resumeCalled"] == true);
    }

    #[rstest::rstest]
    #[case::attached(include_str!("../../../../formal/quint/traces/windows_root_startup_attachedStep_0.itf.json"))]
    #[case::run_failed(include_str!("../../../../formal/quint/traces/windows_root_startup_runFailedStep_0.itf.json"))]
    #[case::nested_failed(include_str!("../../../../formal/quint/traces/windows_root_startup_nestedFailedStep_0.itf.json"))]
    #[case::both_failed(include_str!("../../../../formal/quint/traces/windows_root_startup_bothFailedStep_0.itf.json"))]
    #[case::exit_handle_failed(include_str!("../../../../formal/quint/traces/windows_root_startup_exitHandleFailedStep_0.itf.json"))]
    #[case::resume_api_failed(include_str!("../../../../formal/quint/traces/windows_root_startup_apiFailedStep_0.itf.json"))]
    #[case::already_runnable(include_str!("../../../../formal/quint/traces/windows_root_startup_alreadyRunnableStep_0.itf.json"))]
    #[case::still_suspended(include_str!("../../../../formal/quint/traces/windows_root_startup_stillSuspendedStep_0.itf.json"))]
    fn windows_root_startup_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let retained = Cell::new(false);
        let calls = RefCell::new(Vec::new());
        let previous_count = u32::try_from(number(&input["count"])).unwrap();
        let got_last_error = Cell::new(false);
        let attempt = |field: &str, operation: &'static str| {
            calls.borrow_mut().push(operation);
            if input[field] == true {
                Ok(())
            } else {
                Err(ResourceError::io(
                    operation,
                    io::Error::other("fixture failure"),
                ))
            }
        };

        let result = attach(
            (),
            |&()| attempt("outer", "AssigningRun"),
            |&()| attempt("nested", "AssigningNested"),
            |()| {
                retained.set(true);
                attempt("exitHandle", "Registering")
            },
            || {
                calls.borrow_mut().push("Resuming");
                resume_result(previous_count, || {
                    got_last_error.set(true);
                    io::Error::from_raw_os_error(5)
                })
            },
        );
        let outcome = match result {
            Ok(()) => "Attached",
            Err(ResourceError::Io { operation, source }) => match operation {
                "AssigningRun" => "RunFailed",
                "AssigningNested" => "NestedFailed",
                "Registering" => "RegisterFailed",
                "resume suspended primary thread" if source.raw_os_error() == Some(5) => {
                    "ResumeFailed"
                }
                "resume suspended primary thread"
                    if source.to_string().contains("already runnable") =>
                {
                    "AlreadyRunnable"
                }
                "resume suspended primary thread"
                    if source.to_string().contains("remains suspended") =>
                {
                    "StillSuspended"
                }
                _ => panic!("unexpected startup error: {operation}: {source}"),
            },
            other => panic!("unexpected startup outcome: {other:?}"),
        };
        let stages: Vec<_> = history
            .iter()
            .map(|state| state["s"]["stage"]["tag"].as_str().unwrap())
            .filter(|stage| !matches!(*stage, "New" | "Done"))
            .collect();
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(*calls.borrow(), stages);
        assert_eq!(retained.get(), expected["retained"] == true);
        assert_eq!(
            got_last_error.get(),
            expected["resumeCalled"] == true && previous_count == u32::MAX
        );
    }
}
