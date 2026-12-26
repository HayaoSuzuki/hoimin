"""Check the CLI adapter independently of subprocess scheduling."""

import json
import tempfile
import unittest
from itertools import permutations
from pathlib import Path

from managed import CORPUS, check_display, check_receipts
from replay import check_counts, check_report


def corpus(name):
    rows = CORPUS.with_name(f"{name}.jsonl").read_text().splitlines()
    return [r for r in map(json.loads, rows) if r["mode"] == "strict"]


class RunEvidence(unittest.TestCase):
    def setUp(self):
        cases = corpus("database-isolation")
        self.schedule = next(c for c in cases if c["id"] == "parallel")
        self.ids = [None, "left", "right"]
        self.statuses = ["survived", "killed"]
        self.codes = [0, 0, 1]

    def stream(self, starts, finishes):
        events = [
            {"kind": "run_started"},
            {"kind": "baseline_finished", "termination": {"Exit": 0}},
        ]
        for i in starts:
            events.append(
                {
                    "kind": "mutant_started",
                    "mutant_id": self.ids[i],
                    "mutant_sequence": i,
                }
            )
        for i in finishes:
            events.append(
                {
                    "kind": "mutant_finished",
                    "candidate": {"id": self.ids[i], "sequence": i},
                    "outcome": {
                        "executed": {
                            "termination": {"Exit": self.codes[i]},
                            "output_state": "complete",
                        }
                    },
                    "status": self.statuses[i - 1],
                }
            )
        events.append(
            {
                "kind": "run_finished",
                "counts": {**self.schedule["counts"], "score": 0.5},
            }
        )
        return [dict(e, run_id="run", sequence=2 * i) for i, e in enumerate(events, 1)]

    def compare(self, events):
        return check_report(events, self.ids, self.schedule, self.statuses, self.codes)

    def test_independent_announcement_and_return_order(self):
        for starts in [(1, 2), (2, 1)]:
            for finishes in [(1, 2), (2, 1)]:
                with self.subTest(starts=starts, finishes=finishes):
                    self.assertEqual(
                        self.compare(self.stream(starts, finishes)),
                        {"left": "survived", "right": "killed"},
                    )

    def test_all_announcement_and_return_permutations(self):
        events = self.stream([1, 2], [1, 2])
        serial = next(c for c in corpus("database-isolation") if c["id"] == "serial")
        for order in permutations(range(4)):
            body = [events[2 + i] for i in order]
            stream = [
                dict(e, sequence=i)
                for i, e in enumerate([*events[:2], *body, events[-1]], 1)
            ]
            # Indices 0 and 1 denote starts, 2 and 3 their respective finishes.
            for case, valid in [
                (self.schedule, set(order[:2]) == {0, 1}),
                (serial, order == (0, 2, 1, 3)),
            ]:
                with self.subTest(case=case["id"], order=order):
                    if valid:
                        check_report(stream, self.ids, case, self.statuses, self.codes)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "candidate order"):
                            check_report(
                                stream, self.ids, case, self.statuses, self.codes
                            )

    def test_summary_only_mutation(self):
        for key, value in [
            ("score", 1.0),
            ("score", None),
            ("killed", 2),
            ("inconclusive", 1),
            ("survived", True),
        ]:
            with self.subTest(key=key):
                events = self.stream([1, 2], [2, 1])
                events[-1]["counts"][key] = value
                with self.assertRaisesRegex(RuntimeError, "run counts"):
                    self.compare(events)

    def test_bad_pairings_with_the_same_status_totals(self):
        for index, patch in [
            (1, {"termination": "Timeout"}),
            (2, {"mutant_sequence": 2}),
            (3, {"run_id": "other"}),
            (4, {"sequence": 6}),
            (4, {"candidate": {"id": "left", "sequence": 2}}),
            (
                5,
                {
                    "outcome": {
                        "executed": {
                            "termination": {"Exit": 75},
                            "output_state": "complete",
                        }
                    }
                },
            ),
            (
                5,
                {
                    "outcome": {
                        "executed": {
                            "termination": {"Exit": 1},
                            "output_state": "close_timed_out",
                        }
                    }
                },
            ),
        ]:
            with self.subTest(index=index, patch=patch):
                events = self.stream([1, 2], [1, 2])
                events[index].update(patch)
                with self.assertRaises(RuntimeError):
                    self.compare(events)

    def test_timeout_excluded_from_denominator(self):
        case = next(c for c in corpus("database-isolation") if c["id"] == "timeout")
        counts = {**case["counts"], "score": 1.0}
        check_counts(counts, case["counts"])
        for bad in [0.5, True]:
            with self.assertRaisesRegex(RuntimeError, "score|run counts"):
                check_counts({**counts, "score": bad}, case["counts"])

    def test_no_executed_candidate_means_absent_score(self):
        for case in corpus("managed-environment"):
            if case["id"] in (
                "cancel",
                "reset",
                "create",
                "baselineTimeout",
                "baselineFailure",
            ):
                with self.subTest(case=case["id"]):
                    counts = case["counts"]
                    self.assertIsNone(counts["score"])
                    self.assertEqual(counts["not_run"], len(case["results"]))
                    with self.assertRaisesRegex(RuntimeError, "run counts"):
                        check_counts({**counts, "score": 0}, counts)


