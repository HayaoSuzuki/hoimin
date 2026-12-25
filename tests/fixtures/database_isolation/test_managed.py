"""Check the CLI adapter independently of subprocess scheduling."""

import json
import tempfile
import unittest
from pathlib import Path

from managed import CORPUS, check_display, check_receipts


def corpus(name):
    rows = CORPUS.with_name(f"{name}.jsonl").read_text().splitlines()
    return [r for r in map(json.loads, rows) if r["mode"] == "strict"]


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

    def test_contaminated_or_misattributed_record(self):
        path = self.root / "2.json"
        actual = json.loads(path.read_text())
        for key, value in [
            ("before", 1),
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
