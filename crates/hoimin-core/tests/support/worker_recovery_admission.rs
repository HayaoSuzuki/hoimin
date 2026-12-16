//! Replay an admission refusal on the same active machine. A monitor
//! notification still retires the current request even though the primary
//! error is already present. Compare the secondary list with Lean at every
//! verification and carry the same machine through cleanup and reporting.
use super::{
    Coverage, Graph, Input, InterruptCoverage, Reason, Recovery, Request, Stage, Trace, Witness,
    diagnostic, explore, stop_event,
};
use crate::{FailureEdge, Machine};
use hoimin_core::*;
use serde::Deserialize;

#[derive(Default, Debug, PartialEq)]
pub(crate) struct AdmissionCoverage {
    pub paths: usize,
    pub evidence: usize,
    pub interrupts: InterruptCoverage,
}

#[derive(Deserialize)]
struct Error(String, String);

impl Error {
    fn failure(&self) -> EffectFailure {
        EffectFailure::Other {
            code: self.0.clone(),
            message: self.1.clone(),
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Refusal {
    primary: Error,
    checks: Vec<(Error, Vec<Error>)>,
}

impl Refusal {
    pub(super) fn check_primary(&self, state: &RunState) {
        let report = state.disk_summary().stop.as_ref().expect("missing primary");
        assert_eq!(report.code, self.primary.0);
        assert_eq!(report.message.as_ref(), Some(&self.primary.1));
        assert_eq!((report.owned_bytes, report.available_bytes), (None, None));
    }

    fn check(&self, state: &RunState, expected: &[Error]) {
        self.check_primary(state);
        let report = state.disk_summary().stop.as_ref().unwrap();
        assert_eq!(report.secondary.len(), expected.len());
        for (actual, expected) in report.secondary.iter().zip(expected) {
            let DiskSecondary::Error { code, message } = actual else {
                panic!("monitor observation replaced the projection")
            };
            assert_eq!(code, &expected.0);
            assert_eq!(message, &expected.1);
        }
    }

    fn history(
        &self,
        graph: &Graph,
        path: &Recovery,
        outputs: usize,
        mut trace: Trace<'_>,
        counts: &mut AdmissionCoverage,
    ) {
        let mut ignored = Coverage::default();
        for _ in 0..outputs {
            trace.witness = trace.witness.reply(graph, Input::Ack, 1, &mut ignored);
        }
        let mut expected: &[Error] = &[];
        for (error, next) in &self.checks {
            let w = &trace.witness;
            diagnostic(w.machine.pending.values().next().unwrap(), &w.cause);
            trace = trace.stop(2, false, &mut InterruptCoverage::default());
            let mut w = trace.witness;
            self.check(&w.machine.state, expected);
            let (id, effect) = w.machine.pending.pop_first().unwrap();
            assert_eq!(w.machine.request(&effect), Request::Verify);
            w.cause = error.failure();
            w.machine = w.machine.send(RunEvent::EffectFailed(EffectFailed {
                id,
                failure: w.cause.clone(),
            }));
            expected = next;
            self.check(&w.machine.state, expected);
            trace.witness = w;
            counts.evidence += 1;
        }
        let mut w = trace.witness;
        diagnostic(w.machine.pending.values().next().unwrap(), &w.cause);
        w = w.reply(graph, Input::Ack, 0, &mut ignored);
        w.check(&Stage::Cleanup(false), path, outputs, 2);
        let cleanup = *w.machine.pending.keys().next().unwrap();
        w.machine = w.machine.send(stop_event(2, 77));
        assert!(w.machine.state.is_effect_pending(cleanup));
        self.check(&w.machine.state, expected);
        w = w.reply(graph, Input::Ack, 0, &mut ignored);
        let report = *w.machine.pending.keys().next().unwrap();
        w.machine = w.machine.send(stop_event(2, 99));
        assert!(w.machine.state.is_effect_pending(report));
        w.check(&Stage::Report(DiskCleanupStatus::Clean), path, outputs, 2);
        self.check(&w.machine.state, expected);
        w = w.reply(graph, Input::Ack, 0, &mut ignored);
        if graph.session {
            w.check(&Stage::CloseSession, path, outputs, 2);
            w = w.reply(graph, Input::Ack, 0, &mut ignored);
        }
        w.check(&Stage::Done, path, outputs, 2);
        self.check(&w.machine.state, expected);
    }
}

pub(crate) fn replay(
    graph: &Graph,
    before: &Machine,
    id: EffectId,
    original: &[&RunEffect],
    edge: &FailureEdge,
    counts: &mut AdmissionCoverage,
) {
    let table = &graph.control.interrupt;
    let path = &graph.recoveries[edge.ordinary];
    let outputs = path
        .replies
        .iter()
        .position(|(r, _)| *r == Request::Diagnostic)
        .unwrap();
    for (refusal, code) in table
        .refusals
        .iter()
        .zip([WORKSPACE_SIZE_EXCEEDED, FILESYSTEM_RESERVE_REACHED])
    {
        assert_eq!(refusal.primary.0, code);
        let mut machine = before.clone();
        machine.pending.clear();
        let cause = refusal.primary.failure();
        machine = machine.send(RunEvent::EffectFailed(EffectFailed {
            id,
            failure: cause.clone(),
        }));
        machine.probe_originals(original, edge);
        refusal.check(&machine.state, &[]);
        let trace = Trace {
            witness: Witness {
                machine,
                cursor: 0,
                reason: Reason::Original,
                cause,
                broken: false,
                cleanup: None,
            },
            saved: None,
            first_disk: None,
            disk_events: 0,
            admission: Some(refusal),
        };
        counts.paths += 1;
        refusal.history(graph, path, outputs, trace.clone(), counts);
        if outputs == 2 * graph.jobs.min(graph.outcomes.len()) {
            table
                .admission_peak
                .replay(graph, path, outputs, trace.clone());
            counts.interrupts.peaks += 1;
        }
        explore(
            graph,
            path,
            outputs,
            table.admission[outputs],
            trace,
            &mut counts.interrupts,
        );
    }
}
