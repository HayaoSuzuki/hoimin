"""Verify the published evidence from the documentation tree alone."""

import hashlib
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

if not __debug__:
    raise SystemExit("Run without -O to enable verification.")

archive = Path(__file__).resolve().parents[2]
listed = set()
for line in (archive / "SHA256SUMS").read_text().splitlines():
    digest, name = line.split("  ", 1)
    assert name not in listed, name
    assert hashlib.sha256((archive / name).read_bytes()).hexdigest() == digest, name
    listed.add(name)
actual = {
    path.relative_to(archive).as_posix()
    for path in archive.rglob("*")
    if path.is_file() and path.name not in {"SHA256SUMS", ".DS_Store"}
    and "__pycache__" not in path.parts
}
assert actual == listed, (actual - listed, listed - actual)

records = archive / "records"
progress = (records / "progress.md").read_text().splitlines()
assert sum(line.startswith("Ruling:") for line in progress) == 7
disposition = next(
    line for line in progress
    if line.startswith("- Controller disposition of all six Declinedtojudge items:")
)
assert disposition in (records / "final-controller-dispositions.md").read_text().splitlines()
review = (records / "final-review.md").read_text()
declined = review.split("## Declined to judge", 1)[1].split("## Recommendations", 1)[0]
assert sum(line.startswith("- **") for line in declined.splitlines()) == 6

observation = Path(__file__).with_name("branch-protection-observation.json")
data = json.loads(observation.read_text())
assert data["branch"]["protected"] is True
assert {item["type"] for item in data["effective_rules"]} == {"deletion", "non_fast_forward"}
assert data["branch"]["protection"]["required_status_checks"] == {
    "checks": [], "contexts": [], "enforcement_level": "off"
}

work = archive.parents[1]
topic = "2026-10-19-issue-999-creusot-adoption"
for folder in ("reports", "reviews", "plans", "designs"):
    filename = topic + ("-design.md" if folder == "designs" else ".md")
    page = work / folder / filename
    for link in re.findall(r"\]\(([^\s)]+)", page.read_text()):
        target = urlsplit(link)
        if not target.scheme and target.path:
            assert (page.parent / unquote(target.path)).exists(), (filename, link)
print(f"Verified {len(listed)} files, 7 rulings, 6 dispositions, the branch rules and local links.")