class ManagedEvidence(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.ids = [None, "left", "right"]
        cases = corpus("managed-environment")
        self.rows = next(c for c in cases if c["id"] == "parallel")["receipts"]
        self.tests = [("a", None), ("a", "left"), ("b", "right")]
        for row, (worker, _) in zip(self.rows, self.tests, strict=True):
            writer = row["writer"]
            record = {
                "run": "run",
                "root": str(self.root / worker),
                "mutant": self.ids[writer - 1],
                "before": row["before"],
                "after": row["after"],
                "code": row["code"],
            }
            (self.root / f"{writer}.json").write_text(json.dumps(record))

    def read(self):
        calls = [(str(self.root / w), mutant) for w, mutant in self.tests]
        return check_receipts(self.root, self.rows, self.ids, "run", calls)

    def test_missing_launch_log_is_detected(self):
        self.assertEqual(self.read(), str(self.root / "a"))
        self.tests = []
        with self.assertRaisesRegex(RuntimeError, "receipt coverage"):
            self.read()

    def test_exact_file_set(self):
        (self.root / "2.json").unlink()
        with self.assertRaisesRegex(RuntimeError, "receipt coverage"):
            self.read()
        # The count is now right, but a writer has been replaced.
        (self.root / "4.json").write_text("{}")
        with self.assertRaisesRegex(RuntimeError, "receipt coverage"):
            self.read()

    def test_swapped_candidates_on_distinct_workers(self):
        self.tests = [("a", None), ("b", "left"), ("a", "right")]
        with self.assertRaisesRegex(RuntimeError, "worker receipts"):
            self.read()

    def test_same_worker_preserves_order_but_files_are_unordered(self):
        self.tests = [("b", "right"), ("a", None), ("a", "left")]
        self.assertEqual(self.read(), str(self.root / "a"))
        self.tests.reverse()
        with self.assertRaisesRegex(RuntimeError, "worker receipts"):
            self.read()

    def test_contaminated_or_misattributed_record(self):
        path = self.root / "2.json"
        actual = json.loads(path.read_text())
        for key, value in [
            ("before", 1),
            ("code", 75),
            ("after", 3),
            ("run", "other"),
            ("mutant", "right"),
            ("root", str(self.root / "b")),
        ]:
            with self.subTest(key=key):
                path.write_text(json.dumps({**actual, key: value}))
                with self.assertRaisesRegex(RuntimeError, "receipt"):
                    self.read()


class OrderedIssues(unittest.TestCase):
    def test_equal_causes_still_have_a_worker_order(self):
        pair = next(
            r
            for r in corpus("environment-disposal")
            if r["hooks"] == ["exit:75", "exit:75"] and not r.get("portablePipes")
        )
        ids = ["h0", "h1"]

        def check(names, level="error"):
            message = ", ".join(
                f"environment.destroy for {name}: Exit(75), output Complete"
                for name in names
            )
            event = {"level": level, "code": "environment.destroy", "message": message}
            return check_display(ids, baseline, pair, json.dumps(event).encode())

        for baseline, peer in (ids, ids[::-1]):
            with self.subTest(baseline=baseline):
                self.assertIsNone(check([baseline, peer]))
                for bad in ([peer, baseline], [baseline, baseline], [baseline]):
                    mismatch = check(bad)
                    self.assertNotEqual(mismatch["expected"], mismatch["actual"])
                self.assertIsNotNone(check([baseline, peer], "warning"))


if __name__ == "__main__":
    unittest.main()
