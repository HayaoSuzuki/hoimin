//! Runner-independent, bounded search for whole Python definition removals.
//! Session owns immutable inputs and speculative evidence; only policy-certified
//! evidence can become an applicable diff.
mod artifact_rollback;
mod artifacts;
mod final_publication;
mod final_report;
mod input;
mod output_directory;
mod runner;
mod session;
use clap::Args;
use std::path::PathBuf;

type ArtifactCheckpoint<'a> = dyn Fn() -> std::io::Result<()> + 'a;

#[derive(Debug, Args)]
pub struct ReduceArgs {
    pub plan: PathBuf,
    #[arg(long, required = true)]
    pub candidate: Vec<String>,
    /// Select root-relative `PATH:QUALNAME_GLOB`; repeat for additional definitions.
    #[arg(long, required = true)]
    pub test: Vec<String>,
    /// Keep definitions using the same `PATH:QUALNAME_GLOB` syntax; keep wins.
    #[arg(long)]
    pub keep: Vec<String>,
    /// Search budget in positive integer milliseconds, including original evaluation and final confirmation.
    #[arg(long, required = true, value_name = "MS")]
    pub total_timeout: String,
    #[arg(long, default_value = "5")]
    pub min_reduction: String,
    /// New artifact directory outside the project.
    #[arg(long, required = true)]
    pub output: PathBuf,
}

pub(crate) async fn run(args: ReduceArgs, stderr: impl std::io::Write + Send + 'static) -> i32 {
    match session::run(args).await {
        Ok(code) => code,
        Err(stop) => {
            crate::write_terminal_error(stop.reason, stderr).await;
            stop.exit_code
        }
    }
}
