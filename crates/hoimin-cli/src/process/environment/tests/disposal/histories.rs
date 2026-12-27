//! Quint owns filenames and step budgets. The fixture chooses which
//! schedules it can drive and where to install each process barrier.
use crate::quint_itf::states;
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Group {
    max_steps: usize,
    traces: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Index {
    samples: Group,
    scenarios: Group,
}

pub(super) struct Histories {
    stem: String,
    pub(super) all: BTreeMap<String, Vec<Value>>,
}

impl Histories {
    /// Validate the full file set before selecting any subset for replay.
    pub(super) fn load(model: &str) -> Self {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../formal/quint/traces");
        let stem = format!("environment_{model}");
        let index: Index =
            serde_json::from_str(&fs::read_to_string(dir.join(format!("{stem}.json"))).unwrap())
                .unwrap();
        let prefix = format!("{stem}_");
        let mut names: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .filter(|name| name.starts_with(&prefix))
            .collect();
        names.sort();
        let mut expected = Vec::new();
        for group in [&index.samples, &index.scenarios] {
            assert!(group.max_steps > 0, "zero step limit for {stem}");
            assert!(!group.traces.is_empty(), "empty group for {stem}");
            expected.extend_from_slice(&group.traces);
        }
        expected.sort();
        assert_eq!(names, expected, "{stem}");
        let mut all = BTreeMap::new();
        for group in [index.samples, index.scenarios] {
            for name in group.traces {
                let rows = states(&fs::read_to_string(dir.join(&name)).unwrap());
                assert!(
                    !rows.is_empty() && rows.len() - 1 <= group.max_steps,
                    "{name}"
                );
                all.insert(name, rows);
            }
        }
        Self { stem, all }
    }

    pub(super) fn schedule(&self, name: &str) -> &[Value] {
        &self.all[&format!("{}_{name}Step_0.itf.json", self.stem)]
    }
}
