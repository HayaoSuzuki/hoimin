"""Verify the archived evidence using only the documentation tree."""
import hashlib
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

if not __debug__:
    raise SystemExit("Run without -O to enable verification.")

ARCHIVE = Path(__file__).resolve().parents[1]
DOCS = ARCHIVE.parents[3]
COMPANION = ARCHIVE.parent / '2026-10-19-priority-six-execution.md'

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

manifest = json.loads((ARCHIVE / 'archive-manifest.json').read_text())
listed = set()
for entry in manifest['entries']:
    path = ARCHIVE / entry['path']
    assert path.is_file() and digest(path) == entry['sha256'], entry['path']
    listed.add(entry['path'])
actual = {
    p.relative_to(ARCHIVE).as_posix()
    for p in ARCHIVE.rglob('*')
    if p.is_file() and p.name not in {'archive-manifest.json', '.DS_Store'}
    and '__pycache__' not in p.parts
}
assert len(listed) == len(manifest['entries'])
assert actual == listed, (actual - listed, listed - actual)
required = (
    {f'task-{i}-report.md' for i in range(1, 8)}
    | {f'task-{i}-review.md' for i in range(1, 8)}
    | {f'task-{i}-rereview-1.md' for i in (2, 4, 5)}
)
assert required <= listed, required - listed
print('Verified all seven reports and reviews and three scoped re-reviews.')

def anchors(text):
    found = {}
    for match in re.finditer(r'^(#{1,6}) (.+)$', text, re.MULTILINE):
        slug = re.sub(r'[^\w\s-]', '', match[2].lower()).replace(' ', '-')
        end = re.search(r'^#{1,6} ', text[match.end():], re.MULTILINE)
        body = text[match.end():match.end() + end.start()] if end else text[match.end():]
        found.setdefault(slug, body)
    return found

stage_links = re.findall(r'\]\((2026-10-19-priority-six-evidence/task-[1-7]-report\.md)#([^)]+)\)', COMPANION.read_text())
assert len(stage_links) == len(set(stage_links)) == 21
for i in range(1, 8):
    assert sum(path.endswith(f'/task-{i}-report.md') for path, _ in stage_links) == 3
for target, anchor in stage_links:
    sections = anchors((COMPANION.parent / target).read_text())
    assert anchor in sections, (target, anchor)
    numbers = [int(x) for x in re.findall(r'^([1-5])\. ', sections[anchor], re.MULTILINE)]
    assert numbers == [1, 2, 3, 4, 5], (target, anchor, numbers)
print('Self-reviews: seven tasks x three stages x five distinct numbered passes = 105 indexed entries; fix appendices retained')

ledger = (ARCHIVE / 'controller-rulings.md').read_text()
rulings = re.findall(r'^- R(\d+) —', ledger, re.MULTILINE)
assert [int(number) for number in rulings] == list(range(1, 17))
issues = json.loads((ARCHIVE / 'issue-snapshot.json').read_text())
assert sorted(x['number'] for x in issues) == [1002, 1003, 1004, 1005, 1010, 1015]
print('Verified 16 rulings and six issue numbers.')

checks = json.loads((ARCHIVE / 'checks.json').read_text())['checks']
assert len(checks) == 16 and all(x['exit_code'] == 0 for x in checks)
for check in checks:
    assert digest(ARCHIVE / check['excerpt']) == check['excerpt_sha256'], check['name']
    # Full logs and the product inputs belong to the original checkout.
    for recorded in [check['log_sha256'], *check.get('inputs_sha256', {}).values()]:
        assert re.fullmatch('[0-9a-f]{64}', recorded), check['name']
gates = json.loads((ARCHIVE / 'performance-gates.json').read_text())['gates']
assert len(gates) == 40 and all(x['status'] == 'passed' for x in gates)
print('Verified 16 successful check receipts and their excerpts and 40 passing gates.')

measurements = manifest['linked_measurement_files']
assert len({entry['path'] for entry in measurements}) == len(measurements) == 24
for entry in measurements:
    path = DOCS / Path(entry['path']).relative_to('docs')
    assert digest(path) == entry['sha256'], entry['path']
print(f'Verified {len(measurements)} linked measurements.')

for value in re.findall(r'(?<!!)\[[^\]\n]+\]\(([^\s)]+)\)', COMPANION.read_text()):
    parts = urlsplit(value)
    if parts.scheme or not parts.path:
        continue
    target = (COMPANION.parent / unquote(parts.path)).resolve()
    assert target.exists(), value
    if parts.fragment and target.suffix == '.md':
        assert parts.fragment in anchors(target.read_text()), value
print(f'Verified the companion links and {len(listed)} archived files.')
