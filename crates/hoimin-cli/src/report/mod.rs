pub(crate) mod archive;
pub(crate) mod delivery;
mod jsonl;

use std::io::{self, Write};

use hoimin_core::{EffectFailed, EffectFailure, EmitOutput, OutputEmitted, OutputEvent};

/// Streams execution events as JSON Lines, with diagnostics on stderr.
pub struct ReportHandler<Stdout, Stderr> {
    stdout: Stdout,
    stderr: Stderr,
    lock_stdio_stderr: bool,
    archive: Option<Box<archive::ArchiveOutput>>,
}

impl<Stdout: Write, Stderr: Write> ReportHandler<Stdout, Stderr> {
    pub fn new(stdout: Stdout, stderr: Stderr) -> Self {
        Self {
            stdout,
            stderr,
            lock_stdio_stderr: false,
            archive: None,
        }
    }

    /// Emits and flushes one event before acknowledging delivery.
    ///
    /// # Errors
    ///
    /// Returns an error when the event cannot be serialized or written.
    pub fn handle(&mut self, request: EmitOutput) -> Result<OutputEmitted, EffectFailed> {
        let EmitOutput { id, event } = request;
        if matches!(event, OutputEvent::Diagnostic(_)) {
            // Keep streaming serialization atomic with respect to the tracing
            // output thread. Only owned CLI stdio uses this reentrant lock;
            // arbitrary library writers retain their own synchronization policy.
            let stderr = io::stderr();
            let _record = self.lock_stdio_stderr.then(|| stderr.lock());
            jsonl::write_buffered_event(&mut self.stderr, &event)
                .map_err(|error| serialization_failed(id, &error))?;
            return Ok(OutputEmitted { id });
        }

        let delivered = if let Some(archive) = &mut self.archive {
            let writer = ArchiveTee {
                stdout: &mut self.stdout,
                archive,
            };
            let mut buffered = io::BufWriter::with_capacity(16 * 1024, writer);
            let result = jsonl::write_event(&mut buffered, &event);
            // A failed serialization cannot be resumed by BufWriter::drop.
            let _ = buffered.into_parts();
            if result.is_err() {
                archive.mark_live_failure();
            } else if matches!(event, OutputEvent::RunFinished(_)) {
                archive.mark_summary();
            }
            result
        } else {
            jsonl::write_event(&mut self.stdout, &event)
        };
        delivered.map_err(|error| serialization_failed(id, &error))?;
        Ok(OutputEmitted { id })
    }

    pub(crate) fn flush(&mut self) -> io::Result<()> {
        let stdout = self.stdout.flush();
        if stdout.is_err()
            && let Some(archive) = &mut self.archive
        {
            archive.mark_live_failure();
        }
        let stderr = self.stderr.flush();
        stdout.and(stderr)
    }
}

struct ArchiveTee<'a, W> {
    stdout: &'a mut W,
    archive: &'a mut archive::ArchiveOutput,
}

impl<W: Write> Write for ArchiveTee<'_, W> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let count = self.stdout.write(bytes)?;
        self.archive.feed(&bytes[..count]);
        Ok(count)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stdout.flush()
    }
}

fn serialization_failed(id: hoimin_core::EffectId, error: &serde_json::Error) -> EffectFailed {
    let failure = if error.is_io() {
        EffectFailure::ReportIo {
            operation: "write JSON Lines event".to_owned(),
            message: error.to_string(),
        }
    } else {
        EffectFailure::ReportSerialization {
            message: error.to_string(),
        }
    };
    EffectFailed { id, failure }
}
