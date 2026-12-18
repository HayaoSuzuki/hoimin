//! Inject a single failure at the JSONL boundary with or without archive buffering.
use super::*;
use crate::shell::RunControl;

#[derive(Default)]
struct Trace {
    line: Vec<u8>,
    summary: bool,
    rejected: bool,
    flushes: usize,
}

struct Output {
    trace: Arc<Mutex<Trace>>,
    fault: String,
}

impl Write for Output {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut t = self.trace.lock().unwrap();
        // Force the terminator into its own write even for the archive tee.
        let n = if bytes.len() > 1 && bytes.ends_with(b"\n") {
            bytes.len() - 1
        } else {
            bytes.len()
        };
        t.line.extend_from_slice(&bytes[..n]);
        let marker = br#""kind":"run_finished""#;
        t.summary |= t.line.windows(marker.len()).any(|w| w == marker);
        let point = if bytes == b"\n" { "newline" } else { "body" };
        if t.summary && !t.rejected && self.fault == point {
            t.rejected = true;
            return Err(io::Error::other("injected summary failure"));
        }
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        let mut t = self.trace.lock().unwrap();
        if !t.summary {
            t.line.clear();
            return Ok(());
        }
        t.flushes += 1;
        if matches!(
            (self.fault.as_str(), t.flushes),
            ("flush", 1) | ("barrier", 2)
        ) {
            t.rejected = true;
            return Err(io::Error::other("injected summary failure"));
        }
        Ok(())
    }
}

async fn replay(row: &Value) -> i32 {
    let dir = tempfile::tempdir().unwrap();
    let control = RunControl::new();
    let trace = Arc::new(Mutex::new(Trace::default()));
    let fault = row["fault"].as_str().unwrap();
    if fault == "cleanup" {
        control.inject_delivery_cleanup_identity_failure();
    }
    let output = Output {
        trace: trace.clone(),
        fault: fault.to_owned(),
    };
    let completion = execute(row, dir.path(), &control, output, Writer::default()).await;
    let code = completion.exit_code;
    let result = completion.into_result();
    let t = trace.lock().unwrap();
    assert!(t.summary, "{row}");
    assert_eq!(t.rejected, !matches!(fault, "none" | "cleanup"), "{row}");
    if fault != "body" {
        let summary: Value = serde_json::from_slice(&t.line).unwrap();
        assert_eq!(summary["exit_code"], row["summary"], "{row}");
    }
    assert_eq!(row["libraryError"], result.is_err(), "{row}: {result:?}");
    if t.rejected {
        assert!(result.unwrap_err().contains("injected summary failure"));
    } else if fault == "cleanup" {
        assert!(
            result
                .unwrap_err()
                .contains(hoimin_core::WORKSPACE_CLEANUP_FAILED)
        );
        assert!(control.delivery_cleanup_sentinel().unwrap().exists());
    }
    let events = control.finalization_events();
    let requests = events
        .iter()
        .filter(|&&e| e == "delivery_cleanup_requested_once")
        .count();
    assert_eq!(row["requests"], requests, "{row}");
    assert_eq!(row["ack"], events.contains(&"output_acknowledged"), "{row}");
    assert_eq!(
        row["saved"],
        dir.path().join("run.jsonl.zst").exists(),
        "{row}"
    );
    code
}

#[tokio::test]
async fn final_delivery_matches_lean() {
    let mut mismatches = Vec::new();
    let mut count = 0;
    for row in cases().filter(|r| r["finalization"] == "delivery") {
        let code = tokio::time::timeout(Duration::from_secs(20), replay(&row))
            .await
            .expect("fixture did not reach shutdown");
        if row["exit"] != code {
            mismatches.push((row, code));
        }
        count += 1;
    }
    assert_eq!(count, 48);
    assert!(
        mismatches.is_empty(),
        "{} mismatches: {mismatches:?}",
        mismatches.len()
    );
}
