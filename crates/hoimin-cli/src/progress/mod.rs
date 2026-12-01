mod compare;
mod details;
mod duplicate;
pub(crate) mod input;
mod render;

use std::io::Write;

use crate::artifacts::report_archive::{MAX_PROGRESS_INPUTS, ProgressBudget};
use crate::cli::ProgressArgs;
use compare::ProgressAccumulator;
pub use compare::{Comparison, ProgressResult, ProgressState, compare_reports};
use duplicate::DuplicateInputs;
use input::{InputDisposition, read_report_with_fingerprint};
pub use input::{InputReport, ReportReadError, UnusableReason, UsableReport, read_report};

#[derive(Debug, thiserror::Error)]
pub enum ProgressError {
    #[error("progress accepts at most {MAX_PROGRESS_INPUTS} report paths")]
    TooManyInputs,
    #[error(transparent)]
    Input(#[from] ReportReadError),
    #[error("could not serialize progress output: {source}")]
    Serialize {
        #[source]
        source: serde_json::Error,
    },
    #[error("could not write progress output: {source}")]
    Write {
        #[source]
        source: std::io::Error,
    },
}

/// Reads, compares, and renders ordered mutation run reports.
///
/// # Errors
///
/// Returns an error when an input report cannot be read or validated, or output cannot be written.
pub fn run<Stdout, Stderr>(
    args: ProgressArgs,
    stdout: &mut Stdout,
    stderr: &mut Stderr,
) -> Result<(), ProgressError>
where
    Stdout: Write,
    Stderr: Write,
{
    let ProgressArgs {
        reports,
        patience,
        details,
        details_limit,
    } = args;
    if reports.len() > MAX_PROGRESS_INPUTS {
        return Err(ProgressError::TooManyInputs);
    }
    let required = ProgressBudget::required();
    let mut inputs = Vec::with_capacity(reports.len());
    let mut eligibilities = Vec::with_capacity(reports.len().saturating_sub(1));
    let mut accumulator = ProgressAccumulator::new(patience);
    let mut previous = None;
    let mut duplicates = DuplicateInputs::default();
    let final_index = reports.len().saturating_sub(1);
    let mut final_details = None;
    for (index, path) in reports.into_iter().enumerate() {
        let (current, fingerprint) = read_report_with_fingerprint(&path, &required)?;
        let mut disposition = InputDisposition::from(&current);
        disposition.duplicate = duplicates.observe(&path, fingerprint, &inputs);
        inputs.push(disposition);
        if let Some(previous) = previous.as_ref() {
            let limit = (details && index == final_index).then_some(details_limit);
            let (eligibility, changes) =
                accumulator.advance_with_details(previous, &current, limit);
            if let Some(eligibility) = eligibility {
                eligibilities.push(eligibility);
            }
            if limit.is_some() {
                final_details = Some(details::Details::new(
                    index,
                    details_limit,
                    eligibility,
                    changes,
                ));
            }
        }
        previous = Some(current);
    }
    drop(previous);
    let result = accumulator.into_result();
    render::render(
        &inputs,
        &eligibilities,
        &result,
        final_details.as_ref(),
        stdout,
        stderr,
    )
}
